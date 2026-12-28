import AppKit
import Foundation
import NeonInkCore
import Observation
import UniformTypeIdentifiers

enum STLPreviewRequest: Identifiable, Equatable, Hashable, Sendable {
    case standalone(url: URL)
    case libraryAsset(libraryID: UUID, relativePath: String, sourceDocumentID: DocumentID? = nil)

    var id: Self { self }

    var libraryID: UUID? { if case .libraryAsset(let id, _, _) = self { id } else { nil } }
    var sourceDocumentID: DocumentID? { if case .libraryAsset(_, _, let doc) = self { doc } else { nil } }
    var subtitle: String {
        switch self {
        case .libraryAsset(_, let path, _): path
        case .standalone(let url): url.path
        }
    }

    var displayTitle: String { (subtitle as NSString).lastPathComponent }
    static var contentType: UTType { UTType(filenameExtension: "stl") ?? .data }

    static func resolve(rawHref: String, from document: DocumentID) throws -> STLPreviewRequest? {
        guard STLMeshLoader.isLocalSTLReference(rawHref) else { return nil }
        let path = try STLMeshLoader.resolveRelativePath(reference: rawHref, relativeToDocumentPath: document.relativePath)
        return .libraryAsset(libraryID: document.libraryID, relativePath: path, sourceDocumentID: document)
    }
}

enum STLDisplayUnit: String, CaseIterable, Identifiable, Sendable {
    case unspecified = "model units", millimeters = "mm", centimeters = "cm", meters = "m", inches = "in"
    var id: String { rawValue }
    var symbol: String { rawValue }
    var isPhysical: Bool { self != .unspecified }
    var label: String {
        switch self {
        case .unspecified: "Model units"
        case .millimeters: "Millimeters (mm)"
        case .centimeters: "Centimeters (cm)"
        case .meters: "Meters (m)"
        case .inches: "Inches (in)"
        }
    }

    static func formatDimensions(bounds: STLBounds, unit: STLDisplayUnit) -> String {
        let s = bounds.size
        return "\(scalar(s.x)) × \(scalar(s.y)) × \(scalar(s.z)) \(unit.symbol)"
    }

    private static func scalar(_ v: Float) -> String {
        guard v.isFinite else { return "—" }
        if v != 0, abs(v) < 0.01 || abs(v) >= 1_000_000 {
            return String(format: "%.4g", locale: Locale(identifier: "en_US_POSIX"), v)
        }
        return v.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.fractionLength(0...2)))
    }
}

@MainActor
@Observable
final class STLPreviewController {
    enum LoadState: Equatable { case loading, loaded(LoadedSTLMesh), failed(String) }
    enum ThumbnailState: Equatable { case idle, rendering, ready(Data), failed(String) }
    enum ViewMode: String, CaseIterable, Identifiable, Sendable { case thumbnail, interactive; var id: String { rawValue } }
    typealias MeshLoader = @Sendable (STLPreviewRequest, LibraryRecord?) async throws -> LoadedSTLMesh
    typealias ThumbnailRenderer = @Sendable (STLMesh, STLMetalAppearance) async throws -> Data

    private(set) var state: LoadState = .loading
    private(set) var thumbnailImage: NSImage?
    private(set) var thumbnailState: ThumbnailState = .idle {
        didSet { thumbnailImage = if case .ready(let data) = thumbnailState { NSImage(data: data) } else { nil } }
    }

    var viewMode: ViewMode = .thumbnail
    var selectedUnit: STLDisplayUnit = .unspecified
    var camera: STLMetalCamera = .default

    private let meshLoader: MeshLoader
    private let thumbnailRenderer: ThumbnailRenderer
    private let watcherTimings: STLAssetWatcher.Timings
    @ObservationIgnored private var currentRequest: STLPreviewRequest?
    @ObservationIgnored private var appearance: STLMetalAppearance = .light
    @ObservationIgnored private var libraryLookup: (@MainActor (UUID) -> LibraryRecord?)?
    @ObservationIgnored private var isContextValid: (@MainActor () -> Bool)?
    @ObservationIgnored private var loadGen: UInt64 = 0
    @ObservationIgnored private var thumbGen: UInt64 = 0
    @ObservationIgnored private var watcher: STLAssetWatcher?
    @ObservationIgnored private var loadedLibrary: LibraryRecord?
    @ObservationIgnored private(set) var loadTask: Task<Void, Never>?
    @ObservationIgnored private(set) var thumbnailTask: Task<Void, Never>?
    private(set) var isWatchingFile = false

    init(
        meshLoader: @escaping MeshLoader = { req, lib in
            switch req {
            case .standalone(let url): return try await STLMeshLoader.load(standaloneURL: url)
            case .libraryAsset(let id, let path, _):
                guard let lib else { throw STLMeshError.libraryUnavailable(libraryID: id) }
                return try await STLMeshLoader.load(relativePath: path, in: lib)
            }
        },
        thumbnailRenderer: @escaping ThumbnailRenderer = { try await STLMetalThumbnail.render(mesh: $0, pixelSize: STLMetalThumbnail.previewSize, appearance: $1, camera: STLMetalThumbnail.previewCamera) },
        watcherTimings: STLAssetWatcher.Timings = .default
    ) {
        self.meshLoader = meshLoader
        self.thumbnailRenderer = thumbnailRenderer
        self.watcherTimings = watcherTimings
    }

    isolated deinit { release() }

    func start(
        request: STLPreviewRequest,
        libraryLookup: @escaping @MainActor (UUID) -> LibraryRecord?,
        appearance: STLMetalAppearance,
        isContextValid: @escaping @MainActor () -> Bool = { true }
    ) {
        if request != currentRequest {
            release()
            camera = .default
            selectedUnit = .unspecified
        }
        currentRequest = request
        self.libraryLookup = libraryLookup
        self.appearance = appearance
        self.isContextValid = isContextValid
        reload()
    }

