import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewInboxDatabaseTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 729_000_000.25)

    private func document(_ library: UUID, _ path: String, _ revision: String = "one") -> ReviewSnapshotDocument {
        ReviewSnapshotDocument(id: DocumentID(libraryID: library, relativePath: path), title: path, contentRevision: revision)
    }

    private func files(_ store: ReviewInboxStore) throws -> Set<String> {
        try Set(FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path))
    }

    private func database(_ store: ReviewInboxStore) throws -> ReviewDatabase {
        try XCTUnwrap(ReviewDatabase.open(at: store.stateFileURL, create: false))
    }

    func testEmptyWorkspaceStaysEmptyAndReplacedDatabaseCannotAcceptAReceipt() async throws {
        let root = try makeTempDirectory(prefix: "ReviewEmpty")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Review")
        let store = try ReviewInboxStore(storageDirectoryURL: folder)
        let library = UUID()
        let plan = document(library, "Plan.md")
        let snapshot = ReviewLibrarySnapshot(libraryID: library, documents: [plan])
        try await store.removeLibrary(library)
        try await store.pruneLibraries(keeping: [])
        let rejected = try await store.markRead(documentID: plan.id, expectedRevision: "one")
        XCTAssertEqual(rejected.rejection, .unknownDocument(plan.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        try await store.reconcile(snapshot)
        let databaseURL = store.stateFileURL
        let mode = try FileManager.default.attributesOfItem(atPath: databaseURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let backup = root.appendingPathComponent("untouched.sqlite")
        try FileManager.default.moveItem(at: databaseURL, to: backup)
        do {
            try await store.reconcile(snapshot)
            XCTFail("A missing database requires recovery, even on an unchanged scan.")
        } catch ReviewStoreError.storageIOFailure {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: databaseURL.path))
        let damaged = Data("unknown state".utf8)
        try damaged.write(to: databaseURL)
        do {
            _ = try await store.markRead(documentID: plan.id, expectedRevision: "one", sourceText: "text")
            XCTFail("A moved database must not accept a write on its previous handle.")
        } catch ReviewStoreError.storageIOFailure {}
        let committed = await store.documentState(for: plan.id)
        let record = try XCTUnwrap(committed)
        XCTAssertEqual(record.presence, .present)
        XCTAssertEqual(record.currentRevision, "one")
        XCTAssertNil(record.lastReadRevision)
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: folder))
        XCTAssertEqual(try Data(contentsOf: databaseURL), damaged)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.snapshotsDirectoryURL.path))
    }

    func testMissingDatabaseWithRetainedFolderOrSidecarCannotStartAnEmptyInbox() async throws {
        let root = try makeTempDirectory(prefix: "ReviewMissing")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let library = UUID()
        let snapshot = ReviewLibrarySnapshot(libraryID: library, documents: [document(library, "Plan.md")])
        for name in ["retained", "review.sqlite-journal", "review.sqlite-shm", "review.sqlite-wal"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let writer = try ReviewInboxStore(storageDirectoryURL: folder)
            let leftover = folder.appendingPathComponent(name)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let contents = Data("keep this evidence".utf8)
            if name == "retained" {
                try fm.createDirectory(at: leftover, withIntermediateDirectories: false)
            } else {
                try contents.write(to: leftover)
            }
            func checkCorruption(_ error: Error) {
                guard case ReviewStoreError.corruptedStateFile(let path, _) = error else {
                    return XCTFail("Expected corruption for \(name), got \(error)")
                }
                XCTAssertEqual(path, writer.stateFileURL.path)
            }
            XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: folder), "Restart with \(name)", checkCorruption)
            do {
                try await writer.reconcile(snapshot)
                XCTFail("An existing writer must recheck \(name) before its first write.")
            } catch { checkCorruption(error) }
            XCTAssertThrowsError(try ReviewDatabase.open(at: writer.stateFileURL, create: true), "Create with \(name)", checkCorruption)
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [name])
            if name == "retained" {
                XCTAssertTrue(try files(writer).isEmpty)
            } else {
                XCTAssertEqual(try Data(contentsOf: leftover), contents)
            }

            // A dangling link is still an entry in the pinned folder.
            try fm.removeItem(at: leftover)
            try fm.createSymbolicLink(atPath: leftover.path, withDestinationPath: "missing")
            XCTAssertThrowsError(try ReviewDatabase.open(at: writer.stateFileURL, create: true), "Linked \(name)", checkCorruption)
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: leftover.path), "missing")
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [name])
        }
    }

    func testMissingDatabaseCannotSweepSavedVersionsOrAcceptWritesOnAnOpenConnection() async throws {
        let root = try makeTempDirectory(prefix: "ReviewMissingLive")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent("Review")
        let writer = try ReviewInboxStore(storageDirectoryURL: folder)
        let library = UUID()
        let plan = document(library, "Plan.md")
        try await writer.reconcile(.init(libraryID: library, documents: [plan]))
        _ = try await writer.markRead(documentID: plan.id, expectedRevision: "one", sourceText: "keep")
        let name = try XCTUnwrap(files(writer).first)
        let backup = root.appendingPathComponent("parked.sqlite")
        try fm.moveItem(at: writer.stateFileURL, to: backup)
        let prior = try Data(contentsOf: backup)
        do {
            _ = try await writer.markRead(documentID: plan.id, expectedRevision: "one", sourceText: "replacement")
            XCTFail("An open connection cannot replace a retained version when the database disappears.")
        } catch ReviewStoreError.corruptedStateFile {}
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: folder)) {
            guard case ReviewStoreError.corruptedStateFile = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), ["retained"])
        XCTAssertEqual(try files(writer), [name])
        XCTAssertEqual(try Data(contentsOf: writer.snapshotsDirectoryURL.appendingPathComponent(name)), Data("keep".utf8))
        XCTAssertEqual(try Data(contentsOf: backup), prior)
        try fm.moveItem(at: backup, to: writer.stateFileURL)
        let recovered = try ReviewInboxStore(storageDirectoryURL: folder)
        let retained = await recovered.retainedLastReadSource(for: plan.id)
        XCTAssertEqual(retained?.text, "keep")
    }

    func testReceiptsAndIndexedEvictionTouchOnlyTheTargetAndActualVictims() async throws {
        let root = try makeTempDirectory(prefix: "ReviewWork")
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = ReviewRetentionPolicy(maxBytesPerDocument: 20, maxTotalBytes: 10, maxSnapshotCount: 3, maxHistoryEvents: 4)
        let store = try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: policy)
        let first = try XCTUnwrap(UUID(uuidString: "10000000-0000-0000-0000-000000000000"))
        let second = try XCTUnwrap(UUID(uuidString: "20000000-0000-0000-0000-000000000000"))
        let a = document(first, "A.md"), b = document(first, "B.md")
        let c = document(second, "C.md"), d = document(second, "D.md")
        let other = (0..<1_024).map { document(first, "Other-\($0).md") }
        try await store.reconcile(.init(libraryID: first, documents: other + [a, b], capturedAt: start))
        try await store.reconcile(.init(libraryID: second, documents: [c, d], capturedAt: start))
        let observer = try database(store)
        try observer.run("""
        CREATE TRIGGER guard_other_documents BEFORE UPDATE ON documents WHEN OLD.path LIKE 'Other-%'
        BEGIN SELECT RAISE(ABORT, 'unexpected unrelated update'); END
        """)
        for item in [c, b, a] {
            _ = try await store.markRead(documentID: item.id, expectedRevision: "one", sourceText: "abc", at: start)
        }
        let work = await store.persistenceWork
        XCTAssertEqual(work.documentsVisited, 1)
        XCTAssertEqual(work.documentsWritten, 1)
        XCTAssertEqual(work.historyInserted, 1)
        XCTAssertEqual(work.historyRemoved, 1)
        XCTAssertEqual(work.retentionCandidates, 0)
        XCTAssertEqual(work.snapshotsStaged, 1)
        XCTAssertEqual(work.fullScanSteps, 0)
        XCTAssertEqual(work.sorts, 0)
        XCTAssertEqual(work.commits, 1)
        let version = try observer.dataVersion
        _ = try await store.markRead(documentID: a.id, expectedRevision: "one", sourceText: "abc", at: start)
        let repeated = await store.persistenceWork
        XCTAssertEqual(repeated, ReviewPersistenceWork(documentsVisited: 1))
        XCTAssertEqual(try observer.dataVersion, version)
        XCTAssertEqual(try observer.totals().bytes, 9)

        // Equal capture times are ordered by library then path, regardless of insertion order.
        _ = try await store.markRead(documentID: d.id, expectedRevision: "one", sourceText: "1234567", at: start.addingTimeInterval(1))
        let evicted = await store.persistenceWork
        XCTAssertEqual(evicted.documentsVisited, 1)
        XCTAssertEqual(evicted.documentsWritten, 3)
        XCTAssertEqual(evicted.retentionCandidates, 2)
        XCTAssertEqual(evicted.sorts, 0)
        XCTAssertEqual(evicted.fullScanSteps, 0)
        XCTAssertEqual(evicted.historyInserted, 1)
        XCTAssertEqual(try observer.totals().count, 2)
        XCTAssertEqual(try observer.totals().bytes, 10)
        let pending = await store.takeEvictedSnapshotIDs()
        XCTAssertEqual(pending, [a.id, b.id])
        let drained = await store.takeEvictedSnapshotIDs()
        XCTAssertTrue(drained.isEmpty)
        let active = await store.retainedLastReadSource(for: c.id)
        XCTAssertEqual(active?.text, "abc")
        let history = await store.history()
        XCTAssertEqual(history.count, 4)
        XCTAssertEqual(history.filter { $0.documentID == a.id }.count, 1)

        // A later explicit clear and a replacement that no longer fits accumulate until consumed.
        try await store.clearRetainedSource(for: c.id)
        _ = try await store.markRead(documentID: d.id, expectedRevision: "one", sourceText: String(repeating: "x", count: 21))
        let removed = await store.takeEvictedSnapshotIDs()
        XCTAssertEqual(removed, [c.id, d.id])
        XCTAssertEqual(try observer.totals().bytes, 0)
        XCTAssertEqual(try observer.totals().count, 0)
        XCTAssertTrue(try files(store).isEmpty)
        let rebuilt = try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: policy)
        let rebuiltHistory = await rebuilt.history()
        XCTAssertEqual(rebuiltHistory, history)
        let counts = await rebuilt.counts()
        XCTAssertEqual(counts.totalPresent, 1_028)
    }

    func testFailedHistoryInsertionRollsBackReceiptCountersEvictionAndStagedFile() async throws {
        let root = try makeTempDirectory(prefix: "ReviewRollback")
        defer { try? FileManager.default.removeItem(at: root) }
        let policy = ReviewRetentionPolicy(maxSnapshotCount: 1)
        let store = try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: policy)
        let library = UUID()
        let a = document(library, "A.md"), b = document(library, "B.md")
        try await store.reconcile(.init(libraryID: library, documents: [a, b]))
        _ = try await store.markRead(documentID: a.id, expectedRevision: "one", sourceText: "old")
        let before = try files(store)
        let beforeHistory = await store.history()
        let observer = try database(store)
        try observer.run("""
        CREATE TRIGGER interrupt_history AFTER INSERT ON history
        BEGIN SELECT RAISE(ABORT, 'private control string'); END
        """)
        do {
            _ = try await store.markRead(documentID: b.id, expectedRevision: "one", sourceText: "replacement")
            XCTFail("The final insert should abort this transaction.")
        } catch let error as ReviewStoreError {
            guard case .storageIOFailure(let operation, let path, let detail) = error else { return XCTFail("Unexpected error \(error)") }
            XCTAssertFalse(operation.isEmpty)
            XCTAssertEqual(path, store.stateFileURL.path)
            XCTAssertFalse(detail.isEmpty)
            XCTAssertFalse(detail.contains("private control string"))
            XCTAssertFalse(error.localizedDescription.contains(root.path))
            XCTAssertFalse(error.localizedDescription.contains("private control string"))
            XCTAssertFalse(error.localizedDescription.contains("replacement"))
        }
        let failed = await store.persistenceWork
        XCTAssertEqual(failed.snapshotsStaged, 1)
        XCTAssertEqual(failed.retentionCandidates, 1)
        XCTAssertEqual(failed.commits, 0)
        let evictions = await store.takeEvictedSnapshotIDs()
        XCTAssertTrue(evictions.isEmpty)
        XCTAssertEqual(try files(store), before)
        XCTAssertEqual(try observer.totals().bytes, 3)
        for current in [store, try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: policy)] {
            let old = await current.retainedLastReadSource(for: a.id)
            let target = await current.documentState(for: b.id)
            let unread = try XCTUnwrap(target)
            let history = await current.history()
            XCTAssertEqual(old?.text, "old")
            XCTAssertEqual(unread.presence, .present)
            XCTAssertEqual(unread.currentRevision, "one")
            XCTAssertNil(unread.lastReadRevision)
            XCTAssertEqual(history, beforeHistory)
        }
        try observer.run("DROP TRIGGER interrupt_history")
        _ = try await store.markRead(documentID: b.id, expectedRevision: "one", sourceText: "replacement")
        let evicted = await store.takeEvictedSnapshotIDs()
        XCTAssertEqual(evicted, [a.id])
        XCTAssertTrue(try files(store).isDisjoint(with: before))
        XCTAssertEqual(try observer.totals().bytes, 11)
    }

    func testRecoveryCleansOnlyPrivateOrphansAndNeverFollowsSymlinks() async throws {
        let root = try makeTempDirectory(prefix: "ReviewOrphans")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Review")
        let store = try ReviewInboxStore(storageDirectoryURL: folder)
        let library = UUID()
        let a = document(library, "A.md")
        try await store.reconcile(.init(libraryID: library, documents: [a]))
        _ = try await store.markRead(documentID: a.id, expectedRevision: "one", sourceText: "private")
        let file = try XCTUnwrap(files(store).first)
        let dir = store.snapshotsDirectoryURL
        let url = dir.appendingPathComponent(file)
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        let fm = FileManager.default
        let parked = root.appendingPathComponent("Parked")
        try fm.moveItem(at: dir, to: parked)
        // Simulate interrupted cleanup after a committed clear.
        try await store.clearRetainedSource(for: a.id)
        try fm.moveItem(at: parked, to: dir)
        let temp = ".\(file).\(UUID().uuidString).tmp"
        try Data("interrupted".utf8).write(to: dir.appendingPathComponent(temp))
        try Data("keep".utf8).write(to: dir.appendingPathComponent("unrelated.utf8"))
        let recovered = try ReviewInboxStore(storageDirectoryURL: folder)
        XCTAssertEqual(try files(recovered), ["unrelated.utf8"])
        let cleared = await recovered.documentState(for: a.id)
        XCTAssertEqual(cleared?.retainedSourceUnavailableReason, .clearedByUser)
        _ = try await recovered.markRead(documentID: a.id, expectedRevision: "one", sourceText: "private")
        let name = try XCTUnwrap(files(recovered).first(where: ReviewSnapshotFiles.isSnapshot))
        let saved = dir.appendingPathComponent(name)
        try Data("altered".utf8).write(to: saved)
        let altered = await recovered.retainedLastReadSource(for: a.id)
        XCTAssertNil(altered, "Same-sized replacement bytes must fail digest verification.")
        let outside = root.appendingPathComponent("Outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        let sentinel = outside.appendingPathComponent(name)
        try Data("private".utf8).write(to: sentinel)
        try fm.removeItem(at: saved)
        try fm.createSymbolicLink(at: saved, withDestinationURL: sentinel)
        let linked = await recovered.retainedLastReadSource(for: a.id)
        XCTAssertNil(linked)
        let reopened = try ReviewInboxStore(storageDirectoryURL: folder)
        let unavailable = await reopened.documentState(for: a.id)
        XCTAssertEqual(unavailable?.retainedSourceUnavailableReason, .missingFromStorage)
        XCTAssertEqual(try database(reopened).totals().count, 0)
        try fm.moveItem(at: dir, to: parked)
        try fm.createSymbolicLink(at: dir, withDestinationURL: outside)
        do {
            _ = try await reopened.markRead(documentID: a.id, expectedRevision: "one", sourceText: "new")
            XCTFail("A linked snapshot directory must never receive review text.")
        } catch ReviewStoreError.storageIOFailure {}
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: folder))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [name])
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("private".utf8))
    }
}

