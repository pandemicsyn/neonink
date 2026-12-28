import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewInboxChangesTests: XCTestCase {
    private let time = Date(timeIntervalSinceReferenceDate: 760_000_000.5)

    private func mustUseFullScan(
        _ store: ReviewInboxStore, _ snapshot: ReviewLibrarySnapshot,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        do {
            try await store.reconcileChanges(snapshot)
            XCTFail("Unsafe partial update succeeded", file: file, line: line)
        } catch ReviewStoreError.requiresFullReconciliation {}
    }

    func testPartialUpdateMatchesCompleteScanForChangedRowsAndPreservesAbsentDocuments() async throws {
        let root = try makeTempDirectory(prefix: "InboxPatch")
        defer { try? FileManager.default.removeItem(at: root) }
        let partialURL = root.appendingPathComponent("Partial")
        let fullURL = root.appendingPathComponent("Full")
        let library = UUID()
        let files = (0..<100).map { index in
            ReviewSnapshotDocument(id: .init(libraryID: library, relativePath: "\(index).md"), title: "Plan \(index)", contentRevision: "one",
                                   filesystemIdentity: .init(systemNumber: 1, fileNumber: UInt64(index + 1)))
        }
        let edited = ReviewSnapshotDocument(id: files[2].id, title: "Updated", contentRevision: "two", fileSize: 222, modifiedAt: time,
                                            filesystemIdentity: .init(systemNumber: UInt64.max, fileNumber: UInt64.max))
        let touched = ReviewSnapshotDocument(id: files[10].id, title: "Touched", contentRevision: "one", fileSize: 11,
                                             modifiedAt: time.addingTimeInterval(0.125), filesystemIdentity: files[10].filesystemIdentity)
        let absent = files[12]
        // Both scan paths must start with the same persisted submission IDs.
        do {
            let store = try ReviewInboxStore(storageDirectoryURL: partialURL)
            try await store.reconcile(.init(libraryID: library, documents: files, capturedAt: time))
            for doc in [files[2], files[10], absent] {
                let read = try await store.markRead(documentID: doc.id, expectedRevision: "one", sourceText: doc.title, at: time)
                XCTAssertTrue(read.isApplied)
                let request = try await store.applyReviewRequest(documentID: doc.id, expectedRevision: "one", at: time)
                let target = try XCTUnwrap(request.documentState?.inboxTarget)
                _ = try await store.markReviewed(documentID: doc.id, expected: target, at: time)
            }
        }
        try FileManager.default.copyItem(at: partialURL, to: fullURL)
        let partial = try ReviewInboxStore(storageDirectoryURL: partialURL)
        let full = try ReviewInboxStore(storageDirectoryURL: fullURL)
        let before = await partial.documentState(for: absent.id)
        var replacement = files
        replacement[2] = edited
        replacement[10] = touched
        let next = time.addingTimeInterval(1)
        let patch = try await partial.reconcileChanges(.init(libraryID: library, documents: [touched, edited], capturedAt: next))
        let reference = try await full.reconcile(.init(libraryID: library, documents: replacement, capturedAt: next), stageRenames: true)
        XCTAssertEqual(patch.changedDocuments, reference.changedDocuments)
        XCTAssertEqual(patch.changedDocuments, [edited.id])
        XCTAssertTrue(patch.deletedDocuments.isEmpty)
        XCTAssertTrue(patch.renamedDocuments.isEmpty)
        XCTAssertEqual(patch.unchangedCount, 1)
        let work = await partial.persistenceWork
        XCTAssertEqual(work, ReviewPersistenceWork(documentsVisited: 2, documentsWritten: 2, historyInserted: 1, commits: 1))
        let after = await partial.documentState(for: absent.id)
        XCTAssertEqual(after, before)
        let oldSource = await partial.retainedLastReadSource(for: edited.id)
        XCTAssertEqual(oldSource?.text, files[2].title)
        XCTAssertEqual(oldSource?.matchesCurrentRevision, false)
        for id in [touched.id, edited.id] {
            let updated = await partial.documentState(for: id)
            let expected = await full.documentState(for: id)
            XCTAssertEqual(updated, expected)
        }
        let touchedRecord = await partial.documentState(for: touched.id)
        XCTAssertTrue(touchedRecord?.isCurrentRevisionReviewed == true)
        XCTAssertTrue(touchedRecord?.isCurrentRevisionRead == true)
        XCTAssertEqual(touchedRecord?.revisionGeneration, 0)

        let reopened = try ReviewInboxStore(storageDirectoryURL: partial.storageDirectoryURL)
        let saved = await reopened.documentState(for: edited.id)
        let current = await full.documentState(for: edited.id)
        XCTAssertEqual(saved, current)
        let savedAbsent = await reopened.documentState(for: absent.id)
        XCTAssertEqual(savedAbsent, before)
        let currentHistory = await reopened.history().map(\.kind)
        let expectedHistory = await full.history().map(\.kind)
        XCTAssertEqual(currentHistory, expectedHistory)
        let repeatSummary = try await reopened.reconcileChanges(.init(libraryID: library, documents: [edited], capturedAt: next))
        XCTAssertEqual(repeatSummary.unchangedCount, 1)
        let noOp = await reopened.persistenceWork
        XCTAssertEqual(noOp, ReviewPersistenceWork(documentsVisited: 1))

        try await reopened.reconcileChanges(.init(libraryID: library, documents: [files[2]], capturedAt: next.addingTimeInterval(1)))
        let reverted = await reopened.documentState(for: edited.id)
        XCTAssertEqual(reverted?.revisionGeneration, 2)
        XCTAssertEqual(reverted?.currentRevision, "one")
        XCTAssertEqual(reverted?.previousRevision, "two")
        XCTAssertEqual(reverted?.isCurrentRevisionReviewed, false)
        XCTAssertEqual(reverted?.isCurrentRevisionRead, false)
        XCTAssertEqual(reverted?.status, .reviewed, "The earlier submission is still cleared.")
        let stale = try await reopened.markReviewed(documentID: edited.id, expected: .init(revision: "one", revisionGeneration: 0, submittedGeneration: 0))
        XCTAssertFalse(stale.isApplied)
        _ = try await reopened.markRead(documentID: edited.id, expectedRevision: "one", at: next.addingTimeInterval(2))
        _ = try await reopened.markRead(documentID: edited.id, expectedRevision: "one", at: next.addingTimeInterval(3))
        let reread = try ReviewInboxStore(storageDirectoryURL: partial.storageDirectoryURL)
        let reads = await reread.history(documentID: edited.id).filter { $0.kind == .markedRead(revision: "one") }
        XCTAssertEqual(reads.count, 2, "One read per generation even though the digest repeated.")
        let read = await reread.documentState(for: edited.id)
        XCTAssertEqual(read?.lastReadAt, next.addingTimeInterval(3))
        XCTAssertNil(read?.retainedReadSource)
    }

    func testPartialSnapshotRejectionIsAtomicAndRequiresEstablishedConnectedState() async throws {
        let root = try makeTempDirectory(prefix: "InboxUnsafe")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        func doc(_ name: String, _ hash: String = "one") -> ReviewSnapshotDocument {
            ReviewSnapshotDocument(id: .init(libraryID: library, relativePath: name), title: name, contentRevision: hash)
        }
        let a = doc("A.md"), b = doc("B.md"), c = doc("C.md"), changed = doc("A.md", "two")
        let patch = ReviewLibrarySnapshot(libraryID: library, documents: [changed], capturedAt: time)
        try await mustUseFullScan(store, patch)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.stateFileURL.path))
        try await store.markLibraryDisconnected(libraryID: library)
        try await mustUseFullScan(store, patch)
        try await store.reconcile(.init(libraryID: library, documents: [a, b], capturedAt: time))
        let old = await store.documentState(for: a.id)
        let observer = try XCTUnwrap(ReviewDatabase.open(at: store.stateFileURL, create: false))
        let version = try observer.dataVersion
        for snapshot: ReviewLibrarySnapshot in [
            .init(libraryID: library, documents: [changed, c]),
            .init(libraryID: library, documents: [changed], renames: [b.id: c.id]),
            .init(libraryID: library, documents: [changed], pendingDocumentIDs: [b.id]),
            .init(libraryID: library, documents: [changed], unlistedFolders: ["Cloud"]),
            .init(libraryID: library, documents: [changed], downloadedDocumentIDs: [b.id]),
            .init(libraryID: library, documents: [changed], excludedDocumentIDs: [b.id]),
            .init(libraryID: library, documents: [changed], activeExclusions: ["B.md"])
        ] {
            try await mustUseFullScan(store, snapshot)
        }
        do {
            try await store.reconcileChanges(.init(libraryID: library, documents: [changed, changed]))
            XCTFail("A repeated path cannot be advanced twice.")
        } catch ReviewStoreError.duplicateDocumentInSnapshot {}
        do {
            try await store.reconcileChanges(.init(libraryID: UUID(), documents: [changed]))
            XCTFail("Cross-library input must be rejected.")
        } catch ReviewStoreError.invalidSnapshotLibraryMismatch {}
        XCTAssertEqual(try observer.dataVersion, version)
        let unchanged = await store.documentState(for: a.id)
        XCTAssertEqual(unchanged, old)
        try await store.reconcile(.init(libraryID: library, documents: [a], excludedDocumentIDs: [b.id]))
        try await mustUseFullScan(store, .init(libraryID: library, documents: [b]))
        try await store.reconcile(.init(libraryID: library, documents: []))
        try await mustUseFullScan(store, patch)
        try await store.reconcile(.init(libraryID: library, documents: [a]))
        try await store.markLibraryDisconnected(libraryID: library)
        try await mustUseFullScan(store, patch)
        let offline = await store.documentState(for: a.id)
        XCTAssertEqual(offline?.presence, .disconnected)
        XCTAssertEqual(offline?.currentRevision, "one")
    }

    func testPartialBatchRejectsSwapsMovesAndDuplicateIdentitiesBeforeCommitting() async throws {
        let root = try makeTempDirectory(prefix: "InboxPatchIdentities")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        func doc(_ path: String, _ number: UInt64) -> ReviewSnapshotDocument {
            ReviewSnapshotDocument(id: .init(libraryID: library, relativePath: path), title: path,
                                   contentRevision: "v\(number)", filesystemIdentity: .init(systemNumber: 1, fileNumber: number))
        }
        let a = doc("A.md", 1), b = doc("B.md", 2), other = doc("Other.md", 3)
        try await store.reconcile(.init(libraryID: library, documents: [a, b, other]))
        _ = try await store.markRead(documentID: a.id, expectedRevision: a.contentRevision, sourceText: "A")
        let observer = try XCTUnwrap(ReviewDatabase.open(at: store.stateFileURL, create: false))
        let version = try observer.dataVersion
        let old = await store.documentState(for: a.id)
        let swapped = [doc("A.md", 2), doc("B.md", 1)]
        for batch in [
            swapped,
            [doc("A.md", 2), doc("B.md", 4)],
            [doc("B.md", 4), doc("A.md", 2)],
            [a, doc("B.md", 1)],
            [doc("A.md", 4), doc("B.md", 4)]
        ] {
            try await mustUseFullScan(store, .init(libraryID: library, documents: batch))
            let work = await store.persistenceWork
            XCTAssertEqual(work.commits, 0)
            XCTAssertEqual(work.documentsWritten, 0)
        }
        XCTAssertEqual(try observer.dataVersion, version)
        let after = await store.documentState(for: a.id)
        XCTAssertEqual(after, old)

        let full = try await store.reconcile(.init(libraryID: library, documents: swapped + [other]), stageRenames: true)
        XCTAssertEqual(full.renamedDocuments.map(\.from), [b.id, a.id])
        XCTAssertNotNil(full.renameOperationID)
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        let pending = await reopened.pendingRename(for: library)
        XCTAssertEqual(pending, full)
        let moved = await reopened.retainedLastReadSource(for: b.id)
        XCTAssertEqual(moved?.text, "A")
    }

    func testConcurrentStoreMustRecheckDurableRevisionBeforeWritingAReceipt() async throws {
        let root = try makeTempDirectory(prefix: "InboxConcurrent")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = UUID()
        let id = DocumentID(libraryID: library, relativePath: "Draft.md")
        let first = try ReviewInboxStore(storageDirectoryURL: root)
        try await first.reconcile(.init(libraryID: library, documents: [.init(id: id, title: "Draft", contentRevision: "one")]))
        let second = try ReviewInboxStore(storageDirectoryURL: root)
        try await second.reconcileChanges(.init(libraryID: library, documents: [.init(id: id, title: "Draft", contentRevision: "two")]))
        let rejected = try await first.markRead(documentID: id, expectedRevision: "one", sourceText: "stale")
        XCTAssertEqual(rejected.rejection, .staleRevision(documentID: id, expectedRevision: "one", currentRevision: "two"))
        let captured = try await second.markRead(documentID: id, expectedRevision: "two", sourceText: "commit", at: time)
        let repeated = try await first.markRead(documentID: id, expectedRevision: "two", at: time.addingTimeInterval(1))
        XCTAssertTrue(captured.isApplied)
        XCTAssertTrue(repeated.isApplied)
        let final = try ReviewInboxStore(storageDirectoryURL: root)
        let saved = await final.retainedLastReadSource(for: id)
        XCTAssertEqual(saved?.text, "commit")
        let state = await final.documentState(for: id)
        XCTAssertEqual(state?.lastReadAt, time.addingTimeInterval(1))
        let history = await final.history(documentID: id)
        XCTAssertEqual(history.map(\.kind), [.markedRead(revision: "two")])
    }
}
