import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewDeferredChangesTests: XCTestCase {
    private let library = UUID()
    private let start = Date(timeIntervalSinceReferenceDate: 729_000_000.25)

    private func id(_ path: String) -> DocumentID {
        DocumentID(libraryID: library, relativePath: path)
    }

    private func snapshot(_ revisions: [String: String], inode: UInt64? = nil) -> LibrarySnapshot {
        var documents: [DocumentID: DocumentSnapshot] = [:]
        for (path, revision) in revisions {
            let key = id(path)
            let item = DocumentItem(
                id: key, title: (key.fileName as NSString).deletingPathExtension, fileName: key.fileName, relativePath: path,
                directoryPath: "", format: key.format, fileSize: 0, modifiedAt: nil
            )
            documents[key] = DocumentSnapshot(item: item, revision: revision, filesystemIdentity: inode.map { FilesystemIdentity(systemNumber: 1, fileNumber: $0) })
        }
        return LibrarySnapshot(libraryID: library, rootPath: "/Synthetic", capturedAt: start, documents: documents)
    }

    func testDeferredRenameReportsOnlyVerifiedIdentityMatches() async throws {
        for inode: UInt64 in [1, 2] {
            let root = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try ReviewInboxStore(storageDirectoryURL: root)
            let a = id("A.md"), b = id("B.md")
            let initial = snapshot(["A.md": "same"], inode: 1)
            let moved = snapshot(["B.md": "same"], inode: inode)
            try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: initial))
            _ = try await store.applyReviewRequest(documentID: a, expectedRevision: "same", at: start)
            let delta = LibraryReconciler.reconcile(baseline: initial.baseline, current: moved)
            XCTAssertEqual(delta.renamed, [a: b])
            var receipt = WorkspaceMoveReceipt(generation: nil)
            receipt.deferChanges(delta, in: moved, previous: initial.baseline, operation: UUID(), at: start)
            let restored = try JSONDecoder().decode(WorkspaceMoveReceipt.self, from: JSONEncoder().encode(receipt))
            let reopened = try ReviewInboxStore(storageDirectoryURL: root)
            try await reopened.stageDeferredChanges(restored.deferred, in: library)
            let pending = await reopened.pendingRename(for: library)
            XCTAssertEqual(pending?.renamedDocuments.first?.matchedByFilesystemIdentity, inode == 1)
            let history = await reopened.history(documentID: b)
            XCTAssertTrue(history.contains { $0.kind == .documentRenamed(from: a, to: b, matchedByFilesystemIdentity: inode == 1, contentChanged: false) })
        }
    }

    func testDeleteThenRecreateMovedNoteClearsSubmissionReadAndReviewEvenForIdenticalBytes() async throws {
        for replacement in ["original", "replacement"] {
            let root = try makeTempDirectory(prefix: "ReviewRecreate")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try ReviewInboxStore(storageDirectoryURL: root)
            let a = id("A.md"), b = id("B.md")
            let initial = snapshot(["A.md": "original"])
            let moved = snapshot(["B.md": "original"])
            let deleted = snapshot([:])
            let final = snapshot(["B.md": replacement])
            try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: initial))
            _ = try await store.applyReviewRequest(documentID: a, expectedRevision: "original", at: start)
            let read = try await store.markRead(documentID: a, expectedRevision: "original", sourceText: "original", at: start)
            XCTAssertTrue(read.isApplied)
            let submitted = await store.documentState(for: a)
            let review = try await store.markReviewed(documentID: a, expected: XCTUnwrap(submitted?.inboxTarget), at: start)
            XCTAssertTrue(review.isApplied)
            let held = await store.documentState(for: a)
            let heldSource = await store.retainedLastReadSource(for: a)
            XCTAssertEqual(held?.lastReviewRequestedRevision, "original")
            XCTAssertEqual(held?.isCurrentRevisionRead, true)
            XCTAssertEqual(held?.isCurrentRevisionReviewed, true)
            XCTAssertEqual(heldSource?.text, "original")

            let operations = [UUID(), UUID(), UUID()]
            let snapshots = [initial, moved, deleted, final]
            var receipt = WorkspaceMoveReceipt(generation: UUID())
            for index in operations.indices {
                let before = snapshots[index], after = snapshots[index + 1]
                receipt.deferChanges(LibraryReconciler.reconcile(previous: before, current: after), in: after, previous: before.baseline,
                                     operation: operations[index], at: start.addingTimeInterval(Double(index + 1)))
            }
            XCTAssertEqual(receipt.deferred.compactMap(\.renameOperationID), operations)
            let saved = try JSONDecoder().decode(WorkspaceMoveReceipt.self, from: JSONEncoder().encode(receipt))
            try await store.stageDeferredChanges(saved.deferred, in: library)
            let resumed = try ReviewInboxStore(storageDirectoryURL: root)
            let current = await resumed.documentState(for: b)
            XCTAssertEqual(current?.currentRevision, replacement)
            XCTAssertEqual(current?.revisionGeneration, 1)
            XCTAssertEqual(current?.status, .baseline)
            XCTAssertNil(current?.previousRevision)
            XCTAssertNil(current?.renamedFrom)
            XCTAssertNil(current?.lastReviewRequestedRevision)
            XCTAssertNil(current?.lastReadRevision)
            XCTAssertNil(current?.lastReviewedRevision)
            XCTAssertNil(current?.retainedReadSource)
            let history = await resumed.history(documentID: b)
            XCTAssertEqual(history.first?.kind, .documentDeleted(lastRevision: "original"))
            XCTAssertEqual(history.first?.timestamp, start.addingTimeInterval(2))
            let counts = await resumed.counts(in: library)
            XCTAssertEqual(counts.totalPresent, 1)
            XCTAssertEqual(counts.reviewed, 0)
            for index in operations.indices {
                let next = await resumed.pendingRename(for: library)
                XCTAssertEqual(next?.renameOperationID, operations[index])
                XCTAssertEqual(next?.renameStagedAt, start.addingTimeInterval(Double(index + 1)))
                XCTAssertEqual(next?.stagedAuthorities?["B.md"]?.revision, index == 2 ? replacement : "original")
                XCTAssertEqual(next?.stagedAuthorities?["B.md"]?.revisionGeneration, index == 2 ? 1 : 0)
                try await resumed.finishRename(operations[index], for: library)
            }
            let recreated = try await resumed.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: final))
            XCTAssertEqual(recreated.unchangedCount, 1)
        }
    }

    func testInterruptedDeleteKeepsCommittedMoveAndLaterReuseInOrder() async throws {
        let root = try makeTempDirectory(prefix: "ReviewDeferredRetry")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let a = id("A.md"), b = id("B.md"), c = id("C.md")
        let initial = snapshot(["A.md": "old", "C.md": "other"])
        let moved = snapshot(["B.md": "old", "C.md": "other"])
        let deleted = snapshot(["C.md": "other"])
        let final = snapshot(["B.md": "other", "C.md": "new"])
        try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: initial))
        _ = try await store.applyReviewRequest(documentID: a, expectedRevision: "old", at: start)
        _ = try await store.markRead(documentID: a, expectedRevision: "old", sourceText: "old", at: start)
        _ = try await store.markRead(documentID: c, expectedRevision: "other", sourceText: "other", at: start)
        let first = UUID(), second = UUID(), third = UUID()
        var receipt = WorkspaceMoveReceipt(generation: nil)
        receipt.deferChanges(.init(libraryID: library, renamed: [a: b]), in: moved, previous: initial.baseline, operation: first, at: start)
        receipt.deferChanges(.init(libraryID: library, removed: [b]), in: deleted, previous: moved.baseline,
                             operation: second, at: start.addingTimeInterval(1))
        receipt.deferChanges(.init(libraryID: library, added: [c], renamed: [c: b]), in: final, previous: deleted.baseline,
                             operation: third, at: start.addingTimeInterval(2))
        let db = try XCTUnwrap(ReviewDatabase.open(at: store.stateFileURL, create: false))
        try db.run("""
        CREATE TRIGGER fail_delete AFTER INSERT ON pending_renames WHEN NEW.operation = '\(second.uuidString)'
        BEGIN SELECT RAISE(ABORT, 'interrupt deletion'); END
        """)
        do {
            try await store.stageDeferredChanges(receipt.deferred, in: library)
            XCTFail("A deletion must commit with its handoff.")
        } catch ReviewStoreError.storageIOFailure {}
        try db.run("DROP TRIGGER fail_delete")
        let retry = try ReviewInboxStore(storageDirectoryURL: root)
        let beforeRetry = await retry.documentState(for: b)
        XCTAssertEqual(beforeRetry?.presence, .present)
        XCTAssertEqual(beforeRetry?.lastReviewRequestedRevision, "old")
        XCTAssertTrue(beforeRetry?.hasRetainedReadSource == true)
        try await retry.finishRename(first, for: library)

        try await retry.stageDeferredChanges(Array(receipt.deferred.prefix(2)), in: library)
        let tombstone = await retry.documentState(for: b)
        XCTAssertEqual(tombstone?.presence, .deleted)
        XCTAssertEqual(tombstone?.deletedAt, start.addingTimeInterval(1))
        XCTAssertNil(tombstone?.lastReviewRequestedRevision)
        XCTAssertNil(tombstone?.retainedReadSource)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        try await reopened.stageDeferredChanges(receipt.deferred, in: library)
        try await reopened.finishRename(third, for: library)
        let deletion = await reopened.pendingRename(for: library)
        XCTAssertEqual(deletion?.renameOperationID, second)
        XCTAssertEqual(deletion?.deletedDocuments, [b])
        XCTAssertEqual(deletion?.stagedAuthorities?["B.md"]?.revision, "old")
        try await reopened.finishRename(second, for: library)
        let next = await reopened.pendingRename(for: library)
        XCTAssertEqual(next?.renameOperationID, third)
        XCTAssertEqual(next?.addedDocuments, [c])
        XCTAssertEqual(next?.renamedDocuments.map(\.to), [b])
        XCTAssertEqual(next?.stagedAuthorities?["B.md"]?.revision, "other")
        XCTAssertEqual(next?.stagedAuthorities?["C.md"]?.revision, "new")
        try await reopened.finishRename(third, for: library)

        let verified = try ReviewInboxStore(storageDirectoryURL: root)
        try await verified.stageDeferredChanges(receipt.deferred, in: library)
        let work = await verified.persistenceWork
        XCTAssertEqual(work.commits, 0)
        let pending = await verified.pendingRename(for: library)
        XCTAssertNil(pending)
        let history = await verified.history(documentID: b)
        XCTAssertEqual(history.map(\.kind), [
            .documentDeleted(lastRevision: "old"),
            .documentRenamed(from: a, to: b, matchedByFilesystemIdentity: false, contentChanged: false)
        ])
        let bRecord = await verified.documentState(for: b)
        let cRecord = await verified.documentState(for: c)
        let retained = await verified.retainedLastReadSource(for: b)
        XCTAssertEqual(bRecord?.currentRevision, "other")
        XCTAssertNil(bRecord?.lastReviewRequestedRevision)
        XCTAssertEqual(retained?.text, "other")
        XCTAssertEqual(cRecord?.currentRevision, "new")
        XCTAssertNil(cRecord?.lastReadRevision)
        XCTAssertEqual(try db.totals().count, 1)
    }

    func testFreshInboxUsesPriorCloudRevisionsAndFiltersOutExcludedOrUnverifiedAbsences() async throws {
        let root = try makeTempDirectory(prefix: "ReviewDeferredCloud")
        defer { try? FileManager.default.removeItem(at: root) }
        let removed = id("Removed.md"), unknown = id("Unknown.md"), edited = id("Edited.md"), new = id("New.md")
        let old = id("Old.md"), moved = id("Moved.md"), local = id("Local.md"), renamed = id("Renamed.md")
        var previous = snapshot(["Local.md": "before", "Private/Old.md": "secret", "Ignore.me.md": "private"])
        previous.pendingPaths["Removed.md"] = .init(lastRevision: "prior")
        previous.pendingPaths["Unknown.md"] = .init()
        previous.pendingPaths["Old.md"] = .init(lastRevision: "pending")
        previous.pendingPaths["Edited.md"] = .init(lastRevision: "offline")
        var current = snapshot(["New.md": "new", "Edited.md": "now", "Renamed.md": "after", "Ignored.md": "ignored", "Private/New.md": "secret"])
        current.pendingPaths["Moved.md"] = .init()
        current.pendingPaths["Still.md"] = .init()
        current.unlistedFolders = ["Unlisted"]
        let delta = LibraryReconciliation(
            libraryID: library, added: [new, renamed, id("Private/New.md")], modified: [edited, renamed],
            removed: [removed, unknown, local, id("Ignore.me.md"), id("Still.md"), id("Unlisted/File.md"), id("Private/Old.md")],
            renamed: [local: renamed, old: moved, id("Private/Old.md"): id("Ignored.md")]
        )
        var receipt = WorkspaceMoveReceipt(generation: nil)
        receipt.deferChanges(delta, in: current, previous: previous.baseline, activeExclusions: ["Private", "*.me.md"], operation: nil, at: start)
        let held = try XCTUnwrap(receipt.deferred.first)
        XCTAssertEqual(held.addedDocuments, [new])
        XCTAssertEqual(held.renamedDocuments.map(\.to), [moved, renamed])
        XCTAssertEqual(held.changedDocuments, [edited, renamed])
        XCTAssertEqual(held.deletedDocuments, [removed, unknown])
        XCTAssertEqual(held.stagedPreviousRevisions, ["Edited.md": "offline", "Renamed.md": "before"])
        XCTAssertEqual(held.stagedAuthorities, [
            "New.md": .init(revision: "new", revisionGeneration: 0),
            "Edited.md": .init(revision: "now", revisionGeneration: 1),
            "Moved.md": .init(revision: "pending", revisionGeneration: 0),
            "Removed.md": .init(revision: "prior", revisionGeneration: 0),
            "Renamed.md": .init(revision: "after", revisionGeneration: 1)
        ])
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        let recovered = try ReviewInboxStore(storageDirectoryURL: root)
        let summary = await recovered.pendingRename(for: library)
        XCTAssertEqual(summary, held)
        let state = await recovered.libraryState(for: library)
        XCTAssertEqual(state?.isBaselined, false)
        XCTAssertEqual(state?.pendingInboxCount, 0)
        let tombstone = await recovered.documentState(for: removed)
        let noEvidence = await recovered.documentState(for: unknown)
        let history = await recovered.history()
        XCTAssertEqual(tombstone?.presence, .deleted)
        XCTAssertEqual(tombstone?.currentRevision, "prior")
        XCTAssertNil(noEvidence)
        XCTAssertTrue(history.isEmpty)
    }

    func testFirstTwoDistinctEditsSurviveInterleavedAutosavesAndRestartBeforeRevert() async throws {
        let root = try makeTempDirectory(prefix: "ReviewDeferredEdits")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let a = id("A.md"), b = id("B.md")
        let original = snapshot(["A.md": "R1", "B.md": "S1"])
        try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: original))
        let read = try await store.markRead(documentID: a, expectedRevision: "R1", sourceText: "R1", at: start)
        XCTAssertTrue(read.isApplied)
        for current in [store, try ReviewInboxStore(storageDirectoryURL: root)] {
            let saved = await current.documentState(for: a)
            XCTAssertEqual(saved?.lastReadRevision, "R1")
            XCTAssertEqual(saved?.isCurrentRevisionRead, true)
        }
        var receipt = WorkspaceMoveReceipt(generation: nil)
        // The registry can start one revision behind the Inbox. An observation of
        // R1 alone cannot show that an already-read R1 changed and reverted.
        for (index, number) in [1, 1, 2, 1].enumerated() {
            for (key, revision) in [(a, "R\(number)"), (b, "S\(number)")] {
                receipt.deferChanges(.init(libraryID: library, modified: [key]), in: snapshot([key.relativePath: revision]),
                                     operation: nil, at: start.addingTimeInterval(Double(index)))
            }
            receipt = try JSONDecoder().decode(WorkspaceMoveReceipt.self, from: JSONEncoder().encode(receipt))
        }
        let first = receipt.deferred
        XCTAssertEqual(first.map(\.changedDocuments), [[a], [b], [a], [b]])
        XCTAssertEqual(first.compactMap { $0.stagedAuthorities?["A.md"]?.revision }, ["R1", "R2"])
        XCTAssertEqual(first.compactMap { $0.stagedAuthorities?["B.md"]?.revision }, ["S1", "S2"])
        for index in 0..<500 {
            let key = index.isMultiple(of: 2) ? a : b
            receipt.deferChanges(.init(libraryID: library, modified: [key]), in: snapshot([key.relativePath: "auto-\(index)"]),
                                 operation: nil, at: start.addingTimeInterval(Double(index + 4)))
        }
        XCTAssertEqual(receipt.deferred, first)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        for operation in first.compactMap(\.renameOperationID) { try await store.finishRename(operation, for: library) }
        _ = try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: original))
        let current = await store.documentState(for: a)
        let other = await store.documentState(for: b)
        XCTAssertEqual(current?.revisionGeneration, 2)
        XCTAssertEqual(current?.previousRevision, "R2")
        XCTAssertEqual(current?.isCurrentRevisionRead, false)
        XCTAssertEqual(other?.revisionGeneration, 2)
        XCTAssertEqual(other?.previousRevision, "S2")

        receipt.deferChanges(.init(libraryID: library, removed: [b]), in: snapshot(["A.md": "R1"]),
                             previous: original.baseline, operation: nil, at: start.addingTimeInterval(505))
        receipt.deferChanges(.init(libraryID: library, modified: [a]), in: snapshot(["A.md": "R2"]),
                             operation: nil, at: start.addingTimeInterval(506))
        XCTAssertEqual(receipt.deferred.suffix(2).map(\.changedDocuments), [[], [a]])
        receipt.didStageDeferredMoves()
        receipt.deferChanges(.init(libraryID: library, modified: [a]), in: snapshot(["A.md": "R2"]), operation: nil, at: start)
        XCTAssertEqual(receipt.deferred.count, 1)
    }

    func testSwapAndUnknownSourcesCannotKeepTheOverwrittenDestinationsReceipts() async throws {
        let root = try makeTempDirectory(prefix: "ReviewDeferredSwap")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let a = id("A.md"), b = id("B.md"), c = id("C.md"), d = id("D.md")
        let excluded = id("Excluded.md"), untracked = id("Unknown.md")
        let initial = snapshot(["A.md": "A", "B.md": "B", "C.md": "C", "D.md": "D", "Excluded.md": "private"])
        try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: initial))
        for (key, doc) in initial.documents {
            let request = try await store.applyReviewRequest(documentID: key, expectedRevision: doc.revision, at: start)
            guard case .requested = request else { return XCTFail("Expected a new request, got \(request)") }
            let read = try await store.markRead(documentID: key, expectedRevision: doc.revision, sourceText: doc.revision, at: start)
            XCTAssertTrue(read.isApplied)
        }
        let before = snapshot(["A.md": "A", "B.md": "B", "C.md": "C", "D.md": "D"])
        try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: before, activeExclusions: ["Excluded.md"]))
        try await store.markLibraryDisconnected(libraryID: library)
        let displaced = await store.documentState(for: c)
        let displacedSource = await store.retainedLastReadSource(for: c)
        XCTAssertEqual(displaced?.presence, .disconnected)
        XCTAssertEqual(displaced?.lastReviewRequestedRevision, "C")
        XCTAssertEqual(displaced?.lastReadRevision, "C")
        XCTAssertEqual(displacedSource?.text, "C")
        var final = snapshot(["A.md": "B", "B.md": "A edited", "C.md": "incoming"])
        final.pendingPaths["D.md"] = .init()
        let delta = LibraryReconciliation(libraryID: library, modified: [b], renamed: [a: b, b: a, excluded: c, untracked: d])
        var receipt = WorkspaceMoveReceipt(generation: nil)
        receipt.deferChanges(delta, in: final, previous: before.baseline, operation: nil, at: start)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let queued = await reopened.pendingRename(for: library)
        XCTAssertEqual(queued?.renamedDocuments.count, 4)
        XCTAssertEqual(queued?.stagedPreviousRevisions, ["B.md": "A"])
        XCTAssertEqual(queued?.stagedAuthorities?["B.md"], .init(revision: "A edited", revisionGeneration: 1))
        XCTAssertNil(queued?.stagedAuthorities?["D.md"])
        let retainedA = await reopened.retainedLastReadSource(for: a)
        let retainedB = await reopened.retainedLastReadSource(for: b)
        XCTAssertEqual(retainedA?.text, "B")
        XCTAssertEqual(retainedB?.text, "A")
        XCTAssertEqual(retainedB?.matchesCurrentRevision, false)
        let incoming = await reopened.documentState(for: c)
        let absent = await reopened.documentState(for: d)
        let original = await reopened.documentState(for: excluded)
        XCTAssertEqual(incoming?.presence, .disconnected)
        XCTAssertEqual(incoming?.currentRevision, "incoming")
        XCTAssertNil(incoming?.lastReadRevision)
        XCTAssertNil(incoming?.submittedGeneration)
        XCTAssertNil(incoming?.retainedReadSource)
        XCTAssertNil(absent)
        XCTAssertEqual(original?.presence, .excluded)
        XCTAssertEqual(original?.lastReadRevision, "private")
    }

    func testExclusionAndReturnPreserveReviewWithoutADeletionOrRecreation() async throws {
        let root = try makeTempDirectory(prefix: "ReviewDeferredExclusion")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let key = id("A.md")
        let current = snapshot(["A.md": "keep"])
        try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: current))
        _ = try await store.applyReviewRequest(documentID: key, expectedRevision: "keep", at: start)
        _ = try await store.markRead(documentID: key, expectedRevision: "keep", sourceText: "keep", at: start)
        var receipt = WorkspaceMoveReceipt(generation: nil)
        receipt.deferChanges(.init(libraryID: library, removed: [key]), in: snapshot([:]), previous: current.baseline,
                             activeExclusions: ["A.md"], operation: nil, at: start)
        XCTAssertTrue(receipt.deferred.isEmpty)
        receipt.deferChanges(.init(libraryID: library, added: [key]), in: current, operation: nil, at: start)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        let queued = await store.pendingRename(for: library)
        XCTAssertEqual(queued?.addedDocuments, [])
        XCTAssertEqual(queued?.deletedDocuments, [])
        let state = await store.documentState(for: key)
        XCTAssertEqual(state?.status, .readPendingReview)
        XCTAssertEqual(state?.revisionGeneration, 0)
        XCTAssertEqual(state?.lastReadRevision, "keep")

        try await store.finishRename(XCTUnwrap(queued?.renameOperationID), for: library)
        try await store.reconcile(.init(libraryID: library, documents: [], activeExclusions: ["A.md"], capturedAt: start))
        receipt.didStageDeferredMoves()
        receipt.deferChanges(.init(libraryID: library, added: [key]), in: snapshot(["A.md": "changed"]), operation: nil, at: start)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        let restored = await store.pendingRename(for: library)
        XCTAssertEqual(restored?.restoredDocuments, [key])
        XCTAssertEqual(restored?.changedDocuments, [key])
        XCTAssertEqual(restored?.addedDocuments, [])
        let history = await store.history(documentID: key)
        XCTAssertEqual(history.first?.kind, .documentRestoredFromExcluded(revision: "changed", contentChanged: true))
    }

    func testMoveAndDeletionCarryTheLatestRevisionAfterCoalescedSaves() async throws {
        let root = try makeTempDirectory(prefix: "ReviewDeferredBoundary")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let a = id("A.md"), b = id("B.md"), c = id("C.md")
        var prior = snapshot(["A.md": "A0", "B.md": "B0"])
        try await store.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: prior))
        var receipt = WorkspaceMoveReceipt(generation: nil)
        for index in 1...3 {
            let next = snapshot(["A.md": "A\(index)", "B.md": "B\(index)"])
            receipt.deferChanges(.init(libraryID: library, modified: [a, b]), in: next, previous: prior.baseline,
                                 operation: nil, at: start.addingTimeInterval(Double(index)))
            prior = next
        }
        let operation = UUID()
        let boundary = LibraryReconciliation(libraryID: library, removed: [b], renamed: [a: c])
        for _ in 0..<2 {
            receipt.deferChanges(boundary, in: snapshot(["C.md": "A3"]), previous: prior.baseline,
                                 operation: operation, at: start.addingTimeInterval(4))
        }
        XCTAssertEqual(receipt.deferred.count, 3)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        for entry in receipt.deferred.prefix(2) {
            try await store.finishRename(XCTUnwrap(entry.renameOperationID), for: library)
        }
        let last = await store.pendingRename(for: library)
        XCTAssertEqual(last?.renameOperationID, operation)
        XCTAssertEqual(last?.changedDocuments, [c])
        XCTAssertEqual(last?.renamedDocuments.first?.contentChanged, true)
        XCTAssertEqual(last?.stagedAuthorities, [
            "B.md": .init(revision: "B3", revisionGeneration: 3),
            "C.md": .init(revision: "A3", revisionGeneration: 3)
        ])
        let deleted = await store.documentState(for: b)
        XCTAssertEqual(deleted?.presence, .deleted)
        XCTAssertEqual(deleted?.currentRevision, "B3")
    }
}