extension ReviewInboxDatabaseTests {
    func testFirstBaselineStagesOnlyUnambiguousMonitorMovesWithNoInventedReceipts() async throws {
        let root = try makeTempDirectory(prefix: "ReviewRecoveredMonitor")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        func id(_ path: String) -> DocumentID { DocumentID(libraryID: library, relativePath: path) }
        let target = document(library, "Moved.md", "v2")
        let other = document(library, "Other.md")
        let snapshot = ReviewLibrarySnapshot(
            libraryID: library, documents: [target, other],
            renames: [id("Old.md"): target.id, id("Cloud.md"): id("Pending.md"),
                      id("From1.md"): other.id, id("From2.md"): other.id,
                      id("Absent.md"): id("Missing.md"), id("Same.md"): id("Same.md")],
            pendingDocumentIDs: [id("Pending.md")], capturedAt: start
        )
        // Install a simulated failure on the last step of a new library baseline.
        try await store.reconcile(.init(libraryID: UUID(), documents: []))
        let db = try database(store)
        try db.run("""
        CREATE TRIGGER fail_baseline AFTER INSERT ON pending_renames
        BEGIN SELECT RAISE(ABORT, 'interrupt first move'); END
        """)
        do {
            try await store.reconcile(snapshot, stageRenames: true)
            XCTFail("A failed move handoff must roll back the whole first baseline.")
        } catch ReviewStoreError.storageIOFailure {}
        let absent = await store.libraryState(for: library)
        XCTAssertNil(absent)
        XCTAssertEqual(try db.integer("SELECT COUNT(*) FROM documents"), 0)
        try db.run("DROP TRIGGER fail_baseline")

        let summary = try await store.reconcile(snapshot, stageRenames: true)
        let operation = try XCTUnwrap(summary.renameOperationID)
        XCTAssertNotNil(summary.renameStagedAt)
        XCTAssertTrue(summary.wasInitialBaseline)
        XCTAssertEqual(summary.baselinedDocuments, [target.id, other.id])
        XCTAssertEqual(summary.renamedDocuments.map(\.from), [id("Old.md"), id("Cloud.md")])
        XCTAssertEqual(summary.renamedDocuments.map(\.to), [target.id, id("Pending.md")])
        XCTAssertEqual(summary.stagedAuthorities?["Moved.md"]?.revision, "v2")
        XCTAssertEqual(summary.stagedAuthorities?.count, 1)
        let recovered = try ReviewInboxStore(storageDirectoryURL: root)
        let pending = await recovered.pendingRename(for: library)
        XCTAssertEqual(pending?.renameOperationID, operation)
        XCTAssertEqual(pending?.renameStagedAt, summary.renameStagedAt)
        XCTAssertEqual(pending?.renamedDocuments, summary.renamedDocuments)
        XCTAssertEqual(pending?.baselinedDocuments, [])
        let moved = await recovered.documentState(for: target.id)
        XCTAssertEqual(moved?.status, .baseline)
        XCTAssertNil(moved?.lastReadRevision)
        XCTAssertNil(moved?.lastReviewedRevision)
        let events = await recovered.history(forLibraryID: library)
        XCTAssertEqual(events.map(\.kind), [.libraryBaselined(documentCount: 2)])
        try await recovered.finishRename(operation, for: library)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let finished = await reopened.pendingRename(for: library)
        XCTAssertNil(finished)
    }

