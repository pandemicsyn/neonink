import Foundation
@testable import NeonInk
import NeonInkCore
import simd
import XCTest

@MainActor
final class STLPreviewTests: XCTestCase {
    private actor Gate<T: Sendable> {
        private var continuations: [CheckedContinuation<T, any Error>?] = []
        private var startedWaiters: [CheckedContinuation<Void, Never>] = []
        private var startedCount = 0

        func wait() async throws -> T {
            startedCount += 1
            let waiters = startedWaiters
            startedWaiters.removeAll()
            waiters.forEach { $0.resume() }
            return try await withCheckedThrowingContinuation { continuations.append($0) }
        }

        func waitUntilStarted(_ target: Int) async {
            while startedCount < target {
                await withCheckedContinuation { startedWaiters.append($0) }
            }
        }

        func resolve(at index: Int, with result: Result<T, any Error>) {
            guard continuations.indices.contains(index), let cont = continuations[index] else { return }
            continuations[index] = nil
            switch result {
            case .success(let value): cont.resume(returning: value)
            case .failure(let error): cont.resume(throwing: error)
            }
        }
    }

    private actor Counter {
        var value = 0
        func increment() -> Int { value += 1; return value }
    }

    private func makeMesh(size: SIMD3<Float> = SIMD3(10, 20, 30)) -> STLMesh {
        let normal = SIMD3<Float>(0, 0, 1)
        let verts = [
            STLVertex(position: .zero, normal: normal),
            STLVertex(position: SIMD3(size.x, 0, 0), normal: normal),
            STLVertex(position: SIMD3(0, size.y, size.z), normal: normal)
        ]
        return STLMesh(format: .ascii, vertices: verts, bounds: STLBounds(min: .zero, max: size))
    }

