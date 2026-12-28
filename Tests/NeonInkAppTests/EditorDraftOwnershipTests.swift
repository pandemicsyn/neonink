import Foundation
@testable import NeonInkCore
@testable import NeonInkKit
import Observation
import XCTest

@MainActor
final class EditorDraftOwnershipTests: XCTestCase, BoolWaitUntilTestSupport {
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

    private func conflictedEditor() async throws -> (MarkdownEditorSession, DocumentID, LibraryRecord) {
        let (editor, id, library) = try await openEditor()
        editor.updateText("First")
        _ = await editor.flushDraft()
        try Data("External".utf8).write(to: library.rootURL.appendingPathComponent(id.relativePath))
        _ = await editor.refreshFromDisk()
        XCTAssertTrue(editor.hasActiveConflict)
        return (editor, id, library)
    }

    private func assertLatestEditSurvives(_ editor: MarkdownEditorSession, id: DocumentID) async {
        XCTAssertEqual(editor.text, "Latest")
        XCTAssertTrue(editor.hasUnsavedChanges)
        XCTAssertTrue(editor.hasActiveConflict)
        let reader = EditorDraftStore(stateURL: editor.stateURL)
        let durable = await waitUntil(timeout: 2) { await reader.loadDraft(for: id)?.editedText == "Latest" }
        XCTAssertTrue(durable)
    }

    func testDiskChoiceDoesNotDiscardEditWhileWaitingForRename() async throws {
        let (editor, id, library) = try await conflictedEditor()
        let b = DocumentID(libraryID: library.id, relativePath: "b.md")
        let c = DocumentID(libraryID: library.id, relativePath: "c.md")
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        var entered = false
        editor.beforeDraftRenameForTesting = {
            entered = true
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
        }
        let rename = Task.immediate { await editor.handleExternalRenames([b: c]) }
        guard await waitUntil(condition: { entered }) else { return XCTFail("Rename never paused") }
        let choice = Task.immediate { await editor.useDiskVersion() }
        editor.updateText("Latest")
        release.finish()
        _ = await rename.value
        let adopted = await choice.value
        XCTAssertFalse(adopted)
        await assertLatestEditSurvives(editor, id: id)
        let confirmed = await editor.useDiskVersion()
        XCTAssertTrue(confirmed)
        XCTAssertEqual(editor.text, "External")
        let remaining = await editor.draftStore.loadDraft(for: id)
        XCTAssertNil(remaining)
    }