    func testFirstMoveStagesTheWholeMonitorDeltaAndReplaysItBeforeLaterEdits() async throws {
        let root = try makeTempDirectory(prefix: "ReviewFirstMove")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        func id(_ path: String) -> DocumentID { .init(libraryID: library, relativePath: path) }
        let replacement = document(library, "Draft.md", "new file")
        let moved = document(library, "Plan.md", "revised plan")
        let edited = document(library, "Other.md", "edited")
        let unaffected = document(library, "Notes.md")
        let deleted = id("Deleted.md")
        let hidden = id("Private/Notes.md"), excluded = id("Excluded.md")
        let baseline = LibraryBaseline(libraryID: library, metadata: [
            .init(documentID: replacement.id, revision: "draft"),
            .init(documentID: moved.id, revision: "overwritten"),
            .init(documentID: edited.id, revision: "original"),
            .init(documentID: deleted, revision: "before deletion"),
            .init(documentID: hidden, revision: "private"),
            .init(documentID: excluded, revision: "excluded")
        ])
        let changes = LibraryReconciliation(
            libraryID: library, added: [replacement.id], modified: [edited.id, moved.id],
            removed: [deleted, hidden, excluded], renamed: [replacement.id: moved.id]
        )
        let snapshot = ReviewLibrarySnapshot(
            libraryID: library, documents: [moved, edited, replacement, unaffected], renames: changes.renamed,
            excludedDocumentIDs: [excluded], activeExclusions: ["Private"], capturedAt: start
        )
        var first = try await store.reconcile(snapshot, stageRenames: true, initialChanges: changes, previous: baseline)
        let operation = try XCTUnwrap(first.renameOperationID)
        XCTAssertTrue(first.wasInitialBaseline)
        XCTAssertEqual(first.baselinedDocuments.count, 4)
        XCTAssertEqual(first.renamedDocuments, [
            .init(from: replacement.id, to: moved.id, matchedByFilesystemIdentity: false, contentChanged: true)
        ])
        XCTAssertEqual(first.addedDocuments, [replacement.id])
        XCTAssertEqual(first.changedDocuments, [edited.id, moved.id])
        XCTAssertEqual(first.deletedDocuments, [deleted])
        XCTAssertEqual(first.stagedAuthorities, [
            "Plan.md": .init(revision: "revised plan", revisionGeneration: 1),
            "Other.md": .init(revision: "edited", revisionGeneration: 1),
            "Draft.md": .init(revision: "new file", revisionGeneration: 0),
            "Deleted.md": .init(revision: "before deletion", revisionGeneration: 0)
        ])
        XCTAssertEqual(first.stagedPreviousRevisions, ["Plan.md": "draft", "Other.md": "original"])
        let history = await store.history(forLibraryID: library)
        XCTAssertEqual(history.map(\.kind), [.libraryBaselined(documentCount: 4)])
        let counts = await store.counts()
        XCTAssertEqual(counts.pending, 0)
        let initial = try ReviewInboxStore(storageDirectoryURL: root)
        let record = await initial.documentState(for: moved.id)
        XCTAssertEqual(record?.origin, .baseline)
        XCTAssertEqual(record?.previousRevision, "draft")
        XCTAssertEqual(record?.revisionGeneration, 1)
        let absent = await initial.documentState(for: deleted)
        XCTAssertNil(absent)

        // A later revert and path reuse must not overwrite the blocked handoff.
        let reverted = document(library, moved.id.relativePath, "draft")
        let reused = document(library, deleted.relativePath, "replacement")
        let next = try await initial.reconcile(.init(
            libraryID: library, documents: [reverted, edited, replacement, unaffected, reused], capturedAt: start.addingTimeInterval(1)
        ), stageRenames: true)
        XCTAssertEqual(next.changedDocuments, [moved.id])
        XCTAssertEqual(next.addedDocuments, [deleted])
        XCTAssertEqual(next.stagedAuthorities?["Plan.md"]?.revisionGeneration, 2)
        XCTAssertEqual(next.stagedPreviousRevisions?["Plan.md"], "revised plan")
        let resumed = try ReviewInboxStore(storageDirectoryURL: root)
        first.baselinedDocuments = []
        let pending = await resumed.pendingRename(for: library)
        XCTAssertEqual(pending, first)
        try await resumed.finishRename(operation, for: library)
        let tail = await resumed.pendingRename(for: library)
        XCTAssertEqual(tail, next)
    }

