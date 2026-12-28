import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class WorkspaceCheckpointRecoveryTests: XCTestCase, BoolWaitUntilTestSupport {
    struct Fixture {
        let library: LibraryRecord
        let persistence: PersistenceStore
        let initial: LibrarySnapshot
        let first: DocumentID
        let second: DocumentID
        let generation: UUID

        @MainActor
        func open() -> AppStore {
            AppStore(persistence: persistence, changeMonitor: LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false), autoLaunchRestore: false)
        }

        func swap() throws {
            let folder = library.rootURL
            let a = folder.appending(path: first.relativePath)
            let b = folder.appending(path: second.relativePath)
            let temp = folder.appending(path: "temporary")
            try FileManager.default.moveItem(at: a, to: temp)
            try FileManager.default.moveItem(at: b, to: a)
            try FileManager.default.moveItem(at: temp, to: b)
        }
    }

    private func fixture() async throws -> Fixture {
        let root = try makeTempDirectory(prefix: "WorkspaceRecovery")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Notes")
        try writeUTF8("# First\nAAA", to: "A.md", in: folder)
        try writeUTF8("# Second\nBBB", to: "B.md", in: folder)
        let persistence = PersistenceStore(fileURL: root.appending(path: "Support/state.json"))
        var library = LibraryRecord(displayName: "Notes", rootPath: folder.path, rootIdentity: LibraryRootIdentity.capture(at: folder))
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let inventory = try await scanSnapshot(for: library)
        library.lastDocumentPath = "A.md"
        var folds = DocumentFolds()
        folds["A.md"] = [MarkdownFoldID(Data(repeating: 23, count: 32))]
        library.documentFolds = folds
        var state = AppStateSnapshot(libraries: [library])
        state.favorites[a] = try XCTUnwrap(DocumentFavorite(a, library: library, snapshot: inventory))
        try persistence.save(state)
        let generation = try await LibraryCheckpointStore(persistence: persistence).save(inventory.baseline, for: library)
        return try Fixture(library: library, persistence: persistence, initial: inventory, first: a, second: b, generation: XCTUnwrap(generation))
    }

    private func check(_ store: AppStore, follows target: DocumentID, file: StaticString = #filePath, line: UInt = #line) throws {
        let library = try XCTUnwrap(store.library(for: target.libraryID), file: file, line: line)
        XCTAssertEqual(library.lastDocumentPath, target.relativePath, file: file, line: line)
        XCTAssertEqual(library.documentFolds?[target.relativePath], [MarkdownFoldID(Data(repeating: 23, count: 32))], file: file, line: line)
        XCTAssertEqual(Set(store.favorites.keys), [target], file: file, line: line)
        XCTAssertTrue(store.isFavorite(target), file: file, line: line)
    }

    func testReplacementDoesNotRetainDeferredChangesFromAnEarlierFolder() async throws {
        let sample = try await fixture()
        let id = sample.library.id
        let store = sample.open()
        defer { store.shutdownMonitoring() }
        try sample.swap()
        let changed = try await scanSnapshot(for: sample.library)
        let delta = LibraryReconciler.reconcile(previous: sample.initial, current: changed)
        var receipt = WorkspaceMoveReceipt(generation: sample.generation, root: sample.library.rootIdentity)
        receipt.record(delta.renamed)
        receipt.deferChanges(delta, in: changed, operation: UUID(), at: Date())
        XCTAssertFalse(receipt.deferred.isEmpty)
        store.workspaceMoves[id] = receipt
        store.saveImmediately()
        var registry = sample.persistence.load()
        XCTAssertEqual(registry.workspaceMoves[id]?.deferred.count, 1)
        store.clearStaleStateAfterCleanRootReplacement(for: id, restartMonitor: false)
        XCTAssertNil(store.workspaceMoves[id])
        await store.cleanReplacementResetTasks[id]?.value
        let cleared = try savedRegistry(sample.persistence)
        XCTAssertEqual(cleared.libraries.map(\.id), [id])
        XCTAssertNil(cleared.workspaceMoves[id])

        // Even a stale registry handoff cannot follow the library ID to another root.
        registry.libraries[0].rootIdentity = LibraryRootIdentity(systemNumber: 0, fileNumber: 123456)
        try sample.persistence.save(registry)
        let reopened = sample.open()
        defer { reopened.shutdownMonitoring() }
        XCTAssertNil(reopened.workspaceMoves[id])
    }

    func testRecoveryBeforeAndAfterCommitNeverReplaysASwapTwice() async throws {
        for interrupted in [true, false] {
            let fixture = try await fixture()
            let store = fixture.open()
            let library = fixture.library
            let persistence = fixture.persistence
            await store.ensureMonitoringEventLoopStarted().value
            if interrupted {
                store.checkpoints = LibraryCheckpointStore(persistence: persistence, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
            }
            try fixture.swap()
            let changed = try await scanSnapshot(for: library)
            let reconciliation = LibraryReconciler.reconcile(previous: fixture.initial, current: changed)
            XCTAssertEqual(reconciliation.renamed.count, 2)
            await store.applySuccessfulSnapshot(changed, reconciliation: reconciliation, isInitialBaseline: false)
            try check(store, follows: fixture.second)
            let committed = try await LibraryCheckpointStore(persistence: persistence).load(for: library)
            let checkpoint = try XCTUnwrap(committed)
            if interrupted {
                XCTAssertEqual(checkpoint.generation, fixture.generation)
                XCTAssertEqual(checkpoint.baseline, fixture.initial.baseline)
            } else {
                XCTAssertNotEqual(checkpoint.generation, fixture.generation)
                XCTAssertEqual(checkpoint.baseline, changed.baseline)
            }
            // Simulate an exit before the next debounced registry write.
            var registry = persistence.load()
            if !interrupted {
                var receipt = WorkspaceMoveReceipt(generation: fixture.generation, root: library.rootIdentity)
                receipt.record(reconciliation.renamed)
                registry.workspaceMoves[library.id] = receipt
            }
            XCTAssertEqual(registry.workspaceMoves[library.id]?.generation, fixture.generation)
            store.saveImmediately()
            store.shutdownMonitoring()
            try persistence.save(registry)
            let reopened = await restore(fixture)
            defer { reopened.shutdownMonitoring() }
            try check(reopened, follows: fixture.second)
            reopened.saveImmediately()
            let saved = try savedRegistry(persistence)
            XCTAssertEqual(saved.libraries.map(\.id), [library.id])
            XCTAssertNil(saved.workspaceMoves[library.id])
            let repaired = try await LibraryCheckpointStore(persistence: persistence).load(for: library)
            XCTAssertEqual(repaired?.baseline, changed.baseline)
        }
    }

    func testInterruptedSwapStillRecognizesANewerOfflineRename() async throws {
        let fixture = try await fixture()
        let store = fixture.open()
        let library = fixture.library
        await store.ensureMonitoringEventLoopStarted().value
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        try fixture.swap()
        _ = try await publish(fixture, in: store, after: fixture.initial)
        store.saveImmediately()
        store.shutdownMonitoring()
        try FileManager.default.moveItem(at: library.rootURL.appending(path: "B.md"), to: library.rootURL.appending(path: "C.md"))
        let reopened = fixture.open()
        defer { reopened.shutdownMonitoring() }
        reopened.scanLibrary(id: library.id)
        await reopened.lastMonitoringTask?.value
        let settled = await waitUntil { reopened.latestSnapshotsByLibrary[library.id] != nil && !reopened.isPublishingSnapshot(for: library.id) }
        XCTAssertTrue(settled)
        try check(reopened, follows: DocumentID(libraryID: library.id, relativePath: "C.md"))
    }

    func testInaccessibleInboxDefersPrivateSwapsUntilRecovery() async throws {
        let fixture = try await fixture()
        let library = fixture.library
        let directory = fixture.persistence.reviewStorageDirectoryURL
        let backup = directory.deletingLastPathComponent().appending(path: "Paused")
        let fm = FileManager.default
        do {
            let seed = fixture.open()
            defer { seed.shutdownMonitoring() }
            await seed.ensureMonitoringEventLoopStarted().value
            await seed.applySuccessfulSnapshot(fixture.initial, reconciliation: nil, isInitialBaseline: true)
            let record = try XCTUnwrap(fixture.initial.documents[fixture.first])
            let anchor = try captureAnchor(in: "# First\nAAA", quote: "AAA", surface: .markdownSource, revision: record.revision)
            _ = try await seed.privateNoteStore.createNote(documentID: fixture.first, anchor: anchor, body: "Private")
            seed.saveImmediately()
        }
        try fixture.swap()
        try fm.moveItem(at: directory, to: backup)
        try Data("No access".utf8).write(to: directory)
        for pass in 0...2 {
            if pass == 2 {
                try fm.removeItem(at: directory)
                try fm.moveItem(at: backup, to: directory)
            }
            let store = await restore(fixture)
            defer { store.shutdownMonitoring() }
            let notes = try await store.privateNoteStore.allNotes(in: library.id)
            XCTAssertEqual(notes.map(\.documentID), [pass == 2 ? fixture.second : fixture.first])
            try check(store, follows: fixture.second)
            store.saveImmediately()
        }
    }

    func testMissingInboxStillInvalidatesApprovalAcrossEditAndRevert() async throws {
        let fixture = try await fixture()
        let directory = fixture.persistence.reviewStorageDirectoryURL
        try writeUTF8("damaged", to: "review.sqlite", in: directory)
        let id = fixture.first
        let original = DocumentRevisionAuthority(revision: try XCTUnwrap(fixture.initial.documents[id]?.revision), revisionGeneration: 41)
        do {
            let store = fixture.open()
            defer { store.shutdownMonitoring() }
            XCTAssertNil(store.reviewInboxStore)
            await store.ensureMonitoringEventLoopStarted().value
            let revisions = try XCTUnwrap(store.revisionReviewStore)
            _ = try await revisions.approveByHuman(documentID: id, expected: original, current: original)
            let before = await revisions.isRevisionApproved(documentID: id, current: original)
            XCTAssertTrue(before)
            var previous = fixture.initial
            for text in ["Edited", "# First\nAAA"] {
                try writeUTF8(text, to: id.relativePath, in: fixture.library.rootURL)
                previous = try await publish(fixture, in: store, after: previous)
            }
            store.saveImmediately()
        }
        try FileManager.default.removeItem(at: directory)
        let reopened = fixture.open()
        defer { reopened.shutdownMonitoring() }
        let revisions = try XCTUnwrap(reopened.revisionReviewStore)
        let approved = await revisions.isRevisionApproved(documentID: id, current: original)
        XCTAssertFalse(approved)
        let observed = await revisions.reconciliationMetadata(for: id)
        XCTAssertEqual(observed?.latestAuthority?.revisionGeneration, 43)
        reopened.restoreOnLaunch()
        await reopened.restoreOnLaunchTask?.value
        let settled = await waitUntil { reopened.latestSnapshotsByLibrary[id.libraryID] != nil && !reopened.isPublishingSnapshot(for: id.libraryID) }
        XCTAssertTrue(settled)
        try await assertCanApproveCurrent(id, in: reopened)
    }

    private func assertCanApproveCurrent(_ id: DocumentID, in store: AppStore, file: StaticString = #filePath, line: UInt = #line) async throws {
        let revisions = try XCTUnwrap(store.revisionReviewStore, file: file, line: line)
        let materialized = await store.reviewInboxStore?.documentState(for: id)
        let current = try XCTUnwrap(materialized, file: file, line: line)
        let expected = DocumentRevisionAuthority(reviewState: current)
        let metadata = await revisions.reconciliationMetadata(for: id)
        if let previous = metadata?.latestAuthority {
            XCTAssertGreaterThanOrEqual(current.revisionGeneration, previous.revisionGeneration, file: file, line: line)
        }
        let before = await revisions.isRevisionApproved(for: current)
        XCTAssertFalse(before, file: file, line: line)
        _ = try await revisions.approveByHuman(for: current, expected: expected)
        let after = await revisions.isRevisionApproved(for: current)
        XCTAssertTrue(after, file: file, line: line)
    }

    func testFreshInboxKeepsApprovalGenerationAcrossLaterEdits() async throws {
        let sample = try await fixture()
        let id = sample.first
        let first = try XCTUnwrap(sample.initial.documents[id]?.revision)
        let original = DocumentRevisionAuthority(revision: first, revisionGeneration: 2)
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            let revisions = try XCTUnwrap(store.revisionReviewStore)
            let inbox = try XCTUnwrap(store.reviewInboxStore)
            try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: sample.initial))
            _ = try await revisions.approveByHuman(documentID: id, expected: original, current: original)
        }
        try FileManager.default.removeItem(at: sample.persistence.reviewStorageDirectoryURL)
        let restored = await restore(sample)
        defer { restored.shutdownMonitoring() }
        let baseline = await restored.reviewInboxStore?.documentState(for: id)
        XCTAssertEqual(baseline?.revisionGeneration, original.revisionGeneration)
        var prior = sample.initial
        for text in ["Edited", "# First\nAAA"] {
            try writeUTF8(text, to: id.relativePath, in: sample.library.rootURL)
            prior = try await publish(sample, in: restored, after: prior)
        }
        try await assertCanApproveCurrent(id, in: restored)
    }

    func testRepeatedEditsCanBeApprovedImmediatelyAfterInboxRecovery() async throws {
        for last in ["# First\nAAA", "new revision"] {
            let sample = try await fixture()
            let backup = try await pause(sample)
            let id = sample.first
            do {
                let store = sample.open()
                defer { store.shutdownMonitoring() }
                await store.ensureMonitoringEventLoopStarted().value
                var prior = sample.initial
                for text in ["1", "2", "3", "4", last] {
                    try writeUTF8(text, to: id.relativePath, in: sample.library.rootURL)
                    prior = try await publish(sample, in: store, after: prior)
                }
                store.saveImmediately()
            }
            try resume(sample, backup: backup)
            let resumed = await restore(sample)
            defer { resumed.shutdownMonitoring() }
            let row = await resumed.reviewInboxStore?.documentState(for: id)
            XCTAssertEqual(row?.currentRevision, sha256(last))
            try await assertCanApproveCurrent(id, in: resumed)
        }
    }

    private func pause(_ fixture: Fixture, withFeedback: Bool = false) async throws -> URL {
        let seed = fixture.open()
        defer { seed.shutdownMonitoring() }
        await seed.ensureMonitoringEventLoopStarted().value
        await seed.applySuccessfulSnapshot(fixture.initial, reconciliation: nil, isInitialBaseline: true)
        let state = await seed.reviewInboxStore?.documentState(for: fixture.first)
        let current = try XCTUnwrap(state)
        let revisions = try XCTUnwrap(seed.revisionReviewStore)
        _ = try await revisions.approveByHuman(for: current, expected: DocumentRevisionAuthority(reviewState: current))
        let approved = await revisions.isRevisionApproved(for: current)
        XCTAssertTrue(approved)
        if withFeedback {
            let source = "# First\nAAA"
            let anchor = try captureAnchor(in: source, quote: "AAA", surface: .markdownSource, revision: sha256(source))
            _ = try await seed.privateNoteStore.createNote(documentID: fixture.first, anchor: anchor, body: "Original note")
            _ = try await seed.sharedCommentStore.startThread(documentID: fixture.first, anchor: anchor, body: "Original thread")
            let inbox = try XCTUnwrap(seed.reviewInboxStore)
            let read = try await inbox.markRead(documentID: fixture.first, expectedRevision: current.currentRevision, sourceText: source)
            XCTAssertTrue(read.isApplied)
            let request = try await inbox.applyReviewRequest(documentID: fixture.first, expectedRevision: current.currentRevision)
            guard case .requested = request else {
                XCTFail("The review request wasn't recorded: \(request)")
                throw CancellationError()
            }
            let row = await inbox.documentState(for: fixture.first)
            let seeded = try XCTUnwrap(row)
            XCTAssertEqual(seeded.lastReadRevision, sha256(source))
            XCTAssertEqual(seeded.lastReviewRequestedRevision, sha256(source))
            XCTAssertTrue(seeded.isPendingInInbox)
            let retained = await inbox.retainedLastReadSource(for: fixture.first)
            XCTAssertEqual(retained?.text, source)
        }
        seed.saveImmediately()
        let directory = fixture.persistence.reviewStorageDirectoryURL
        let backup = directory.deletingLastPathComponent().appending(path: "Paused")
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("No access".utf8).write(to: directory)
        return backup
    }

    private func resume(_ fixture: Fixture, backup: URL) throws {
        let directory = fixture.persistence.reviewStorageDirectoryURL
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: backup, to: directory)
    }

    private func publish(_ fixture: Fixture, in store: AppStore, after previous: LibrarySnapshot) async throws -> LibrarySnapshot {
        let next = try await scanSnapshot(for: fixture.library)
        let delta = LibraryReconciler.reconcile(previous: previous, current: next)
        await store.applySuccessfulSnapshot(next, reconciliation: delta, isInitialBaseline: false)
        return next
    }

    private func restore(_ fixture: Fixture, line: UInt = #line) async -> AppStore {
        let store = fixture.open()
        let id = fixture.library.id
        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value
        let settled = await waitUntil { store.latestSnapshotsByLibrary[id] != nil && !store.isPublishingSnapshot(for: id) }
        XCTAssertTrue(settled, line: line)
        return store
    }

    func testDeletedMoveDestinationLosesItsSubmissionAndSharedThreadsBeforePathReuse() async throws {
        enum Reuse: CaseIterable { case identical, different, movedOntoPath }
        for reuse in Reuse.allCases {
            let sample = try await fixture()
            let id = DocumentID(libraryID: sample.library.id, relativePath: "Moved.md")
            let backup = try await pause(sample, withFeedback: true)
            do {
                let store = sample.open()
                defer { store.shutdownMonitoring() }
                await store.ensureMonitoringEventLoopStarted().value
                let folder = sample.library.rootURL
                let path = folder.appending(path: id.relativePath)
                try FileManager.default.moveItem(at: folder.appending(path: sample.first.relativePath), to: path)
                let moved = try await publish(sample, in: store, after: sample.initial)
                try FileManager.default.removeItem(at: path)
                let deleted = try await publish(sample, in: store, after: moved)
                switch reuse {
                case .identical: try writeUTF8("# First\nAAA", to: id.relativePath, in: folder)
                case .different: try writeUTF8("# Another file", to: id.relativePath, in: folder)
                case .movedOntoPath:
                    try FileManager.default.moveItem(at: folder.appending(path: sample.second.relativePath), to: path)
                }
                _ = try await publish(sample, in: store, after: deleted)
                store.saveImmediately()
                let receipts = sample.persistence.load().workspaceMoves[id.libraryID]?.deferred ?? []
                XCTAssertEqual(receipts.flatMap(\.deletedDocuments), [id])
            }
            try resume(sample, backup: backup)
            let reopened = await restore(sample)
            defer { reopened.shutdownMonitoring() }
            let raw = await reopened.reviewInboxStore?.documentState(for: id)
            let state = try XCTUnwrap(raw)
            XCTAssertFalse(state.isPendingInInbox)
            XCTAssertNil(state.lastReviewRequestedRevision)
            XCTAssertNil(state.lastReadRevision)
            let retained = await reopened.reviewInboxStore?.retainedLastReadSource(for: id)
            XCTAssertNil(retained)
            let notes = try await reopened.privateNoteStore.notes(for: id)
            XCTAssertEqual(notes.map(\.body), reuse == .identical ? ["Original note"] : [])
            let visible = try await reopened.sharedCommentStore.threads(for: id)
            XCTAssertTrue(visible.isEmpty)
            try await assertCanApproveCurrent(id, in: reopened)
        }
    }

    func testDebouncedDraftFollowsMoveWhenInboxIsOffline() async throws {
        let sample = try await fixture()
        let backup = try await pause(sample)
        let moved = DocumentID(libraryID: sample.library.id, relativePath: "Moved.md")
        let edited = "Unsaved draft"
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            await store.ensureMonitoringEventLoopStarted().value
            let document = try DocumentLoader.load(documentID: sample.first, in: sample.library)
            let session = store.sourceEditor.session
            _ = await session.open(document: document, in: sample.library)
            XCTAssertTrue(session.isOpen)
            let folder = sample.library.rootURL
            try FileManager.default.moveItem(at: folder.appending(path: sample.first.relativePath), to: folder.appending(path: moved.relativePath))
            let next = try await scanSnapshot(for: sample.library)
            let delta = LibraryReconciler.reconcile(previous: sample.initial, current: next)
            session.updateText(edited)
            XCTAssertTrue(session.hasUnsavedChanges)
            await store.applySuccessfulSnapshot(next, reconciliation: delta, isInitialBaseline: false)
            _ = await session.flushDraft()
            let pending = await store.editorDraftStore.loadDraft(for: sample.first)
            XCTAssertEqual(pending?.editedText, edited)
            store.saveImmediately()
        }
        try resume(sample, backup: backup)
        let restored = await restore(sample)
        defer { restored.shutdownMonitoring() }
        let relocated = await restored.editorDraftStore.loadDraft(for: moved)
        let old = await restored.editorDraftStore.loadResult(for: sample.first)
        XCTAssertEqual(relocated?.editedText, edited)
        XCTAssertEqual(old, .missing)
    }

    func testDeletionUsesLastPublishedBytesDuringFailedInboxWrites() async throws {
        let sample = try await fixture()
        let store = sample.open()
        defer { store.shutdownMonitoring() }
        await store.ensureMonitoringEventLoopStarted().value
        await store.applySuccessfulSnapshot(sample.initial, reconciliation: nil, isInitialBaseline: true)
        let path = sample.persistence.reviewStorageDirectoryURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
        let id = sample.first
        let text = "New before deletion"
        let url = try writeUTF8(text, to: id.relativePath, in: sample.library.rootURL)
        let edited = try await publish(sample, in: store, after: sample.initial)
        XCTAssertNotNil(store.reviewStoreErrorMessage)
        let anchor = try captureAnchor(in: text, quote: "New", surface: .markdownSource, revision: sha256(text))
        _ = try await store.privateNoteStore.createNote(documentID: id, anchor: anchor, body: "On new text")
        try FileManager.default.removeItem(at: url)
        let deleted = try await publish(sample, in: store, after: edited)
        let hidden = try await store.privateNoteStore.notes(for: id)
        XCTAssertTrue(hidden.isEmpty)
        try writeUTF8(text, to: id.relativePath, in: sample.library.rootURL)
        _ = try await publish(sample, in: store, after: deleted)
        let returned = try await store.privateNoteStore.notes(for: id)
        XCTAssertEqual(returned.map(\.body), ["On new text"])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        let now = try await scanSnapshot(for: sample.library)
        _ = try await publish(sample, in: store, after: now)
        let recovered = try await store.privateNoteStore.notes(for: id)
        XCTAssertEqual(recovered.map(\.body), ["On new text"])
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        let row = await inbox.documentState(for: id)
        XCTAssertEqual(row?.presence, .present)
        XCTAssertEqual(row?.currentRevision, sha256(text))
        let pending = await inbox.pendingRename(for: id.libraryID)
        XCTAssertNil(pending)
        XCTAssertNil(store.reviewStoreErrorMessage)
    }

    func testHeldMoveDoesNotRestoreApprovalAfterEditAndRevert() async throws {
        for editWithMove in [false, true] {
            let sample = try await fixture()
            let id = DocumentID(libraryID: sample.library.id, relativePath: "Moved.md")
            let backup = try await pause(sample)
            do {
                let store = sample.open()
                defer { store.shutdownMonitoring() }
                XCTAssertNil(store.reviewInboxStore)
                await store.ensureMonitoringEventLoopStarted().value
                let folder = sample.library.rootURL
                let moved = folder.appending(path: id.relativePath)
                try FileManager.default.moveItem(at: folder.appending(path: sample.first.relativePath), to: moved)
                var prior = sample.initial
                if !editWithMove { prior = try await publish(sample, in: store, after: prior) }
                // Preserve the inode so one scan can detect both the edit and the move.
                try Data("Edited in place".utf8).write(to: moved)
                prior = try await publish(sample, in: store, after: prior)
                try Data("# First\nAAA".utf8).write(to: moved)
                _ = try await publish(sample, in: store, after: prior)
                store.saveImmediately()
                let held = sample.persistence.load().workspaceMoves[sample.library.id]?.deferred ?? []
                XCTAssertEqual(held.flatMap(\.renamedDocuments).map(\.to), [id])
                XCTAssertTrue(held.flatMap(\.changedDocuments).contains(id))
            }
            try resume(sample, backup: backup)
            let resumed = await restore(sample)
            defer { resumed.shutdownMonitoring() }
            let state = await resumed.reviewInboxStore?.documentState(for: id)
            let current = try XCTUnwrap(state)
            XCTAssertEqual(current.currentRevision, sample.initial.documents[sample.first]?.revision)
            XCTAssertGreaterThanOrEqual(current.revisionGeneration, 2)
            let revisions = try XCTUnwrap(resumed.revisionReviewStore)
            let approved = await revisions.isRevisionApproved(for: current)
            XCTAssertFalse(approved)
            let retired = await resumed.reviewInboxStore?.pendingRename(for: id.libraryID)
            XCTAssertNil(retired)
        }
    }

    func testBlockedImportCannotReapproveAnotherNoteAfterAnEditAndRevertInAFreshInbox() async throws {
        for editWithMove in [false, true] {
            let sample = try await fixture()
            let folder = sample.library.rootURL
            let id = sample.second
            let target = editWithMove ? DocumentID(libraryID: id.libraryID, relativePath: "Other.md") : id
            _ = try await pause(sample, withFeedback: true)
            let revision = try XCTUnwrap(sample.initial.documents[id]?.revision)
            let approved = DocumentRevisionAuthority(revision: revision, revisionGeneration: 5)
            do {
                let store = sample.open()
                defer { store.shutdownMonitoring() }
                await store.ensureMonitoringEventLoopStarted().value
                let reviews = try XCTUnwrap(store.revisionReviewStore)
                _ = try await reviews.approveByHuman(documentID: id, expected: approved, current: approved)
                try FileManager.default.moveItem(at: folder.appending(path: sample.first.relativePath), to: folder.appending(path: "Moved.md"))
                _ = try await publish(sample, in: store, after: sample.initial)
                store.saveImmediately()
            }
            // Lose the Inbox, but keep the previous approval. A different note
            // holds up recovery while we edit this one and return to its original bytes.
            try FileManager.default.removeItem(at: sample.persistence.reviewStorageDirectoryURL)
            let threads = SharedCommentStore(stateURL: sample.persistence.fileURL).storageFileURL
            let original = try Data(contentsOf: threads)
            try Data("Unavailable".utf8).write(to: threads, options: .atomic)
            do {
                let store = await restore(sample)
                defer { store.shutdownMonitoring() }
                let inbox = try XCTUnwrap(store.reviewInboxStore)
                let head = await inbox.pendingRename(for: id.libraryID)
                XCTAssertEqual(head?.renamedDocuments.first?.from, sample.first)
                var prior = try await scanSnapshot(for: sample.library)
                let url = folder.appending(path: target.relativePath)
                if editWithMove { try FileManager.default.moveItem(at: folder.appending(path: id.relativePath), to: url) }
                for text in ["Temporary change", "# Second\nBBB"] {
                    try Data(text.utf8).write(to: url)
                    prior = try await publish(sample, in: store, after: prior)
                }
                let pending = await inbox.pendingRenames(for: id.libraryID)
                XCTAssertTrue(pending.dropFirst().contains { $0.changedDocuments.contains(target) })
                if editWithMove { XCTAssertTrue(pending.flatMap(\.renamedDocuments).contains { $0.to == target && $0.contentChanged }) }
                store.saveImmediately()
            }
            try original.write(to: threads, options: .atomic)
            let resumed = await restore(sample)
            defer { resumed.shutdownMonitoring() }
            let current = await resumed.reviewInboxStore?.documentState(for: target)
            let state = try XCTUnwrap(current)
            XCTAssertEqual(state.currentRevision, revision)
            XCTAssertGreaterThan(state.revisionGeneration, approved.revisionGeneration)
            let pending = await resumed.reviewInboxStore?.pendingRename(for: id.libraryID)
            XCTAssertNil(pending)
            try await assertCanApproveCurrent(target, in: resumed)
        }
    }

    func testBlockedImportComparesAnApprovalWithTheLastEditToThatPath() async throws {
        enum Scenario: CaseIterable { case importedAddition, unrelatedEdit, editAndRevert }
        for scenario in Scenario.allCases {
            let sample = try await fixture()
            let folder = sample.library.rootURL
            let id = scenario == .importedAddition ? DocumentID(libraryID: sample.library.id, relativePath: "New.md") : sample.second
            let moved = DocumentID(libraryID: sample.library.id, relativePath: "Moved.md")
            let backup = try await pause(sample, withFeedback: true)
            do {
                let store = sample.open()
                defer { store.shutdownMonitoring() }
                await store.ensureMonitoringEventLoopStarted().value
                try FileManager.default.moveItem(at: folder.appending(path: sample.first.relativePath), to: folder.appending(path: moved.relativePath))
                let prior = try await publish(sample, in: store, after: sample.initial)
                if scenario == .importedAddition {
                    try writeUTF8("New", to: id.relativePath, in: folder)
                    _ = try await publish(sample, in: store, after: prior)
                }
                store.saveImmediately()
            }
            try resume(sample, backup: backup)
            let threads = SharedCommentStore(stateURL: sample.persistence.fileURL).storageFileURL
            let original = try Data(contentsOf: threads)
            try Data("Unavailable".utf8).write(to: threads, options: .atomic)
            let approved: DocumentRevisionAuthority
            do {
                let store = await restore(sample)
                defer { store.shutdownMonitoring() }
                let inbox = try XCTUnwrap(store.reviewInboxStore)
                let head = await inbox.pendingRename(for: id.libraryID)
                XCTAssertEqual(head?.renamedDocuments.first?.to, moved)
                let before = try await scanSnapshot(for: sample.library)
                try writeUTF8("Approved", to: id.relativePath, in: folder)
                var prior = try await publish(sample, in: store, after: before)
                try await assertCanApproveCurrent(id, in: store)
                let row = await inbox.documentState(for: id)
                approved = DocumentRevisionAuthority(reviewState: try XCTUnwrap(row))
                if scenario == .editAndRevert {
                    for text in ["Another edit", "Approved"] {
                        try writeUTF8(text, to: id.relativePath, in: folder)
                        prior = try await publish(sample, in: store, after: prior)
                    }
                }
                if scenario != .importedAddition {
                    try writeUTF8("Another note", to: moved.relativePath, in: folder)
                    _ = try await publish(sample, in: store, after: prior)
                    let pending = await inbox.pendingRenames(for: id.libraryID)
                    XCTAssertEqual(Set(pending.last?.changedDocuments ?? []), [id, moved])
                }
                store.saveImmediately()
            }
            try original.write(to: threads, options: .atomic)
            let restored = await restore(sample)
            defer { restored.shutdownMonitoring() }
            let pending = await restored.reviewInboxStore?.pendingRename(for: id.libraryID)
            XCTAssertNil(pending)
            let row = await restored.reviewInboxStore?.documentState(for: id)
            let current = try XCTUnwrap(row)
            XCTAssertEqual(current.currentRevision, approved.revision)
            if scenario == .editAndRevert {
                XCTAssertGreaterThan(current.revisionGeneration, approved.revisionGeneration)
                try await assertCanApproveCurrent(id, in: restored)
            } else {
                XCTAssertEqual(DocumentRevisionAuthority(reviewState: current), approved, "\(scenario)")
                let valid = await restored.revisionReviewStore?.isRevisionApproved(for: current)
                XCTAssertEqual(valid, true, "\(scenario)")
            }
        }
    }

    func testHeldSwapsKeepFeedbackWrittenBetweenAndAfterMoves() async throws {
        let sample = try await fixture()
        let backup = try await pause(sample)
        let id = sample.library.id
        let b = sample.second
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            await store.ensureMonitoringEventLoopStarted().value
            try sample.swap()
            let first = try await publish(sample, in: store, after: sample.initial)
            let body = "# First\nAAA"
            let anchor = try captureAnchor(in: body, quote: "AAA", surface: .markdownSource, revision: sha256(body))
            _ = try await store.privateNoteStore.createNote(documentID: b, anchor: anchor, body: "Between")
            _ = try await store.editorDraftStore.save(EditorDraft(documentID: b, baseRawData: Data(body.utf8), editedText: body + "!", version: 1))
            try sample.swap()
            _ = try await publish(sample, in: store, after: first)
            let last = "# Second\nBBB"
            let later = try captureAnchor(in: last, quote: "BBB", surface: .markdownSource, revision: sha256(last))
            _ = try await store.privateNoteStore.createNote(documentID: b, anchor: later, body: "After")
            store.saveImmediately()
            XCTAssertEqual(sample.persistence.load().workspaceMoves[id]?.deferred.count, 2)
        }
        try resume(sample, backup: backup)
        let restored = await restore(sample)
        defer { restored.shutdownMonitoring() }
        let notes = try await restored.privateNoteStore.allNotes(in: id)
        XCTAssertEqual(Dictionary(grouping: notes, by: \.body).mapValues { $0.map(\.documentID) }, ["Between": [sample.first], "After": [b]])
        let draft = await restored.editorDraftStore.loadDraft(for: sample.first)
        XCTAssertEqual(draft?.editedText, "# First\nAAA!")
        let stale = await restored.editorDraftStore.loadResult(for: b)
        XCTAssertEqual(stale, .missing)
        let current = await restored.reviewInboxStore?.documentState(for: sample.first)
        let approved = try await restored.revisionReviewStore?.isRevisionApproved(for: XCTUnwrap(current))
        XCTAssertEqual(approved, true)
    }

    func testBlockedMoveProtectsTheReusedSourceAcrossASecondInboxOutage() async throws {
        let sample = try await fixture()
        let source = sample.first
        let moved = DocumentID(libraryID: source.libraryID, relativePath: "Moved.md")
        let folder = sample.library.rootURL
        let sourceURL = folder.appending(path: source.relativePath)
        let other = sample.second
        let otherURL = folder.appending(path: other.relativePath)
        let original = "# Second\nBBB"
        let backup = try await pause(sample, withFeedback: true)
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            await store.ensureMonitoringEventLoopStarted().value
            let anchor = try captureAnchor(in: original, quote: "BBB", surface: .markdownSource, revision: sha256(original))
            _ = try await store.privateNoteStore.createNote(documentID: other, anchor: anchor, body: "Original second")
            try FileManager.default.moveItem(at: sourceURL, to: folder.appending(path: moved.relativePath))
            _ = try await publish(sample, in: store, after: sample.initial)
            store.saveImmediately()
        }
        try resume(sample, backup: backup)
        let threads = SharedCommentStore(stateURL: sample.persistence.fileURL).storageFileURL
        let originalThreads = try Data(contentsOf: threads)
        try Data("Unavailable".utf8).write(to: threads, options: .atomic)
        do {
            let store = await restore(sample)
            defer { store.shutdownMonitoring() }
            let move = await store.reviewInboxStore?.pendingRename(for: source.libraryID)
            XCTAssertEqual(move?.renamedDocuments.first?.to, moved)
            let prior = try await scanSnapshot(for: sample.library)
            try writeUTF8("Replacement", to: source.relativePath, in: folder)
            let reused = try await publish(sample, in: store, after: prior)
            // Deletion and recreation of an unrelated path queue behind the blocked move.
            try FileManager.default.removeItem(at: otherURL)
            let removed = try await publish(sample, in: store, after: reused)
            try writeUTF8("Different second", to: other.relativePath, in: folder)
            _ = try await publish(sample, in: store, after: removed)
            store.saveImmediately()
            let registry = sample.persistence.load()
            let receipt = try XCTUnwrap(registry.workspaceMoves[source.libraryID])
            XCTAssertTrue(receipt.deferred.isEmpty)
            XCTAssertEqual(receipt.pendingReviewPaths, [source.relativePath, moved.relativePath, other.relativePath])
        }
        // Now Shared Comments can be written, but even reading the Inbox fails.
        try originalThreads.write(to: threads, options: .atomic)
        let directory = sample.persistence.reviewStorageDirectoryURL
        try FileManager.default.moveItem(at: directory, to: backup)
        try Data("Unavailable".utf8).write(to: directory)
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            XCTAssertNil(store.reviewInboxStore)
            await store.ensureMonitoringEventLoopStarted().value
            let prior = try await scanSnapshot(for: sample.library)
            try FileManager.default.removeItem(at: sourceURL)
            try FileManager.default.removeItem(at: otherURL)
            _ = try await publish(sample, in: store, after: prior)
            store.saveImmediately()
            let protected = try await store.privateNoteStore.notes(for: other)
            XCTAssertEqual(protected.map(\.body), ["Original second"])
            let waiting = try await store.sharedCommentStore.threads(for: source)
            XCTAssertEqual(waiting.count, 1)
        }
        try resume(sample, backup: backup)
        let store = await restore(sample)
        defer { store.shutdownMonitoring() }
        let carried = try await store.sharedCommentStore.threads(for: moved)
        let old = try await store.sharedCommentStore.threads(for: source)
        XCTAssertEqual(carried.count, 1)
        XCTAssertTrue(old.isEmpty)
        let pending = await store.reviewInboxStore?.pendingRename(for: source.libraryID)
        XCTAssertNil(pending)
        store.saveImmediately()
        let finished = try savedRegistry(sample.persistence)
        XCTAssertEqual(finished.libraries.map(\.id), [source.libraryID])
        XCTAssertNil(finished.workspaceMoves[source.libraryID])
        let prior = try await scanSnapshot(for: sample.library)
        try writeUTF8(original, to: other.relativePath, in: folder)
        _ = try await publish(sample, in: store, after: prior)
        let returned = try await store.privateNoteStore.notes(for: other)
        XCTAssertEqual(returned.map(\.body), ["Original second"])
    }

    func testUnchangedExclusionRoundTripPreservesApprovalAndThreadsWithoutInbox() async throws {
        try await checkExclusionRoundTrip(freshInbox: false)
        try await checkExclusionRoundTrip(freshInbox: true)
    }

    private func checkExclusionRoundTrip(freshInbox: Bool) async throws {
        let sample = try await fixture()
        let id = sample.first
        let backup = try await pause(sample, withFeedback: true)
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            await store.ensureMonitoringEventLoopStarted().value
            var previous = sample.initial
            for exclusions in [[id.relativePath], []] {
                store.libraries[0].exclusions = exclusions
                let snapshot = try await scanSnapshot(for: store.libraries[0])
                let delta = LibraryReconciler.reconcile(previous: previous, current: snapshot)
                if exclusions.isEmpty { XCTAssertEqual(delta.added, [id]) }
                await store.applySuccessfulSnapshot(snapshot, reconciliation: delta, isInitialBaseline: false)
                previous = snapshot
            }
            store.saveImmediately()
        }
        if freshInbox { try FileManager.default.removeItem(at: sample.persistence.reviewStorageDirectoryURL) }
        else { try resume(sample, backup: backup) }
        let store = await restore(sample)
        defer { store.shutdownMonitoring() }
        let state = await store.reviewInboxStore?.documentState(for: id)
        let approved = try await store.revisionReviewStore?.isRevisionApproved(for: XCTUnwrap(state))
        let threads = try await store.sharedCommentStore.threads(for: id)
        XCTAssertEqual(approved, true)
        XCTAssertEqual(threads.count, 1)
    }

    func testEditRevertAndExclusionRepairGenerationBeforeNoteReturns() async throws {
        let sample = try await fixture()
        let id = sample.first
        let backup = try await pause(sample)
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            await store.ensureMonitoringEventLoopStarted().value
            var previous = sample.initial
            for content in ["Edited", "# First\nAAA"] {
                try writeUTF8(content, to: id.relativePath, in: sample.library.rootURL)
                previous = try await publish(sample, in: store, after: previous)
            }
            store.libraries[0].exclusions = [id.relativePath]
            store.saveImmediately()
        }
        try resume(sample, backup: backup)
        let store = await restore(sample)
        defer { store.shutdownMonitoring() }
        let state = await store.reviewInboxStore?.documentState(for: id)
        XCTAssertEqual(state?.presence, .excluded)
        let scoped = try await scanSnapshot(for: store.libraries[0])
        store.libraries[0].exclusions = sample.library.exclusions
        _ = try await publish(sample, in: store, after: scoped)
        let returned = await store.reviewInboxStore?.documentState(for: id)
        XCTAssertEqual(returned?.presence, .present)
        try await assertCanApproveCurrent(id, in: store)
    }

    func testFreshInboxClassifiesMissingAndReturningDeferredNotesOnTheFirstScan() async throws {
        for returnsBeforeLaunch in [false, true] {
            let sample = try await fixture()
            let folder = sample.library.rootURL
            let original = sample.first
            let id = returnsBeforeLaunch ? original : DocumentID(libraryID: original.libraryID, relativePath: "Moved.md")
            let url = folder.appending(path: id.relativePath)
            _ = try await pause(sample, withFeedback: true)
            do {
                let store = sample.open()
                defer { store.shutdownMonitoring() }
                await store.ensureMonitoringEventLoopStarted().value
                if returnsBeforeLaunch { try FileManager.default.removeItem(at: url) }
                else { try FileManager.default.moveItem(at: folder.appending(path: original.relativePath), to: url) }
                _ = try await publish(sample, in: store, after: sample.initial)
                store.saveImmediately()
            }
            try FileManager.default.removeItem(at: sample.persistence.reviewStorageDirectoryURL)
            if returnsBeforeLaunch { try writeUTF8("# First\nAAA", to: id.relativePath, in: folder) }
            else { try FileManager.default.removeItem(at: url) }
            let store = await restore(sample)
            defer { store.shutdownMonitoring() }
            if !returnsBeforeLaunch {
                let missing = await store.reviewInboxStore?.documentState(for: id)
                XCTAssertEqual(missing?.presence, .deleted)
                let prior = try await scanSnapshot(for: sample.library)
                try writeUTF8("# First\nAAA", to: id.relativePath, in: folder)
                _ = try await publish(sample, in: store, after: prior)
            }
            let notes = try await store.privateNoteStore.notes(for: id)
            XCTAssertEqual(notes.map(\.body), ["Original note"])
            let shared = try await store.sharedCommentStore.threads(for: id)
            XCTAssertTrue(shared.isEmpty)
            try await assertCanApproveCurrent(id, in: store)
        }
    }

    func testEditWithUnrelatedAdditionSurvivesRestartDisconnectionAndExclusionChange() async throws {
        let sample = try await fixture()
        let backup = try await pause(sample)
        let library = sample.library
        do {
            let store = sample.open()
            defer { store.shutdownMonitoring() }
            await store.ensureMonitoringEventLoopStarted().value
            try writeUTF8("another", to: "Unrelated.md", in: library.rootURL)
            try writeUTF8("Edited", to: sample.first.relativePath, in: library.rootURL)
            _ = try await publish(sample, in: store, after: sample.initial)
            store.libraries[0].exclusions = ["Unrelated.md"]
            store.saveImmediately()
        }
        try writeUTF8("# First\nAAA", to: sample.first.relativePath, in: library.rootURL)
        try resume(sample, backup: backup)
        let inbox = try ReviewInboxStore(storageDirectoryURL: sample.persistence.reviewStorageDirectoryURL)
        try await inbox.markLibraryDisconnected(libraryID: library.id)
        let restored = await restore(sample)
        defer { restored.shutdownMonitoring() }
        let state = await restored.reviewInboxStore?.documentState(for: sample.first)
        let current = try XCTUnwrap(state)
        XCTAssertGreaterThanOrEqual(current.revisionGeneration, 2)
        let approved = await restored.revisionReviewStore?.isRevisionApproved(for: current)
        XCTAssertEqual(approved, false)
    }

    func testCommittedLiveSwapCannotBeStagedAgainAfterAnUncertainWrite() async throws {
        let sample = try await fixture()
        let operation = UUID()
        let id = sample.library.id
        try sample.swap()
        let swapped = try await scanSnapshot(for: sample.library)
        let delta = LibraryReconciler.reconcile(previous: sample.initial, current: swapped)
        let snapshot = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: swapped, reconciliation: delta)
        let directory = sample.persistence.reviewStorageDirectoryURL
        do {
            let inbox = try ReviewInboxStore(storageDirectoryURL: directory)
            try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: sample.initial))
            try await inbox.reconcile(snapshot, stageRenames: true, initialChanges: delta, previous: sample.initial.baseline, operation: operation)
        }
        // The registry deferred the operation because confirmation never returned.
        var receipt = WorkspaceMoveReceipt(generation: sample.generation, root: sample.library.rootIdentity)
        receipt.deferChanges(delta, in: swapped, operation: operation, at: Date())
        let reopened = try ReviewInboxStore(storageDirectoryURL: directory)
        try await reopened.stageDeferredChanges(receipt.deferred, in: id)
        let first = await reopened.pendingRename(for: id)
        XCTAssertEqual(first?.renameOperationID, operation)
        try await reopened.finishRename(operation, for: id)
        try await reopened.stageDeferredChanges(receipt.deferred, in: id)
        let pending = await reopened.pendingRename(for: id)
        XCTAssertNil(pending)
        let actual = await reopened.documentState(for: sample.second)
        XCTAssertEqual(actual?.currentRevision, sample.initial.documents[sample.first]?.revision)
    }

    func testAcknowledgedDeferredSwapCannotBeReimportedAfterInterruption() async throws {
        let sample = try await fixture()
        let directory = sample.persistence.reviewStorageDirectoryURL
        let id = sample.library.id
        let first = UUID()
        let second = UUID()
        var receipt = WorkspaceMoveReceipt(generation: sample.generation)
        try sample.swap()
        let changed = try await scanSnapshot(for: sample.library)
        receipt.deferChanges(LibraryReconciler.reconcile(previous: sample.initial, current: changed),
                             in: changed, operation: first, at: Date())
        let moved = DocumentID(libraryID: id, relativePath: "Moved.md")
        try FileManager.default.moveItem(at: sample.library.rootURL.appending(path: sample.second.relativePath),
                                         to: sample.library.rootURL.appending(path: moved.relativePath))
        let final = try await scanSnapshot(for: sample.library)
        receipt.deferChanges(LibraryReconciler.reconcile(previous: changed, current: final),
                             in: final, operation: second, at: Date())
        let original = try XCTUnwrap(sample.initial.documents[sample.first]?.revision)
        do {
            let inbox = try ReviewInboxStore(storageDirectoryURL: directory)
            try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: sample.initial))
            _ = try await inbox.markRead(documentID: sample.first, expectedRevision: original, sourceText: "# First\nAAA")
            try await inbox.stageDeferredChanges([receipt.deferred[0]], in: id)
            try await inbox.finishRename(first, for: id)
        }
        // Resume with both observations in the registry, after the first was
        // already acknowledged and removed from the Inbox's queue.
        do {
            let inbox = try ReviewInboxStore(storageDirectoryURL: directory)
            try await inbox.stageDeferredChanges(receipt.deferred, in: id)
            let next = await inbox.pendingRename(for: id)
            XCTAssertEqual(next?.renameOperationID, second)
            try await inbox.finishRename(second, for: id)
        }
        let inbox = try ReviewInboxStore(storageDirectoryURL: directory)
        try await inbox.stageDeferredChanges(receipt.deferred, in: id)
        let pending = await inbox.pendingRename(for: id)
        XCTAssertNil(pending)
        let state = await inbox.documentState(for: moved)
        XCTAssertEqual(state?.currentRevision, original)
        XCTAssertEqual(state?.isCurrentRevisionRead, true)
        let retained = await inbox.retainedLastReadSource(for: moved)
        XCTAssertEqual(retained?.text, "# First\nAAA")
        let obsolete = await inbox.documentState(for: sample.second)
        XCTAssertNil(obsolete)
    }

    func testFreshInboxReplaysMixedMoveWithOlderAuthorityAndDeletion() async throws {
        for interrupted in [false, true] {
            let sample = try await fixture()
            let id = sample.library.id
            let moved = DocumentID(libraryID: id, relativePath: "Moved.md")
            let root = sample.library.rootURL
            let newText = "After moving"
            let original = DocumentRevisionAuthority(revision: try XCTUnwrap(sample.initial.documents[sample.first]?.revision), revisionGeneration: 41)
            do {
                let store = sample.open()
                defer { store.shutdownMonitoring() }
                await store.ensureMonitoringEventLoopStarted().value
                let revisions = try XCTUnwrap(store.revisionReviewStore)
                _ = try await revisions.approveByHuman(documentID: sample.first, expected: original, current: original)
                let anchor = try captureAnchor(in: "# Second\nBBB", quote: "BBB", surface: .markdownSource, revision: sha256("# Second\nBBB"))
                _ = try await store.privateNoteStore.createNote(documentID: sample.second, anchor: anchor, body: "Second")
                try FileManager.default.moveItem(at: root.appending(path: sample.first.relativePath), to: root.appending(path: moved.relativePath))
                try Data(newText.utf8).write(to: root.appending(path: moved.relativePath))
                try FileManager.default.removeItem(at: root.appending(path: sample.second.relativePath))
                let snapshot = try await scanSnapshot(for: sample.library)
                let delta = LibraryReconciler.reconcile(previous: sample.initial, current: snapshot)
                XCTAssertEqual(delta.renamed[sample.first], moved)
                XCTAssertTrue(delta.modified.contains(moved))
                if interrupted {
                    let inbox = try XCTUnwrap(store.reviewInboxStore)
                    let complete = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snapshot, reconciliation: delta)
                    let queued = try await inbox.reconcile(complete, stageRenames: true, initialChanges: delta, previous: sample.initial.baseline)
                    XCTAssertNotNil(queued.renameOperationID)
                    XCTAssertTrue(queued.wasInitialBaseline)
                } else {
                    await store.applySuccessfulSnapshot(snapshot, reconciliation: delta, isInitialBaseline: false)
                    store.saveImmediately()
                }
            }
            let restored = await restore(sample)
            defer { restored.shutdownMonitoring() }
            let old = await restored.revisionReviewStore?.reconciliationMetadata(for: sample.first)
            XCTAssertNil(old)
            let new = await restored.revisionReviewStore?.reconciliationMetadata(for: moved)
            XCTAssertEqual(new?.latestAuthority?.revision, sha256(newText))
            XCTAssertEqual(new?.latestAuthority?.revisionGeneration, 42)
            let protected = await restored.revisionReviewStore?.isRevisionApproved(documentID: moved, current: original)
            XCTAssertEqual(protected, false)
            let notes = try await restored.privateNoteStore.allNotes(in: id)
            XCTAssertTrue(notes.isEmpty)
            let next = await restored.reviewInboxStore?.pendingRename(for: id)
            XCTAssertNil(next)
        }
    }

    func testReconnectDuringCommitRetainsCorrectGenerationForNextSwap() async throws {
        let fixture = try await fixture()
        let store = fixture.open()
        defer { store.shutdownMonitoring() }
        let library = fixture.library
        await store.ensureMonitoringEventLoopStarted().value
        let barrier = ScanBarrier()
        barrier.arm()
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeCommit: { barrier.onBeforeOpenRoot() })
        let finished = XCTestExpectation(description: "Checkpoint writer finished")
        let write = Task {
            defer { finished.fulfill() }
            await store.commitCheckpoint(for: library, previous: nil, replacements: nil) {
                store.library(for: library.id)?.rootPath == library.rootPath ? library : nil
            }
        }
        guard await waitUntil(condition: { barrier.scansSinceArm > 0 }) else {
            write.cancel()
            barrier.releasePausedScan()
            let cleanup = await XCTWaiter.fulfillment(of: [finished], timeout: 5)
            return XCTFail("Checkpoint writer never reached commit (cleanup: \(cleanup))")
        }
        let move = Result {
            defer { barrier.releasePausedScan() }
            let moved = library.rootURL.deletingLastPathComponent().appending(path: "Moved")
            try FileManager.default.moveItem(at: library.rootURL, to: moved)
            store.libraries[0].rootPath = moved.path
        }
        await write.value
        try move.get()
        let current = store.libraries[0]
        let checkpoint = try await store.checkpoints.load(for: current)
        let committed = try XCTUnwrap(checkpoint?.generation)
        XCTAssertNotEqual(committed, fixture.generation)
        XCTAssertEqual(store.checkpointGenerations[library.id], committed)
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        let movedFixture = Fixture(library: current, persistence: fixture.persistence, initial: fixture.initial, first: fixture.first,
                                   second: fixture.second, generation: committed)
        try movedFixture.swap()
        _ = try await publish(movedFixture, in: store, after: fixture.initial)
        store.saveImmediately()
        XCTAssertEqual(fixture.persistence.load().workspaceMoves[library.id]?.generation, committed)
        store.shutdownMonitoring()
        let reopened = movedFixture.open()
        defer { reopened.shutdownMonitoring() }
        reopened.scanLibrary(id: library.id)
        await reopened.lastMonitoringTask?.value
        let settled = await waitUntil { reopened.latestSnapshotsByLibrary[library.id] != nil && !reopened.isPublishingSnapshot(for: library.id) }
        XCTAssertTrue(settled)
        try check(reopened, follows: fixture.second)
    }

    func testWorkspaceWriteFailureCannotAdvanceTheCheckpoint() async throws {
        let fixture = try await fixture()
        let store = fixture.open()
        defer { store.shutdownMonitoring() }
        await store.ensureMonitoringEventLoopStarted().value
        let old = try Data(contentsOf: fixture.persistence.fileURL)
        try FileManager.default.removeItem(at: fixture.persistence.fileURL)
        try FileManager.default.createDirectory(at: fixture.persistence.fileURL, withIntermediateDirectories: false)
        try fixture.swap()
        _ = try await publish(fixture, in: store, after: fixture.initial)
        let saved = try await LibraryCheckpointStore(persistence: fixture.persistence).load(for: fixture.library)
        XCTAssertEqual(saved?.generation, fixture.generation)
        try FileManager.default.removeItem(at: fixture.persistence.fileURL)
        try old.write(to: fixture.persistence.fileURL)
    }

    func testEarlyRefreshAndSaveWaitForTheSameInventory() async throws {
        let fixture = try await fixture()
        let library = fixture.library
        let store = fixture.open()
        defer { store.shutdownMonitoring() }
        try fixture.swap()
        let barrier = ScanBarrier()
        barrier.arm()
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeLoad: { barrier.onBeforeOpenRoot() })
        store.restoreOnLaunch()
        await barrier.waitUntilEntered()
        store.scanLibrary(id: library.id)
        store.reloadAfterHumanSave(fixture.first)
        let active = await store.changeMonitor.isMonitoring(libraryID: library.id)
        barrier.releasePausedScan()
        XCTAssertFalse(active)
        await store.restoreOnLaunchTask?.value
        await store.lastMonitoringTask?.value
        await store.humanSaveRescanTasks[library.id]?.value
        let settled = await waitUntil { store.latestSnapshotsByLibrary[library.id] != nil && !store.isPublishingSnapshot(for: library.id) }
        XCTAssertTrue(settled)
        XCTAssertEqual(barrier.scansSinceArm, 1)
        try check(store, follows: fixture.second)
    }
}