    func testDiskChoiceDoesNotFollowRenameToNewPath() async throws {
        let (editor, id, library) = try await conflictedEditor()
        let next = DocumentID(libraryID: library.id, relativePath: "moved.md")
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(id.relativePath), to: library.rootURL.appendingPathComponent(next.relativePath))
        let rename = Task.immediate { await editor.handleExternalRenames([id: next]) }
        let choice = Task.immediate { await editor.useDiskVersion() }
        _ = await rename.value
        let adopted = await choice.value
        XCTAssertFalse(adopted)
        XCTAssertEqual(editor.documentID, next)
        XCTAssertEqual(editor.text, "First")
        _ = await editor.close()
        let draft = await editor.draftStore.loadDraft(for: next)
        XCTAssertEqual(draft?.editedText, "First")
    }

    func testFailedDiskChoicePersistsPendingEdit() async throws {
        let (editor, id, _) = try await conflictedEditor()
        try PersistenceStore(fileURL: editor.stateURL).save(.init(libraries: []))
        editor.updateText("Latest")
        let adopted = await editor.useDiskVersion()
        XCTAssertFalse(adopted)
        await assertLatestEditSurvives(editor, id: id)
    }

    func testCloseWhileDiscardIsInFlightKeepsRecovery() async throws {
        let (editor, id, _) = try await conflictedEditor()
        XCTAssertFalse(editor.needsFlushBeforeQuit)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let (entered, notify) = AsyncStream.makeStream(of: Void.self)
        let pause = Task { await editor.draftStore.pauseForDiskChoice(notify, release: release) }
        var iterator = entered.makeAsyncIterator()
        _ = await iterator.next()
        let choice = Task.immediate { await editor.useDiskVersion() }
        let needsFlush = await waitUntil(timeout: 2) { editor.needsFlushBeforeQuit }
        XCTAssertTrue(needsFlush)
        let close = Task.immediate { await editor.close() }
        release.signal()
        await pause.value
        let adopted = await choice.value
        let closed = await close.value
        XCTAssertFalse(adopted)
        XCTAssertTrue(closed)
        let stored = await EditorDraftStore(stateURL: editor.stateURL).loadDraft(for: id)
        XCTAssertEqual(stored?.editedText, "First")
    }

    func testDiskChoiceRejectsThirdRevisionAndKeepsDraftThroughClose() async throws {
        let (editor, id, library) = try await conflictedEditor()
        editor.updateText("Latest")
        let url = library.rootURL.appendingPathComponent(id.relativePath)
        try Data("Third".utf8).write(to: url)
        let adopted = await editor.useDiskVersion()
        XCTAssertFalse(adopted)
        XCTAssertEqual(editor.conflict?.diskText, "Third")
        let closed = await editor.close()
        XCTAssertTrue(closed)
        let stored = await EditorDraftStore(stateURL: editor.stateURL).loadDraft(for: id)
        XCTAssertEqual(stored?.editedText, "Latest")
        XCTAssertEqual(try Data(contentsOf: url), Data("Third".utf8))
    }

    func testDiskChoiceSurfacesReplacementDraft() async throws {
        let (editor, id, _) = try await conflictedEditor()
        try await editor.draftStore.save(EditorDraft(documentID: id, baseRawData: Data("External".utf8), editedText: "Other", version: 2))
        let adopted = await editor.useDiskVersion()
        XCTAssertTrue(adopted)
        XCTAssertTrue(editor.hasRecoverableDraft)
        XCTAssertFalse(editor.isEditable)
        let stored = await editor.draftStore.loadDraft(for: id)
        XCTAssertEqual(stored?.editedText, "Other")
    }

    func testChangedRecoveryChoiceRequiresNewDecision() async throws {
        for (renamed, explicit) in [(true, false), (true, true), (false, false)] {
            let (editor, id, library) = try await openEditor()
            editor.updateText("First")
            _ = await editor.close()
            let target = renamed ? DocumentID(libraryID: library.id, relativePath: "b.md") : id
            let url = library.rootURL.appendingPathComponent(target.relativePath)
            if renamed { try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(id.relativePath), to: url) }
            let file = try FileHandle(forWritingTo: url)
            try file.write(contentsOf: Data("External".utf8))
            try file.close()
            let document = try DocumentLoader.load(documentID: target, in: library)
            _ = await editor.open(document: document, in: library, renamedFrom: explicit ? id : nil)
            XCTAssertTrue(editor.hasRecoverableDraft)
            let original = await editor.draftStore.loadDraft(for: id)
            try await editor.draftStore.save(EditorDraft(
                documentID: id, baseRawData: Data("External".utf8), editedText: "Original",
                version: 2, baseFilesystemIdentity: original?.baseFilesystemIdentity
            ))
            let result = await editor.recoverDraft()
            XCTAssertEqual(result, .superseded)
            XCTAssertEqual(editor.text, "External")
            XCTAssertTrue(editor.hasRecoverableDraft)
            let preserved = await editor.draftStore.loadDraft(for: id)
            XCTAssertEqual(preserved?.editedText, "Original")
            _ = await editor.recoverDraft()
            XCTAssertEqual(editor.text, "Original")
            XCTAssertTrue(editor.hasUnsavedChanges)
            XCTAssertFalse(editor.hasActiveConflict)
        }
    }

    func testDiskChoiceAdvancesPastClearedReplacementWithoutClaimingIt() async throws {
        let (editor, id, _) = try await conflictedEditor()
        try await editor.draftStore.save(EditorDraft(documentID: id, baseRawData: Data("Original".utf8), editedText: "Other", version: 2))
        _ = try await editor.draftStore.discard(for: id, upToVersion: 2)
        let adopted = await editor.useDiskVersion()
        XCTAssertTrue(adopted)
        editor.updateText("Next")
        let closed = await editor.close()
        XCTAssertTrue(closed)
        let stored = await editor.draftStore.loadDraft(for: id)
        XCTAssertEqual(stored?.editedText, "Next")
        XCTAssertEqual(stored?.version, 3)
    }

    private func offeredMovedDraft(explicit: Bool = false) async throws -> (MarkdownEditorSession, DocumentID, DocumentID, URL) {
        let (editor, id, library) = try await openEditor()
        editor.updateText("First")
        _ = await editor.close()
        let target = DocumentID(libraryID: library.id, relativePath: "moved.md")
        let url = library.rootURL.appendingPathComponent(target.relativePath)
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(id.relativePath), to: url)
        let document = try DocumentLoader.load(documentID: target, in: library)
        _ = await editor.open(document: document, in: library, renamedFrom: explicit ? id : nil)
        XCTAssertTrue(editor.hasRecoverableDraft)
        return (editor, id, target, url)
    }

    func testRecoveryComparesWithRefreshDuringRelocation() async throws {
        let (editor, _, target, url) = try await offeredMovedDraft()
        let (entered, notify) = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await editor.draftStore.setBeforeRenameUnlinkForTesting {
            notify.yield()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        }
        let recovery = Task {
            defer { notify.finish() }
            return await editor.recoverDraft()
        }
        var iterator = entered.makeAsyncIterator()
        guard await iterator.next() != nil else { return XCTFail("Recovery did not relocate the draft") }
        try Data("External".utf8).write(to: url, options: .atomic)
        _ = await editor.refreshFromDisk()
        XCTAssertEqual(editor.text, "External")
        release.signal()
        let result = await recovery.value
        XCTAssertEqual(result, .recovered(hasConflict: true))
        XCTAssertEqual(editor.conflict?.diskText, "External")
        XCTAssertEqual(editor.text, "First")
        let stored = await editor.draftStore.loadDraft(for: target)
        XCTAssertEqual(stored?.editedText, "First")
    }

    func testChangedRecoveryRechecksMissingAndReplacedFiles() async throws {
        for missing in [false, true] {
            let (editor, source, _, url) = try await offeredMovedDraft()
            let original = await editor.draftStore.loadDraft(for: source)
            if missing {
                try FileManager.default.removeItem(at: url)
            } else {
                try Data("Replacement".utf8).write(to: url, options: .atomic)
            }
            try await editor.draftStore.save(EditorDraft(
                documentID: source, baseRawData: Data("Original".utf8), editedText: "Other",
                version: 2, baseFilesystemIdentity: original?.baseFilesystemIdentity
            ))
            let result = await editor.recoverDraft()
            XCTAssertEqual(result, .superseded)
            XCTAssertFalse(editor.hasRecoverableDraft)
            XCTAssertEqual(editor.isEditable, !missing)
            if !missing { XCTAssertEqual(editor.text, "Replacement") }
            let preserved = await editor.draftStore.loadDraft(for: source)
            XCTAssertEqual(preserved?.editedText, "Other")
        }
    }

    func testChangedRecoveryReoffersAgainstCurrentRevision() async throws {
        let (editor, source, _, url) = try await offeredMovedDraft(explicit: true)
        let originalSummary = editor.draftRecovery?.summary
        try Data("External".utf8).write(to: url, options: .atomic)
        try await editor.draftStore.save(EditorDraft(documentID: source, baseRawData: Data("Original".utf8), editedText: "Other", version: 2))
        let result = await editor.recoverDraft()
        XCTAssertEqual(result, .superseded)
        XCTAssertEqual(editor.text, "External")
        XCTAssertEqual(editor.draftRecovery?.canRecover, true)
        XCTAssertNotEqual(editor.draftRecovery?.summary, originalSummary)
        let confirmed = await editor.recoverDraft()
        XCTAssertEqual(confirmed, .recovered(hasConflict: true))
        XCTAssertEqual(editor.text, "Other")
        XCTAssertEqual(editor.conflict?.diskText, "External")
    }

    func testChangedRecoveryOffersDiscardForActualUnreadableSlot() async throws {
        for corruptTarget in [false, true] {
            let (editor, source, target, _) = try await offeredMovedDraft(explicit: true)
            if corruptTarget {
                try await editor.draftStore.save(EditorDraft(documentID: source, baseRawData: Data("Original".utf8), editedText: "Other", version: 2))
            }
            let slot = editor.draftStore.draftFileURL(for: corruptTarget ? target : source)
            try Data("broken".utf8).write(to: slot, options: .atomic)
            _ = await editor.recoverDraft()
            XCTAssertFalse(editor.isEditable)
            XCTAssertEqual(editor.draftRecovery?.canRecover, false)
            XCTAssertEqual(editor.draftRecovery?.canDiscard, true)
            let discarded = await editor.discardDraft()
            XCTAssertEqual(discarded, .discarded)
            XCTAssertFalse(FileManager.default.fileExists(atPath: slot.path))
            if corruptTarget {
                let preserved = await editor.draftStore.loadDraft(for: source)
                XCTAssertEqual(preserved?.editedText, "Other")
            }
        }
    }

    func testChangedInferredRecoveryMustStillMatchFileIdentity() async throws {
        let (editor, id, _, _) = try await offeredMovedDraft()
        try await editor.draftStore.save(EditorDraft(
            documentID: id, baseRawData: Data("Different file".utf8), editedText: "Unrelated", version: 2
        ))
        let result = await editor.recoverDraft()
        XCTAssertEqual(result, .superseded)
        XCTAssertFalse(editor.hasRecoverableDraft)
        XCTAssertTrue(editor.isEditable)
        let preserved = await editor.draftStore.loadDraft(for: id)
        XCTAssertEqual(preserved?.editedText, "Unrelated")
    }

    func testRenameKeepsExplicitHeadingMatchingFilename() async throws {
        for heading in [true, false] {
            let (editor, id, library) = try await openEditor()
            let url = library.rootURL.appendingPathComponent(id.relativePath)
            if heading {
                _ = await editor.close()
                try Data("# a\n".utf8).write(to: url)
                _ = await editor.open(document: try DocumentLoader.load(documentID: id, in: library), in: library)
            }
            let next = DocumentID(libraryID: library.id, relativePath: "archive.md")
            try FileManager.default.moveItem(at: url, to: library.rootURL.appendingPathComponent(next.relativePath))
            _ = await editor.handleExternalRenames([id: next])
            XCTAssertEqual(editor.documentTitle, heading ? "a" : "archive")
        }
    }

    func testDiscardRequiresExactPresentedBytesEvenWhenVersionIsReused() async throws {
        let (editor, id, library) = try await openEditor()
        _ = await editor.close()
        let date = Date(timeIntervalSince1970: 1000)
        func draft(_ text: String) -> EditorDraft {
            EditorDraft(documentID: id, baseRawData: Data("Original".utf8), editedText: text, version: 1, createdAt: date, updatedAt: date)
        }
        try await editor.draftStore.save(draft("café"))
        _ = await editor.open(document: try DocumentLoader.load(documentID: id, in: library), in: library)
        try FileManager.default.removeItem(at: editor.draftStore.draftFileURL(for: id))
        let other = EditorDraftStore(stateURL: editor.stateURL)
        let replacement = "cafe\u{301}"
        try await other.save(draft(replacement))
        let result = await editor.discardDraft()
        XCTAssertEqual(result, .superseded)
        XCTAssertFalse(editor.isEditable)
        let stored = await other.loadDraft(for: id)
        XCTAssertEqual(stored.map { Data($0.editedText.utf8) }, Data(replacement.utf8))
        let confirmed = await editor.discardDraft()
        XCTAssertEqual(confirmed, .discarded)
    }

    func testDiscardReoffersChangedRenameSource() async throws {
        for explicit in [true, false] {
            let (editor, source, target, _) = try await offeredMovedDraft(explicit: explicit)
            let original = await editor.draftStore.loadDraft(for: source)
            try await editor.draftStore.save(EditorDraft(
                documentID: source, baseRawData: Data("Original".utf8), editedText: "Other",
                version: 2, baseFilesystemIdentity: original?.baseFilesystemIdentity
            ))
            let result = await editor.discardDraft()
            XCTAssertEqual(result, .superseded)
            XCTAssertFalse(editor.isEditable)
            XCTAssertEqual(editor.draftRecovery?.canRecover, true)
            let restored = await editor.recoverDraft()
            XCTAssertEqual(restored, .recovered(hasConflict: false))
            XCTAssertEqual(editor.text, "Other")
            let stored = await editor.draftStore.loadDraft(for: target)
            XCTAssertEqual(stored?.editedText, "Other")
        }
    }

    func testClearedSlotAdvancesFloorForBothRecoveryChoices() async throws {
        for restore in [false, true] {
            let (editor, id, library) = try await openEditor()
            editor.updateText("First")
            _ = await editor.close()
            _ = await editor.open(document: try DocumentLoader.load(documentID: id, in: library), in: library)
            _ = try await editor.draftStore.discard(for: id, upToVersion: 4)
            if restore {
                let result = await editor.recoverDraft()
                XCTAssertEqual(result, .superseded)
            } else {
                let result = await editor.discardDraft()
                XCTAssertEqual(result, .superseded)
            }
            XCTAssertTrue(editor.isEditable)
            editor.updateText("Next")
            let closed = await editor.close()
            XCTAssertTrue(closed)
            let saved = await editor.draftStore.loadDraft(for: id)
            XCTAssertEqual(saved?.version, 5)
            XCTAssertEqual(saved?.editedText, "Next")
        }
    }

    func testDiscardOfRenameSourceReconcilesClearedDestinationFloor() async throws {
        let (editor, _, target, _) = try await offeredMovedDraft()
        _ = try await editor.draftStore.discard(for: target, upToVersion: 4)
        let result = await editor.discardDraft()
        XCTAssertEqual(result, .discarded)
        editor.updateText("Next")
        let closed = await editor.close()
        XCTAssertTrue(closed)
        let saved = await editor.draftStore.loadDraft(for: target)
        XCTAssertEqual(saved?.version, 5)
    }

    func testDiscardSupersedingRecoveryAfterRelocationUsesMovedCopy() async throws {
        let (editor, source, target, _) = try await offeredMovedDraft()
        // Start the competing action synchronously when the moved prompt is
        // published, before recovery can finish its final disk read.
        let (actions, signal) = AsyncStream.makeStream(of: Task<MarkdownEditorDiscardOutcome, Never>.self)
        withObservationTracking {
            _ = editor.draftRecovery
        } onChange: {
            MainActor.assumeIsolated {
                let discard = Task.immediate { await editor.discardDraft() }
                signal.yield(discard)
            }
        }
        let result = await editor.recoverDraft()
        signal.finish()
        XCTAssertEqual(result, .superseded)
        var iterator = actions.makeAsyncIterator()
        let action = await iterator.next()
        let discarded = await action?.value
        XCTAssertEqual(discarded, .discarded)
        XCTAssertFalse(editor.hasRecoverableDraft)
        for id in [source, target] {
            let stored = await editor.draftStore.loadDraft(for: id)
            XCTAssertNil(stored)
        }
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
        let result = await editor.discardDraft()
        XCTAssertEqual(result, .superseded)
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
        XCTAssertEqual(editor.documentID, destination)
        XCTAssertTrue(editor.hasRecoverableDraft)
        let saved = await editor.draftStore.loadDraft(for: destination)
        XCTAssertEqual(saved?.editedText, "Other")
        let source = await editor.draftStore.loadResult(for: id)
        XCTAssertEqual(source, .missing)
    }

    func testOpenIgnoresRenameHintFromAnotherLibrary() async throws {
        let (editor, id, library) = try await openEditor()
        let closed = await editor.close()
        XCTAssertTrue(closed)
        let unrelated = DocumentID(libraryID: UUID(), relativePath: id.relativePath)
        try await editor.draftStore.save(EditorDraft(documentID: unrelated, baseRawData: Data("Original".utf8), editedText: "Private", version: 1))
        let document = try DocumentLoader.load(documentID: id, in: library)
        let opened = await editor.open(document: document, in: library, renamedFrom: unrelated)
        XCTAssertEqual(opened, .opened(documentID: id, revision: document.contentRevision, hasRecoverableDraft: false))
        XCTAssertEqual(editor.text, "Original")
        XCTAssertTrue(editor.isEditable)
        XCTAssertFalse(editor.hasRecoverableDraft)
        let discarded = await editor.discardDraft()
        XCTAssertEqual(discarded, .nothingToDiscard)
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
        let movedSource = await editor.draftStore.loadResult(for: doc("b.md"))
        XCTAssertEqual(movedSource, .missing)
    }

    func testInvalidRenameNeverMovesRecoveryBeforeValidation() async throws {
        let (editor, id, _) = try await openEditor()
        editor.updateText("Mine")
        let flushed = await editor.flushDraft()
        XCTAssertTrue(flushed)
        let drafts = try directorySnapshot(at: editor.draftStore.draftsDirectoryURL)
        XCTAssertFalse(drafts.isEmpty)
        for destination in [DocumentID(libraryID: id.libraryID, relativePath: "a.html"), DocumentID(libraryID: UUID(), relativePath: "b.md")] {
            let moved = await editor.handleExternalRenames([id: destination])
            XCTAssertFalse(moved)
            XCTAssertEqual(editor.documentID, id)
            let saved = await editor.draftStore.loadDraft(for: id)
            XCTAssertEqual(saved?.editedText, "Mine")
            XCTAssertEqual(try directorySnapshot(at: editor.draftStore.draftsDirectoryURL), drafts)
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
        let source = await editor.draftStore.loadResult(for: id)
        XCTAssertEqual(source, .missing)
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
        let closedConflict = await reopened.close()
        XCTAssertTrue(closedConflict)

        try Data("Original".utf8).write(to: library.rootURL.appendingPathComponent(id.relativePath))
        let restored = try DocumentLoader.load(documentID: id, in: library)
        _ = await reopened.open(document: restored, in: library)
        let result = await reopened.recoverDraft()
        XCTAssertEqual(result, .recovered(hasConflict: false))
        let closedClean = await reopened.close()
        XCTAssertTrue(closedClean)
        let remaining = await reopened.draftStore.loadDraft(for: id)
        XCTAssertNil(remaining)
        _ = await reopened.open(document: restored, in: library)
        XCTAssertFalse(reopened.hasRecoverableDraft)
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

private extension EditorDraftStore {
    /// Keep the actor occupied until close can observe the outstanding discard.
    func pauseForDiskChoice(_ entered: AsyncStream<Void>.Continuation, release: DispatchSemaphore) {
        entered.finish()
        XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
    }
}