    func testFirstScanWithoutMovesKeepsItsSilentBaselineDespiteAMonitorDelta() async throws {
        let root = try makeTempDirectory(prefix: "ReviewFirstScan")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        let edited = document(library, "Plan.md", "revised")
        let added = document(library, "Other.md")
        let deleted = document(library, "Deleted.md")
        let baseline = LibraryBaseline(libraryID: library, metadata: [
            .init(documentID: edited.id, revision: "draft"), .init(documentID: deleted.id, revision: "old")
        ])
        let changes = LibraryReconciliation(libraryID: library, added: [added.id], modified: [edited.id], removed: [deleted.id])
        let summary = try await store.reconcile(.init(libraryID: library, documents: [edited, added]),
                                                stageRenames: true, initialChanges: changes, previous: baseline)
        XCTAssertTrue(summary.wasInitialBaseline)
        XCTAssertEqual(summary.baselinedDocuments, [added.id, edited.id])
        XCTAssertTrue(summary.changedDocuments.isEmpty && summary.addedDocuments.isEmpty && summary.deletedDocuments.isEmpty)
        XCTAssertNil(summary.renameOperationID)
        XCTAssertNil(summary.stagedAuthorities)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let record = await reopened.documentState(for: edited.id)
        XCTAssertEqual(record?.revisionGeneration, 0)
        XCTAssertNil(record?.previousRevision)
        let pending = await reopened.pendingRename(for: library)
        XCTAssertNil(pending)
    }