    func reload() {
        guard let request = currentRequest, isContextValid?() == true else { return }
        let library = request.libraryID.flatMap { libraryLookup?($0) }
        if let loadedLibrary, Self.scopeChanged(loadedLibrary, library) { clearAsset() }
        loadTask?.cancel()
        // Keep listening through a partial write or a delete/recreate gap. A
        // verified replacement takes ownership only after its sources are armed.
        loadGen &+= 1
        let generation = loadGen
        let loader = meshLoader
        loadTask = Task { [weak self] in
            do {
                // The new watcher checks for changes between opening and watching.
                // Retry a bounded number of times before offering a manual reload.
                for _ in 0..<3 {
                    try Task.checkCancellation()
                    let loaded = try await loader(request, library)
                    guard let self, self.loadGen == generation, self.validate(request, expected: library) else { return }
                    let next = STLAssetWatcher(timings: watcherTimings)
                    let target: STLAssetWatcher.Target
                    switch request {
                    case .standalone:
                        target = .standalone(canonicalURL: loaded.fileURL)
                    case .libraryAsset(let id, let path, _):
                        guard let library else { throw STLMeshError.libraryUnavailable(libraryID: id) }
                        target = .library(library: library, relativePath: loaded.canonicalRelativePath ?? path)
                    }
                    let outcome = await next.arm(target: target, loaded: loaded) { [weak self, weak next] in
                        Task { @MainActor in
                            guard let self, let next, self.watcher === next || self.loadGen == generation else { return }
                            self.reload()
                        }
                    }
                    guard self.loadGen == generation, self.validate(request, expected: library) else {
                        await next.stop()
                        return
                    }
                    if outcome == .needsReload { continue }
                    self.stopWatching()
                    self.isWatchingFile = outcome == .watching
                    self.watcher = self.isWatchingFile ? next : nil
                    self.loadedLibrary = library
                    if case .loaded(let previous) = self.state,
                       previous.contentRevision == loaded.contentRevision,
                       previous.fileURL == loaded.fileURL {
                        if case .failed = self.thumbnailState {
                            self.renderThumbnail(loaded, request: request, library: library)
                        }
                        return
                    }
                    self.state = .loaded(loaded)
                    self.renderThumbnail(loaded, request: request, library: library)
                    return
                }
                throw STLMeshError.ioFailure("The model changed while opening. Try reloading it.")
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.loadGen == generation, self.validate(request, expected: library) else { return }
                self.clearAsset(keepingWatch: Self.mayRecoverAfterSave(error))
                self.state = .failed(error.localizedDescription)
            }
        }
    }

    func updateAppearance(_ next: STLMetalAppearance) {
        guard next != appearance else { return }
        appearance = next
        guard case .loaded(let loaded) = state, let request = currentRequest,
              validate(request, expected: loadedLibrary) else { return }
        renderThumbnail(loaded, request: request, library: loadedLibrary)
    }

    func release() {
        loadGen &+= 1
        loadTask?.cancel()
        loadTask = nil
        clearAsset()
        currentRequest = nil
        libraryLookup = nil
        isContextValid = nil
        viewMode = .thumbnail
    }

    private func renderThumbnail(_ loaded: LoadedSTLMesh, request: STLPreviewRequest, library: LibraryRecord?) {
        thumbGen &+= 1
        let generation = thumbGen
        let renderer = thumbnailRenderer
        let targetAppearance = appearance
        thumbnailTask?.cancel()
        thumbnailState = .rendering
        thumbnailTask = Task { [weak self] in
            let result: ThumbnailState
            do {
                result = try await .ready(renderer(loaded.mesh, targetAppearance))
            } catch is CancellationError {
                return
            } catch {
                result = .failed(error.localizedDescription)
            }
            guard let self, self.thumbGen == generation, self.validate(request, expected: library) else { return }
            self.thumbnailState = result
        }
    }

    static func scopeChanged(_ old: LibraryRecord?, _ new: LibraryRecord?) -> Bool {
        old?.id != new?.id || old?.rootPath != new?.rootPath || old?.rootIdentity != new?.rootIdentity || old?.exclusions != new?.exclusions
    }

    private func validate(_ request: STLPreviewRequest, expected: LibraryRecord?) -> Bool {
        guard currentRequest == request, !Task.isCancelled else { return false }
        guard isContextValid?() == true else {
            if watcher != nil || thumbnailTask != nil { clearAsset() }
            return false
        }
        guard let id = request.libraryID else { return true }
        let live = libraryLookup?(id)
        guard Self.scopeChanged(expected, live) else { return true }
        clearAsset()
        if live != nil { reload() }
        return false
    }

    private func stopWatching() {
        isWatchingFile = false
        if let watcher {
            self.watcher = nil
            Task { await watcher.stop() }
        }
    }

    private static func mayRecoverAfterSave(_ error: Error) -> Bool {
        guard let error = error as? STLMeshError else { return false }
        switch error {
        case .fileNotFound, .emptyInput, .emptyMesh, .truncatedData, .malformedData, .nonFiniteValue,
             .fileTooLarge, .triangleLimitExceeded:
            return true
        default: return false
        }
    }

    private func clearAsset(keepingWatch: Bool = false) {
        if !keepingWatch {
            stopWatching()
            loadedLibrary = nil
        }
        thumbGen &+= 1
        thumbnailTask?.cancel()
        thumbnailTask = nil
        thumbnailState = .idle
        state = .loading
    }
}
