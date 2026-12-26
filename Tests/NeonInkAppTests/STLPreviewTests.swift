import Foundation
@testable import NeonInk
import NeonInkCore
import simd
import XCTest

@MainActor
final class STLPreviewTests: XCTestCase {
    private static let testWatcherTimings = STLAssetWatcher.Timings(
        parentQuietPeriod: .milliseconds(15),
        fileWriteQuietPeriod: .milliseconds(35),
        settleDelay: .milliseconds(10)
    )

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

        store.banners.dismissBanner()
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
        let url = URL(fileURLWithPath: "/tmp/lab/part.stl")
        let req = STLPreviewRequest.libraryAsset(libraryID: libID, relativePath: "part.stl", sourceDocumentID: DocumentID(libraryID: libID, relativePath: "doc.md"))

        let controller = STLPreviewController(
            meshLoader: { _, _ in try await gate.wait() },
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

    func testScopeChangeDiscardsPendingThumbnailAndStopsWatching() async throws {
        let directory = try makeTempDir()
        let file = directory.appendingPathComponent("part.stl")
        try asciiSTL(scale: 2).write(to: file)
        var library = LibraryRecord(id: UUID(), displayName: "Lab", rootPath: directory.path, exclusions: [])
        let source = DocumentID(libraryID: library.id, relativePath: "doc.md")
        let image = Gate<Data>()
        let controller = STLPreviewController(thumbnailRenderer: { _, _ in try await image.wait() })
        defer { controller.release() }
        controller.start(
            request: .libraryAsset(libraryID: library.id, relativePath: "part.stl", sourceDocumentID: source),
            libraryLookup: { _ in library }, appearance: .light
        )
        await controller.loadTask?.value
        guard controller.isWatchingFile else { return XCTFail("Expected a verified watch") }
        await image.waitUntilStarted(1)
        library.exclusions = ["part.stl"]
        let pending = controller.thumbnailTask
        await image.resolve(at: 0, with: .success(Data("stale".utf8)))
        await pending?.value
        await controller.loadTask?.value
        XCTAssertEqual(controller.state, .failed(STLMeshError.excludedPath("part.stl").localizedDescription))
        XCTAssertEqual(controller.thumbnailState, .idle)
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
            },
            watcherTimings: Self.testWatcherTimings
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

        try await waitUntil {
            if case .loaded(let updated) = controller.state { updated.contentRevision != first.contentRevision } else { false }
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

    private func waitUntil(_ condition: @MainActor () -> Bool, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The model did not reach its expected state", line: line)
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testSiblingSavesDoNotReloadWhileInPlaceAtomicAndSymlinkChangesDo() async throws {
        let dir = try makeTempDir()
        let libRoot = dir.appendingPathComponent("Lib", isDirectory: true)
        let models = libRoot.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let stlURL = models.appendingPathComponent("part.stl")
        try asciiSTL(scale: 1).write(to: stlURL, options: .atomic)
        let lib = LibraryRecord(displayName: "CAD", rootPath: libRoot.path, rootIdentity: LibraryRootIdentity.capture(at: libRoot))
        let req = STLPreviewRequest.libraryAsset(libraryID: lib.id, relativePath: "models/part.stl")
        let loads = Counter(), thumbs = Counter()
        let controller = STLPreviewController(
            meshLoader: { r, rec in
                _ = await loads.increment()
                guard case .libraryAsset(_, let rel, _) = r, let rec else { throw STLMeshError.libraryUnavailable(libraryID: lib.id) }
                return try await STLMeshLoader.load(relativePath: rel, in: rec)
            },
            thumbnailRenderer: { m, _ in
                let n = await thumbs.increment()
                return Data("t-\(n)-\(m.bounds.maxExtent)".utf8)
            },
            watcherTimings: Self.testWatcherTimings
        )

        controller.start(request: req, libraryLookup: { _ in lib }, appearance: .light)
        await controller.loadTask?.value
        await controller.thumbnailTask?.value
        XCTAssertTrue(controller.isWatchingFile)

        // Unrelated sibling create + atomic save in the same directory must not reload the mesh
        let sibling = models.appendingPathComponent("notes.md")
        try Data("# hi".utf8).write(to: sibling)
        try Data("# updated".utf8).write(to: sibling, options: .atomic)
        try await Task.sleep(for: .milliseconds(75))
        let sLoads = await loads.value, sThumbs = await thumbs.value
        XCTAssertEqual(sLoads, 1)
        XCTAssertEqual(sThumbs, 1)

        // In-place edit (same inode) and atomic replace (new inode) both refresh
        try asciiSTL(scale: 2).write(to: stlURL)
        try await waitUntil { if case .loaded(let m) = controller.state { m.mesh.bounds.maxExtent == 2 } else { false } }
        await controller.thumbnailTask?.value
        let inPlaceLoads = await loads.value
        XCTAssertEqual(inPlaceLoads, 2)

        try asciiSTL(scale: 4).write(to: stlURL, options: .atomic)
        try await waitUntil { if case .loaded(let m) = controller.state { m.mesh.bounds.maxExtent == 4 } else { false } }
        await controller.thumbnailTask?.value
        let atomicLoads = await loads.value
        XCTAssertEqual(atomicLoads, 3)

        // Replacing target with a symlink fails and releases the watch
        let outside = dir.appendingPathComponent("outside.stl")
        try asciiSTL(scale: 9).write(to: outside)
        try FileManager.default.removeItem(at: stlURL)
        try FileManager.default.createSymbolicLink(at: stlURL, withDestinationURL: outside)
        try await waitUntil { if case .failed = controller.state { true } else { false } }
        XCTAssertEqual(controller.state, .failed(STLMeshError.symlinkNotAllowed("models/part.stl").localizedDescription))
        XCTAssertFalse(controller.isWatchingFile)
        controller.release()
    }

    func testPreviewRecoversAfterAnIncompleteExportAndDeletionWithoutLosingTheCamera() async throws {
        let url = try makeTempDir().appendingPathComponent("part.stl")
        try asciiSTL(scale: 1).write(to: url)
        let controller = STLPreviewController(
            thumbnailRenderer: { _, _ in Data() },
            watcherTimings: Self.testWatcherTimings
        )
        defer { controller.release() }
        controller.start(request: .standalone(url: url), libraryLookup: { _ in nil }, appearance: .light)
        await controller.loadTask?.value
        XCTAssertTrue(controller.isWatchingFile)
        controller.viewMode = .interactive
        controller.camera.zoom(by: 2)
        controller.selectedUnit = .millimeters

        try Data().write(to: url)
        try await waitUntil { if case .failed = controller.state { true } else { false } }
        XCTAssertTrue(controller.isWatchingFile)
        XCTAssertNil(controller.thumbnailImage)
        try asciiSTL(scale: 2).write(to: url)
        try await waitUntil { if case .loaded(let part) = controller.state { part.mesh.bounds.maxExtent == 2 } else { false } }

        try FileManager.default.removeItem(at: url)
        try await waitUntil { if case .failed = controller.state { true } else { false } }
        XCTAssertTrue(controller.isWatchingFile)
        try asciiSTL(scale: 3).write(to: url, options: .atomic)
        try await waitUntil { if case .loaded(let part) = controller.state { part.mesh.bounds.maxExtent == 3 } else { false } }
        XCTAssertEqual(controller.camera.zoom, 2)
        XCTAssertEqual(controller.viewMode, .interactive)
        XCTAssertEqual(controller.selectedUnit, .millimeters)
    }

    func testMidLoadReplacementIsCaughtAndUnvalidatedSymlinksAreNeverWatched() async throws {
        let dir = try makeTempDir()
        let realDir = dir.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let stlURL = realDir.appendingPathComponent("box.stl")
        try asciiSTL(scale: 1).write(to: stlURL, options: .atomic)
        let pauseGate = Gate<Void>(), loads = Counter()
        let controller = STLPreviewController(
            meshLoader: { req, _ in
                let call = await loads.increment()
                guard case .standalone(let url) = req else { throw STLMeshError.invalidPath("bad") }
                let loaded = try await STLMeshLoader.load(standaloneURL: url)
                if call == 1 { try await pauseGate.wait() }
                return loaded
            },
            thumbnailRenderer: { m, _ in Data("t-\(m.bounds.maxExtent)".utf8) },
            watcherTimings: Self.testWatcherTimings
        )

        controller.start(request: .standalone(url: stlURL), libraryLookup: { _ in nil }, appearance: .light)
        await pauseGate.waitUntilStarted(1)
        XCTAssertFalse(controller.isWatchingFile)
        try asciiSTL(scale: 5).write(to: stlURL, options: .atomic)
        await pauseGate.resolve(at: 0, with: .success(()))

        try await waitUntil { if case .loaded(let m) = controller.state { m.mesh.bounds.maxExtent == 5 } else { false } }
        let loadCount = await loads.value
        XCTAssertEqual(loadCount, 2)
        XCTAssertTrue(controller.isWatchingFile)

        let linkDir = dir.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        controller.start(request: .standalone(url: linkDir.appendingPathComponent("box.stl")), libraryLookup: { _ in nil }, appearance: .light)
        await controller.loadTask?.value
        XCTAssertEqual(controller.state, .failed(STLMeshError.symlinkNotAllowed("box.stl").localizedDescription))
        XCTAssertFalse(controller.isWatchingFile)
        controller.release()
    }
}