    private func makeLoaded(revision: String, url: URL, size: SIMD3<Float> = SIMD3(10, 20, 30)) -> LoadedSTLMesh {
        LoadedSTLMesh(
            mesh: makeMesh(size: size),
            fileURL: url,
            canonicalRelativePath: "models/part.stl",
            fileSizeBytes: 128,
            contentRevision: revision
        )
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkSTLPreviewTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func asciiSTL(scale: Float) -> Data {
        let text = """
        solid tri
          facet normal 0 0 1
            outer loop
              vertex 0 0 0
              vertex \(scale) 0 0
              vertex 0 \(scale) 0
            endloop
          endfacet
        endsolid tri
        """
        return Data(text.utf8)
    }

    func testLocalOnlyRouting() throws {
        let doc = DocumentID(libraryID: UUID(), relativePath: "docs/spec.md")

        XCTAssertTrue(STLPreviewRequest.isLocalSTLReference("part.stl"))
        XCTAssertTrue(STLPreviewRequest.isLocalSTLReference("../models/My%20Part.STL?v=1#view"))
        XCTAssertTrue(STLPreviewRequest.isLocalSTLReference("/assets/cube.stl"))

        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("https://example.com/part.stl"))
        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("http://example.com/part.stl"))
        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("file:///tmp/part.stl"))
        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("mailto:a@b.stl"))
        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("#heading.stl"))
        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("?file=part.stl"))
        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("docs/other.md"))
        XCTAssertFalse(STLPreviewRequest.isLocalSTLReference("models/folder.stl/"))

        let resolved = try STLPreviewRequest.resolve(rawHref: "../models/bracket.stl", from: doc)
        XCTAssertEqual(
            resolved,
            .libraryAsset(libraryID: doc.libraryID, relativePath: "models/bracket.stl", sourceDocumentID: doc)
        )
        XCTAssertNil(try STLPreviewRequest.resolve(rawHref: "https://example.com/bracket.stl", from: doc))
        XCTAssertNil(try STLPreviewRequest.resolve(rawHref: "file:///tmp/bracket.stl", from: doc))
        XCTAssertThrowsError(try STLPreviewRequest.resolve(rawHref: "../../escape.stl", from: doc))
        XCTAssertThrowsError(try STLPreviewRequest.resolve(rawHref: ".hidden/secret.stl", from: doc))
    }

    func testReaderIsolationForRelativeAndStandaloneSTL() throws {
        let dir = try makeTempDir()
        let appSupport = dir.appendingPathComponent("AppSupport", isDirectory: true)
        let libRoot = dir.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libRoot.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libRoot.appendingPathComponent("models"), withIntermediateDirectories: true)
        try Data("# Spec\n\nSee [part](../models/part.stl).".utf8).write(to: libRoot.appendingPathComponent("docs/spec.md"))
        try asciiSTL(scale: 1).write(to: libRoot.appendingPathComponent("models/part.stl"))

        let lib = LibraryRecord(displayName: "Lab", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: lib.id, relativePath: "docs/spec.md")
        let persistence = PersistenceStore(fileURL: appSupport.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: [lib], selectedSidebar: .library(lib.id), currentDocument: docID, appearance: .default))
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(persistence: persistence, changeMonitor: LibraryChangeMonitor(), reviewInboxStore: reviewStore, autoLaunchRestore: false)
        let initialScrollRev = store.scrollRequestRevision

        store.handleLinkTap(rawHref: "../models/part.stl")
        XCTAssertEqual(store.activeSTLPreview, .libraryAsset(libraryID: lib.id, relativePath: "models/part.stl", sourceDocumentID: docID))
        XCTAssertEqual(store.currentDocumentID, docID)
        XCTAssertEqual(store.scrollRequestRevision, initialScrollRev)
        XCTAssertTrue(store.backHistory.isEmpty)
        XCTAssertTrue(store.forwardHistory.isEmpty)

        store.activeSTLPreview = nil
        store.handleLinkTap(rawHref: "../../../escape.stl")
        XCTAssertNil(store.activeSTLPreview)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(store.currentDocumentID, docID)

        store.dismissBanner()
        store.handleLinkTap(rawHref: "file:///tmp/part.stl")
        XCTAssertNil(store.activeSTLPreview)
        XCTAssertEqual(store.statusBanner?.kind, .warning)

        let standaloneURL = dir.appendingPathComponent("standalone.stl")
        try asciiSTL(scale: 2).write(to: standaloneURL)
        store.openStandaloneSTL(url: standaloneURL)
        XCTAssertEqual(store.activeSTLPreview, .standalone(url: standaloneURL))
        XCTAssertEqual(store.currentDocumentID, docID)
        XCTAssertEqual(store.scrollRequestRevision, initialScrollRev)

        store.activeSTLPreview = .libraryAsset(libraryID: lib.id, relativePath: "models/part.stl", sourceDocumentID: docID)
        store.removeLibrary(id: lib.id)
        XCTAssertNil(store.activeSTLPreview)
    }

    func testUnitSelectionDefaultsToRawModelUnits() {
        let controller = STLPreviewController()
        XCTAssertEqual(controller.selectedUnit, .unspecified)
        XCTAssertFalse(controller.selectedUnit.isPhysical)

        let bounds = STLBounds(min: .zero, max: SIMD3(10, 20.5, 0.25))
        XCTAssertEqual(STLDisplayUnit.formatDimensions(bounds: bounds, unit: .unspecified), "10 × 20.5 × 0.25 model units")
        XCTAssertEqual(STLDisplayUnit.formatDimensions(bounds: bounds, unit: .millimeters), "10 × 20.5 × 0.25 mm")
        XCTAssertEqual(STLDisplayUnit.formatDimensions(bounds: bounds, unit: .inches), "10 × 20.5 × 0.25 in")
        XCTAssertTrue(STLDisplayUnit.millimeters.isPhysical)
        let extremeDimensions = STLBounds(min: .zero, max: SIMD3(0.00025, 1e8, 0))
        XCTAssertEqual(STLDisplayUnit.formatDimensions(bounds: extremeDimensions, unit: .unspecified), "0.00025 × 1E+08 × 0 model units")
    }

    func testStaleLoadAndThumbnailResultsAreIgnored() async {
        let loadGate = Gate<LoadedSTLMesh>()
        let thumbGate = Gate<Data>()
        let urlA = URL(fileURLWithPath: "/tmp/a.stl")
        let urlB = URL(fileURLWithPath: "/tmp/b.stl")
        let loadedA = makeLoaded(revision: "rev-a", url: urlA)
        let loadedB = makeLoaded(revision: "rev-b", url: urlB)

        let controller = STLPreviewController(
            meshLoader: { _, _ in try await loadGate.wait() },
            thumbnailRenderer: { _, _ in try await thumbGate.wait() }
        )

        controller.start(request: .standalone(url: urlA), libraryLookup: { _ in nil }, appearance: .light)
        await loadGate.waitUntilStarted(1)
        controller.start(request: .standalone(url: urlB), libraryLookup: { _ in nil }, appearance: .light)
        await loadGate.waitUntilStarted(2)

        await loadGate.resolve(at: 1, with: .success(loadedB))
        await controller.loadTask?.value
        await loadGate.resolve(at: 0, with: .success(loadedA))
        await Task.yield()
        XCTAssertEqual(controller.state, .loaded(loadedB))

        await thumbGate.waitUntilStarted(1)
        controller.updateAppearance(.dark)
        await thumbGate.waitUntilStarted(2)
        let darkThumb = Data("dark".utf8)
        await thumbGate.resolve(at: 1, with: .success(darkThumb))
        await controller.thumbnailTask?.value
        await thumbGate.resolve(at: 0, with: .success(Data("light".utf8)))
        await Task.yield()
        XCTAssertEqual(controller.thumbnailState, .ready(darkThumb))

        controller.release()
    }

    func testLiveLibraryValidationAndIgnoreFailuresAfterDismissOrSwitch() async {
        let libID = UUID()
        var currentLibrary: LibraryRecord? = LibraryRecord(id: libID, displayName: "Lab", rootPath: "/tmp/lab", exclusions: [".git"])
        let gate = Gate<LoadedSTLMesh>()
        let calls = Counter()
        let url = URL(fileURLWithPath: "/tmp/lab/part.stl")
        let req = STLPreviewRequest.libraryAsset(libraryID: libID, relativePath: "part.stl", sourceDocumentID: DocumentID(libraryID: libID, relativePath: "doc.md"))

        let controller = STLPreviewController(
            meshLoader: { _, _ in
                _ = await calls.increment()
                return try await gate.wait()
            },
            thumbnailRenderer: { _, _ in Data("ok".utf8) }
        )

        @MainActor final class PreviewContext { var valid = true }
        let context = PreviewContext()
        controller.start(request: req, libraryLookup: { _ in currentLibrary }, appearance: .light, isContextValid: { context.valid })
        await gate.waitUntilStarted(1)
        // Mutate live library exclusions mid-load: stale result must trigger fresh reload against live library.
        currentLibrary = LibraryRecord(id: libID, displayName: "Lab", rootPath: "/tmp/lab", exclusions: [".git", "part.stl"])
        await gate.resolve(at: 0, with: .success(makeLoaded(revision: "stale", url: url)))
        await gate.waitUntilStarted(2)
        XCTAssertEqual(controller.state, .loading)
        await gate.resolve(at: 1, with: .failure(STLMeshError.excludedPath("part.stl")))
        await controller.loadTask?.value
        XCTAssertEqual(controller.state, .failed(STLMeshError.excludedPath("part.stl").localizedDescription))

        // Failure after switched document is ignored.
        controller.reload()
        await gate.waitUntilStarted(3)
        context.valid = false
        await gate.resolve(at: 2, with: .failure(STLMeshError.ioFailure("late error")))
        await controller.loadTask?.value
        XCTAssertEqual(controller.state, .failed(STLMeshError.excludedPath("part.stl").localizedDescription))

        // Failure after dismissal is ignored and watcher/state released.
        context.valid = true
        controller.reload()
        await gate.waitUntilStarted(4)
        controller.release()
        await gate.resolve(at: 3, with: .failure(STLMeshError.ioFailure("after dismiss")))
        await Task.yield()
        XCTAssertEqual(controller.state, .loading)
        XCTAssertFalse(controller.isWatchingFile)
    }

    func testChangedAssetRefreshesOnAtomicReplaceAndStopsWatchingOnRelease() async throws {
        let dir = try makeTempDir()
        let stlURL = dir.appendingPathComponent("box.stl")
        try asciiSTL(scale: 1).write(to: stlURL, options: .atomic)

        let thumbCounter = Counter()
        let controller = STLPreviewController(
            thumbnailRenderer: { mesh, _ in
                let count = await thumbCounter.increment()
                return Data("thumb-\(count)-\(mesh.bounds.maxExtent)".utf8)
            }
        )

        controller.start(request: .standalone(url: stlURL), libraryLookup: { _ in nil }, appearance: .light)
        await controller.loadTask?.value
        await controller.thumbnailTask?.value

        guard case .loaded(let first) = controller.state else {
            return XCTFail("Expected initial STL load to succeed, got \(controller.state)")
        }
        XCTAssertTrue(controller.isWatchingFile)
        XCTAssertEqual(first.mesh.bounds.maxExtent, 1, accuracy: 0.001)

        try asciiSTL(scale: 4).write(to: stlURL, options: .atomic)

        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if case .loaded(let updated) = controller.state, updated.contentRevision != first.contentRevision {
                break
            }
            try await Task.sleep(for: .milliseconds(40))
        }
        await controller.thumbnailTask?.value

        guard case .loaded(let refreshed) = controller.state else {
            return XCTFail("Expected refreshed STL load, got \(controller.state)")
        }
        XCTAssertNotEqual(refreshed.contentRevision, first.contentRevision)
        XCTAssertEqual(refreshed.mesh.bounds.maxExtent, 4, accuracy: 0.001)
        let renderCount = await thumbCounter.value
        XCTAssertEqual(renderCount, 2)

        controller.release()
        XCTAssertFalse(controller.isWatchingFile)
        XCTAssertEqual(controller.state, .loading)
        XCTAssertEqual(controller.thumbnailState, .idle)
        XCTAssertNil(controller.thumbnailImage)
    }
}
