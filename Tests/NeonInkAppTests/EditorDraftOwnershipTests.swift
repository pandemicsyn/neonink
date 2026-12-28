import Foundation
@testable import NeonInkCore
@testable import NeonInkKit
import XCTest

@MainActor
final class EditorDraftOwnershipTests: XCTestCase {
    private func openEditor(saveAction: @escaping MarkdownEditorSaveAction = MarkdownEditorDiskIO.defaultSaveAction) async throws -> (MarkdownEditorSession, DocumentID, LibraryRecord) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Docs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let library = LibraryRecord(displayName: "Docs", rootPath: folder.path)
        try PersistenceStore(fileURL: state).save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id)))
        let id = DocumentID(libraryID: library.id, relativePath: "a.md")
        try Data("Original".utf8).write(to: folder.appendingPathComponent(id.relativePath))
        let document = try DocumentLoader.load(documentID: id, in: library)
        let editor = MarkdownEditorSession(stateURL: state, draftStore: EditorDraftStore(stateURL: state), draftDebounceNanoseconds: 10_000_000_000, saveAction: saveAction)
        _ = await editor.open(document: document, in: library)
        XCTAssertTrue(editor.isEditable)
        return (editor, id, library)
    }

    func testDiscardOfUnreadableRecordKeepsValidReplacement() async throws {
        let (editor, id, library) = try await openEditor()
        _ = await editor.close()
        let slot = editor.draftStore.draftFileURL(for: id)
        try FileManager.default.createDirectory(at: slot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: slot)
        let document = try DocumentLoader.load(documentID: id, in: library)
        _ = await editor.open(document: document, in: library)
        XCTAssertEqual(editor.draftRecovery?.canRecover, false)
        try FileManager.default.removeItem(at: slot)
        try await editor.draftStore.save(EditorDraft(documentID: id, baseRawData: Data("Original".utf8), editedText: "Replacement", version: 1))
        _ = await editor.discardDraft()
        XCTAssertEqual(editor.draftRecovery?.canRecover, true)
        _ = await editor.recoverDraft()
        XCTAssertEqual(editor.text, "Replacement")
    }

    func testOwnedVersionCannotOverwriteUnreadableReplacement() async throws {
        let (editor, id, _) = try await openEditor()
        editor.updateText("First edit")
        let persisted = await editor.flushDraft()
        XCTAssertTrue(persisted)
        let slot = editor.draftStore.draftFileURL(for: id)
        let replacement = Data("Unreadable replacement".utf8)
        try replacement.write(to: slot, options: .atomic)
        editor.updateText("Second edit")
        let saved = await editor.flushDraft()
        XCTAssertFalse(saved)
        XCTAssertEqual(try Data(contentsOf: slot), replacement)
        XCTAssertEqual(editor.text, "Second edit")
    }

    func testRetryAfterStaleWriteCannotReplaceAnotherEditorsDraft() async throws {
        let (editor, id, _) = try await openEditor()
        try await editor.draftStore.save(EditorDraft(documentID: id, baseRawData: Data("Original".utf8), editedText: "Other", version: 4))
        editor.updateText("Mine")
        let first = await editor.flushDraft()
        XCTAssertFalse(first)
        editor.updateText("Mine again")
        let closed = await editor.close()
        XCTAssertFalse(closed)
        XCTAssertEqual(editor.text, "Mine again")
        let saved = await editor.draftStore.loadDraft(for: id)
        XCTAssertEqual(saved?.editedText, "Other")
    }

    func testRenameOfCleanBufferSurfacesDraftAddedAfterOpen() async throws {
        let (editor, id, library) = try await openEditor()
        try await editor.draftStore.save(EditorDraft(documentID: id, baseRawData: Data("Original".utf8), editedText: "Other", version: 1))
        let destination = DocumentID(libraryID: library.id, relativePath: "b.md")
        let folder = URL(fileURLWithPath: library.rootPath)
        try FileManager.default.moveItem(at: folder.appendingPathComponent(id.relativePath), to: folder.appendingPathComponent(destination.relativePath))
        _ = await editor.handleExternalRenames([id: destination])
        _ = await editor.flushDraft()
        XCTAssertTrue(editor.hasRecoverableDraft)
        let saved = await editor.draftStore.loadDraft(for: destination)
        XCTAssertEqual(saved?.editedText, "Other")
    }

    func testOpenIgnoresRenameHintFromAnotherLibrary() async throws {
        let (editor, id, library) = try await openEditor()
        _ = await editor.close()
        let unrelated = DocumentID(libraryID: UUID(), relativePath: id.relativePath)
        try await editor.draftStore.save(EditorDraft(documentID: unrelated, baseRawData: Data("Original".utf8), editedText: "Private", version: 1))
        let document = try DocumentLoader.load(documentID: id, in: library)
        _ = await editor.open(document: document, in: library, renamedFrom: unrelated)
        XCTAssertFalse(editor.hasRecoverableDraft)
        _ = await editor.discardDraft()
        let preserved = await editor.draftStore.loadDraft(for: unrelated)
        XCTAssertEqual(preserved?.editedText, "Private")
    }

    func testUnsupportedActiveMoveAllowsIndependentDraftRelocation() async throws {
        let (editor, id, library) = try await openEditor()
        func doc(_ path: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: path) }
        editor.updateText("Mine")
        let flushed = await editor.flushDraft()
        XCTAssertTrue(flushed)
        for name in ["b.md", "incoming.md"] {
            try await editor.draftStore.save(EditorDraft(documentID: doc(name), baseRawData: Data("Original".utf8), editedText: name, version: 1))
        }
        let moved = await editor.handleExternalRenames([id: doc("bad\tname.md"), doc("incoming.md"): id, doc("b.md"): doc("c.md")])
        XCTAssertFalse(moved)
        for (path, expected) in [("a.md", "Mine"), ("incoming.md", "incoming.md"), ("c.md", "b.md")] {
            let saved = await editor.draftStore.loadDraft(for: doc(path))
            XCTAssertEqual(saved?.editedText, expected)
        }
    }

    func testInvalidRenameNeverMovesRecoveryBeforeValidation() async throws {
        let (editor, id, _) = try await openEditor()
        editor.updateText("Mine")
        _ = await editor.flushDraft()
        for destination in [DocumentID(libraryID: id.libraryID, relativePath: "a.html"), DocumentID(libraryID: UUID(), relativePath: "b.md")] {
            let moved = await editor.handleExternalRenames([id: destination])
            XCTAssertFalse(moved)
            XCTAssertEqual(editor.documentID, id)
            let saved = await editor.draftStore.loadDraft(for: id)
            XCTAssertEqual(saved?.editedText, "Mine")
        }
    }

    func testRenamingAfterAnotherWriterReplacesOwnedVersionKeepsBothEdits() async throws {
        let (editor, id, library) = try await openEditor()
        editor.updateText("Mine")
        let persisted = await editor.flushDraft()
        XCTAssertTrue(persisted)
        try await editor.draftStore.save(EditorDraft(documentID: id, baseRawData: Data("Original".utf8), editedText: "Other", version: 2))
        let destination = DocumentID(libraryID: library.id, relativePath: "next.md")
        let folder = URL(fileURLWithPath: library.rootPath)
        try FileManager.default.moveItem(at: folder.appendingPathComponent(id.relativePath), to: folder.appendingPathComponent(destination.relativePath))
        let moved = await editor.handleExternalRenames([id: destination])
        XCTAssertFalse(moved)
        XCTAssertEqual(editor.documentID, destination)
        editor.updateText("My latest edit")
        let flushed = await editor.flushDraft()
        XCTAssertFalse(flushed)
        XCTAssertEqual(editor.text, "My latest edit")
        let saved = await editor.draftStore.loadDraft(for: destination)
        XCTAssertEqual(saved?.editedText, "Other")
    }

    func testUndoDuringConflictRestoresLatestBufferOnReopen() async throws {
        let (editor, id, library) = try await openEditor()
        editor.updateText("Temporary")
        _ = await editor.flushDraft()
        try Data("External".utf8).write(to: URL(fileURLWithPath: library.rootPath).appendingPathComponent(id.relativePath))
        _ = await editor.refreshFromDisk()
        XCTAssertTrue(editor.hasActiveConflict)
        editor.updateText("Original")
        let closed = await editor.close()
        XCTAssertTrue(closed)
        XCTAssertFalse(editor.isOpen)

        // A fresh session can only get the undone text from the saved recovery copy.
        let reopened = MarkdownEditorSession(
            stateURL: editor.stateURL, draftStore: EditorDraftStore(stateURL: editor.stateURL), draftDebounceNanoseconds: 10_000_000_000
        )
        let document = try DocumentLoader.load(documentID: id, in: library)
        _ = await reopened.open(document: document, in: library)
        XCTAssertEqual(reopened.text, "External")
        XCTAssertEqual(reopened.draftRecovery?.canRecover, true)
        let recovered = await reopened.recoverDraft()
        XCTAssertEqual(recovered, .recovered(hasConflict: true))
        XCTAssertEqual(reopened.text, "Original")
        XCTAssertEqual(reopened.conflict?.diskText, "External")
    }

    func testUndoDuringSaveSurvivesClosingBeforeCommit() async throws {
        let (entered, gate) = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let (editor, id, library) = try await openEditor { library, path, revision, data, state, reauthorize in
            gate.yield()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            return try HumanMarkdownSaveService.save(library: library, path: path, expectedRevision: revision, data: data, stateURL: state, reauthorize: reauthorize)
        }
        editor.updateText("Committed")
        let saving = Task {
            defer { gate.finish() }
            return await editor.save()
        }
        var iterator = entered.makeAsyncIterator()
        guard await iterator.next() != nil else { return XCTFail("Save ended before reaching the disk write.") }
        editor.updateText("Original")
        let closed = await editor.close()
        XCTAssertTrue(closed)
        release.signal()
        _ = await saving.value
        _ = await editor.flushDraft()
        let document = try DocumentLoader.load(documentID: id, in: library)
        _ = await editor.open(document: document, in: library)
        XCTAssertEqual(editor.text, "Committed")
        let recovered = await editor.recoverDraft()
        XCTAssertEqual(recovered, .recovered(hasConflict: true))
        XCTAssertEqual(editor.text, "Original")
    }
}
