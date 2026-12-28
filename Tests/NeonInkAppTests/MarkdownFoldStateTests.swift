import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class MarkdownFoldStateTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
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

    func testStandaloneCRLFReturnsToDiskFoldCoordinates() async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let disk = "# A\r\nfirst\r\n# B\r\nlast"
        let url = try writeUTF8(disk, to: "A.md", in: base)
        let target = try MarkdownTarget.standalone(url)
        let (store, _, _) = try makeStore(appSupportDir: base.appendingPathComponent("Profile"))
        defer { store.shutdownMonitoring() }
        let window = MarkdownWindow(target: target, document: try target.load(), store: store, owner: MarkdownWindows())
        await window.edit()
        await window.folds.pending?.value
        XCTAssertTrue(window.session.isOpen)
        XCTAssertTrue(window.folds.isUsingEditor)
        // Live counts one unit per line ending, so the last body ends three units sooner.
        XCTAssertEqual(window.folds.model?.regions.last?.body.utf16.upperBound, 18)
        window.folds.foldAll()
        await window.read()
        await window.folds.pending?.value
        XCTAssertFalse(window.session.isOpen)
        XCTAssertFalse(window.folds.isUsingEditor)
        XCTAssertEqual(window.folds.model?.regions.last?.body.utf16.upperBound, 21)
        XCTAssertEqual(window.folds.model?.regions.count, 2)
        XCTAssertEqual(window.folds.closed, Set(window.folds.model?.regions.map(\.id) ?? []))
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
        XCTAssertEqual(state.wanted.count, 4)
        window.session.updateText(source)
        await state.pending?.value
        XCTAssertEqual(state.closed.count, 4)
        try store.persistCurrentState()
        XCTAssertTrue(persistence.load().libraries.isEmpty)
        let reopened = MarkdownWindow(target: target, document: document, store: store, owner: owner)
        reopened.folds.readerReady(document)
        await reopened.folds.pending?.value
        XCTAssertTrue(reopened.folds.closed.isEmpty)
        _ = await window.session.close()
    }

    func testExplicitChangesPreserveMissingChoicesUntilDiskParse() async throws {
        let state = MarkdownFoldState()
        let id = DocumentID(libraryID: UUID(), relativePath: "A.md")
        state.update(id, source: source, dialect: .init(), editing: false)
        await state.pending?.value
        state.foldAll()
        let saved = state.closed
        let other = try XCTUnwrap(state.model?.regions.last?.id)
        let draft = source.replacingOccurrences(of: "Leaf", with: "Changed")
        state.update(id, source: draft, dialect: .init(), editing: true)
        await state.pending?.value
        state.toggle(other)
        XCTAssertEqual(state.wanted, saved.subtracting([other]))
        state.toggle(other)
        XCTAssertEqual(state.wanted, saved)
        state.update(id, source: draft, dialect: .init(), editing: false)
        await state.pending?.value
        XCTAssertEqual(state.wanted, [other])
        state.update(id, source: "```", dialect: .init(), editing: true)
        await state.pending?.value
        state.unfoldAll()
        XCTAssertTrue(state.wanted.isEmpty)
    }

    func testRevealUsesHalfOpenBodyBoundaries() async throws {
        let state = MarkdownFoldState()
        let id = DocumentID(libraryID: UUID(), relativePath: "A.md")
        state.update(id, source: source, dialect: .init(), editing: false)
        await state.pending?.value
        let first = try XCTUnwrap(state.model?.regions.first)
        let body = first.body.utf16
        state.toggle(first.id)
        XCTAssertFalse(state.reveal(utf16: 0..<body.lowerBound))
        XCTAssertFalse(state.reveal(utf16: body.upperBound..<source.utf16.count))
        XCTAssertFalse(state.reveal(utf16: body.upperBound))
        XCTAssertTrue(state.reveal(utf16: body.lowerBound))
        state.foldAll()
        XCTAssertFalse(state.reveal(utf16: source.utf16.count))
        XCTAssertTrue(state.reveal(utf16: source.utf16.count - 1))
    }

    func testDraftFenceUndoAndReturnRestoreTheCorrectSource() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Shelf", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let disk = source.replacingOccurrences(of: "\n", with: "\r\n")
        try writeUTF8(disk, to: id.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.openDocument(id, targetSlug: "other")
        await flushDocumentWork(store)
        let state = store.folds
        await state.pending?.value
        let diskBody = try XCTUnwrap(state.model?.regions.last?.body.utf16)
        state.foldAll()
        let saved = state.closed
        XCTAssertEqual(saved.count, 4)
        let editor = store.sourceEditor
        editor.beginEditing()
        guard await waitUntil(condition: { editor.isEditing }) else { return XCTFail("Editor did not open") }
        await state.pending?.value
        XCTAssertEqual(state.model?.regions.last?.body.utf16.upperBound, source.utf16.count)
        let undo = EditorUndoController()
        let view = undo.ensureTextView(accessibilityLabel: "Note", themeSnapshot: AppearancePreferences.default.snapshot(for: .light))
        view.replaceDocumentTextWithoutUndo(editor.text, selection: EditorSelection(), clearUndoStack: true)
        view.insertText("```\n", replacementRange: NSRange(location: 0, length: 0))
        editor.text = view.string
        await state.pending?.value
        XCTAssertTrue(state.closed.isEmpty)
        XCTAssertEqual(store.closedFolds(for: id), saved)
        undo.undoManager.undo()
        editor.text = view.string
        await state.pending?.value
        XCTAssertEqual(editor.text, source)
        XCTAssertEqual(state.closed, saved)
        editor.text = "intro\n" + source
        await state.pending?.value
        XCTAssertEqual(state.closed, saved)
        editor.returnToReader()
        guard await waitUntil(condition: { !editor.isEditing }) else { return XCTFail("Editor did not close") }
        await state.pending?.value
        XCTAssertEqual(state.model?.regions.last?.body.utf16, diskBody)
        XCTAssertEqual(state.closed, saved)
        _ = await editor.flushPendingDraft()
    }

    func testClosingPreviousEditorDoesNotInvalidateNewDocument() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Shelf", rootPath: root.path)
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        try writeUTF8(source, to: a.relativePath, in: root)
        try writeUTF8("# Second\nbody", to: b.relativePath, in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.openDocument(a, targetSlug: "other")
        await flushDocumentWork(store)
        let editor = store.sourceEditor
        editor.beginEditing()
        guard await waitUntil(condition: { editor.isEditing }) else { return XCTFail("Editor did not open") }
        editor.text = "intro\n" + source
        store.currentDocumentID = b
        let next = try DocumentLoader.load(documentID: b, in: library)
        store.loadedDocument = next
        store.folds.readerReady(next)
        await store.folds.pending?.value
        store.folds.foldAll()
        let body = try XCTUnwrap(store.folds.hidden.first)
        _ = await editor.session.close()
        XCTAssertNil(store.folds.pending)
        XCTAssertEqual(store.folds.hidden, [body])
        editor.returnToReader()
        XCTAssertNil(store.folds.pending)
        XCTAssertEqual(store.folds.hidden, [body])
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
        let reload = try XCTUnwrap(store.loadTask)
        XCTAssertTrue(rendering.isCancelled)
        await rendering.value
        await reload.value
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
