import AppKit
import Darwin
import Foundation
import NeonInkCore
import Observation
import UniformTypeIdentifiers

enum STLPreviewRequest: Identifiable, Equatable, Hashable, Sendable {
    case standalone(url: URL)
    case libraryAsset(libraryID: UUID, relativePath: String, sourceDocumentID: DocumentID? = nil)

    var id: String {
        switch self {
        case .standalone(let url): "standalone:\(url.path)"
        case .libraryAsset(let id, let path, _): "library:\(id.uuidString):\(path)"
        }
    }

    var libraryID: UUID? { if case .libraryAsset(let id, _, _) = self { id } else { nil } }
    var sourceDocumentID: DocumentID? { if case .libraryAsset(_, _, let doc) = self { doc } else { nil } }
    var subtitle: String { if case .libraryAsset(_, let path, _) = self { path } else if case .standalone(let url) = self { url.path } else { "" } }
    var displayTitle: String { (subtitle as NSString).lastPathComponent }
    static var contentType: UTType { UTType(filenameExtension: "stl") ?? .data }

    static func isLocalSTLReference(_ rawHref: String) -> Bool {
        STLMeshLoader.isLocalSTLReference(rawHref)
    }

    static func resolve(rawHref: String, from document: DocumentID) throws -> STLPreviewRequest? {
        guard isLocalSTLReference(rawHref) else { return nil }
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
        return v.formatted(.number.locale(Locale(identifier: "en_US_POSIX")).grouping(.never).precision(.fractionLength(0 ... 2)))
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
    @ObservationIgnored private var currentRequest: STLPreviewRequest?
    @ObservationIgnored private var appearance: STLMetalAppearance = .light
    @ObservationIgnored private var libraryLookup: (@MainActor (UUID) -> LibraryRecord?)?
    @ObservationIgnored private var isContextValid: (@MainActor () -> Bool)?
    @ObservationIgnored private var loadGen: UInt64 = 0
    @ObservationIgnored private var thumbGen: UInt64 = 0
    @ObservationIgnored private var watchSources: [any DispatchSourceFileSystemObject] = []
    @ObservationIgnored private var watchDebounceTask: Task<Void, Never>?
    @ObservationIgnored var loadTask: Task<Void, Never>?
    @ObservationIgnored var thumbnailTask: Task<Void, Never>?
    var isWatchingFile: Bool { !watchSources.isEmpty }

    init(
        meshLoader: @escaping MeshLoader = { req, lib in
            switch req {
            case .standalone(let url): return try await STLMeshLoader.load(standaloneURL: url)
            case .libraryAsset(let id, let path, _):
                guard let lib else { throw STLMeshError.libraryUnavailable(libraryID: id) }
                return try await STLMeshLoader.load(relativePath: path, in: lib)
            }
        },
        thumbnailRenderer: @escaping ThumbnailRenderer = { try await STLMetalThumbnail.render(mesh: $0, pixelSize: CGSize(width: 1600, height: 1000), appearance: $1, camera: STLMetalCamera(zoom: 1.18)) }
    ) { self.meshLoader = meshLoader; self.thumbnailRenderer = thumbnailRenderer }

    isolated deinit { release() }

    func start(
        request: STLPreviewRequest,
        libraryLookup: @escaping @MainActor (UUID) -> LibraryRecord?,
        appearance: STLMetalAppearance,
        isContextValid: @escaping @MainActor () -> Bool = { true }
    ) {
        let isNew = currentRequest != request
        currentRequest = request; self.libraryLookup = libraryLookup; self.appearance = appearance; self.isContextValid = isContextValid
        if isNew {
            viewMode = .thumbnail; camera = .default; state = .loading; resetThumbnail()
            if case .standalone(let url) = request { armWatcher(for: url) } else { stopWatcher() }
        }
        reload()
    }

    func reload() {
        guard let request = currentRequest, isContextValid?() ?? true else { return }
        loadGen &+= 1; let gen = loadGen, library = request.libraryID.flatMap { libraryLookup?($0) }, loader = meshLoader
        loadTask?.cancel()
        loadTask = Task { @MainActor [weak self] in
            do {
                let loaded = try await loader(request, library)
                guard let self, self.isCurrent(request), self.loadGen == gen else { return }
                if let libID = request.libraryID {
                    guard let live = self.libraryLookup?(libID) else { return }
                    if live.rootPath != library?.rootPath || live.rootIdentity != library?.rootIdentity || live.exclusions != library?.exclusions {
                        self.reload(); return
                    }
                }
                let unchanged = if case .loaded(let cur) = self.state { cur.contentRevision == loaded.contentRevision && cur.fileURL == loaded.fileURL } else { false }
                self.armWatcher(for: loaded.fileURL)
                guard !unchanged else { return }
                self.state = .loaded(loaded)
                self.renderThumbnail(for: loaded.mesh, request: request)
            } catch is CancellationError { return } catch {
                guard let self, self.isCurrent(request), self.loadGen == gen else { return }
                if let libID = request.libraryID, library != nil, self.libraryLookup?(libID) == nil { return }
                self.resetThumbnail(); self.state = .failed(error.localizedDescription)
            }
        }
    }

    func updateAppearance(_ next: STLMetalAppearance) {
        guard next != appearance else { return }
        appearance = next
        if case .loaded(let loaded) = state, let request = currentRequest { renderThumbnail(for: loaded.mesh, request: request) }
    }

    func release() {
        loadGen &+= 1; loadTask?.cancel(); loadTask = nil
        resetThumbnail(); stopWatcher()
        currentRequest = nil; libraryLookup = nil; isContextValid = nil
        state = .loading; viewMode = .thumbnail
    }

    private func isCurrent(_ request: STLPreviewRequest) -> Bool { currentRequest == request && !Task.isCancelled && (isContextValid?() ?? true) }
    private func resetThumbnail() { thumbGen &+= 1; thumbnailTask?.cancel(); thumbnailTask = nil; thumbnailState = .idle }
    private func stopWatcher() { watchDebounceTask?.cancel(); watchDebounceTask = nil; watchSources.forEach { $0.cancel() }; watchSources.removeAll() }

    private func armWatcher(for url: URL) {
        stopWatcher()
        let specs: [(String, Int32, DispatchSource.FileSystemEvent)] = [
            (url.deletingLastPathComponent().path, O_EVTONLY | O_CLOEXEC, [.write, .rename, .delete, .attrib]),
            (url.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC, [.write, .extend, .delete, .rename, .attrib])
        ]
        watchSources = specs.compactMap { path, flags, mask in
            let fd = Darwin.open(path, flags); guard fd >= 0 else { return nil }
            let src = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: mask, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.watchDebounceTask?.cancel()
                    self?.watchDebounceTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(75))
                        guard let self, !Task.isCancelled else { return }
                        self.reload()
                    }
                }
            }
            src.setCancelHandler { _ = Darwin.close(fd) }; src.resume(); return src
        }
    }

    private func renderThumbnail(for mesh: STLMesh, request: STLPreviewRequest) {
        thumbGen &+= 1; let gen = thumbGen, targetAppearance = appearance, renderer = thumbnailRenderer
        thumbnailTask?.cancel(); thumbnailState = .rendering
        thumbnailTask = Task { @MainActor [weak self] in
            do {
                let data = try await renderer(mesh, targetAppearance)
                guard let self, self.isCurrent(request), self.thumbGen == gen else { return }
                self.thumbnailState = .ready(data)
            } catch is CancellationError { return } catch {
                guard let self, self.isCurrent(request), self.thumbGen == gen else { return }
                self.thumbnailState = .failed(error.localizedDescription)
            }
        }
    }
}