    func testInitialMoveKeepsKnownCloudRevisionsAndSkipsExcludedPaths() async throws {
        let root = try makeTempDirectory(prefix: "ReviewMonitorCloud")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        func id(_ path: String) -> DocumentID { .init(libraryID: library, relativePath: path) }
        var previous = LibrarySnapshot(libraryID: library, rootPath: root.path, documents: [:])
        previous.pendingPaths["Old.md"] = .init(lastRevision: "before move")
        previous.pendingPaths["Removed.md"] = .init(lastRevision: "before deletion")
        previous.pendingPaths["Unknown.md"] = .init()
        previous.pendingPaths["Downloaded.md"] = .init(lastRevision: "before download")
        let downloaded = document(library, "Downloaded.md", "now local")
        let moved = id("Moved.md"), excluded = id("Private/Moved.md")
        let changes = LibraryReconciliation(
            libraryID: library, modified: [downloaded.id], removed: [id("Removed.md"), id("Unknown.md")],
            renamed: [id("Old.md"): moved, id("Private/Source.md"): id("Ignored.md"), id("Other.md"): excluded]
        )
        let snapshot = ReviewLibrarySnapshot(
            libraryID: library, documents: [downloaded], renames: changes.renamed,
            pendingDocumentIDs: [moved, id("Ignored.md"), excluded], downloadedDocumentIDs: [downloaded.id],
            activeExclusions: ["Private"]
        )
        try await store.reconcile(snapshot, stageRenames: true, initialChanges: changes, previous: previous.baseline)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let pending = await reopened.pendingRename(for: library)
        XCTAssertEqual(pending?.renamedDocuments.map(\.to), [moved])
        XCTAssertEqual(pending?.renamedDocuments.first?.contentChanged, false)
        XCTAssertEqual(pending?.deletedDocuments, changes.removed)
        XCTAssertEqual(pending?.stagedPreviousRevisions, ["Downloaded.md": "before download"])
        XCTAssertEqual(pending?.stagedAuthorities, [
            "Downloaded.md": .init(revision: "now local", revisionGeneration: 1),
            "Moved.md": .init(revision: "before move", revisionGeneration: 0),
            "Removed.md": .init(revision: "before deletion", revisionGeneration: 0)
        ])
    }