extension ReviewDeferredChangesTests {
    func testFirstBaselineDeletesOnlyVerifiedMissingImportsAndRecreatesIdenticalBytes() async throws {
        for disconnected in [false, true] {
            let root = try makeTempDirectory(prefix: "ReviewMissingImports")
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try ReviewInboxStore(storageDirectoryURL: root)
            let old = id("Old.md"), moved = id("Moved.md"), edited = id("Edited.md")
            let pending = id("Pending.md"), unlisted = id("Cloud/Hidden.md"), excluded = id("Private/Plan.md")
            let before = snapshot(["Old.md": "old", "Edited.md": "old"])
            let imported = snapshot([
                "Moved.md": "moved", "Edited.md": "edited", "Pending.md": "pending",
                "Cloud/Hidden.md": "hidden", "Private/Plan.md": "private"
            ])
            let changes = LibraryReconciliation(libraryID: library, added: [pending, unlisted, excluded],
                                                modified: [edited, moved], renamed: [old: moved])
            var receipt = WorkspaceMoveReceipt(generation: nil)
            let operation = UUID()
            receipt.deferChanges(changes, in: imported, previous: before.baseline, operation: operation, at: start)
            try await store.stageDeferredChanges(receipt.deferred, in: library)
            try await store.finishRename(operation, for: library)
            if disconnected { try await store.markLibraryDisconnected(libraryID: library, at: start) }

            var scan = snapshot([:])
            scan.pendingPaths["Pending.md"] = .init()
            scan.unlistedFolders = ["Cloud", "Private"]
            let recovery = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: scan, activeExclusions: ["Private"])
            let resumed = try ReviewInboxStore(storageDirectoryURL: root)
            let summary = try await resumed.reconcile(recovery, stageRenames: true, initialChanges: .empty(libraryID: library),
                                                      previous: nil, surviving: [:])
            XCTAssertTrue(summary.wasInitialBaseline)
            XCTAssertEqual(summary.reconnectedFromDisconnected, disconnected)
            XCTAssertEqual(summary.deletedDocuments, [edited, moved])
            XCTAssertEqual(summary.excludedDocuments, [excluded])
            XCTAssertEqual(summary.stagedAuthorities, [
                "Edited.md": .init(revision: "edited", revisionGeneration: 1),
                "Moved.md": .init(revision: "moved", revisionGeneration: 1)
            ])
            let deletion = try XCTUnwrap(summary.renameOperationID)
            let reopened = try ReviewInboxStore(storageDirectoryURL: root)
            let queued = await reopened.pendingRename(for: library)
            XCTAssertEqual(queued, summary)
            try await reopened.finishRename(deletion, for: library)
            let again = try await reopened.reconcile(recovery, stageRenames: true)
            XCTAssertTrue(again.deletedDocuments.isEmpty)
            XCTAssertNil(again.renameOperationID)
            let expected: [DocumentID: ReviewDocumentPresence] = [
                edited: .deleted, moved: .deleted, pending: .present, unlisted: .present, excluded: .excluded
            ]
            for (id, presence) in expected {
                let state = await reopened.documentState(for: id)
                XCTAssertEqual(state?.presence, presence, id.relativePath)
            }

            let restored = try await reopened.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: imported))
            XCTAssertEqual(restored.addedDocuments, [edited, moved])
            XCTAssertEqual(restored.restoredDocuments, [excluded])
            for id in [edited, moved] {
                let current = await reopened.documentState(for: id)
                XCTAssertEqual(current?.revisionGeneration, 2)
                XCTAssertNil(current?.renamedFrom)
                XCTAssertNil(current?.previousRevision)
            }
        }
    }

    func testFirstBaselineRecreatesImportedDeletionEvenWhenCheckpointMatches() async throws {
        let root = try makeTempDirectory(prefix: "ReviewRestoredImport")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let note = id("Plan.md")
        let original = snapshot(["Plan.md": "same"])
        let operation = UUID()
        var receipt = WorkspaceMoveReceipt(generation: nil)
        receipt.deferChanges(.init(libraryID: library, removed: [note]), in: snapshot([:]), previous: original.baseline, operation: operation, at: start)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        try await store.finishRename(operation, for: library)
        let tombstone = await store.documentState(for: note)
        XCTAssertEqual(tombstone?.presence, .deleted)

        let recovery = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: original)
        let summary = try await store.reconcile(recovery, stageRenames: true, initialChanges: .empty(libraryID: library),
                                                previous: original.baseline, surviving: [
                                                    note: .init(isDeleted: true, latestAuthority: .init(revision: "same", revisionGeneration: 41))
                                                ])
        XCTAssertTrue(summary.wasInitialBaseline)
        XCTAssertEqual(summary.addedDocuments, [note])
        XCTAssertTrue(summary.changedDocuments.isEmpty)
        XCTAssertEqual(summary.stagedAuthorities?["Plan.md"], .init(revision: "same", revisionGeneration: 42))
        let recreation = try XCTUnwrap(summary.renameOperationID)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let queued = await reopened.pendingRename(for: library)
        XCTAssertEqual(queued?.renameOperationID, recreation)
        XCTAssertEqual(queued?.addedDocuments, [note])
        XCTAssertEqual(queued?.stagedAuthorities, summary.stagedAuthorities)
        try await reopened.finishRename(recreation, for: library)
        let again = try await reopened.reconcile(recovery, stageRenames: true)
        XCTAssertNil(again.renameOperationID)
        XCTAssertEqual(again.unchangedCount, 1)
        let current = await reopened.documentState(for: note)
        XCTAssertEqual(current?.presence, .present)
        XCTAssertEqual(current?.revisionGeneration, 42)
        XCTAssertEqual(current?.status, .baseline)
        XCTAssertNil(current?.deletedAt)
    }

    func testFirstBaselineStagesImportedRevertWithTheRestOfTheMonitorChanges() async throws {
        let root = try makeTempDirectory(prefix: "ReviewImportedRevert")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let edited = id("Edited.md"), other = id("Other.md"), added = id("New.md"), removed = id("Removed.md")
        let before = snapshot(["Edited.md": "original", "Other.md": "before", "Removed.md": "removed", "Unchanged.md": "stable"])
        let imported = snapshot(["Edited.md": "intermediate"])
        let final = snapshot(["Edited.md": "original", "Other.md": "after", "New.md": "added", "Unchanged.md": "stable"])
        var receipt = WorkspaceMoveReceipt(generation: nil)
        let operation = UUID()
        receipt.deferChanges(.init(libraryID: library, modified: [edited]), in: imported, previous: before.baseline, operation: operation, at: start)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        let monitor = LibraryReconciler.reconcile(previous: before, current: final)
        XCTAssertEqual(monitor.modified, [other])
        let recovered = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: final, reconciliation: monitor)
        let summary = try await store.reconcile(recovered, stageRenames: true, initialChanges: monitor, previous: before.baseline)
        XCTAssertTrue(summary.wasInitialBaseline)
        XCTAssertEqual(summary.changedDocuments, [edited, other])
        XCTAssertEqual(summary.addedDocuments, [added])
        XCTAssertEqual(summary.deletedDocuments, [removed])
        XCTAssertEqual(summary.stagedPreviousRevisions, ["Edited.md": "intermediate", "Other.md": "before"])
        XCTAssertEqual(summary.stagedAuthorities, [
            "Edited.md": .init(revision: "original", revisionGeneration: 2),
            "Other.md": .init(revision: "after", revisionGeneration: 1),
            "New.md": .init(revision: "added", revisionGeneration: 0),
            "Removed.md": .init(revision: "removed", revisionGeneration: 0)
        ])
        let replay = try XCTUnwrap(summary.renameOperationID)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let queued = await reopened.pendingRenames(for: library)
        XCTAssertEqual(queued.compactMap(\.renameOperationID), [operation, replay])
        XCTAssertEqual(queued.last?.stagedAuthorities, summary.stagedAuthorities)
        XCTAssertEqual(queued.last?.baselinedDocuments, [])
        let history = await reopened.history()
        XCTAssertEqual(history.map(\.kind), [.libraryBaselined(documentCount: 4)])
    }

    func testFirstBaselineCarriesImportsThroughMovesWithoutLeakingToReusedSources() async throws {
        let root = try makeTempDirectory(prefix: "ReviewMovedImports")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let a = id("A.md"), b = id("B.md"), c = id("C.md"), d = id("D.md")
        let checkpoint = snapshot(["A.md": "first", "C.md": "other"])
        let imported = snapshot(["A.md": "edited", "C.md": "offline"])
        let operation = UUID()
        var receipt = WorkspaceMoveReceipt(generation: nil)
        receipt.deferChanges(.init(libraryID: library, modified: [a, c]), in: imported, previous: checkpoint.baseline, operation: operation, at: start)
        try await store.stageDeferredChanges(receipt.deferred, in: library)
        try await store.finishRename(operation, for: library)

        var final = snapshot(["A.md": "replacement", "B.md": "edited again"])
        final.pendingPaths["D.md"] = .init()
        let changes = LibraryReconciliation(libraryID: library, added: [a], modified: [b], renamed: [a: b, c: d])
        let scan = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: final, reconciliation: changes)
        let move = UUID()
        let summary = try await store.reconcile(scan, stageRenames: true, initialChanges: changes, previous: checkpoint.baseline, operation: move)
        XCTAssertEqual(summary.renameOperationID, move)
        XCTAssertEqual(summary.renamedDocuments.map(\.to), [b, d])
        XCTAssertEqual(summary.renamedDocuments.map(\.contentChanged), [true, false])
        XCTAssertEqual(summary.addedDocuments, [a])
        XCTAssertEqual(summary.changedDocuments, [b])
        XCTAssertTrue(summary.deletedDocuments.isEmpty)
        XCTAssertEqual(summary.stagedAuthorities, [
            "A.md": .init(revision: "replacement", revisionGeneration: 0),
            "B.md": .init(revision: "edited again", revisionGeneration: 2),
            "D.md": .init(revision: "offline", revisionGeneration: 1)
        ])
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let oldSource = await reopened.documentState(for: c)
        let pending = await reopened.documentState(for: d)
        let savedReplacement = await reopened.documentState(for: a)
        let fresh = try XCTUnwrap(savedReplacement)
        XCTAssertNil(oldSource)
        XCTAssertEqual(pending?.renamedFrom, c)
        XCTAssertEqual(fresh.presence, .present)
        XCTAssertEqual(fresh.currentRevision, "replacement")
        XCTAssertEqual(fresh.revisionGeneration, 0)
        XCTAssertNil(fresh.previousRevision)
        XCTAssertNil(fresh.renamedFrom)
    }
}
