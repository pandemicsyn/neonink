import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class InterruptedRenameTests: XCTestCase, AppStoreFactoryTestSupport {
    func testResumeAfterEachCommit() async throws {
        for completed in 0...4 {
            try await exercise(completed: completed)
        }
    }

    func testDuplicateReplay() async throws {
        try await exercise(completed: 4, replay: true)
    }

    func testInterruptedDraftCopy() async throws {
        try await exercise(completed: 4, restoreSource: true)
    }

    func testReusedSourceKeepsNewDraftAndNotes() async throws {
        try await exercise(completed: 4, reuse: true)
    }

    func testNewFeedbackSurvivesBeforeFirstParticipantCommits() async throws {
        try await exercise(completed: 0, reuse: true)
    }

    func testOneDraftSwapSurvivesEditingAndDiscardBeforeAcknowledgement() async throws {
        let root = try makeTempDirectory(prefix: "DraftSwap")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let libraryID = UUID()
        let a = DocumentID(libraryID: libraryID, relativePath: "A.md")
        let b = DocumentID(libraryID: libraryID, relativePath: "B.md")
        let original = EditorDraftStore(stateURL: state)
        let operation = UUID()
        _ = try await original.save(EditorDraft(documentID: a, baseRawData: Data(), editedText: "First", version: 1))
        try await original.applyRenames([a: b, b: a], operationID: operation)
        let marker = original.draftsDirectoryURL.appendingPathComponent(".rename-" + libraryID.uuidString)
        try FileManager.default.removeItem(at: marker) // Simulate a crash before batch completion.
        _ = try await original.save(EditorDraft(documentID: b, baseRawData: Data(), editedText: "Edited", version: 3))
        let retry = EditorDraftStore(stateURL: state)
        try await retry.applyRenames([a: b, b: a], operationID: operation)
        let edited = await retry.loadDraft(for: b)
        XCTAssertEqual(edited?.editedText, "Edited")
        let discarded = try await retry.discard(for: b)
        XCTAssertEqual(discarded, .discarded(previousVersion: 3))
        _ = try await retry.save(EditorDraft(documentID: a, baseRawData: Data(), editedText: "New", version: 4))
        let reopened = EditorDraftStore(stateURL: state)
        try await reopened.applyRenames([a: b, b: a], operationID: operation)
        let new = await reopened.loadDraft(for: a)
        XCTAssertEqual(new?.editedText, "New")
        let restored = await reopened.loadDraft(for: b)
        XCTAssertNil(restored)
    }

    func testDraftFailureKeepsPendingOperationUntilRetry() async throws {
        try await exercise(completed: 0, blockDraft: true)
    }

    func testQueuedScansKeepOriginalAuthoritiesAndDeletionRevision() async throws {
        let root = try makeTempDirectory(prefix: "QueuedRename")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Library")
        let support = root.appendingPathComponent("Support")
        let library = LibraryRecord(displayName: "Library", rootPath: folder.path)
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: path) }
        let a = try writeUTF8("Plan", to: "A.md", in: folder)
        let b = folder.appendingPathComponent("B.md")
        let c = folder.appendingPathComponent("C.md")
        let d = try writeUTF8("Old", to: "D.md", in: folder)
        let (store, _, inbox) = try makeStore(appSupportDir: support, libraries: [library])
        defer { store.shutdownMonitoring() }
        let initial = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        let revisions = try XCTUnwrap(store.revisionReviewStore)
        let aState = await inbox.documentState(for: id("A.md"))
        let saved = ReadingAnchor(snippet: "Plan", characterOffset: 2)
        try await store.readingPositions.database.save([id("A.md"): saved])
        let current = try XCTUnwrap(aState)
        _ = try await revisions.approveByHuman(for: current, expected: DocumentRevisionAuthority(reviewState: current))
        let anchor = try captureAnchor(in: "Old", quote: "Old", surface: .markdownSource, revision: sha256("Old"))
        _ = try await store.privateNoteStore.createNote(documentID: id("D.md"), anchor: anchor, body: "Private")

        func queueScan() async throws {
            let scan = try await scanSnapshot(for: library)
            try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: scan), stageRenames: true)
        }
        try FileManager.default.moveItem(at: a, to: b)
        try await queueScan()
        try FileManager.default.removeItem(at: d)
        try await queueScan()
        try FileManager.default.moveItem(at: b, to: c)
        _ = try writeUTF8("Replacement", to: "B.md", in: folder)
        _ = try writeUTF8("Unrelated", to: "D.md", in: folder)
        try await queueScan()
        _ = try writeUTF8("Edited replacement", to: "B.md", in: folder)
        try await queueScan()

        let latest = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(latest, reconciliation: nil, isInitialBaseline: true)
        let cState = await inbox.documentState(for: id("C.md"))
        let approved = try await revisions.isRevisionApproved(for: XCTUnwrap(cState))
        XCTAssertTrue(approved)
        let carried = try await store.readingPositions.database.anchor(for: id("C.md"))
        let reused = try await store.readingPositions.database.anchor(for: id("B.md"))
        XCTAssertEqual(carried, saved)
        XCTAssertNil(reused)
        let notes = try await store.privateNoteStore.notes(for: id("D.md"))
        XCTAssertTrue(notes.isEmpty)
        let pending = await inbox.pendingRename(for: library.id)
        XCTAssertNil(pending)
    }

    func testPartialEditorMoveDoesNotCompleteOrReverseRemainingSwap() async throws {
        let root = try makeTempDirectory(prefix: "PartialRename")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let libraryID = UUID()
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: libraryID, relativePath: name + ".md") }
        let store = EditorDraftStore(stateURL: state)
        let operation = UUID()
        for name in ["A", "X"] {
            _ = try await store.save(EditorDraft(documentID: id(name), baseRawData: Data(), editedText: name))
        }
        try await store.applyRenames([id("A"): id("B")], operationID: operation, partial: true)
        let reopened = EditorDraftStore(stateURL: state)
        func check(_ expected: [String: String], line: UInt = #line) async {
            for name in ["A", "B", "X", "Y"] {
                let draft = await reopened.loadDraft(for: id(name))
                XCTAssertEqual(draft?.editedText, expected[name], name, line: line)
            }
        }
        await check(["B": "A", "X": "X"])
        try await reopened.applyRenames([id("A"): id("B"), id("B"): id("A"), id("X"): id("Y")], operationID: operation)
        await check(["B": "A", "Y": "X"])
    }

    private func exercise(completed: Int, replay: Bool = false, restoreSource: Bool = false,
                          reuse: Bool = false, blockDraft: Bool = false) async throws {
        let root = try makeTempDirectory(prefix: "InterruptedRename")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Library")
        let support = root.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let identity = try XCTUnwrap(LibraryRootIdentity.capture(at: folder))
        let library = LibraryRecord(displayName: "Library", rootPath: folder.path, rootIdentity: identity)
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
        let moves = [id("A"): id("B"), id("B"): id("A"), id("X"): id("Y")]
        let (store, _, inbox) = try makeStore(appSupportDir: support, libraries: [library])
        defer { store.shutdownMonitoring() }
        let revisions = try XCTUnwrap(store.revisionReviewStore)
        for source in moves.keys {
            _ = try writeUTF8(source.relativePath, to: source.relativePath, in: folder)
        }
        let before = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(before, reconciliation: nil, isInitialBaseline: true)
        for source in moves.keys {
            let body = source.relativePath
            let anchor = try captureAnchor(in: body, quote: body, surface: .markdownSource, revision: sha256(body))
            _ = try await store.privateNoteStore.createNote(documentID: source, anchor: anchor, body: body)
            _ = try await store.sharedCommentStore.startThread(documentID: source, anchor: anchor, body: body)
            let record = await inbox.documentState(for: source)
            let state = try XCTUnwrap(record)
            _ = try await revisions.captureBaselineIfNeeded(for: state, expected: DocumentRevisionAuthority(reviewState: state),
                                                            sourceText: body, trigger: .reviewStarted)
            _ = try await store.editorDraftStore.save(EditorDraft(documentID: source, baseRawData: Data(body.utf8), editedText: body + "!", version: 1))
        }
        for (from, to) in [("A.md", "tmp"), ("B.md", "A.md"), ("tmp", "B.md"), ("X.md", "Y.md")] {
            try FileManager.default.moveItem(at: folder.appendingPathComponent(from), to: folder.appendingPathComponent(to))
        }
        _ = try writeUTF8("Replacement", to: "X.md", in: folder)
        let after = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: before, current: after)
        let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: after, reconciliation: delta), stageRenames: true)
        let operationID = try XCTUnwrap(summary.renameOperationID)
        XCTAssertEqual(summary.renamedDocuments.count, 3)
        // Stop at a durable boundary, discarding all in-memory progress.
        if completed >= 1 { try await revisions.applyRenames(moves, operationID: operationID) }
        if completed >= 2 { _ = try await store.privateNoteStore.applyReconciliation(operationID: operationID, renames: moves) }
        if completed >= 3 { _ = try await store.sharedCommentStore.applyReconciliation(operationID: operationID, renames: moves) }
        if completed >= 4 {
            if restoreSource {
                await store.editorDraftStore.setBeforeRenameUnlinkForTesting { throw CocoaError(.fileWriteUnknown) }
            }
            do {
                try await store.editorDraftStore.applyRenames(moves, operationID: operationID)
                XCTAssertFalse(restoreSource)
            } catch let error as CocoaError {
                XCTAssertTrue(restoreSource)
                XCTAssertEqual(error.code, .fileWriteUnknown)
            }
        }
        if reuse {
            let anchor = try captureAnchor(in: "Replacement", quote: "Replacement", surface: .markdownSource, revision: sha256("Replacement"))
            _ = try await store.privateNoteStore.createNote(documentID: id("X"), anchor: anchor, body: "New")
            _ = try await store.sharedCommentStore.startThread(documentID: id("X"), anchor: anchor, body: "New")
            _ = try await store.privateNoteStore.createNote(documentID: id("Y"), anchor: anchor, body: "Later")
            _ = try await store.sharedCommentStore.startThread(documentID: id("Y"), anchor: anchor, body: "Later")
            if completed == 4 {
                _ = try await store.editorDraftStore.save(EditorDraft(documentID: id("X"), baseRawData: Data("Replacement".utf8),
                                                                      editedText: "New", version: 10))
                let state = await inbox.documentState(for: id("X"))
                let current = try XCTUnwrap(state)
                _ = try await revisions.approveByHuman(for: current, expected: DocumentRevisionAuthority(reviewState: current))
            }
        }
        if replay {
            // Refuse the final Inbox write after all four participants have committed.
            let file = inbox.stateFileURL
            let backup = file.appendingPathExtension("backup")
            try FileManager.default.moveItem(at: file, to: backup)
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
            do {
                try await inbox.finishRename(operationID, for: library.id)
                XCTFail("An unwritable Inbox must retain the operation")
            } catch {
                let pending = await inbox.pendingRename(for: library.id)
                XCTAssertEqual(pending?.renameOperationID, operationID)
            }
            try FileManager.default.removeItem(at: file)
            try FileManager.default.moveItem(at: backup, to: file)
        }
        store.shutdownMonitoring()
        let (resumed, _, resumedInbox) = try makeStore(appSupportDir: support, libraries: [library])
        defer { resumed.shutdownMonitoring() }
        var latest = after
        if blockDraft {
            let blocked = resumed.editorDraftStore.draftFileURL(for: id("Y"))
            try Data("Invalid draft".utf8).write(to: blocked)
            await resumed.applySuccessfulSnapshot(after, reconciliation: nil, isInitialBaseline: true)
            let pending = await resumedInbox.pendingRename(for: library.id)
            XCTAssertEqual(pending?.renameOperationID, operationID)
            _ = try writeUTF8("Unrelated", to: "Z.md", in: folder)
            let next = try await scanSnapshot(for: library)
            await resumed.applySuccessfulSnapshot(next, reconciliation: nil, isInitialBaseline: false)
            let tracked = await resumedInbox.documentState(for: id("Z"))
            XCTAssertEqual(tracked?.currentRevision, sha256("Unrelated"))
            try FileManager.default.removeItem(at: blocked)
            latest = try await scanSnapshot(for: library)
        }
        if replay {
            _ = await resumed.reconcileM4Stores(for: after, reconciliation: nil, reviewSummary: summary,
                                                isInitialBaseline: false, activeExclusions: [], isCurrent: { true })
        }
        await resumed.applySuccessfulSnapshot(latest, reconciliation: nil, isInitialBaseline: true)
        if blockDraft {
            let kept = await resumedInbox.documentState(for: id("Z"))
            XCTAssertEqual(kept?.presence, .present)
            XCTAssertEqual(kept?.currentRevision, sha256("Unrelated"))
        }
        // A monitor that missed the final baseline save can send the same explicit delta.
        if replay { await resumed.applySuccessfulSnapshot(after, reconciliation: delta, isInitialBaseline: false) }
        for (source, destination) in moves {
            let notes = try await resumed.privateNoteStore.notes(for: destination)
            let threads = try await resumed.sharedCommentStore.threads(for: destination)
            let baseline = await resumed.revisionReviewStore?.baseline(for: destination)
            let draft = await resumed.editorDraftStore.loadDraft(for: destination)
            let expected = [source.relativePath] + (reuse && destination == id("Y") ? ["Later"] : [])
            XCTAssertEqual(notes.map(\.body), expected)
            XCTAssertEqual(threads.compactMap { $0.messages.first?.body }, expected)
            XCTAssertEqual(baseline?.authority.revision, sha256(source.relativePath))
            XCTAssertEqual(draft?.editedText, source.relativePath + "!")
        }
        let pending = await resumedInbox.pendingRename(for: library.id)
        XCTAssertNil(pending)
        let stale = await resumed.editorDraftStore.loadDraft(for: id("X"))
        XCTAssertEqual(stale?.editedText, reuse && completed == 4 ? "New" : nil)
        if reuse, completed == 4 {
            let state = await resumedInbox.documentState(for: id("X"))
            let approved = try await resumed.revisionReviewStore?.isRevisionApproved(for: XCTUnwrap(state))
            XCTAssertEqual(approved, true)
        }
        let newNotes = try await resumed.privateNoteStore.notes(for: id("X"))
        let newThreads = try await resumed.sharedCommentStore.threads(for: id("X"))
        XCTAssertEqual(newNotes.map(\.body), reuse ? ["New"] : [])
        XCTAssertEqual(newThreads.map { $0.messages.map(\.body) }, reuse ? [["New"]] : [])
        if replay {
            try FileManager.default.moveItem(at: folder.appendingPathComponent("Y.md"), to: folder.appendingPathComponent("Z.md"))
            _ = try writeUTF8("Replacement saved again", to: "X.md", in: folder)
            let movedAgain = try await scanSnapshot(for: library)
            let staleDelta = LibraryReconciler.reconcile(previous: before, current: movedAgain)
            await resumed.applySuccessfulSnapshot(movedAgain, reconciliation: staleDelta, isInitialBaseline: false)
            let movedNotes = try await resumed.privateNoteStore.notes(for: id("Z"))
            XCTAssertEqual(movedNotes.map(\.body), ["X.md"])
        }
    }
}