    func testSwapAndQueuedAuthorityCommitAtomicallyThenSurviveInterruptedAcknowledgement() async throws {
        let root = try makeTempDirectory(prefix: "ReviewMove")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        let a = document(library, "A.md", "A1"), b = document(library, "B.md", "B1")
        try await store.reconcile(.init(libraryID: library, documents: [a, b], capturedAt: start))
        for doc in [a, b] {
            _ = try await store.markRead(documentID: doc.id, expectedRevision: doc.contentRevision, sourceText: doc.contentRevision)
            let request = try await store.applyReviewRequest(documentID: doc.id, expectedRevision: doc.contentRevision)
            guard case .requested = request else { return XCTFail("Expected a new request, got \(request)") }
        }
        let oldFiles = try files(store)
        let moved = ReviewLibrarySnapshot(
            libraryID: library, documents: [document(library, "B.md", "A2"), document(library, "A.md", "B1")],
            renames: [a.id: b.id, b.id: a.id], capturedAt: start.addingTimeInterval(1)
        )
        let db = try database(store)
        try db.run("""
        CREATE TRIGGER fail_move AFTER INSERT ON pending_renames
        BEGIN SELECT RAISE(ABORT, 'interrupt handoff'); END
        """)
        do {
            try await store.reconcile(moved, stageRenames: true)
            XCTFail("A move cannot commit separately from the handoff.")
        } catch ReviewStoreError.storageIOFailure {}
        for current in [store, try ReviewInboxStore(storageDirectoryURL: root)] {
            let original = await current.documentState(for: a.id)
            let other = await current.documentState(for: b.id)
            let source = await current.retainedLastReadSource(for: a.id)
            let pending = await current.pendingRename(for: library)
            XCTAssertEqual(original?.currentRevision, "A1")
            XCTAssertEqual(other?.currentRevision, "B1")
            XCTAssertEqual(original?.lastReviewRequestedRevision, "A1")
            XCTAssertEqual(other?.lastReviewRequestedRevision, "B1")
            XCTAssertEqual(original?.isModifiedSinceSubmission, false)
            XCTAssertEqual(other?.isModifiedSinceSubmission, false)
            XCTAssertEqual(source?.text, "A1")
            XCTAssertNil(pending)
        }
        XCTAssertEqual(try files(store), oldFiles)
        try db.run("DROP TRIGGER fail_move")
        let summary = try await store.reconcile(moved, stageRenames: true)
        let operation = try XCTUnwrap(summary.renameOperationID)
        let resumed = try ReviewInboxStore(storageDirectoryURL: root)
        let pending = await resumed.pendingRename(for: library)
        XCTAssertEqual(pending, summary)
        XCTAssertEqual(try files(resumed), oldFiles)
        XCTAssertEqual(try db.totals().bytes, 4)
        let readA = await resumed.retainedLastReadSource(for: a.id)
        let readB = await resumed.retainedLastReadSource(for: b.id)
        XCTAssertEqual(readA?.text, "B1")
        XCTAssertEqual(readB?.text, "A1")
        XCTAssertEqual(readB?.matchesCurrentRevision, false)
        let movedToA = await resumed.documentState(for: a.id)
        let movedToB = await resumed.documentState(for: b.id)
        XCTAssertEqual(movedToA?.lastReviewRequestedRevision, "B1")
        XCTAssertEqual(movedToA?.isModifiedSinceSubmission, false)
        XCTAssertEqual(movedToB?.lastReviewRequestedRevision, "A1")
        XCTAssertEqual(movedToB?.currentRevision, "A2")
        XCTAssertEqual(movedToB?.isModifiedSinceSubmission, true)
        XCTAssertEqual(pending?.stagedAuthorities?["B.md"]?.revisionGeneration, 1)
        XCTAssertEqual(pending?.stagedPreviousRevisions?["B.md"], "A1")

        let a2 = document(library, "A.md", "B2"), b2 = document(library, "B.md", "A3")
        do {
            try await resumed.reconcileChanges(.init(libraryID: library, documents: [a2]))
            XCTFail("A partial update cannot bypass a blocked move.")
        } catch ReviewStoreError.requiresFullReconciliation {}
        _ = try await resumed.reconcile(.init(libraryID: library, documents: [a2, moved.documents[0]]), stageRenames: true)
        let latest = try await resumed.reconcile(.init(libraryID: library, documents: [a2, b2]), stageRenames: true)
        let tail = try XCTUnwrap(latest.renameOperationID)
        try await resumed.finishRename(tail, for: library)
        XCTAssertEqual(try db.integer("SELECT COUNT(*) FROM pending_renames"), 2)
        try db.run("""
        CREATE TRIGGER fail_ack AFTER DELETE ON pending_renames
        BEGIN SELECT RAISE(ABORT, 'interrupt acknowledgement'); END
        """)
        do {
            try await resumed.finishRename(operation, for: library)
            XCTFail("An interrupted acknowledgement must retain its receipt.")
        } catch ReviewStoreError.storageIOFailure {}
        try db.run("DROP TRIGGER fail_ack")
        let recovered = try ReviewInboxStore(storageDirectoryURL: root)
        let head = await recovered.pendingRename(for: library)
        XCTAssertEqual(head, pending)
        try await recovered.finishRename(operation, for: library)
        try await recovered.finishRename(operation, for: library)
        let queued = await recovered.pendingRename(for: library)
        XCTAssertEqual(queued?.renameOperationID, tail)
        XCTAssertEqual(queued?.changedDocuments, [a.id, b.id])
        XCTAssertEqual(queued?.stagedPreviousRevisions, ["A.md": "B1", "B.md": "A2"])
        XCTAssertEqual(queued?.stagedAuthorities?["A.md"]?.revision, "B2")
        XCTAssertEqual(queued?.stagedAuthorities?["B.md"]?.revision, "A3")
        try await recovered.removeLibrary(library)
        let deleted = try ReviewInboxStore(storageDirectoryURL: root)
        let after = await deleted.libraryState(for: library)
        let afterHistory = await deleted.history()
        let afterQueue = await deleted.pendingRename(for: library)
        XCTAssertNil(after)
        XCTAssertNil(afterQueue)
        XCTAssertTrue(afterHistory.isEmpty)
        XCTAssertEqual(try db.totals().count, 0)
        XCTAssertEqual(try db.totals().bytes, 0)
        XCTAssertTrue(try files(deleted).isEmpty)
    }

