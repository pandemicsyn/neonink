import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class MarkdownFoldStateTests: XCTestCase, AppStoreFactoryTestSupport {
    private let source = "# H🌊\n## Child\n- Parent\n  - Leaf\n# Other\ntext"

    func testSharedStateUsesActiveSourceAndRevealsIntersectingFolds() async throws {
        let root = try makeTempDirectory()
        let support = try makeTempDirectory()
        defer {
            for dir in [root, support] { try? FileManager.default.removeItem(at: dir) }
        }
        let library = LibraryRecord(displayName: "Shelf", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let disk = "\u{feff}" + source.replacingOccurrences(of: "\n", with: "\r\n")
        try writeUTF8(disk, to: id.relativePath, in: root)
        let (store, persistence, _) = try makeStore(appSupportDir: support, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.currentDocumentID = id
        store.loadedDocument = try DocumentLoader.load(documentID: id, in: library)
        let state = store.folds
        XCTAssertNil(state.pending)
        state.readerReady(try XCTUnwrap(store.loadedDocument))
        await state.pending?.value
        let regions = try XCTUnwrap(state.model?.regions)
        guard regions.count == 4 else { return XCTFail() }
        state.foldAll()
        XCTAssertEqual(state.hidden.count, 2)
        state.toggle(regions[0].id)
        XCTAssertEqual(state.hidden.first, regions[1].body)
        state.toggle(regions[0].id)
        try store.persistCurrentState()
        XCTAssertEqual(persistence.load().libraries.first?.documentFolds?[id.relativePath], state.closed)
        let resumed = MarkdownFoldState(store: store)
        resumed.refresh(store.loadedDocument, waitForRender: true)
        await resumed.pending?.value
        XCTAssertEqual(resumed.closed, state.closed)
        state.update(id, source: source, dialect: .init(), editing: true)
        await state.pending?.value
        XCTAssertEqual(state.closed.count, 4)
        let leaf = (source as NSString).range(of: "Leaf").location
        XCTAssertTrue(state.reveal(utf16: leaf))
        XCTAssertEqual(state.closed, [regions[3].id])
        XCTAssertFalse(state.reveal(utf16: leaf))
        state.foldAll()
        XCTAssertTrue(state.reveal(utf16: 0..<(leaf + 1)))
        XCTAssertEqual(state.closed, [regions[3].id])
        state.unfoldAll()
        XCTAssertTrue(state.hidden.isEmpty)
        XCTAssertTrue(store.closedFolds(for: id).isEmpty)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(id.relativePath)), Data(disk.utf8))
    }

    func testStandaloneWindowUsesSessionChangesWithoutPersisting() async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = try writeUTF8(source, to: "A.md", in: base)
        let target = try MarkdownTarget.standalone(url)
        let (store, persistence, _) = try makeStore(appSupportDir: base.appendingPathComponent("Profile"))
        defer { store.shutdownMonitoring() }
        let owner = MarkdownWindows()
        let document = try target.load()
        let window = MarkdownWindow(target: target, document: document, store: store, owner: owner)
        let state = window.folds
        XCTAssertNil(state.pending)
        state.readerReady(document)
        await state.pending?.value
        state.foldAll()
        XCTAssertEqual(state.closed.count, 4)
        await window.edit()
        XCTAssertTrue(window.session.isOpen)
        window.session.updateText("# Superseded\nother")
        window.session.updateText("intro\n" + source)
        await state.pending?.value
        XCTAssertEqual(state.closed.count, 4)
        XCTAssertEqual(state.model?.regions.first?.label.utf16.lowerBound, 6)
        window.session.updateText(source.replacingOccurrences(of: "Leaf", with: "Changed"))
        await state.pending?.value
        XCTAssertEqual(state.closed.count, 1)
        try store.persistCurrentState()
        XCTAssertTrue(persistence.load().libraries.isEmpty)
        let reopened = MarkdownWindow(target: target, document: document, store: store, owner: owner)
        reopened.folds.readerReady(document)
        await reopened.folds.pending?.value
        XCTAssertTrue(reopened.folds.closed.isEmpty)
        _ = await window.session.close()
    }

    func testCancelledRenderDoesNotStrandFoldsWhenReloadFails() async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let library = LibraryRecord(displayName: "Shelf", rootPath: base.path)
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let url = try writeUTF8(source, to: id.relativePath, in: base)
        let (store, _, _) = try makeStore(appSupportDir: base.appendingPathComponent("Profile"), libraries: [library])
        defer { store.shutdownMonitoring() }
        store.currentDocumentID = id
        store.loadedDocument = try DocumentLoader.load(documentID: id, in: library)
        store.reRenderPreservingAnchor()
        let rendering = try XCTUnwrap(store.renderTask)
        XCTAssertNil(store.folds.pending)
        try FileManager.default.removeItem(at: url)
        store.reloadCurrentDocumentPreservingAnchor(for: id, skipEntryRootGuard: true)
        XCTAssertTrue(rendering.isCancelled)
        await rendering.value
        await store.folds.pending?.value
        XCTAssertEqual(store.loadedDocument?.sourceText, source)
        XCTAssertEqual(store.folds.model?.regions.count, 4)
    }

    func testMissingRenderTreeDoesNotDeferFoldsInEitherWindow() async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let url = try writeUTF8(source, to: "A.md", in: base)
        let target = try MarkdownTarget.standalone(url)
        let (store, _, _) = try makeStore(appSupportDir: base.appendingPathComponent("Profile"))
        defer { store.shutdownMonitoring() }
        let document = LoadedDocument(id: try target.load().id, fileURL: url, format: .markdown, fileSizeBytes: Int64(source.utf8.count),
                                      sourceText: source, isTruncatedExcerpt: false, parsedDocument: nil, outline: [], fallbackReason: nil, parseDiagnostics: [])
        store.loadedDocument = document
        let window = MarkdownWindow(target: target, document: document, store: store, owner: MarkdownWindows())
        await store.folds.pending?.value
        await window.folds.pending?.value
        XCTAssertEqual(store.folds.model?.regions.count, 4)
        XCTAssertEqual(window.folds.model?.regions.count, 4)
    }
}