    func testAgeAndReducedPolicyApplyAcrossReopensAndKeepReadReceipts() async throws {
        let root = try makeTempDirectory(prefix: "ReviewRetentionReset")
        defer { try? FileManager.default.removeItem(at: root) }
        let first = UUID(), second = UUID()
        let a = document(first, "A.md"), b = document(second, "B.md"), c = document(second, "C.md")
        let policy = ReviewRetentionPolicy(maxSnapshotAge: 20)
        let store = try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: policy)
        try await store.reconcile(.init(libraryID: first, documents: [a], capturedAt: start))
        try await store.reconcile(.init(libraryID: second, documents: [b, c], capturedAt: start))
        for (index, doc) in [a, b, c].enumerated() {
            _ = try await store.markRead(documentID: doc.id, expectedRevision: "one", sourceText: String(repeating: "é", count: index + 1),
                                         at: start.addingTimeInterval(Double(index)))
        }
        let db = try database(store)
        XCTAssertEqual(try db.totals().bytes, 12)
        try await store.reconcileChanges(.init(libraryID: second, documents: [b], capturedAt: start.addingTimeInterval(20)))
        let boundary = await store.persistenceWork
        XCTAssertEqual(boundary.commits, 0)
        try await store.reconcileChanges(.init(libraryID: second, documents: [b], capturedAt: start.addingTimeInterval(20.125)))
        let expired = await store.takeEvictedSnapshotIDs()
        XCTAssertEqual(expired, [a.id])
        let work = await store.persistenceWork
        XCTAssertEqual(work.retentionCandidates, 1)
        XCTAssertEqual(work.documentsWritten, 1)
        XCTAssertEqual(work.historyInserted, 0)
        let reduced = try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: .init(maxTotalBytes: 6, maxHistoryEvents: 2))
        let old = await reduced.documentState(for: a.id)
        let evicted = await reduced.documentState(for: b.id)
        let retained = await reduced.retainedLastReadSource(for: c.id)
        let history = await reduced.history()
        XCTAssertEqual(old?.retainedSourceUnavailableReason, .expired)
        XCTAssertEqual(evicted?.retainedSourceUnavailableReason, .evictedForBudget)
        XCTAssertTrue(evicted?.isCurrentRevisionRead == true)
        XCTAssertEqual(retained?.byteCount, 6)
        XCTAssertEqual(history.compactMap(\.documentID), [c.id, b.id])
        XCTAssertEqual(try db.totals().bytes, 6)
        XCTAssertEqual(try files(reduced).count, 1)
        let none = try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: .init(maxBytesPerDocument: 3, maxHistoryEvents: 0))
        let tooLarge = await none.documentState(for: c.id)
        XCTAssertEqual(tooLarge?.retainedSourceUnavailableReason, .exceedsPerDocumentLimit(actualBytes: 6, limitBytes: 3))
        XCTAssertEqual(try db.totals().bytes, 0)
        XCTAssertEqual(try db.integer("SELECT COUNT(*) FROM history"), 0)
        XCTAssertTrue(try files(none).isEmpty)
    }
}

extension ReviewInboxDatabaseTests {
    func testEquivalentUnicodeSpellingTransfersOneRecordAndOneSource() async throws {
        let root = try makeTempDirectory(prefix: "ReviewUnicode")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        let original = document(library, "Café.md")
        let normalized = document(library, "Cafe\u{301}.md")
        XCTAssertEqual(original.id, normalized.id)
        XCTAssertNotEqual(Array(original.id.relativePath.utf8), Array(normalized.id.relativePath.utf8))
        try await store.reconcile(.init(libraryID: library, documents: [original]))
        _ = try await store.markRead(documentID: original.id, expectedRevision: "one", sourceText: "kept")
        try await store.reconcileChanges(.init(libraryID: library, documents: [normalized]))
        let db = try database(store)
        XCTAssertEqual(try db.integer("SELECT COUNT(*) FROM documents"), 1)
        XCTAssertEqual(try db.totals().count, 1)
        XCTAssertEqual(try db.totals().bytes, 4)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let saved = await reopened.documentState(for: original.id)
        let source = await reopened.retainedLastReadSource(for: original.id)
        let record = try XCTUnwrap(saved)
        XCTAssertEqual(Array(record.id.relativePath.utf8), Array(normalized.id.relativePath.utf8))
        XCTAssertEqual(record.revisionGeneration, 0)
        XCTAssertEqual(source?.text, "kept")
        let placeholder = DocumentID(libraryID: library, relativePath: "Moved.md")
        try await reopened.reconcile(.init(libraryID: library, documents: [], renames: [original.id: placeholder],
                                           pendingDocumentIDs: [placeholder]))
        let again = try ReviewInboxStore(storageDirectoryURL: root)
        let movedSource = await again.retainedLastReadSource(for: placeholder)
        let vacated = await again.documentState(for: original.id)
        XCTAssertEqual(movedSource?.text, "kept")
        XCTAssertNil(vacated)
        XCTAssertEqual(try db.integer("SELECT COUNT(*) FROM documents"), 1)
        XCTAssertEqual(try db.totals().bytes, 4)
    }

    func testDamagedCountersAndLinkedDatabaseFailWithoutDiscardingFiles() async throws {
        let root = try makeTempDirectory(prefix: "ReviewCorrupt")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        let plan = document(library, "Plan.md")
        try await store.reconcile(.init(libraryID: library, documents: [plan]))
        _ = try await store.markRead(documentID: plan.id, expectedRevision: "one", sourceText: "private")
        let unreferenced = store.snapshotsDirectoryURL.appendingPathComponent("\(UUID().uuidString).utf8")
        try Data("preserve until validated".utf8).write(to: unreferenced)
        let names = try files(store)
        let db = try database(store)
        try db.run("UPDATE retention SET bytes = bytes + 1")
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: root)) {
            guard case ReviewStoreError.corruptedStateFile = $0 else { return XCTFail("Unexpected error \($0)") }
        }
        XCTAssertEqual(try files(store), names)
        try db.run("UPDATE retention SET bytes = bytes - 1")
        let linkedFolder = root.appendingPathComponent("Untrusted")
        let fm = FileManager.default
        try fm.createDirectory(at: linkedFolder, withIntermediateDirectories: false)
        let linkedFile = linkedFolder.appendingPathComponent("review.sqlite")
        try fm.createSymbolicLink(at: linkedFile, withDestinationURL: store.stateFileURL)
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: linkedFolder))
        let recovered = try ReviewInboxStore(storageDirectoryURL: root)
        let source = await recovered.retainedLastReadSource(for: plan.id)
        XCTAssertEqual(source?.text, "private")
        XCTAssertEqual(try files(recovered), names.subtracting([unreferenced.lastPathComponent]))
        try db.run("DROP TRIGGER release_source")
        do {
            try await recovered.clearRetainedSource(for: plan.id)
            XCTFail("A missing retention trigger must prevent writes.")
        } catch ReviewStoreError.corruptedStateFile {}
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: root))
        XCTAssertEqual(try files(recovered), names.subtracting([unreferenced.lastPathComponent]))
    }
}
