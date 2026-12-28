import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewInboxStoreTests: XCTestCase {
    // MARK: - Synthetic Fixture Helpers

    /// Scans a synthetic library folder into a `ReviewLibrarySnapshot` using SHA-256 content revisions
    /// and real filesystem device/inode identities.
    private func scanSyntheticSnapshot(
        for library: LibraryRecord,
        capturedAt: Date = Date()
    ) throws -> ReviewLibrarySnapshot {
        let items = try LibraryFileSystem.scanLibrary(library).get()
        let rootURL = library.rootURL
        let docs: [ReviewSnapshotDocument] = try items.map { item in
            let fileURL = try XCTUnwrap(
                LibraryFileSystem.resolveDocumentURL(relativePath: item.relativePath, in: rootURL)
            )
            let revision = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: fileURL))
            let identity = LibraryFileSystem.fileIdentity(of: fileURL)
            return ReviewSnapshotDocument(
                id: item.id,
                title: item.title,
                format: item.format,
                contentRevision: revision,
                fileSize: item.fileSize,
                modifiedAt: item.modifiedAt,
                filesystemIdentity: identity
            )
        }
        return ReviewLibrarySnapshot(
            libraryID: library.id,
            documents: docs,
            activeExclusions: library.exclusions,
            capturedAt: capturedAt
        )
    }

    private func makeDoc(
        libraryID: UUID,
        path: String,
        title: String? = nil,
        revision: String,
        size: Int64 = 128,
        identity: FilesystemIdentity? = nil
    ) -> ReviewSnapshotDocument {
        let id = DocumentID(libraryID: libraryID, relativePath: path)
        let stem = (id.fileName as NSString).deletingPathExtension
        return ReviewSnapshotDocument(
            id: id,
            title: title ?? stem,
            contentRevision: revision,
            fileSize: size,
            filesystemIdentity: identity
        )
    }

    private func snapshotFileCount(in store: ReviewInboxStore) throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path).count
    }

    // MARK: - 1. Initial Silent Baseline (Markdown & HTML + Empty Library)

    func testInitialScanEstablishesSilentBaselineForMarkdownAndHTML() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewBaseline")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let emptyLibID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let mdDoc = makeDoc(libraryID: libID, path: "notes/Plan.md", revision: "rev-md-1")
        let htmlDoc = makeDoc(libraryID: libID, path: "reports/Bench.html", revision: "rev-html-1")

        let baselineSummary = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [mdDoc, htmlDoc], capturedAt: t0)
        )

        XCTAssertTrue(baselineSummary.wasInitialBaseline)
        XCTAssertFalse(baselineSummary.reconnectedFromDisconnected)
        XCTAssertEqual(baselineSummary.baselinedDocuments, [mdDoc.id, htmlDoc.id])
        XCTAssertTrue(baselineSummary.addedDocuments.isEmpty)
        XCTAssertTrue(baselineSummary.changedDocuments.isEmpty)

        // Existing notes & HTML reports must never flood the inbox on first scan.
        let pending = await store.documents(in: libID, filter: .pending)
        XCTAssertTrue(pending.isEmpty)

        let counts = await store.counts(in: libID)
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(counts.unread, 0)
        XCTAssertEqual(counts.readPendingReview, 0)
        XCTAssertEqual(counts.reviewed, 0)
        XCTAssertEqual(counts.totalPresent, 2)

        let mdState = try await XCTUnwrapAsync(store.documentState(for: mdDoc.id))
        let htmlState = try await XCTUnwrapAsync(store.documentState(for: htmlDoc.id))
        XCTAssertEqual(mdState.origin, .baseline)
        XCTAssertEqual(mdState.status, .baseline)
        XCTAssertFalse(mdState.isPendingInInbox)
        XCTAssertEqual(mdState.format, .markdown)
        XCTAssertEqual(htmlState.origin, .baseline)
        XCTAssertEqual(htmlState.status, .baseline)
        XCTAssertEqual(htmlState.format, .html)

        // Subsequent unchanged scan keeps inbox empty.
        let secondSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [mdDoc, htmlDoc],
                capturedAt: t0.addingTimeInterval(30)
            )
        )
        XCTAssertFalse(secondSummary.wasInitialBaseline)
        XCTAssertEqual(secondSummary.unchangedCount, 2)
        let pendingAfterSecond = await store.documents(in: libID, filter: .pending)
        XCTAssertTrue(pendingAfterSecond.isEmpty)

        // Empty library baseline still marks the library baselined; filesystem additions alone
        // stay `.baseline` until explicitly or automatically submitted by an agent.
        let emptyBaseline = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: emptyLibID, documents: [], capturedAt: t0)
        )
        XCTAssertTrue(emptyBaseline.wasInitialBaseline)
        XCTAssertTrue(emptyBaseline.baselinedDocuments.isEmpty)

        let newFile = makeDoc(libraryID: emptyLibID, path: "First.md", revision: "rev-1")
        let afterAdd = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: emptyLibID,
                documents: [newFile],
                capturedAt: t0.addingTimeInterval(60)
            )
        )
        XCTAssertFalse(afterAdd.wasInitialBaseline)
        XCTAssertEqual(afterAdd.addedDocuments, [newFile.id])
        let emptyLibPendingBeforeSubmit = await store.documents(in: emptyLibID, filter: .pending)
        XCTAssertTrue(emptyLibPendingBeforeSubmit.isEmpty)
        let newFileBaselineState = try await XCTUnwrapAsync(store.documentState(for: newFile.id))
        XCTAssertEqual(newFileBaselineState.status, .baseline)
        XCTAssertFalse(newFileBaselineState.isPendingInInbox)

        let submitted = try await store.applyReviewRequest(
            documentID: newFile.id,
            expectedRevision: "rev-1",
            at: t0.addingTimeInterval(61)
        )
        guard case .requested = submitted else {
            return XCTFail("Expected .requested, got \(submitted)")
        }
        let emptyLibPending = await store.documents(in: emptyLibID, filter: .pending)
        XCTAssertEqual(emptyLibPending.map(\.id), [newFile.id])
        XCTAssertEqual(emptyLibPending.first?.status, .unread)
    }

    func testUnchangedScanKeepsSavedRecordsAndEveryRealChangeIsSaved() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewUnchanged")
        defer { try? FileManager.default.removeItem(at: storageDir) }
        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let plan = makeDoc(libraryID: libID, path: "Plan.md", revision: "plan-1")
        let notes = makeDoc(libraryID: libID, path: "Notes.md", revision: "notes-1")
        func scan(_ documents: [ReviewSnapshotDocument], after seconds: TimeInterval) async throws {
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libID, documents: documents, capturedAt: t0.addingTimeInterval(seconds)))
        }
        try await scan([plan, notes], after: 0)
        let observer = try XCTUnwrap(ReviewDatabase.open(at: store.stateFileURL, create: false))
        let baseline = try observer.dataVersion
        try await scan([plan, notes], after: 60)
        XCTAssertEqual(try observer.dataVersion, baseline)
        let seen = await store.documentState(for: plan.id)
        XCTAssertEqual(seen?.lastSeenAt, t0.addingTimeInterval(60), "This session still knows when it last saw the file.")
        let noOp = await store.persistenceWork
        XCTAssertEqual(noOp.documentsWritten, 0)
        XCTAssertEqual(noOp.commits, 0)

        let edited = makeDoc(libraryID: libID, path: "Plan.md", revision: "plan-2")
        for (step, documents) in [[edited, notes], [edited]].enumerated() {
            let before = try observer.dataVersion
            try await scan(documents, after: 120 + Double(step))
            XCTAssertNotEqual(try observer.dataVersion, before)
            let work = await store.persistenceWork
            XCTAssertEqual(work.documentsWritten, 1)
            XCTAssertEqual(work.commits, 1)
        }
        let disconnected = try observer.dataVersion
        try await store.markLibraryDisconnected(libraryID: libID)
        XCTAssertNotEqual(try observer.dataVersion, disconnected)
        try await scan([edited], after: 180)

        let reopened = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let reopenedPlan = await reopened.documentState(for: plan.id)
        let reopenedNotes = await reopened.documentState(for: notes.id)
        XCTAssertEqual(reopenedPlan?.currentRevision, "plan-2")
        XCTAssertEqual(reopenedPlan?.presence, .present, "Reconnecting is saved.")
        XCTAssertEqual(reopenedNotes?.presence, .deleted)
    }

    func testInboxCandidatesProduceTheSameInboxAsEveryPresentDocument() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewCandidates")
        defer { try? FileManager.default.removeItem(at: storageDir) }
        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = ["Quiet", "Read", "Requested", "Gone"].map { makeDoc(libraryID: libID, path: "\($0).md", revision: "\($0)-1") }
        _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libID, documents: first, capturedAt: t0))
        _ = try await store.markRead(documentID: first[1].id, expectedRevision: "Read-1", at: t0.addingTimeInterval(1))
        for document in [first[2], first[3]] {
            _ = try await store.applyReviewRequest(documentID: document.id, expectedRevision: document.contentRevision, at: t0.addingTimeInterval(2))
        }
        let next = [first[0], makeDoc(libraryID: libID, path: "Read.md", revision: "Read-2"), first[2]]
        _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libID, documents: next, capturedAt: t0.addingTimeInterval(3)))

        let all = await store.documents(in: nil, filter: .allPresent)
        let candidates = await store.inboxCandidates()
        XCTAssertEqual(candidates.map(\.id.relativePath).sorted(), ["Read.md", "Requested.md"])
        func rows(_ states: [ReviewDocumentState]) -> [ReviewInboxRowItem] {
            ReviewInboxPresentationAdapter.makeRowItems(from: states, libraryNamesByID: [libID: "Notes"])
        }
        XCTAssertEqual(rows(candidates), rows(all))
        XCTAssertEqual(rows(candidates).map(\.documentID), [first[2].id])
        let changed = Set(candidates.filter(\.hasChangesSinceLastRead).map(\.id))
        XCTAssertEqual(changed, Set(all.filter(\.hasChangesSinceLastRead).map(\.id)))
        XCTAssertEqual(changed, [first[1].id])
    }

    // MARK: - 2. Unread vs Reviewed Per Revision & Later Changes (Markdown & HTML)

    func testNewChangedUnreadReviewedAndLaterChangesLifecycleForMarkdownAndHTML() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewLifecycle")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_001_000)

        let baselineDoc = makeDoc(libraryID: libID, path: "Existing.md", revision: "base-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [baselineDoc], capturedAt: t0)
        )

        // Add new Markdown plan + standalone HTML report on disk: filesystem scan alone stays quiet.
        let planV1 = makeDoc(libraryID: libID, path: "MigrationPlan.md", revision: "plan-v1")
        let reportV1 = makeDoc(libraryID: libID, path: "Benchmark.html", revision: "html-v1")
        let addSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineDoc, planV1, reportV1],
                capturedAt: t0.addingTimeInterval(10)
            )
        )
        XCTAssertEqual(Set(addSummary.addedDocuments), [planV1.id, reportV1.id])
        let beforeSubmitCounts = await store.counts(in: libID)
        XCTAssertEqual(beforeSubmitCounts.pending, 0)

        // Submit planV1 automatically (MCP write) and reportV1 explicitly (`request_review`).
        let planSubmit = try await store.applyReviewRequest(
            documentID: planV1.id,
            expectedRevision: "plan-v1",
            at: t0.addingTimeInterval(11),
            isAutomatic: true
        )
        let reportSubmit = try await store.applyReviewRequest(
            documentID: reportV1.id,
            expectedRevision: "html-v1",
            at: t0.addingTimeInterval(12),
            isAutomatic: false
        )
        guard case .requested = planSubmit, case .requested = reportSubmit else {
            return XCTFail("Expected two new requests, got \(planSubmit) and \(reportSubmit)")
        }
        XCTAssertEqual(planSubmit.documentState?.isAutomaticSubmission, true)
        XCTAssertEqual(planSubmit.documentState?.isCurrentRevisionReviewRequested, false)
        XCTAssertEqual(planSubmit.documentState?.inboxReason, .newDocument)
        XCTAssertEqual(reportSubmit.documentState?.isAutomaticSubmission, false)
        XCTAssertEqual(reportSubmit.documentState?.isCurrentRevisionReviewRequested, true)
        XCTAssertEqual(reportSubmit.documentState?.inboxReason, .reviewRequested)

        let initialCounts = await store.counts(in: libID)
        XCTAssertEqual(initialCounts.pending, 2)
        XCTAssertEqual(initialCounts.unread, 2)
        XCTAssertEqual(initialCounts.readPendingReview, 0)

        // Reading planV1 marks it read, NOT reviewed — still pending in inbox.
        let readPlan = try await store.markRead(
            documentID: planV1.id,
            expectedRevision: "plan-v1",
            sourceText: "# Migration Plan v1\n",
            at: t0.addingTimeInterval(20)
        )
        XCTAssertTrue(readPlan.isApplied)
        XCTAssertEqual(readPlan.documentState?.status, .readPendingReview)
        XCTAssertEqual(readPlan.documentState?.isCurrentRevisionRead, true)
        XCTAssertEqual(readPlan.documentState?.isCurrentRevisionReviewed, false)
        XCTAssertEqual(readPlan.documentState?.isPendingInInbox, true)

        let afterReadCounts = await store.counts(in: libID)
        XCTAssertEqual(afterReadCounts.pending, 2)
        XCTAssertEqual(afterReadCounts.unread, 1)
        XCTAssertEqual(afterReadCounts.readPendingReview, 1)

        let reviewedPlan = try await store.markReviewed(
            documentID: planV1.id,
            expectedRevision: "plan-v1",
            at: t0.addingTimeInterval(30)
        )
        XCTAssertEqual(reviewedPlan.documentState?.status, .reviewed)
        XCTAssertEqual(reviewedPlan.documentState?.isCurrentRevisionRead, true)
        XCTAssertEqual(reviewedPlan.documentState?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(reviewedPlan.documentState?.isPendingInInbox, false)

        // Mark reportV1 reviewed WITHOUT reading first -> reviewed is tracked independently of read!
        let reviewedReport = try await store.markReviewed(
            documentID: reportV1.id,
            expectedRevision: "html-v1",
            at: t0.addingTimeInterval(35)
        )
        XCTAssertEqual(reviewedReport.documentState?.status, .reviewed)
        XCTAssertEqual(reviewedReport.documentState?.isCurrentRevisionRead, false)
        XCTAssertEqual(reviewedReport.documentState?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(reviewedReport.documentState?.isPendingInInbox, false)

        let allReviewedCounts = await store.counts(in: libID)
        XCTAssertEqual(allReviewedCounts.pending, 0)
        XCTAssertEqual(allReviewedCounts.reviewed, 2)

        // Reopen reportV1 for review -> returns to unread because it was never read.
        let unreviewedReport = try await store.markUnreviewed(
            documentID: reportV1.id,
            expectedRevision: "html-v1",
            at: t0.addingTimeInterval(40)
        )
        XCTAssertEqual(unreviewedReport.documentState?.status, .unread)
        XCTAssertEqual(unreviewedReport.documentState?.isPendingInInbox, true)

        // Reopen planV1 for review -> preserves read status as readPendingReview.
        _ = try await store.markUnreviewed(documentID: planV1.id, expectedRevision: "plan-v1", at: t0.addingTimeInterval(41))
        let planReopened = try await XCTUnwrapAsync(store.documentState(for: planV1.id))
        XCTAssertEqual(planReopened.status, .readPendingReview)

        // Re-read & re-review both before testing later changes.
        _ = try await store.markRead(documentID: planV1.id, expectedRevision: "plan-v1", sourceText: "# v1", at: t0.addingTimeInterval(45))
        _ = try await store.markReviewed(documentID: planV1.id, expectedRevision: "plan-v1", at: t0.addingTimeInterval(46))
        _ = try await store.markRead(documentID: reportV1.id, expectedRevision: "html-v1", sourceText: "<h1>v1</h1>", at: t0.addingTimeInterval(47))
        _ = try await store.markReviewed(documentID: reportV1.id, expectedRevision: "html-v1", at: t0.addingTimeInterval(48))

        // Passive disk changes to reviewed docs must NOT reopen them, while preserving diff capability.
        let planV2 = makeDoc(libraryID: libID, path: "MigrationPlan.md", revision: "plan-v2")
        let reportV2 = makeDoc(libraryID: libID, path: "Benchmark.html", revision: "html-v2")
        let changeSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineDoc, planV2, reportV2],
                capturedAt: t0.addingTimeInterval(60)
            )
        )
        XCTAssertEqual(Set(changeSummary.changedDocuments), [planV2.id, reportV2.id])

        let planV2BeforeSubmit = try await XCTUnwrapAsync(store.documentState(for: planV2.id))
        XCTAssertEqual(planV2BeforeSubmit.status, .reviewed)
        XCTAssertFalse(planV2BeforeSubmit.isPendingInInbox)
        XCTAssertTrue(planV2BeforeSubmit.isModifiedSinceSubmission)
        XCTAssertFalse(planV2BeforeSubmit.isCurrentRevisionReviewed)
        XCTAssertTrue(planV2BeforeSubmit.canDiffSinceLastRead)

        let reportV2BeforeSubmit = try await XCTUnwrapAsync(store.documentState(for: reportV2.id))
        XCTAssertEqual(reportV2BeforeSubmit.status, .reviewed)
        XCTAssertFalse(reportV2BeforeSubmit.isPendingInInbox)
        XCTAssertTrue(reportV2BeforeSubmit.isModifiedSinceSubmission)
        XCTAssertFalse(reportV2BeforeSubmit.isCurrentRevisionReviewed)
        let reportSourceBeforeSubmit = await store.retainedLastReadSource(for: reportV2.id)
        XCTAssertEqual(reportSourceBeforeSubmit?.revision, "html-v1")
        XCTAssertEqual(reportSourceBeforeSubmit?.text, "<h1>v1</h1>")

        // New agent submissions for v2 reopen both Markdown and HTML into Needs Review!
        _ = try await store.applyReviewRequest(
            documentID: planV2.id,
            expectedRevision: "plan-v2",
            at: t0.addingTimeInterval(61),
            isAutomatic: true
        )
        _ = try await store.applyReviewRequest(
            documentID: reportV2.id,
            expectedRevision: "html-v2",
            at: t0.addingTimeInterval(62),
            isAutomatic: false
        )

        let planV2State = try await XCTUnwrapAsync(store.documentState(for: planV2.id))
        let reportV2State = try await XCTUnwrapAsync(store.documentState(for: reportV2.id))
        XCTAssertEqual(planV2State.status, .unread)
        XCTAssertEqual(planV2State.inboxReason, .changed)
        XCTAssertEqual(planV2State.previousRevision, "plan-v1")
        XCTAssertEqual(planV2State.lastReadRevision, "plan-v1")
        XCTAssertEqual(planV2State.lastReviewedRevision, "plan-v1")
        XCTAssertFalse(planV2State.isCurrentRevisionRead)
        XCTAssertFalse(planV2State.isCurrentRevisionReviewed)
        XCTAssertFalse(planV2State.isModifiedSinceSubmission)
        XCTAssertTrue(planV2State.canDiffSinceLastRead)

        XCTAssertEqual(reportV2State.status, .unread)
        XCTAssertEqual(reportV2State.inboxReason, .reviewRequested)
        XCTAssertTrue(reportV2State.isCurrentRevisionReviewRequested)
        XCTAssertTrue(reportV2State.canDiffSinceLastRead)

        // Reverting plan back to "plan-v1" bytes after intervening "plan-v2" and submitting it
        // does NOT silently inherit prior review from generation 0.
        let revertSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineDoc, planV1, reportV2],
                capturedAt: t0.addingTimeInterval(90)
            )
        )
        XCTAssertEqual(revertSummary.changedDocuments, [planV1.id])
        _ = try await store.applyReviewRequest(
            documentID: planV1.id,
            expectedRevision: "plan-v1",
            at: t0.addingTimeInterval(91),
            isAutomatic: true
        )
        let revertedState = try await XCTUnwrapAsync(store.documentState(for: planV1.id))
        XCTAssertEqual(revertedState.status, .unread)
        XCTAssertFalse(revertedState.isCurrentRevisionReviewed)
        XCTAssertTrue(revertedState.isPendingInInbox)

        let htmlOnly = await store.documents(in: libID, filter: .pending, format: .html)
        let mdOnly = await store.documents(in: libID, filter: .pending, format: .markdown)
        XCTAssertEqual(htmlOnly.map(\.id), [reportV2.id])
        XCTAssertEqual(mdOnly.map(\.id), [planV1.id])
    }

    // MARK: - 3. Stale Actions Rejected Safely

    func testReviewRequiresBothDisplayedGenerationsAndAllowsMetadataEnrichment() async throws {
        let directory = try makeTempDirectory(prefix: "ReviewTarget")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ReviewInboxStore(storageDirectoryURL: directory)
        let library = UUID()
        let a = makeDoc(libraryID: library, path: "Plan.md", revision: "A")
        let b = makeDoc(libraryID: library, path: "Plan.md", revision: "B")
        func scan(_ document: ReviewSnapshotDocument) async throws {
            _ = try await store.reconcile(.init(libraryID: library, documents: [document]))
        }
        func target() async throws -> ReviewInboxTarget {
            let state = await store.documentState(for: a.id)
            return try XCTUnwrap(state).inboxTarget
        }
        func assertRejected(_ old: ReviewInboxTarget) async throws {
            let before = await store.history()
            let review = try await store.markReviewed(documentID: a.id, expected: old)
            let reopen = try await store.markUnreviewed(documentID: a.id, expected: old)
            let stale = ReviewActionRejection.staleRevision(documentID: a.id, expectedRevision: old.revision, currentRevision: old.revision)
            XCTAssertEqual(review.rejection, stale)
            XCTAssertEqual(reopen.rejection, stale)
            let after = await store.history()
            XCTAssertEqual(before, after)
        }

        try await scan(a)
        _ = try await store.applyReviewRequest(documentID: a.id, expectedRevision: "A")
        let original = try await target()
        try await scan(b)
        try await scan(a)
        let reverted = try await target()
        let stateAfterRevert = await store.documentState(for: a.id)
        XCTAssertEqual(stateAfterRevert?.currentRevision, stateAfterRevert?.lastReviewRequestedRevision)
        XCTAssertEqual(stateAfterRevert?.isModifiedSinceSubmission, true)
        XCTAssertEqual(original.submittedGeneration, reverted.submittedGeneration)
        XCTAssertNotEqual(original.revisionGeneration, reverted.revisionGeneration)
        try await assertRejected(original)

        _ = try await store.applyReviewRequest(documentID: a.id, expectedRevision: "A")
        try await assertRejected(original)
        try await scan(b)
        let edited = try await target()
        _ = try await store.applyReviewRequest(documentID: a.id, expectedRevision: "B", isAutomatic: true)
        let replacement = try await target()
        XCTAssertEqual(edited.revisionGeneration, replacement.revisionGeneration)
        XCTAssertNotEqual(edited.submittedGeneration, replacement.submittedGeneration)
        try await assertRejected(edited)

        _ = try await store.applyReviewRequest(documentID: a.id, expectedRevision: "B", metadata: .init(title: "Updated plan"))
        let reviewed = try await store.markReviewed(documentID: a.id, expected: replacement)
        XCTAssertTrue(reviewed.isApplied)
        try await assertRejected(edited)
        let state = await store.documentState(for: a.id)
        XCTAssertEqual(state?.status, .reviewed)
        XCTAssertEqual(state?.submissionMetadata?.title, "Updated plan")
    }

    func testStaleActionsRejectedForChangedRenamedDeletedExcludedDisconnectedAndUnknownDocuments() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewStale")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_002_000)

        let docA = makeDoc(libraryID: libID, path: "A.md", revision: "rev-1")
        let docB = makeDoc(libraryID: libID, path: "B.md", revision: "rev-b1")
        let docC = makeDoc(libraryID: libID, path: "archive/C.md", revision: "rev-c1")
        let docD = makeDoc(libraryID: libID, path: "D.html", revision: "rev-d1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docA, docB, docC, docD], capturedAt: t0)
        )
        // Submit A before it changes on disk so we also verify stale actions against a pending submission.
        _ = try await store.applyReviewRequest(documentID: docA.id, expectedRevision: "rev-1", at: t0.addingTimeInterval(1))

        // Change A -> rev-2, rename B -> B-renamed.md, exclude archive/C.md, delete D.html.
        let docAv2 = makeDoc(libraryID: libID, path: "A.md", revision: "rev-2")
        let docBRenamed = makeDoc(libraryID: libID, path: "B-renamed.md", revision: "rev-b1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [docAv2, docBRenamed],
                renames: [docB.id: docBRenamed.id],
                activeExclusions: ["archive"],
                capturedAt: t0.addingTimeInterval(10)
            )
        )

        let staleRead = try await store.markRead(documentID: docA.id, expectedRevision: "rev-1", sourceText: "old")
        XCTAssertEqual(staleRead, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        let staleReview = try await store.markReviewed(documentID: docA.id, expectedRevision: "rev-1")
        XCTAssertEqual(staleReview, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        let staleUnreview = try await store.markUnreviewed(documentID: docA.id, expectedRevision: "rev-1")
        XCTAssertEqual(staleUnreview, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        let staleRequest = try await store.applyReviewRequest(documentID: docA.id, expectedRevision: "rev-1")
        XCTAssertEqual(staleRequest, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        // A remains unread (modified since submission) and has no retained source from the rejected stale write.
        let aState = try await XCTUnwrapAsync(store.documentState(for: docA.id))
        XCTAssertEqual(aState.status, .unread)
        XCTAssertTrue(aState.isModifiedSinceSubmission)
        let aRetained = await store.retainedLastReadSource(for: docA.id)
        XCTAssertNil(aRetained)

        // Old DocumentID after rename returns unknownDocument.
        let staleRenamedAction = try await store.markReviewed(documentID: docB.id, expectedRevision: "rev-b1")
        XCTAssertEqual(staleRenamedAction, .rejected(.unknownDocument(docB.id)))

        // Excluded & deleted documents reject actions as unavailable.
        let excludedAction = try await store.markRead(documentID: docC.id, expectedRevision: "rev-c1")
        XCTAssertEqual(excludedAction, .rejected(.documentUnavailable(documentID: docC.id, presence: .excluded)))

        let deletedAction = try await store.markReviewed(documentID: docD.id, expectedRevision: "rev-d1")
        XCTAssertEqual(deletedAction, .rejected(.documentUnavailable(documentID: docD.id, presence: .deleted)))

        let unknownID = DocumentID(libraryID: libID, relativePath: "NeverExisted.md")
        let unknownAction = try await store.markRead(documentID: unknownID, expectedRevision: "rev-1")
        XCTAssertEqual(unknownAction, .rejected(.unknownDocument(unknownID)))

        // Disconnected library rejects actions as unavailable(.disconnected).
        try await store.markLibraryDisconnected(libraryID: libID, reason: "Volume ejected", at: t0.addingTimeInterval(20))
        let disconnectedAction = try await store.markRead(documentID: docAv2.id, expectedRevision: "rev-2")
        XCTAssertEqual(disconnectedAction, .rejected(.documentUnavailable(documentID: docAv2.id, presence: .disconnected)))
    }

    // MARK: - 4. Explicit Renames, Swaps, Chains & Rename-With-Edit

    func testExplicitRenamesSwapsChainsAndRenameWithContentChange() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewExplicitRenames")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_003_000)

        let baselineSeed = makeDoc(libraryID: libID, path: "Seed.md", revision: "seed-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [baselineSeed], capturedAt: t0)
        )

        let docA = makeDoc(libraryID: libID, path: "A.md", revision: "a-1")
        let docB = makeDoc(libraryID: libID, path: "B.md", revision: "b-1")
        let htmlDoc = makeDoc(libraryID: libID, path: "Report.html", revision: "h-1")
        let chainStart = makeDoc(libraryID: libID, path: "Chain0.md", revision: "c-1")

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineSeed, docA, docB, htmlDoc, chainStart],
                capturedAt: t0.addingTimeInterval(10)
            )
        )

        // Submit all four documents, then read & review A and htmlDoc; read B only; leave chainStart unread.
        _ = try await store.applyReviewRequest(documentID: docA.id, expectedRevision: "a-1", at: t0.addingTimeInterval(10.1))
        _ = try await store.applyReviewRequest(documentID: docB.id, expectedRevision: "b-1", at: t0.addingTimeInterval(10.2))
        _ = try await store.applyReviewRequest(documentID: htmlDoc.id, expectedRevision: "h-1", at: t0.addingTimeInterval(10.3))
        _ = try await store.applyReviewRequest(documentID: chainStart.id, expectedRevision: "c-1", at: t0.addingTimeInterval(10.4))

        _ = try await store.markRead(documentID: docA.id, expectedRevision: "a-1", sourceText: "Alpha v1", at: t0.addingTimeInterval(11))
        _ = try await store.markReviewed(documentID: docA.id, expectedRevision: "a-1", at: t0.addingTimeInterval(12))

        _ = try await store.markRead(documentID: docB.id, expectedRevision: "b-1", sourceText: "Beta v1", at: t0.addingTimeInterval(13))

        _ = try await store.markRead(documentID: htmlDoc.id, expectedRevision: "h-1", sourceText: "<h1>Report v1</h1>", at: t0.addingTimeInterval(14))
        _ = try await store.markReviewed(documentID: htmlDoc.id, expectedRevision: "h-1", at: t0.addingTimeInterval(15))

        // Swap A <-> B (unchanged content), rename+edit Report.html -> Q2Report.html (h-2),
        // and transitive chain Chain0.md -> Chain1.md -> Chain2.md.
        let swappedA = makeDoc(libraryID: libID, path: "A.md", revision: "b-1")
        let swappedB = makeDoc(libraryID: libID, path: "B.md", revision: "a-1")
        let renamedHTML = makeDoc(libraryID: libID, path: "Q2Report.html", revision: "h-2")
        let chainMidID = DocumentID(libraryID: libID, relativePath: "Chain1.md")
        let chainEnd = makeDoc(libraryID: libID, path: "Chain2.md", revision: "c-1")

        let summary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineSeed, swappedA, swappedB, renamedHTML, chainEnd],
                renames: [
                    docA.id: swappedB.id,
                    docB.id: swappedA.id,
                    htmlDoc.id: renamedHTML.id,
                    chainStart.id: chainMidID,
                    chainMidID: chainEnd.id
                ],
                capturedAt: t0.addingTimeInterval(30)
            )
        )

        XCTAssertEqual(summary.renamedDocuments.count, 4)
        XCTAssertTrue(summary.deletedDocuments.isEmpty)
        XCTAssertEqual(summary.changedDocuments, [renamedHTML.id])

        // Former A (now at B.md) stays reviewed with "Alpha v1" retained source.
        let bState = try await XCTUnwrapAsync(store.documentState(for: swappedB.id))
        XCTAssertEqual(bState.status, .reviewed)
        XCTAssertEqual(bState.renamedFrom, docA.id)
        let bSource = await store.retainedLastReadSource(for: swappedB.id)
        XCTAssertEqual(bSource?.text, "Alpha v1")
        XCTAssertEqual(bSource?.matchesCurrentRevision, true)

        // Former B (now at A.md) stays readPendingReview with "Beta v1" retained source.
        let aState = try await XCTUnwrapAsync(store.documentState(for: swappedA.id))
        XCTAssertEqual(aState.status, .readPendingReview)
        XCTAssertEqual(aState.renamedFrom, docB.id)
        let aSource = await store.retainedLastReadSource(for: swappedA.id)
        XCTAssertEqual(aSource?.text, "Beta v1")

        // Former Report.html (now Q2Report.html at h-2) stays reviewed after manual rename+edit
        // while keeping "<h1>Report v1</h1>" for diff; a new agent submission reopens it.
        let htmlState = try await XCTUnwrapAsync(store.documentState(for: renamedHTML.id))
        XCTAssertEqual(htmlState.status, .reviewed)
        XCTAssertFalse(htmlState.isPendingInInbox)
        XCTAssertTrue(htmlState.isModifiedSinceSubmission)
        XCTAssertFalse(htmlState.isCurrentRevisionReviewed)
        XCTAssertEqual(htmlState.renamedFrom, htmlDoc.id)
        XCTAssertTrue(htmlState.canDiffSinceLastRead)
        let htmlSource = await store.retainedLastReadSource(for: renamedHTML.id)
        XCTAssertEqual(htmlSource?.revision, "h-1")
        XCTAssertEqual(htmlSource?.text, "<h1>Report v1</h1>")
        XCTAssertEqual(htmlSource?.matchesCurrentRevision, false)

        // Transitive chain preserved unread status without creating a delete+add.
        let chainState = try await XCTUnwrapAsync(store.documentState(for: chainEnd.id))
        XCTAssertEqual(chainState.status, .unread)
        XCTAssertEqual(chainState.renamedFrom, chainStart.id)
        let oldChainState = await store.documentState(for: chainStart.id)
        XCTAssertNil(oldChainState)

        // Rename + brand-new file created at vacated path: neither enters inbox without a submission.
        let movedSeed = makeDoc(libraryID: libID, path: "SeedArchive.md", revision: "seed-1")
        let brandNewSeed = makeDoc(libraryID: libID, path: "Seed.md", revision: "seed-new-1")
        let moveAndReplace = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [movedSeed, brandNewSeed, swappedA, swappedB, renamedHTML, chainEnd],
                renames: [baselineSeed.id: movedSeed.id],
                capturedAt: t0.addingTimeInterval(60)
            )
        )
        XCTAssertEqual(moveAndReplace.addedDocuments, [brandNewSeed.id])
        XCTAssertEqual(moveAndReplace.renamedDocuments.map(\.to), [movedSeed.id])
        let movedSeedState = try await XCTUnwrapAsync(store.documentState(for: movedSeed.id))
        let newSeedState = try await XCTUnwrapAsync(store.documentState(for: brandNewSeed.id))
        XCTAssertEqual(movedSeedState.status, .baseline)
        XCTAssertEqual(newSeedState.status, .baseline)
        XCTAssertFalse(newSeedState.isPendingInInbox)
        XCTAssertEqual(newSeedState.origin, .addedAfterBaseline)
    }

    // MARK: - 5. Offline Renames via FilesystemIdentity, Hard-Link Safety & Atomic Saves

    func testOfflineRenamesViaFilesystemIdentityAndHardLinkSafetyAndAtomicSaves() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewOfflineRenames")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_004_000)

        let idGuide = FilesystemIdentity(systemNumber: 1, fileNumber: 101)
        let idReport = FilesystemIdentity(systemNumber: 1, fileNumber: 102)
        let idAtomic = FilesystemIdentity(systemNumber: 1, fileNumber: 103)
        let idAtomicNewInode = FilesystemIdentity(systemNumber: 1, fileNumber: 203)
        let idHardLinkShared = FilesystemIdentity(systemNumber: 1, fileNumber: 104)
        let idReplacedOld = FilesystemIdentity(systemNumber: 1, fileNumber: 105)
        let idReplacementNew = FilesystemIdentity(systemNumber: 1, fileNumber: 205)

        do {
            let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
            let seed = makeDoc(libraryID: libID, path: "Seed.md", revision: "s1")
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libID, documents: [seed], capturedAt: t0))

            let guide = makeDoc(libraryID: libID, path: "Guide.md", revision: "g-1", identity: idGuide)
            let report = makeDoc(libraryID: libID, path: "Report.html", revision: "r-1", identity: idReport)
            let atomic = makeDoc(libraryID: libID, path: "Atomic.md", revision: "at-1", identity: idAtomic)
            let link1 = makeDoc(libraryID: libID, path: "HardLink1.md", revision: "hl-1", identity: idHardLinkShared)
            let link2 = makeDoc(libraryID: libID, path: "HardLink2.md", revision: "hl-1", identity: idHardLinkShared)
            let replaced = makeDoc(libraryID: libID, path: "Slot.md", revision: "slot-1", identity: idReplacedOld)

            _ = try await store.reconcile(
                ReviewLibrarySnapshot(
                    libraryID: libID,
                    documents: [seed, guide, report, atomic, link1, link2, replaced],
                    capturedAt: t0.addingTimeInterval(10)
                )
            )

            _ = try await store.applyReviewRequest(documentID: guide.id, expectedRevision: "g-1", at: t0.addingTimeInterval(10.1))
            _ = try await store.applyReviewRequest(documentID: report.id, expectedRevision: "r-1", at: t0.addingTimeInterval(10.2))
            _ = try await store.applyReviewRequest(documentID: atomic.id, expectedRevision: "at-1", at: t0.addingTimeInterval(10.3))
            _ = try await store.applyReviewRequest(
                documentID: replaced.id,
                expectedRevision: "slot-1",
                at: t0.addingTimeInterval(10.4),
                metadata: ReviewSubmissionMetadata(title: "Slot Original", agent: "AgentSlot")
            )

            // Give each hard link private data that an ambiguous match could leak.
            let linkRequest = try await store.applyReviewRequest(
                documentID: link1.id,
                expectedRevision: "hl-1",
                at: t0.addingTimeInterval(10.5),
                metadata: ReviewSubmissionMetadata(title: "Linked request")
            )
            guard case .requested(let requestedLink) = linkRequest else {
                return XCTFail("Expected a new request, got \(linkRequest)")
            }
            XCTAssertTrue(requestedLink.isPendingInInbox)
            XCTAssertEqual(requestedLink.submissionMetadata?.title, "Linked request")
            _ = try await store.markRead(documentID: link2.id, expectedRevision: "hl-1", sourceText: "Linked text", at: t0.addingTimeInterval(10.6))
            let linkSource = await store.retainedLastReadSource(for: link2.id)
            XCTAssertEqual(linkSource?.text, "Linked text")

            _ = try await store.markRead(documentID: guide.id, expectedRevision: "g-1", sourceText: "Guide v1", at: t0.addingTimeInterval(11))
            _ = try await store.markReviewed(documentID: guide.id, expectedRevision: "g-1", at: t0.addingTimeInterval(12))

            _ = try await store.markRead(documentID: report.id, expectedRevision: "r-1", sourceText: "<html>v1</html>", at: t0.addingTimeInterval(13))
            _ = try await store.markReviewed(documentID: report.id, expectedRevision: "r-1", at: t0.addingTimeInterval(14))

            _ = try await store.markRead(documentID: atomic.id, expectedRevision: "at-1", sourceText: "Atomic v1", at: t0.addingTimeInterval(15))
            _ = try await store.markReviewed(documentID: atomic.id, expectedRevision: "at-1", at: t0.addingTimeInterval(16))

            _ = try await store.markRead(documentID: replaced.id, expectedRevision: "slot-1", sourceText: "Slot original", at: t0.addingTimeInterval(17))
            _ = try await store.markReviewed(documentID: replaced.id, expectedRevision: "slot-1", at: t0.addingTimeInterval(18))
        }

        // Simulate app restart — fresh ReviewInboxStore loads durable state from disk.
        let restarted = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let seed = makeDoc(libraryID: libID, path: "Seed.md", revision: "s1")

        // Offline operations (renames dict is EMPTY):
        // 1. Pure offline rename: Guide.md -> docs/Guide.md (same inode, same revision)
        let movedGuide = makeDoc(libraryID: libID, path: "docs/Guide.md", revision: "g-1", identity: idGuide)
        // 2. Offline rename + edit: Report.html -> reports/Q3.html (same inode, rev r-2)
        let movedEditedReport = makeDoc(libraryID: libID, path: "reports/Q3.html", revision: "r-2", identity: idReport)
        // 3. Atomic save on Atomic.md: inode changes 103 -> 203, rev at-2 (NOT a rename!)
        let atomicSaved = makeDoc(libraryID: libID, path: "Atomic.md", revision: "at-2", identity: idAtomicNewInode)
        // 4. Hard-link ambiguity: both HardLink1.md and HardLink2.md disappear, one new path HardLink3.md appears with shared inode -> must NOT guess!
        let hardLink3 = makeDoc(libraryID: libID, path: "HardLink3.md", revision: "hl-1", identity: idHardLinkShared)
        // 5. Move Slot.md -> OldSlot.md (inode 105) AND create brand-new Slot.md (inode 205)
        let movedSlot = makeDoc(libraryID: libID, path: "OldSlot.md", revision: "slot-1", identity: idReplacedOld)
        let newSlot = makeDoc(libraryID: libID, path: "Slot.md", revision: "slot-brand-new", identity: idReplacementNew)

        let summary = try await restarted.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [seed, movedGuide, movedEditedReport, atomicSaved, hardLink3, movedSlot, newSlot],
                renames: [:],
                capturedAt: t0.addingTimeInterval(100)
            )
        )

        // Verify offline renames matched uniquely by FilesystemIdentity.
        let renameByTarget = Dictionary(uniqueKeysWithValues: summary.renamedDocuments.map { ($0.to, $0) })
        XCTAssertEqual(renameByTarget.count, 3)
        XCTAssertEqual(
            renameByTarget[movedGuide.id],
            ReviewRenamedDocument(
                from: DocumentID(libraryID: libID, relativePath: "Guide.md"),
                to: movedGuide.id,
                matchedByFilesystemIdentity: true,
                contentChanged: false
            )
        )
        XCTAssertEqual(
            renameByTarget[movedEditedReport.id],
            ReviewRenamedDocument(
                from: DocumentID(libraryID: libID, relativePath: "Report.html"),
                to: movedEditedReport.id,
                matchedByFilesystemIdentity: true,
                contentChanged: true
            )
        )
        XCTAssertEqual(
            renameByTarget[movedSlot.id],
            ReviewRenamedDocument(
                from: DocumentID(libraryID: libID, relativePath: "Slot.md"),
                to: movedSlot.id,
                matchedByFilesystemIdentity: true,
                contentChanged: false
            )
        )

        // Pure offline rename kept reviewed status & retained source.
        let guideState = try await XCTUnwrapAsync(restarted.documentState(for: movedGuide.id))
        XCTAssertEqual(guideState.status, .reviewed)
        let movedGuideSource = await restarted.retainedLastReadSource(for: movedGuide.id)
        XCTAssertEqual(movedGuideSource?.text, "Guide v1")

        // Offline rename + manual edit does NOT reopen a reviewed item, while retaining pre-rename last-read source for diff!
        let reportState = try await XCTUnwrapAsync(restarted.documentState(for: movedEditedReport.id))
        XCTAssertEqual(reportState.status, .reviewed)
        XCTAssertFalse(reportState.isPendingInInbox)
        XCTAssertTrue(reportState.isModifiedSinceSubmission)
        XCTAssertFalse(reportState.isCurrentRevisionReviewed)
        XCTAssertTrue(reportState.canDiffSinceLastRead)
        let reportRetained = await restarted.retainedLastReadSource(for: movedEditedReport.id)
        XCTAssertEqual(reportRetained?.text, "<html>v1</html>")
        XCTAssertEqual(reportRetained?.revision, "r-1")

        // Atomic save was handled in-place (not renamed), updated inode, did not reopen reviewed item, kept last-read source.
        XCTAssertTrue(summary.changedDocuments.contains(atomicSaved.id))
        let atomicState = try await XCTUnwrapAsync(restarted.documentState(for: atomicSaved.id))
        XCTAssertNil(atomicState.renamedFrom)
        XCTAssertEqual(atomicState.filesystemIdentity, idAtomicNewInode)
        XCTAssertEqual(atomicState.status, .reviewed)
        XCTAssertTrue(atomicState.isModifiedSinceSubmission)
        let atomicRetained = await restarted.retainedLastReadSource(for: atomicSaved.id)
        XCTAssertEqual(atomicRetained?.text, "Atomic v1")

        // Hard-link ambiguity did NOT merge; both old paths became deleted and HardLink3.md was added fresh (baseline).
        XCTAssertTrue(summary.addedDocuments.contains(hardLink3.id))
        XCTAssertEqual(
            Set(summary.deletedDocuments),
            [
                DocumentID(libraryID: libID, relativePath: "HardLink1.md"),
                DocumentID(libraryID: libID, relativePath: "HardLink2.md")
            ]
        )
        let hardLinkState = try await XCTUnwrapAsync(restarted.documentState(for: hardLink3.id))
        XCTAssertEqual(hardLinkState.origin, .addedAfterBaseline)
        XCTAssertEqual(hardLinkState.status, .baseline)
        XCTAssertNil(hardLinkState.submittedGeneration)
        XCTAssertNil(hardLinkState.submissionMetadata)
        XCTAssertNil(hardLinkState.lastReadRevision)
        XCTAssertNil(hardLinkState.retainedReadSource)
        XCTAssertNil(hardLinkState.renamedFrom)

        // Moved Slot.md preserved reviewed state & metadata while brand-new Slot.md stayed baseline with zero leaked metadata!
        let movedSlotState = try await XCTUnwrapAsync(restarted.documentState(for: movedSlot.id))
        let newSlotState = try await XCTUnwrapAsync(restarted.documentState(for: newSlot.id))
        XCTAssertEqual(movedSlotState.status, .reviewed)
        XCTAssertEqual(movedSlotState.submissionMetadata?.title, "Slot Original")
        XCTAssertEqual(newSlotState.status, .baseline)
        XCTAssertFalse(newSlotState.isPendingInInbox)
        XCTAssertNil(newSlotState.submissionMetadata)
        XCTAssertFalse(newSlotState.isModifiedSinceSubmission)
        XCTAssertEqual(newSlotState.origin, .addedAfterBaseline)
        XCTAssertEqual(newSlotState.filesystemIdentity, idReplacementNew)
    }

    // MARK: - 6. Deleted, Recreated, Excluded & Un-excluded Documents

    func testDeletedExcludedAndRestoredDocuments() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewDeleteExclude")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_005_000)

        let keep = makeDoc(libraryID: libID, path: "Keep.md", revision: "k-1")
        let toDelete = makeDoc(libraryID: libID, path: "Temp.md", revision: "d-1")
        let archivedBase = makeDoc(libraryID: libID, path: "archive/OldNote.md", revision: "a-1")
        let generatedDoc = makeDoc(libraryID: libID, path: "docs/generated/Report.html", revision: "g-1")
        let draftDoc = makeDoc(libraryID: libID, path: "notes/Idea.draft.md", revision: "dr-1")
        let explicitExcluded = makeDoc(libraryID: libID, path: "Secret.md", revision: "s-1")

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep, toDelete, archivedBase, generatedDoc, draftDoc, explicitExcluded],
                capturedAt: t0
            )
        )

        // Submit, read & review Temp.md and generatedDoc (after an edit) so we can check retained source & metadata behavior.
        let toDeleteV2 = makeDoc(libraryID: libID, path: "Temp.md", revision: "d-2")
        let generatedV2 = makeDoc(libraryID: libID, path: "docs/generated/Report.html", revision: "g-2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep, toDeleteV2, archivedBase, generatedV2, draftDoc, explicitExcluded],
                capturedAt: t0.addingTimeInterval(10)
            )
        )
        _ = try await store.applyReviewRequest(
            documentID: toDeleteV2.id,
            expectedRevision: "d-2",
            at: t0.addingTimeInterval(10.5),
            metadata: ReviewSubmissionMetadata(title: "Old Temp", message: "Must not leak")
        )
        _ = try await store.applyReviewRequest(
            documentID: generatedV2.id,
            expectedRevision: "g-2",
            at: t0.addingTimeInterval(10.6)
        )
        _ = try await store.markRead(documentID: toDeleteV2.id, expectedRevision: "d-2", sourceText: "Temp v2", at: t0.addingTimeInterval(11))
        _ = try await store.markReviewed(documentID: toDeleteV2.id, expectedRevision: "d-2", at: t0.addingTimeInterval(12))
        _ = try await store.markRead(documentID: generatedV2.id, expectedRevision: "g-2", sourceText: "<p>Gen v2</p>", at: t0.addingTimeInterval(13))
        _ = try await store.markReviewed(documentID: generatedV2.id, expectedRevision: "g-2", at: t0.addingTimeInterval(14))

        let seededTemp = try await XCTUnwrapAsync(store.documentState(for: toDeleteV2.id))
        let seededTempSource = await store.retainedLastReadSource(for: toDeleteV2.id)
        XCTAssertEqual(seededTemp.currentRevision, "d-2")
        XCTAssertEqual(seededTemp.submissionMetadata, ReviewSubmissionMetadata(title: "Old Temp", message: "Must not leak"))
        XCTAssertTrue(seededTemp.isCurrentRevisionRead)
        XCTAssertTrue(seededTemp.isCurrentRevisionReviewed)
        XCTAssertEqual(seededTempSource?.text, "Temp v2")

        // Delete Temp.md and exclude the 4 excluded docs via both activeExclusions and excludedDocumentIDs.
        let dropSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep],
                excludedDocumentIDs: [explicitExcluded.id],
                activeExclusions: ["archive", "docs/generated", "*.draft.md"],
                capturedAt: t0.addingTimeInterval(20)
            )
        )

        XCTAssertEqual(dropSummary.deletedDocuments, [toDeleteV2.id])
        XCTAssertEqual(
            Set(dropSummary.excludedDocuments),
            [archivedBase.id, generatedV2.id, draftDoc.id, explicitExcluded.id]
        )

        let deletedState = try await XCTUnwrapAsync(store.documentState(for: toDeleteV2.id))
        XCTAssertEqual(deletedState.presence, .deleted)
        XCTAssertFalse(deletedState.isPendingInInbox)
        XCTAssertNil(deletedState.submissionMetadata)
        XCTAssertNil(deletedState.retainedReadSource)
        XCTAssertEqual(deletedState.retainedSourceUnavailableReason, .documentUnavailable(.deleted))

        let excludedGenState = try await XCTUnwrapAsync(store.documentState(for: generatedV2.id))
        XCTAssertEqual(excludedGenState.presence, .excluded)
        XCTAssertFalse(excludedGenState.isPendingInInbox)

        // Recreate Temp.md with the EXACT same revision "d-2" -> stays .baseline with ZERO leaked metadata!
        // Un-exclude archive/OldNote.md unchanged -> stays .baseline (no inbox flood!).
        // Un-exclude docs/generated/Report.html with new revision "g-3" -> stays .reviewed (manual edit doesn't reopen) with "g-2" retained source intact!
        let generatedV3 = makeDoc(libraryID: libID, path: "docs/generated/Report.html", revision: "g-3")
        let restoreSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep, toDeleteV2, archivedBase, generatedV3],
                excludedDocumentIDs: [explicitExcluded.id],
                activeExclusions: ["*.draft.md"],
                capturedAt: t0.addingTimeInterval(40)
            )
        )

        XCTAssertEqual(restoreSummary.addedDocuments, [toDeleteV2.id])
        XCTAssertEqual(Set(restoreSummary.restoredDocuments), [archivedBase.id, generatedV3.id])
        XCTAssertEqual(restoreSummary.changedDocuments, [generatedV3.id])

        let recreatedState = try await XCTUnwrapAsync(store.documentState(for: toDeleteV2.id))
        XCTAssertEqual(recreatedState.presence, .present)
        XCTAssertEqual(recreatedState.status, .baseline)
        XCTAssertNil(recreatedState.inboxReason)
        XCTAssertNil(recreatedState.submissionMetadata)
        XCTAssertFalse(recreatedState.isPendingInInbox)
        XCTAssertFalse(recreatedState.isModifiedSinceSubmission)
        XCTAssertNil(recreatedState.lastReadRevision)
        XCTAssertNil(recreatedState.lastReadAt)
        XCTAssertNil(recreatedState.lastReviewedRevision)
        XCTAssertNil(recreatedState.lastReviewedAt)
        XCTAssertFalse(recreatedState.isCurrentRevisionRead)
        XCTAssertFalse(recreatedState.hasChangesSinceLastRead)
        XCTAssertFalse(recreatedState.isCurrentRevisionReviewed)

        let unexcludedBaseline = try await XCTUnwrapAsync(store.documentState(for: archivedBase.id))
        XCTAssertEqual(unexcludedBaseline.presence, .present)
        XCTAssertEqual(unexcludedBaseline.status, .baseline)
        XCTAssertFalse(unexcludedBaseline.isPendingInInbox)

        let unexcludedChanged = try await XCTUnwrapAsync(store.documentState(for: generatedV3.id))
        XCTAssertEqual(unexcludedChanged.presence, .present)
        XCTAssertEqual(unexcludedChanged.status, .reviewed)
        XCTAssertFalse(unexcludedChanged.isPendingInInbox)
        XCTAssertTrue(unexcludedChanged.isModifiedSinceSubmission)
        XCTAssertTrue(unexcludedChanged.canDiffSinceLastRead)
        let unexcludedSource = await store.retainedLastReadSource(for: generatedV3.id)
        XCTAssertEqual(unexcludedSource?.text, "<p>Gen v2</p>")
    }

    // MARK: - 7. Disconnected Library & Reconnect

    func testDisconnectedLibraryPreservesStateAndReconnectDetectsChangesWithoutFlooding() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewDisconnect")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let unbaselinedLibID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_006_000)

        let idRenamed = FilesystemIdentity(systemNumber: 2, fileNumber: 500)
        let baseUnchanged = makeDoc(libraryID: libID, path: "Base.md", revision: "b-1")
        let baseModified = makeDoc(libraryID: libID, path: "EditedWhileOffline.md", revision: "e-1")
        let baseDeleted = makeDoc(libraryID: libID, path: "GoneWhileOffline.md", revision: "del-1")
        let baseRenamed = makeDoc(libraryID: libID, path: "MoveMe.md", revision: "m-1", identity: idRenamed)

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baseUnchanged, baseModified, baseDeleted, baseRenamed],
                capturedAt: t0
            )
        )

        // Read baseModified before disconnect so we have a last-read source for diff on reconnect.
        _ = try await store.markRead(
            documentID: baseModified.id,
            expectedRevision: "e-1",
            sourceText: "Before disconnect",
            at: t0.addingTimeInterval(5)
        )

        // Add and submit one unread post-baseline doc before disconnect.
        let pendingBeforeDisconnect = makeDoc(libraryID: libID, path: "Pending.html", revision: "p-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baseUnchanged, baseModified, baseDeleted, baseRenamed, pendingBeforeDisconnect],
                capturedAt: t0.addingTimeInterval(10)
            )
        )
        _ = try await store.applyReviewRequest(
            documentID: pendingBeforeDisconnect.id,
            expectedRevision: "p-1",
            at: t0.addingTimeInterval(11)
        )
        let preDisconnectCounts = await store.counts(in: libID)
        XCTAssertEqual(preDisconnectCounts.pending, 1)
        let pendingBefore = await store.documents(in: libID, filter: .pending)
        XCTAssertEqual(pendingBefore.map(\.id), [pendingBeforeDisconnect.id])
        XCTAssertEqual(pendingBefore.first?.status, .unread)
        XCTAssertNil(pendingBefore.first?.lastReadRevision)

        try await store.markLibraryDisconnected(
            libraryID: libID,
            reason: "External drive not mounted",
            at: t0.addingTimeInterval(20)
        )

        let disconnectedLibState = try await XCTUnwrapAsync(store.libraryState(for: libID))
        XCTAssertFalse(disconnectedLibState.connectionState.isConnected)
        XCTAssertEqual(disconnectedLibState.presentDocumentCount, 0)
        XCTAssertEqual(disconnectedLibState.pendingInboxCount, 0)
        XCTAssertEqual(disconnectedLibState.retainedSourceCount, 1)

        let disconnectedCounts = await store.counts(in: libID)
        XCTAssertEqual(disconnectedCounts.pending, 0)
        XCTAssertEqual(disconnectedCounts.disconnected, 5)

        // Reconnect with full scan:
        // - baseUnchanged unchanged -> stays baseline
        // - pendingBeforeDisconnect unchanged -> returns as unread
        // - baseModified changed -> stays baseline with retained "Before disconnect" source
        // - baseRenamed moved offline -> matched by FilesystemIdentity, stays baseline
        // - baseDeleted missing -> transitions to .deleted
        // - newWhileOffline added -> stays baseline out of inbox
        let editedV2 = makeDoc(libraryID: libID, path: "EditedWhileOffline.md", revision: "e-2")
        let movedTarget = makeDoc(libraryID: libID, path: "Moved.md", revision: "m-1", identity: idRenamed)
        let newWhileOffline = makeDoc(libraryID: libID, path: "AddedOffline.html", revision: "new-1")

        let reconnectSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baseUnchanged, editedV2, movedTarget, pendingBeforeDisconnect, newWhileOffline],
                capturedAt: t0.addingTimeInterval(60)
            )
        )

        XCTAssertTrue(reconnectSummary.reconnectedFromDisconnected)
        XCTAssertFalse(reconnectSummary.wasInitialBaseline)
        XCTAssertEqual(reconnectSummary.addedDocuments, [newWhileOffline.id])
        XCTAssertEqual(reconnectSummary.changedDocuments, [editedV2.id])
        XCTAssertEqual(reconnectSummary.deletedDocuments, [baseDeleted.id])
        XCTAssertEqual(reconnectSummary.renamedDocuments.map(\.to), [movedTarget.id])
        XCTAssertEqual(reconnectSummary.unchangedCount, 2)

        let pendingAfterReconnect = await store.documents(in: libID, filter: .pending)
        XCTAssertEqual(pendingAfterReconnect.map(\.id), [pendingBeforeDisconnect.id])
        XCTAssertEqual(pendingAfterReconnect.first?.status, .unread)
        XCTAssertNil(pendingAfterReconnect.first?.lastReadRevision)
        let editedRetained = await store.retainedLastReadSource(for: editedV2.id)
        XCTAssertEqual(editedRetained?.text, "Before disconnect")
        let editedState = try await XCTUnwrapAsync(store.documentState(for: editedV2.id))
        XCTAssertEqual(editedState.status, .baseline)
        XCTAssertTrue(editedState.canDiffSinceLastRead)
        let addedOfflineState = try await XCTUnwrapAsync(store.documentState(for: newWhileOffline.id))
        XCTAssertEqual(addedOfflineState.status, .baseline)
        let baseUnchangedState = await store.documentState(for: baseUnchanged.id)
        XCTAssertEqual(baseUnchangedState?.status, .baseline)
        let movedTargetState = await store.documentState(for: movedTarget.id)
        XCTAssertEqual(movedTargetState?.status, .baseline)

        // Disconnecting an unbaselined library still establishes a silent baseline when first scanned.
        try await store.markLibraryDisconnected(libraryID: unbaselinedLibID, reason: "Missing on launch", at: t0)
        let unbaselinedDoc = makeDoc(libraryID: unbaselinedLibID, path: "ExistingNote.md", revision: "u-1")
        let firstConnectSummary = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: unbaselinedLibID, documents: [unbaselinedDoc], capturedAt: t0.addingTimeInterval(5))
        )
        XCTAssertTrue(firstConnectSummary.wasInitialBaseline)
        XCTAssertTrue(firstConnectSummary.reconnectedFromDisconnected)
        let unbaselinedCounts = await store.counts(in: unbaselinedLibID)
        XCTAssertEqual(unbaselinedCounts.pending, 0)
    }

    // MARK: - 8. Bounded Last-Read Source Retention, Eviction & Clearing

    func testBoundedLastReadSourceRetentionSeparateFromLatestRevisionAndEvictionAndClearing() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewRetention")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let policy = ReviewRetentionPolicy(
            maxBytesPerDocument: 50,
            maxTotalBytes: 80,
            maxSnapshotCount: 2,
            maxHistoryEvents: 100,
            maxSnapshotAge: 3_600
        )
        let store = try ReviewInboxStore(storageDirectoryURL: storageDir, retentionPolicy: policy)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_007_000)

        let doc1 = makeDoc(libraryID: libID, path: "Doc1.md", revision: "1-v1")
        let doc2 = makeDoc(libraryID: libID, path: "Doc2.md", revision: "2-v1")
        let doc3 = makeDoc(libraryID: libID, path: "Doc3.md", revision: "3-v1")
        let bigDoc = makeDoc(libraryID: libID, path: "Big.md", revision: "big-v1")

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1, doc2, doc3, bigDoc], capturedAt: t0)
        )

        // Read doc1 at v1 -> retain 30-byte source.
        let v1Text = String(repeating: "a", count: 30)
        _ = try await store.markRead(documentID: doc1.id, expectedRevision: "1-v1", sourceText: v1Text, at: t0.addingTimeInterval(1))

        // Reconcile doc1 to v2, then v3 WITHOUT re-reading -> retained source MUST stay pinned to v1!
        let doc1v2 = makeDoc(libraryID: libID, path: "Doc1.md", revision: "1-v2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1v2, doc2, doc3, bigDoc], capturedAt: t0.addingTimeInterval(2))
        )
        let doc1v3 = makeDoc(libraryID: libID, path: "Doc1.md", revision: "1-v3")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1v3, doc2, doc3, bigDoc], capturedAt: t0.addingTimeInterval(3))
        )

        let retainedV1 = try await XCTUnwrapAsync(store.retainedLastReadSource(for: doc1.id))
        XCTAssertEqual(retainedV1.revision, "1-v1")
        XCTAssertEqual(retainedV1.text, v1Text)
        XCTAssertFalse(retainedV1.matchesCurrentRevision)

        // Reading doc1 at v3 replaces the v1 file on disk and deletes the old snapshot file.
        let v3Text = String(repeating: "b", count: 35)
        _ = try await store.markRead(documentID: doc1.id, expectedRevision: "1-v3", sourceText: v3Text, at: t0.addingTimeInterval(4))
        let retainedV3 = try await XCTUnwrapAsync(store.retainedLastReadSource(for: doc1.id))
        XCTAssertEqual(retainedV3.revision, "1-v3")
        XCTAssertEqual(retainedV3.text, v3Text)
        XCTAssertTrue(retainedV3.matchesCurrentRevision)
        XCTAssertEqual(try snapshotFileCount(in: store), 1)

        // Oversized document (> 50 bytes) still marks read, records .exceedsPerDocumentLimit, and does NOT evict doc1.
        let oversizedText = String(repeating: "x", count: 60)
        let bigRead = try await store.markRead(documentID: bigDoc.id, expectedRevision: "big-v1", sourceText: oversizedText, at: t0.addingTimeInterval(5))
        XCTAssertTrue(bigRead.isApplied)
        XCTAssertEqual(bigRead.documentState?.isCurrentRevisionRead, true)
        XCTAssertNil(bigRead.documentState?.retainedReadSource)
        XCTAssertEqual(
            bigRead.documentState?.retainedSourceUnavailableReason,
            .exceedsPerDocumentLimit(actualBytes: 60, limitBytes: 50)
        )
        let doc1AfterBig = await store.retainedLastReadSource(for: doc1.id)
        XCTAssertNotNil(doc1AfterBig)

        // Read doc2 (35 bytes) -> total 70 <= 80, count 2 <= 2.
        let doc2Text = String(repeating: "c", count: 35)
        _ = try await store.markRead(documentID: doc2.id, expectedRevision: "2-v1", sourceText: doc2Text, at: t0.addingTimeInterval(6))
        let stateAfterDoc2 = try await XCTUnwrapAsync(store.libraryState(for: libID))
        XCTAssertEqual(stateAfterDoc2.retainedSourceCount, 2)
        XCTAssertEqual(stateAfterDoc2.retainedSourceBytes, 70)
        XCTAssertEqual(try snapshotFileCount(in: store), 2)

        // Read doc3 (30 bytes) -> exceeds both count (3 > 2) and totalBytes (100 > 80) -> evicts oldest (doc1)!
        let doc3Text = String(repeating: "d", count: 30)
        _ = try await store.markRead(documentID: doc3.id, expectedRevision: "3-v1", sourceText: doc3Text, at: t0.addingTimeInterval(7))

        let stateAfterDoc3 = try await XCTUnwrapAsync(store.libraryState(for: libID))
        XCTAssertEqual(stateAfterDoc3.retainedSourceCount, 2)
        XCTAssertEqual(stateAfterDoc3.retainedSourceBytes, 65)
        XCTAssertEqual(try snapshotFileCount(in: store), 2)

        let doc1EvictedSource = await store.retainedLastReadSource(for: doc1.id)
        XCTAssertNil(doc1EvictedSource)
        let doc1AfterEviction = try await XCTUnwrapAsync(store.documentState(for: doc1.id))
        XCTAssertEqual(doc1AfterEviction.retainedSourceUnavailableReason, .evictedForBudget)
        XCTAssertEqual(doc1AfterEviction.lastReadRevision, "1-v3") // Read state preserved!
        let doc2StillPresent = await store.retainedLastReadSource(for: doc2.id)
        let doc3StillPresent = await store.retainedLastReadSource(for: doc3.id)
        XCTAssertNotNil(doc2StillPresent)
        XCTAssertNotNil(doc3StillPresent)

        // Reading doc2 at a newer revision WITHOUT sourceText clears older revision's snapshot so it is never misattributed.
        let doc2v2 = makeDoc(libraryID: libID, path: "Doc2.md", revision: "2-v2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1v3, doc2v2, doc3, bigDoc], capturedAt: t0.addingTimeInterval(8))
        )
        _ = try await store.markRead(documentID: doc2v2.id, expectedRevision: "2-v2", sourceText: nil, at: t0.addingTimeInterval(9))
        let doc2ClearedSource = await store.retainedLastReadSource(for: doc2v2.id)
        XCTAssertNil(doc2ClearedSource)
        XCTAssertEqual(try snapshotFileCount(in: store), 1)

        let attachedRead = try await store.markRead(documentID: doc2v2.id, expectedRevision: "2-v2", sourceText: "doc2 v2 body", at: t0.addingTimeInterval(10))
        XCTAssertTrue(attachedRead.isApplied)
        let doc2Attached = await store.retainedLastReadSource(for: doc2v2.id)
        XCTAssertEqual(doc2Attached?.text, "doc2 v2 body")

        // Explicit clearRetainedSources clears snapshot files while keeping read/review status intact.
        try await store.clearRetainedSources(forLibraryID: libID)
        let stateAfterClear = try await XCTUnwrapAsync(store.libraryState(for: libID))
        XCTAssertEqual(stateAfterClear.retainedSourceCount, 0)
        XCTAssertEqual(try snapshotFileCount(in: store), 0)
        let doc2AfterClear = await store.documentState(for: doc2v2.id)
        XCTAssertEqual(doc2AfterClear?.lastReadRevision, "2-v2")
        XCTAssertEqual(doc2AfterClear?.retainedSourceUnavailableReason, .clearedByUser)

        // Age expiry test (> 3600 seconds later).
        _ = try await store.markRead(documentID: doc2v2.id, expectedRevision: "2-v2", sourceText: "fresh", at: t0.addingTimeInterval(100))
        let stateBeforeExpiry = try await XCTUnwrapAsync(store.libraryState(for: libID))
        XCTAssertEqual(stateBeforeExpiry.retainedSourceCount, 1)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [doc1v3, doc2v2, doc3, bigDoc],
                capturedAt: t0.addingTimeInterval(4_000)
            )
        )
        let stateAfterExpiry = try await XCTUnwrapAsync(store.libraryState(for: libID))
        XCTAssertEqual(stateAfterExpiry.retainedSourceCount, 0)
        let doc2AfterExpiry = await store.documentState(for: doc2v2.id)
        XCTAssertEqual(doc2AfterExpiry?.retainedSourceUnavailableReason, .expired)
    }

    func testClearingOneLibraryKeepsReceiptsHistoryAndTheOtherLibrarysSource() async throws {
        let storageDir = try makeAutoCleaningTempDirectory(prefix: "ReviewClearLibrary")
        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let t0 = Date(timeIntervalSince1970: 1_700_007_500)
        let a = makeDoc(libraryID: UUID(), path: "Plan.md", revision: "a-1")
        let b = makeDoc(libraryID: UUID(), path: "Plan.md", revision: "b-1")
        for doc in [a, b] {
            try await store.reconcile(ReviewLibrarySnapshot(libraryID: doc.id.libraryID, documents: [doc], capturedAt: t0))
            let request = try await store.applyReviewRequest(documentID: doc.id, expectedRevision: doc.contentRevision, at: t0.addingTimeInterval(1))
            guard case .requested = request else { return XCTFail("Expected a new request, got \(request)") }
            let read = try await store.markRead(
                documentID: doc.id, expectedRevision: doc.contentRevision,
                sourceText: doc.contentRevision, at: t0.addingTimeInterval(2)
            )
            let reviewed = try await store.markReviewed(documentID: doc.id, expectedRevision: doc.contentRevision, at: t0.addingTimeInterval(3))
            XCTAssertTrue(read.isApplied)
            XCTAssertTrue(reviewed.isApplied)
        }
        for current in [store, try ReviewInboxStore(storageDirectoryURL: storageDir)] {
            for doc in [a, b] {
                let events = await current.history(documentID: doc.id)
                XCTAssertEqual(events.map(\.kind), [
                    .markedReviewed(revision: doc.contentRevision),
                    .markedRead(revision: doc.contentRevision),
                    .reviewRequested(revision: doc.contentRevision)
                ])
                XCTAssertEqual(events.map(\.timestamp), [3, 2, 1].map { t0.addingTimeInterval($0) })
            }
        }
        let history = await store.history()
        let otherState = await store.documentState(for: b.id)
        XCTAssertEqual(try snapshotFileCount(in: store), 2)

        try await store.clearRetainedSources(forLibraryID: a.id.libraryID)
        XCTAssertEqual(try snapshotFileCount(in: store), 1)
        for current in [store, try ReviewInboxStore(storageDirectoryURL: storageDir)] {
            let cleared = try await XCTUnwrapAsync(current.documentState(for: a.id))
            let clearedSource = await current.retainedLastReadSource(for: a.id)
            XCTAssertNil(clearedSource)
            XCTAssertEqual(cleared.retainedSourceUnavailableReason, .clearedByUser)
            XCTAssertEqual(cleared.lastReadAt, t0.addingTimeInterval(2))
            XCTAssertEqual(cleared.lastReviewedAt, t0.addingTimeInterval(3))
            XCTAssertTrue(cleared.isCurrentRevisionRead)
            XCTAssertTrue(cleared.isCurrentRevisionReviewed)
            XCTAssertEqual(cleared.status, .reviewed)
            let kept = await current.documentState(for: b.id)
            let keptSource = await current.retainedLastReadSource(for: b.id)
            let currentHistory = await current.history()
            XCTAssertEqual(kept, otherState)
            XCTAssertEqual(keptSource?.text, "b-1")
            XCTAssertEqual(currentHistory, history)
        }
    }

    // MARK: - 9. Persistence Across Restart, Changed While Closed, Search Index Loss & Zero Library Writes

    func testPersistenceRestartChangedWhileClosedIndexLossAndZeroUserLibraryWrites() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewPersistenceE2E")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let userLibraryRoot = workspace.appendingPathComponent("UserNotes", isDirectory: true)
        let appSupportRoot = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        let stateParent = appSupportRoot.appendingPathComponent("NeonInk", isDirectory: true)
        let persistence = PersistenceStore(fileURL: stateParent.appendingPathComponent("state.json"))
        let reviewStorageDir = persistence.reviewStorageDirectoryURL
        let searchIndexURL = persistence.searchDatabaseURL
        XCTAssertEqual(reviewStorageDir.path, stateParent.appendingPathComponent("Review").standardizedFileURL.path)

        try FileManager.default.createDirectory(at: userLibraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateParent, withIntermediateDirectories: true)
        do { _ = try SearchIndex(databaseURL: searchIndexURL) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: searchIndexURL.path))

        _ = try writeUTF8("# Handbook\n\nOriginal baseline content.\n", to: "Handbook.md", in: userLibraryRoot)
        _ = try writeUTF8("# Rename Me\n\nStable notes.\n", to: "Draft.md", in: userLibraryRoot)
        _ = try writeUTF8("# Delete Me\n\nTemporary note.\n", to: "Scratch.md", in: userLibraryRoot)
        _ = try writeUTF8("<html><body><h1>Q1</h1></body></html>", to: "reports/Q1.html", in: userLibraryRoot)

        let library = LibraryRecord(displayName: "UserNotes", rootPath: userLibraryRoot.path)
        let inventoryBeforeSession1 = try snapshotDirectoryInventory(at: userLibraryRoot)

        let t0 = Date(timeIntervalSince1970: 1_700_008_000)

        // Session 1: Baseline, read Handbook.md & Draft.md, review Draft.md, verify zero writes to userLibraryRoot.
        let snapshotsDirectory: URL
        do {
            let store1 = try ReviewInboxStore(storageDirectoryURL: reviewStorageDir)
            snapshotsDirectory = store1.snapshotsDirectoryURL
            XCTAssertFalse(LibraryFileSystem.pathComponentsContain(root: userLibraryRoot, candidate: store1.storageDirectoryURL))

            let initialSnapshot = try scanSyntheticSnapshot(for: library, capturedAt: t0)
            let baselineSummary = try await store1.reconcile(initialSnapshot)
            XCTAssertTrue(baselineSummary.wasInitialBaseline)
            let session1Counts = await store1.counts(in: library.id)
            XCTAssertEqual(session1Counts.pending, 0)

            let handbookID = DocumentID(libraryID: library.id, relativePath: "Handbook.md")
            let handbookRev = try XCTUnwrap(initialSnapshot.documents.first { $0.id == handbookID }?.contentRevision)
            _ = try await store1.markRead(
                documentID: handbookID,
                expectedRevision: handbookRev,
                sourceText: "# Handbook\n\nOriginal baseline content.\n",
                at: t0.addingTimeInterval(5)
            )

            let draftID = DocumentID(libraryID: library.id, relativePath: "Draft.md")
            let draftRev = try XCTUnwrap(initialSnapshot.documents.first { $0.id == draftID }?.contentRevision)
            _ = try await store1.markRead(
                documentID: draftID,
                expectedRevision: draftRev,
                sourceText: "# Rename Me\n\nStable notes.\n",
                at: t0.addingTimeInterval(6)
            )
            _ = try await store1.markReviewed(
                documentID: draftID,
                expectedRevision: draftRev,
                at: t0.addingTimeInterval(7)
            )

            // Private state landed in the workspace's Review folder.
            XCTAssertTrue(FileManager.default.fileExists(atPath: reviewStorageDir.appendingPathComponent("review.sqlite").path))
            XCTAssertEqual(snapshotsDirectory.deletingLastPathComponent().standardizedFileURL.path, reviewStorageDir.path)
            XCTAssertEqual(try snapshotFileCount(in: store1), 2)

            // Confirm zero writes inside userLibraryRoot during Session 1.
            XCTAssertEqual(inventoryBeforeSession1, try snapshotDirectoryInventory(at: userLibraryRoot))
        }

        // While app is closed:
        // 1. Delete the rebuildable search SQLite index completely (index loss!).
        try SearchIndex.deleteDatabase(at: searchIndexURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: searchIndexURL.path))

        // 2. Leave an unreferenced private file for startup recovery.
        let orphanFile = snapshotsDirectory.appendingPathComponent("\(UUID().uuidString).utf8")
        try Data("orphan".utf8).write(to: orphanFile)

        // 3. Perform external edits while closed:
        //    - Modify Handbook.md
        //    - Rename Draft.md -> Published.md (real filesystem move preserving inode)
        //    - Delete Scratch.md
        //    - Create a new standalone HTML report reports/Q2.html
        _ = try writeUTF8("# Handbook\n\nUpdated while Neon Ink was closed.\n", to: "Handbook.md", in: userLibraryRoot)
        try FileManager.default.moveItem(
            at: userLibraryRoot.appendingPathComponent("Draft.md"),
            to: userLibraryRoot.appendingPathComponent("Published.md")
        )
        try FileManager.default.removeItem(at: userLibraryRoot.appendingPathComponent("Scratch.md"))
        _ = try writeUTF8("<html><body><h1>Q2 Benchmark</h1></body></html>", to: "reports/Q2.html", in: userLibraryRoot)

        let inventoryBeforeSession2 = try snapshotDirectoryInventory(at: userLibraryRoot)

        // Session 2: Reopen ReviewInboxStore after restart and index loss.
        let store2 = try ReviewInboxStore(storageDirectoryURL: reviewStorageDir)

        // Orphan snapshot was cleaned up on load.
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanFile.path))

        // Pre-restart durable state survived search index deletion.
        let handbookID = DocumentID(libraryID: library.id, relativePath: "Handbook.md")
        let handbookPreReconcileSource = await store2.retainedLastReadSource(for: handbookID)
        XCTAssertEqual(
            handbookPreReconcileSource?.text,
            "# Handbook\n\nOriginal baseline content.\n"
        )
        let draftID = DocumentID(libraryID: library.id, relativePath: "Draft.md")
        let handbookBeforeScan = try await XCTUnwrapAsync(store2.documentState(for: handbookID))
        let draftBeforeScan = try await XCTUnwrapAsync(store2.documentState(for: draftID))
        let draftSourceBeforeScan = await store2.retainedLastReadSource(for: draftID)
        XCTAssertEqual(handbookBeforeScan.lastReadAt, t0.addingTimeInterval(5))
        XCTAssertTrue(handbookBeforeScan.isCurrentRevisionRead)
        XCTAssertFalse(handbookBeforeScan.isCurrentRevisionReviewed)
        XCTAssertEqual(draftBeforeScan.lastReadAt, t0.addingTimeInterval(6))
        XCTAssertEqual(draftBeforeScan.lastReviewedAt, t0.addingTimeInterval(7))
        XCTAssertTrue(draftBeforeScan.isCurrentRevisionRead)
        XCTAssertTrue(draftBeforeScan.isCurrentRevisionReviewed)
        XCTAssertEqual(draftSourceBeforeScan?.text, "# Rename Me\n\nStable notes.\n")

        let postRestartSnapshot = try scanSyntheticSnapshot(for: library, capturedAt: t0.addingTimeInterval(300))
        let reconcileSummary = try await store2.reconcile(postRestartSnapshot)

        let q2ID = DocumentID(libraryID: library.id, relativePath: "reports/Q2.html")
        let publishedID = DocumentID(libraryID: library.id, relativePath: "Published.md")
        let scratchID = DocumentID(libraryID: library.id, relativePath: "Scratch.md")
        let q1ID = DocumentID(libraryID: library.id, relativePath: "reports/Q1.html")

        XCTAssertFalse(reconcileSummary.wasInitialBaseline)
        XCTAssertEqual(reconcileSummary.addedDocuments, [q2ID])
        XCTAssertEqual(reconcileSummary.changedDocuments, [handbookID])
        XCTAssertEqual(reconcileSummary.deletedDocuments, [scratchID])
        XCTAssertEqual(reconcileSummary.renamedDocuments.count, 1)
        XCTAssertEqual(reconcileSummary.renamedDocuments.first?.to, publishedID)
        XCTAssertEqual(reconcileSummary.renamedDocuments.first?.matchedByFilesystemIdentity, true)
        XCTAssertEqual(reconcileSummary.renamedDocuments.first?.contentChanged, false)

        // Passive offline filesystem edits/additions must NOT flood the Inbox!
        let pendingIDs = await Set(store2.documents(in: library.id, filter: .pending).map(\.id))
        XCTAssertTrue(pendingIDs.isEmpty)

        // Handbook.md still has its pre-restart last-read source ready for diffing!
        let handbookDiffSource = try await XCTUnwrapAsync(store2.retainedLastReadSource(for: handbookID))
        XCTAssertEqual(handbookDiffSource.text, "# Handbook\n\nOriginal baseline content.\n")
        XCTAssertFalse(handbookDiffSource.matchesCurrentRevision)

        // Published.md preserved its baseline/read/reviewed state and retained source across the offline move.
        let publishedState = try await XCTUnwrapAsync(store2.documentState(for: publishedID))
        XCTAssertEqual(publishedState.status, .baseline)
        XCTAssertTrue(publishedState.isCurrentRevisionReviewed)
        let publishedRetained = await store2.retainedLastReadSource(for: publishedID)
        XCTAssertEqual(publishedRetained?.text, "# Rename Me\n\nStable notes.\n")

        // Unchanged Q1.html stayed out of inbox.
        let q1State = await store2.documentState(for: q1ID)
        XCTAssertEqual(q1State?.status, .baseline)

        // History persisted across restart without logging passive filesystem churn for un-submitted docs.
        let historyEvents = await store2.history(forLibraryID: library.id)
        XCTAssertTrue(historyEvents.contains { if case .libraryBaselined = $0.kind { return true }; return false })
        XCTAssertTrue(historyEvents.contains { if case .markedRead = $0.kind { return true }; return false })
        XCTAssertFalse(historyEvents.contains { if case .documentAdded = $0.kind { return true }; return false })
        XCTAssertFalse(historyEvents.contains { if case .documentChanged = $0.kind { return true }; return false })

        // User library folder remained completely unmodified by ReviewInboxStore.
        XCTAssertEqual(inventoryBeforeSession2, try snapshotDirectoryInventory(at: userLibraryRoot))

        // Corrupt state file and unsupported future schema version throw typed errors.
        let corruptDir = try makeTempDirectory(prefix: "ReviewCorrupt")
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        try Data("invalid database".utf8).write(to: corruptDir.appendingPathComponent("review.sqlite"))
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: corruptDir)) { error in
            guard case ReviewStoreError.corruptedStateFile = error else {
                XCTFail("Expected corruptedStateFile, got \(error)")
                return
            }
        }

        let futureSchemaDir = try makeTempDirectory(prefix: "ReviewFutureSchema")
        defer { try? FileManager.default.removeItem(at: futureSchemaDir) }
        try SearchDatabase(url: futureSchemaDir.appendingPathComponent("review.sqlite")).run("PRAGMA user_version = 999")
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: futureSchemaDir)) { error in
            XCTAssertEqual(error as? ReviewStoreError, .unsupportedSchemaVersion(found: 999, supported: ReviewDatabase.schemaVersion))
        }
    }

    // MARK: - 10. Library Removal Clears All Data & Snapshots Cleanly

    func testRemoveLibraryClearsAllStateHistoryAndSnapshotFilesWithoutTouchingOtherLibrariesOrDisk() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewRemoveLibrary")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let alphaRoot = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let betaRoot = workspace.appendingPathComponent("Beta", isDirectory: true)
        let storageDir = workspace.appendingPathComponent("ReviewStore", isDirectory: true)
        try FileManager.default.createDirectory(at: alphaRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Alpha Doc\n", to: "Alpha.md", in: alphaRoot)
        _ = try writeUTF8("# Beta Doc\n", to: "Beta.md", in: betaRoot)
        let alphaInventoryBefore = try snapshotDirectoryInventory(at: alphaRoot)

        let alphaLib = LibraryRecord(displayName: "Alpha", rootPath: alphaRoot.path)
        let betaLib = LibraryRecord(displayName: "Beta", rootPath: betaRoot.path)

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let t0 = Date(timeIntervalSince1970: 1_700_009_000)

        let alphaSnap = try scanSyntheticSnapshot(for: alphaLib, capturedAt: t0)
        let betaSnap = try scanSyntheticSnapshot(for: betaLib, capturedAt: t0)
        _ = try await store.reconcile(alphaSnap)
        _ = try await store.reconcile(betaSnap)

        let alphaDocID = DocumentID(libraryID: alphaLib.id, relativePath: "Alpha.md")
        let betaDocID = DocumentID(libraryID: betaLib.id, relativePath: "Beta.md")
        let alphaRev = try XCTUnwrap(alphaSnap.documents.first?.contentRevision)
        let betaRev = try XCTUnwrap(betaSnap.documents.first?.contentRevision)

        _ = try await store.markRead(documentID: alphaDocID, expectedRevision: alphaRev, sourceText: "# Alpha Doc\n", at: t0.addingTimeInterval(5))
        _ = try await store.markRead(documentID: betaDocID, expectedRevision: betaRev, sourceText: "# Beta Doc\n", at: t0.addingTimeInterval(6))
        XCTAssertEqual(try snapshotFileCount(in: store), 2)

        try await store.removeLibrary(alphaLib.id)

        let alphaLibAfterRemove = await store.libraryState(for: alphaLib.id)
        let alphaDocAfterRemove = await store.documentState(for: alphaDocID)
        let alphaSourceAfterRemove = await store.retainedLastReadSource(for: alphaDocID)
        let alphaHistoryAfterRemove = await store.history(forLibraryID: alphaLib.id)
        XCTAssertNil(alphaLibAfterRemove)
        XCTAssertNil(alphaDocAfterRemove)
        XCTAssertNil(alphaSourceAfterRemove)
        XCTAssertTrue(alphaHistoryAfterRemove.isEmpty)
        XCTAssertEqual(try snapshotFileCount(in: store), 1)

        // Beta remains untouched, including across restart.
        let reloaded = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let reloadedAlphaLib = await reloaded.libraryState(for: alphaLib.id)
        let reloadedBetaLib = await reloaded.libraryState(for: betaLib.id)
        let reloadedBetaSource = await reloaded.retainedLastReadSource(for: betaDocID)
        let reloadedBetaHistory = await reloaded.history(forLibraryID: betaLib.id)
        XCTAssertNil(reloadedAlphaLib)
        XCTAssertNotNil(reloadedBetaLib)
        XCTAssertEqual(reloadedBetaSource?.text, "# Beta Doc\n")
        XCTAssertFalse(reloadedBetaHistory.isEmpty)

        // Alpha user directory on disk is completely untouched.
        XCTAssertEqual(alphaInventoryBefore, try snapshotDirectoryInventory(at: alphaRoot))

        // Re-adding Alpha later starts a fresh silent baseline.
        let reAddedSummary = try await reloaded.reconcile(alphaSnap)
        XCTAssertTrue(reAddedSummary.wasInitialBaseline)
        let reAddedCounts = await reloaded.counts(in: alphaLib.id)
        XCTAssertEqual(reAddedCounts.pending, 0)
    }

    // MARK: - 11. Snapshot Validation

    func testSnapshotValidationRejectsMismatchedLibraryIDsAndDuplicates() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewValidation")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libA = UUID()
        let libB = UUID()

        let wrongDoc = makeDoc(libraryID: libB, path: "Wrong.md", revision: "w-1")
        do {
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libA, documents: [wrongDoc]))
            XCTFail("Expected invalidSnapshotLibraryMismatch")
        } catch let error as ReviewStoreError {
            XCTAssertEqual(
                error,
                .invalidSnapshotLibraryMismatch(expected: libA, actual: libB, documentID: wrongDoc.id)
            )
        }

        let dupDoc1 = makeDoc(libraryID: libA, path: "Dup.md", revision: "r-1")
        let dupDoc2 = makeDoc(libraryID: libA, path: "Dup.md", revision: "r-2")
        do {
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libA, documents: [dupDoc1, dupDoc2]))
            XCTFail("Expected duplicateDocumentInSnapshot")
        } catch let error as ReviewStoreError {
            XCTAssertEqual(error, .duplicateDocumentInSnapshot(dupDoc1.id))
        }

        let crossRenameSnapshot = ReviewLibrarySnapshot(
            libraryID: libA,
            documents: [dupDoc1],
            renames: [wrongDoc.id: dupDoc1.id]
        )
        do {
            _ = try await store.reconcile(crossRenameSnapshot)
            XCTFail("Expected invalidSnapshotLibraryMismatch for cross-library rename")
        } catch let error as ReviewStoreError {
            XCTAssertEqual(
                error,
                .invalidSnapshotLibraryMismatch(expected: libA, actual: libB, documentID: wrongDoc.id)
            )
        }

        // Failed reconciles must not have created a baselined library.
        let libAState = await store.libraryState(for: libA)
        XCTAssertNil(libAState)
    }

    // MARK: - 12. History Bounding, Filtering, Missing Snapshot Recovery & Total-Budget Guard

    func testHistoryBoundingFilteringMissingSnapshotRecoveryAndTotalBudgetGuard() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewHistoryAndRecovery")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let policy = ReviewRetentionPolicy(
            maxBytesPerDocument: 100,
            maxTotalBytes: 60,
            maxSnapshotCount: 5,
            maxHistoryEvents: 5,
            maxSnapshotAge: nil
        )

        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_010_000)
        let docA = makeDoc(libraryID: libID, path: "A.md", revision: "a-1")
        let docB = makeDoc(libraryID: libID, path: "B.md", revision: "b-1")
        let docARenamed = makeDoc(libraryID: libID, path: "A-moved.md", revision: "a-1")

        let snapshotsDir: URL
        do {
            let store = try ReviewInboxStore(storageDirectoryURL: storageDir, retentionPolicy: policy)
            snapshotsDir = store.snapshotsDirectoryURL
            _ = try await store.reconcile(
                ReviewLibrarySnapshot(libraryID: libID, documents: [docA, docB], capturedAt: t0)
            )

            // Retain 40-byte source for docA.
            _ = try await store.markRead(
                documentID: docA.id,
                expectedRevision: "a-1",
                sourceText: String(repeating: "a", count: 40),
                at: t0.addingTimeInterval(1)
            )

            // docB source (75 bytes) fits per-doc limit (100) but exceeds total budget (60) ->
            // must record .exceedsTotalBudget and NOT evict docA!
            let bRead = try await store.markRead(
                documentID: docB.id,
                expectedRevision: "b-1",
                sourceText: String(repeating: "b", count: 75),
                at: t0.addingTimeInterval(2)
            )
            XCTAssertEqual(
                bRead.documentState?.retainedSourceUnavailableReason,
                .exceedsTotalBudget(actualBytes: 75, budgetBytes: 60)
            )
            let aStillRetained = await store.retainedLastReadSource(for: docA.id)
            XCTAssertNotNil(aStillRetained)

            // Submit docB so its revision changes log review history, then exceed maxHistoryEvents (5).
            _ = try await store.applyReviewRequest(
                documentID: docB.id,
                expectedRevision: "b-1",
                at: t0.addingTimeInterval(2.5)
            )
            _ = try await store.reconcile(
                ReviewLibrarySnapshot(
                    libraryID: libID,
                    documents: [docARenamed, docB],
                    renames: [docA.id: docARenamed.id],
                    capturedAt: t0.addingTimeInterval(3)
                )
            )
            for step in 2...6 {
                let updatedB = makeDoc(libraryID: libID, path: "B.md", revision: "b-\(step)")
                _ = try await store.reconcile(
                    ReviewLibrarySnapshot(
                        libraryID: libID,
                        documents: [docARenamed, updatedB],
                        capturedAt: t0.addingTimeInterval(Double(step + 3))
                    )
                )
            }

            let allHistory = await store.history(forLibraryID: libID)
            // Only B's five latest changes remain, newest first.
            XCTAssertEqual(allHistory.map(\.documentID), Array(repeating: docB.id, count: 5))
            XCTAssertEqual(allHistory.map(\.timestamp), (5...9).reversed().map { t0.addingTimeInterval(Double($0)) })
            XCTAssertEqual(allHistory.map(\.kind), (1...5).reversed().map {
                ReviewHistoryEventKind.documentChanged(fromRevision: "b-\($0)", toRevision: "b-\($0 + 1)")
            })
            let limitedHistory = await store.history(forLibraryID: libID, limit: 2)
            XCTAssertEqual(limitedHistory, Array(allHistory.prefix(2)))

            // Retain a second small snapshot for B (15 bytes -> 40 + 15 = 55 <= 60), then clear only B.
            _ = try await store.markRead(
                documentID: docB.id,
                expectedRevision: "b-6",
                sourceText: String(repeating: "z", count: 15),
                at: t0.addingTimeInterval(20)
            )
            XCTAssertEqual(try snapshotFileCount(in: store), 2)
            try await store.clearRetainedSource(for: docB.id)
            XCTAssertEqual(try snapshotFileCount(in: store), 1)
            let aAfterClearingB = await store.retainedLastReadSource(for: docARenamed.id)
            XCTAssertNotNil(aAfterClearingB)
        }

        // Delete docARenamed's backing snapshot file externally while closed to test graceful recovery.
        let files = try FileManager.default.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: nil)
        guard files.count == 1, let snapshotURL = files.first else {
            return XCTFail("Expected one recovery snapshot, found \(files.count)")
        }
        try FileManager.default.removeItem(at: snapshotURL)

        let recovered = try ReviewInboxStore(storageDirectoryURL: storageDir, retentionPolicy: policy)
        let recoveredAState = try await XCTUnwrapAsync(recovered.documentState(for: docARenamed.id))
        XCTAssertNil(recoveredAState.retainedReadSource)
        XCTAssertEqual(recoveredAState.retainedSourceUnavailableReason, .missingFromStorage)
        let recoveredSource = await recovered.retainedLastReadSource(for: docARenamed.id)
        XCTAssertNil(recoveredSource)
        let recoveredLibState = try await XCTUnwrapAsync(recovered.libraryState(for: libID))
        XCTAssertEqual(recoveredLibState.retainedSourceCount, 0)
        XCTAssertEqual(recoveredLibState.retainedSourceBytes, 0)

        // Repair commits on reopen. Recreating the missing file cannot revive the stale reference.
        try Data(repeating: 0x61, count: 40).write(to: snapshotURL)
        let reopened = try ReviewInboxStore(storageDirectoryURL: storageDir, retentionPolicy: policy)
        let repaired = await reopened.documentState(for: docARenamed.id)
        XCTAssertEqual(repaired?.retainedSourceUnavailableReason, .missingFromStorage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
        let unchanged = try await recovered.reconcile(ReviewLibrarySnapshot(
            libraryID: libID, documents: [docARenamed, makeDoc(libraryID: libID, path: "B.md", revision: "b-6")],
            capturedAt: t0.addingTimeInterval(30)
        ))
        XCTAssertEqual(unchanged.unchangedCount, 2)
        let work = await recovered.persistenceWork
        XCTAssertEqual(work.commits, 0)
    }

    func testPruneLibrariesRemovesOrphanedStateHistoryAndSnapshotsWhilePreservingAllowedAndDisconnected() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewPruneLibraries")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let storageDir = workspace.appendingPathComponent("ReviewStorage", isDirectory: true)
        let libA = UUID()
        let libRemoved = UUID()
        let libOffline = UUID()
        let docA = DocumentID(libraryID: libA, relativePath: "a.md")
        let docRemoved = DocumentID(libraryID: libRemoved, relativePath: "removed.md")
        let docOffline = DocumentID(libraryID: libOffline, relativePath: "offline.md")
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libA,
                documents: [ReviewSnapshotDocument(id: docA, title: "A", contentRevision: "rev-a")],
                capturedAt: t0
            )
        )
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libRemoved,
                documents: [ReviewSnapshotDocument(id: docRemoved, title: "Removed", contentRevision: "rev-r")],
                capturedAt: t0
            )
        )
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libOffline,
                documents: [ReviewSnapshotDocument(id: docOffline, title: "Offline", contentRevision: "rev-o")],
                capturedAt: t0
            )
        )

        _ = try await store.markRead(documentID: docA, expectedRevision: "rev-a", sourceText: "# A\n", at: t0)
        _ = try await store.markRead(documentID: docRemoved, expectedRevision: "rev-r", sourceText: "# Removed\n", at: t0)
        _ = try await store.markRead(documentID: docOffline, expectedRevision: "rev-o", sourceText: "# Offline\n", at: t0)
        try await store.markLibraryDisconnected(libraryID: libOffline, reason: "Unmounted", at: t0.addingTimeInterval(5))
        XCTAssertEqual(try snapshotFileCount(in: store), 3)

        let db = try XCTUnwrap(ReviewDatabase.open(at: store.stateFileURL, create: false))
        try db.run("""
        CREATE TRIGGER fail_prune AFTER DELETE ON libraries WHEN (SELECT COUNT(*) FROM libraries) = 1
        BEGIN SELECT RAISE(ABORT, 'interrupt second removal'); END
        """)
        let before = await store.history()
        do {
            try await store.pruneLibraries(keeping: [libOffline])
            XCTFail("Pruning must commit all removals together.")
        } catch ReviewStoreError.storageIOFailure {}
        // Check memory before another mutation can reload the committed state.
        let historyAfterFailure = await store.history()
        XCTAssertEqual(historyAfterFailure, before)
        for (id, revision, text) in [(docA, "rev-a", "# A\n"), (docRemoved, "rev-r", "# Removed\n")] {
            let record = await store.documentState(for: id)
            let library = await store.libraryState(for: id.libraryID)
            let source = await store.retainedLastReadSource(for: id)
            XCTAssertEqual(record?.presence, .present)
            XCTAssertEqual(record?.lastReadRevision, revision)
            XCTAssertEqual(library?.trackedDocumentCount, 1)
            XCTAssertEqual(source?.text, text)
        }
        let evictions = await store.takeEvictedSnapshotIDs()
        XCTAssertTrue(evictions.isEmpty)
        let restored = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let savedHistory = await restored.history()
        XCTAssertEqual(savedHistory, before)
        XCTAssertEqual(try db.totals().count, 3)
        XCTAssertEqual(try snapshotFileCount(in: restored), 3)
        try db.run("DROP TRIGGER fail_prune")

        let pruned = try await store.pruneLibraries(keeping: [libA, libOffline])
        XCTAssertEqual(pruned, [libRemoved])
        let invalidated = await store.takeEvictedSnapshotIDs()
        XCTAssertEqual(invalidated, [docRemoved])
        XCTAssertEqual(try db.totals().count, 2)

        let removedState = await store.libraryState(for: libRemoved)
        let removedHistory = await store.history(forLibraryID: libRemoved)
        let aState = await store.libraryState(for: libA)
        let offlineState = await store.libraryState(for: libOffline)
        let offlineSource = await store.retainedLastReadSource(for: docOffline)
        XCTAssertNil(removedState)
        XCTAssertTrue(removedHistory.isEmpty)
        XCTAssertNotNil(aState)
        let disconnected = ReviewLibraryConnectionState.disconnected(reason: "Unmounted", since: t0.addingTimeInterval(5))
        XCTAssertEqual(offlineState?.connectionState, disconnected)
        XCTAssertEqual(offlineSource?.text, "# Offline\n")
        XCTAssertEqual(try snapshotFileCount(in: store), 2)

        // Persisted state after reload matches pruned state.
        let reloaded = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let reloadedRemoved = await reloaded.libraryState(for: libRemoved)
        let reloadedOffline = await reloaded.libraryState(for: libOffline)
        XCTAssertNil(reloadedRemoved)
        XCTAssertEqual(reloadedOffline?.connectionState, disconnected)
    }

    // MARK: - 13. Agent-Submission-Only Inbox Lifecycle

    func testFilesystemEventsAloneNeverCreateOrReopenInboxItemsWhilePreservingReadHistoryAndDiff() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewFilesystemOnlyQuiet")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        let baseMD = makeDoc(libraryID: libID, path: "notes/Note.md", revision: "n-1")
        let baseHTML = makeDoc(libraryID: libID, path: "reports/Daily.html", revision: "h-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [baseMD, baseHTML], capturedAt: t0)
        )

        _ = try await store.markRead(
            documentID: baseMD.id,
            expectedRevision: "n-1",
            sourceText: "# Note v1\n",
            at: t0.addingTimeInterval(5)
        )
        let historyAfterBaselineRead = await store.history(forLibraryID: libID).count

        // New docs, external edits, renames, deletions, and recreations in Markdown & HTML.
        let editedMD = makeDoc(libraryID: libID, path: "notes/Note.md", revision: "n-2")
        let movedHTML = makeDoc(libraryID: libID, path: "reports/DailyRenamed.html", revision: "h-2")
        let brandNewMD = makeDoc(libraryID: libID, path: "notes/NewExternal.md", revision: "new-md-1")
        let brandNewHTML = makeDoc(libraryID: libID, path: "reports/NewExternal.html", revision: "new-html-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [editedMD, movedHTML, brandNewMD, brandNewHTML],
                renames: [baseHTML.id: movedHTML.id],
                capturedAt: t0.addingTimeInterval(10)
            )
        )

        // Delete & recreate NewExternal.md.
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [editedMD, movedHTML, brandNewHTML],
                capturedAt: t0.addingTimeInterval(15)
            )
        )
        let recreatedMD = makeDoc(libraryID: libID, path: "notes/NewExternal.md", revision: "new-md-2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [editedMD, movedHTML, recreatedMD, brandNewHTML],
                capturedAt: t0.addingTimeInterval(20)
            )
        )

        let counts = await store.counts(in: libID)
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(counts.unread, 0)
        XCTAssertEqual(counts.readPendingReview, 0)
        XCTAssertEqual(counts.reviewed, 0)
        XCTAssertEqual(counts.totalPresent, 4)

        let pending = await store.documents(in: libID, filter: .pending)
        XCTAssertTrue(pending.isEmpty)

        // Read history and retained last-read diff snapshot remain completely intact!
        let noteState = try await XCTUnwrapAsync(store.documentState(for: editedMD.id))
        XCTAssertEqual(noteState.status, .baseline)
        XCTAssertFalse(noteState.isPendingInInbox)
        XCTAssertFalse(noteState.isModifiedSinceSubmission)
        XCTAssertNil(noteState.submissionMetadata)
        XCTAssertTrue(noteState.hasChangesSinceLastRead)
        XCTAssertTrue(noteState.canDiffSinceLastRead)
        let retained = await store.retainedLastReadSource(for: editedMD.id)
        XCTAssertEqual(retained?.text, "# Note v1\n")
        XCTAssertEqual(retained?.matchesCurrentRevision, false)

        // Passive filesystem churn on un-submitted docs did NOT append noisy history events.
        let historyAfterChurn = await store.history(forLibraryID: libID).count
        XCTAssertEqual(historyAfterChurn, historyAfterBaselineRead)
    }

    func testAutoSubmitAndExplicitReviewRequestEnrichmentLatestWinsAndReviewedGuard() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewSubmissionEnrichment")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_001_000)

        let docV1 = makeDoc(libraryID: libID, path: "plans/Rollout.md", revision: "rev-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docV1], capturedAt: t0)
        )

        let codexSession = ReviewSessionReference(
            provider: "codex",
            id: "11111111-2222-3333-4444-555555555555"
        )
        let autoMeta = ReviewSubmissionMetadata(
            agent: "Codex",
            session: codexSession
        )

        // 1. Automatic submission on MCP write: enters Inbox, isAutomaticSubmission == true,
        //    isCurrentRevisionReviewRequested == false.
        let autoOutcome = try await store.applyReviewRequest(
            documentID: docV1.id,
            expectedRevision: "rev-1",
            at: t0.addingTimeInterval(1),
            metadata: autoMeta,
            isAutomatic: true
        )
        guard case .requested(let autoState) = autoOutcome else {
            return XCTFail("Expected .requested for auto-submit, got \(autoOutcome)")
        }
        XCTAssertEqual(autoState.status, .unread)
        XCTAssertTrue(autoState.isPendingInInbox)
        XCTAssertTrue(autoState.isAutomaticSubmission)
        XCTAssertFalse(autoState.isCurrentRevisionReviewRequested)
        XCTAssertFalse(autoState.isModifiedSinceSubmission)
        XCTAssertEqual(autoState.submissionMetadata, autoMeta)

        // 2. Same-revision explicit `request_review` enriches auto-submit without clobbering
        //    existing agent/session and promotes isAutomaticSubmission -> false.
        let explicitMeta = ReviewSubmissionMetadata(
            title: "Rollout Plan",
            message: "Please check rollback steps."
        )
        let enrichOutcome = try await store.applyReviewRequest(
            documentID: docV1.id,
            expectedRevision: "rev-1",
            at: t0.addingTimeInterval(2),
            metadata: explicitMeta,
            isAutomatic: false
        )
        guard case .requested(let enrichedState) = enrichOutcome else {
            return XCTFail("Expected .requested on auto->explicit enrichment, got \(enrichOutcome)")
        }
        XCTAssertFalse(enrichedState.isAutomaticSubmission)
        XCTAssertTrue(enrichedState.isCurrentRevisionReviewRequested)
        XCTAssertEqual(enrichedState.inboxReason, .reviewRequested)
        XCTAssertEqual(enrichedState.submissionMetadata?.title, "Rollout Plan")
        XCTAssertEqual(enrichedState.submissionMetadata?.message, "Please check rollback steps.")
        XCTAssertEqual(enrichedState.submissionMetadata?.agent, "Codex")
        XCTAssertEqual(enrichedState.submissionMetadata?.session, codexSession)

        // 3. Repeated identical request deduplicates cleanly with zero duplicate history.
        let historyBeforeDup = await store.history(forLibraryID: libID).count
        let dupOutcome = try await store.applyReviewRequest(
            documentID: docV1.id,
            expectedRevision: "rev-1",
            at: t0.addingTimeInterval(3),
            metadata: explicitMeta,
            isAutomatic: false
        )
        guard case .alreadyRequested = dupOutcome else {
            return XCTFail("Expected .alreadyRequested for identical repeat, got \(dupOutcome)")
        }
        let historyAfterDup = await store.history(forLibraryID: libID).count
        XCTAssertEqual(historyAfterDup, historyBeforeDup)

        // 4. Late/out-of-order automatic submission for same revision does NOT downgrade explicit
        //    or overwrite explicit title/message.
        let lateAutoOutcome = try await store.applyReviewRequest(
            documentID: docV1.id,
            expectedRevision: "rev-1",
            at: t0.addingTimeInterval(4),
            metadata: ReviewSubmissionMetadata(title: "Stale Auto Title", agent: "OtherAgent"),
            isAutomatic: true
        )
        guard case .alreadyRequested(let afterLateAuto) = lateAutoOutcome else {
            return XCTFail("Expected .alreadyRequested for late auto-submit with already-populated fields, got \(lateAutoOutcome)")
        }
        XCTAssertFalse(afterLateAuto.isAutomaticSubmission)
        XCTAssertTrue(afterLateAuto.isCurrentRevisionReviewRequested)
        XCTAssertEqual(afterLateAuto.submissionMetadata?.title, "Rollout Plan")
        XCTAssertEqual(afterLateAuto.submissionMetadata?.agent, "Codex")

        // 5. Same-revision explicit request supplying previously omitted data (e.g. a new message)
        //    enriches and returns `.requested` so UI refreshes.
        let docOmitted = makeDoc(libraryID: libID, path: "plans/Notes.md", revision: "o-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docV1, docOmitted], capturedAt: t0.addingTimeInterval(5))
        )
        let omittedRequest = try await store.applyReviewRequest(
            documentID: docOmitted.id,
            expectedRevision: "o-1",
            at: t0.addingTimeInterval(6),
            metadata: nil,
            isAutomatic: false
        )
        guard case .requested = omittedRequest else {
            return XCTFail("Expected .requested without metadata, got \(omittedRequest)")
        }
        let omittedState = try await XCTUnwrapAsync(store.documentState(for: docOmitted.id))
        XCTAssertTrue(omittedState.isPendingInInbox)
        XCTAssertTrue(omittedState.isCurrentRevisionReviewRequested)
        XCTAssertEqual(omittedState.lastReviewRequestedRevision, "o-1")
        XCTAssertNil(omittedState.submissionMetadata)
        let omittedHistory = await store.history(documentID: docOmitted.id)
        let omittedRequests = omittedHistory.filter { $0.kind == .reviewRequested(revision: "o-1") }
        XCTAssertEqual(omittedRequests.map(\.timestamp), [t0.addingTimeInterval(6)])
        let omittedEnrich = try await store.applyReviewRequest(
            documentID: docOmitted.id,
            expectedRevision: "o-1",
            at: t0.addingTimeInterval(7),
            metadata: ReviewSubmissionMetadata(title: "Added Later", message: "Context added"),
            isAutomatic: false
        )
        guard case .requested(let omittedEnrichedState) = omittedEnrich else {
            return XCTFail("Expected .requested when enriching previously omitted metadata, got \(omittedEnrich)")
        }
        XCTAssertEqual(omittedEnrichedState.submissionMetadata?.title, "Added Later")
        XCTAssertEqual(omittedEnrichedState.submissionMetadata?.message, "Context added")
        XCTAssertEqual(omittedEnrichedState.submittedGeneration, omittedState.submittedGeneration)
        let enrichedHistory = await store.history(documentID: docOmitted.id)
        XCTAssertEqual(enrichedHistory, omittedHistory)

        // 6. Further agent edit on docV1: stays ONE row, latest submission wins completely!
        let docV2 = makeDoc(libraryID: libID, path: "plans/Rollout.md", revision: "rev-2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docV2, docOmitted], capturedAt: t0.addingTimeInterval(10))
        )
        let v2Meta = ReviewSubmissionMetadata(agent: "Claude")
        let v2Outcome = try await store.applyReviewRequest(
            documentID: docV2.id,
            expectedRevision: "rev-2",
            at: t0.addingTimeInterval(11),
            metadata: v2Meta,
            isAutomatic: true
        )
        guard case .requested(let v2State) = v2Outcome else {
            return XCTFail("Expected .requested for new agent revision, got \(v2Outcome)")
        }
        XCTAssertTrue(v2State.isAutomaticSubmission)
        XCTAssertFalse(v2State.isCurrentRevisionReviewRequested)
        XCTAssertFalse(v2State.isModifiedSinceSubmission)
        XCTAssertNil(v2State.submissionMetadata?.title, "New revision must not inherit stale prior revision title.")
        XCTAssertEqual(v2State.submissionMetadata?.agent, "Claude")
        let pendingDocs = await store.documents(in: libID, filter: .pending)
        XCTAssertEqual(pendingDocs.filter { $0.id == docV2.id }.count, 1)

        // 7. Review rev-2 -> repeated explicit request (even with metadata) CANNOT reopen reviewed item.
        _ = try await store.markReviewed(documentID: docV2.id, expectedRevision: "rev-2", at: t0.addingTimeInterval(12))
        let reopenAttempt = try await store.applyReviewRequest(
            documentID: docV2.id,
            expectedRevision: "rev-2",
            at: t0.addingTimeInterval(13),
            metadata: ReviewSubmissionMetadata(title: "Should Not Reopen"),
            isAutomatic: false
        )
        guard case .alreadyReviewed(let stillReviewed) = reopenAttempt else {
            return XCTFail("Expected .alreadyReviewed, got \(reopenAttempt)")
        }
        XCTAssertEqual(stillReviewed.status, .reviewed)
        XCTAssertFalse(stillReviewed.isPendingInInbox)
        XCTAssertEqual(stillReviewed.submissionMetadata, v2Meta)
    }

    func testNonAgentEditToPendingSubmissionPreservesMetadataAndClearsWithoutReviewingNewerBytes() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewModifiedPending")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_002_000)

        let docV1 = makeDoc(libraryID: libID, path: "RFC.md", revision: "rfc-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docV1], capturedAt: t0)
        )

        let originalMeta = ReviewSubmissionMetadata(
            title: "Caching RFC",
            message: "Proposed invalidation flow.",
            agent: "Claude",
            session: ReviewSessionReference(provider: "claude-code", id: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee")
        )
        _ = try await store.applyReviewRequest(
            documentID: docV1.id,
            expectedRevision: "rfc-1",
            at: t0.addingTimeInterval(1),
            metadata: originalMeta,
            isAutomatic: false
        )

        // Non-agent manual edit changes file to rfc-2.
        let docV2 = makeDoc(libraryID: libID, path: "RFC.md", revision: "rfc-2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docV2], capturedAt: t0.addingTimeInterval(10))
        )

        let modifiedState = try await XCTUnwrapAsync(store.documentState(for: docV2.id))
        XCTAssertEqual(modifiedState.status, .unread)
        XCTAssertTrue(modifiedState.isPendingInInbox)
        XCTAssertTrue(modifiedState.isModifiedSinceSubmission)
        XCTAssertEqual(modifiedState.submissionMetadata, originalMeta)
        XCTAssertFalse(modifiedState.isAutomaticSubmission)
        XCTAssertEqual(modifiedState.lastReviewRequestedRevision, "rfc-1")
        XCTAssertFalse(
            modifiedState.isCurrentRevisionReviewRequested,
            "Manual edit must not attach agent submission authorship to newer bytes."
        )

        // Reading rfc-2 moves status to .readPendingReview while staying modified since submission.
        _ = try await store.markRead(
            documentID: docV2.id,
            expectedRevision: "rfc-2",
            sourceText: "# RFC v2 (human tweak)",
            at: t0.addingTimeInterval(15)
        )
        let readModified = try await XCTUnwrapAsync(store.documentState(for: docV2.id))
        XCTAssertEqual(readModified.status, .readPendingReview)
        XCTAssertTrue(readModified.isPendingInInbox)
        XCTAssertTrue(readModified.isModifiedSinceSubmission)
        XCTAssertTrue(readModified.isCurrentRevisionRead)

        // Stale-action guard rejects clearing with outdated rfc-1 revision.
        let staleClear = try await store.markReviewed(
            documentID: docV2.id,
            expectedRevision: "rfc-1",
            at: t0.addingTimeInterval(20)
        )
        XCTAssertEqual(
            staleClear,
            .rejected(.staleRevision(documentID: docV2.id, expectedRevision: "rfc-1", currentRevision: "rfc-2"))
        )

        // Deliberately clearing with current disk revision rfc-2 moves item out of Needs Review
        // WITHOUT marking newer bytes rfc-2 as reviewed!
        let cleared = try await store.markReviewed(
            documentID: docV2.id,
            expectedRevision: "rfc-2",
            at: t0.addingTimeInterval(25)
        )
        guard case .applied(let clearedState) = cleared else {
            return XCTFail("Expected .applied, got \(cleared)")
        }
        XCTAssertEqual(clearedState.status, .reviewed)
        XCTAssertFalse(clearedState.isPendingInInbox)
        XCTAssertTrue(clearedState.isModifiedSinceSubmission)
        XCTAssertEqual(clearedState.lastReviewedRevision, "rfc-1")
        XCTAssertFalse(
            clearedState.isCurrentRevisionReviewed,
            "Clearing a modified-since-submission item must not imply review of newer bytes."
        )

        // Reopening via markUnreviewed returns it to Needs Review (.readPendingReview).
        let reopened = try await store.markUnreviewed(
            documentID: docV2.id,
            expectedRevision: "rfc-2",
            at: t0.addingTimeInterval(30)
        )
        XCTAssertEqual(reopened.documentState?.status, .readPendingReview)
        XCTAssertEqual(reopened.documentState?.isPendingInInbox, true)
        XCTAssertEqual(reopened.documentState?.isModifiedSinceSubmission, true)

        // Clear again, then verify an agent can still explicitly submit rfc-2 because rfc-2 was never reviewed!
        let clearedAgain = try await store.markReviewed(documentID: docV2.id, expectedRevision: "rfc-2", at: t0.addingTimeInterval(35))
        XCTAssertTrue(clearedAgain.isApplied)
        let stateClearedAgain = try await XCTUnwrapAsync(store.documentState(for: docV2.id))
        XCTAssertEqual(stateClearedAgain.status, .reviewed)
        XCTAssertFalse(stateClearedAgain.isPendingInInbox)
        XCTAssertEqual(stateClearedAgain.lastReviewedRevision, "rfc-1")
        XCTAssertFalse(stateClearedAgain.isCurrentRevisionReviewed)
        let agentSubmitV2 = try await store.applyReviewRequest(
            documentID: docV2.id,
            expectedRevision: "rfc-2",
            at: t0.addingTimeInterval(40),
            metadata: ReviewSubmissionMetadata(title: "RFC v2 Agent Submit"),
            isAutomatic: false
        )
        guard case .requested(let v2State) = agentSubmitV2 else {
            return XCTFail("Expected .requested for unreviewed rfc-2, got \(agentSubmitV2)")
        }
        XCTAssertEqual(v2State.status, .readPendingReview)
        XCTAssertTrue(v2State.isPendingInInbox)
        XCTAssertFalse(v2State.isModifiedSinceSubmission)
        XCTAssertTrue(v2State.isCurrentRevisionReviewRequested)
        XCTAssertEqual(v2State.submissionMetadata?.title, "RFC v2 Agent Submit")
    }

    func testManualEditToReviewedSubmissionDoesNotReopenWhileNewAgentSubmissionDoes() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewManualEditReviewed")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_003_000)

        let v1 = makeDoc(libraryID: libID, path: "Guide.md", revision: "g-1")
        _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libID, documents: [v1], capturedAt: t0))
        _ = try await store.applyReviewRequest(
            documentID: v1.id,
            expectedRevision: "g-1",
            at: t0.addingTimeInterval(1),
            metadata: ReviewSubmissionMetadata(title: "Guide v1", agent: "Codex"),
            isAutomatic: false
        )
        _ = try await store.markReviewed(documentID: v1.id, expectedRevision: "g-1", at: t0.addingTimeInterval(2))

        // Manual edit to g-2 must NOT reopen the reviewed item.
        let v2 = makeDoc(libraryID: libID, path: "Guide.md", revision: "g-2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [v2], capturedAt: t0.addingTimeInterval(10))
        )

        let afterManualEdit = try await XCTUnwrapAsync(store.documentState(for: v2.id))
        XCTAssertEqual(afterManualEdit.status, .reviewed)
        XCTAssertFalse(afterManualEdit.isPendingInInbox)
        XCTAssertTrue(afterManualEdit.isModifiedSinceSubmission)
        XCTAssertFalse(afterManualEdit.isCurrentRevisionReviewed)
        let pendingAfterManual = await store.documents(in: libID, filter: .pending)
        XCTAssertTrue(pendingAfterManual.isEmpty)

        // New agent revision g-3 DOES reopen it into Needs Review!
        let v3 = makeDoc(libraryID: libID, path: "Guide.md", revision: "g-3")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [v3], capturedAt: t0.addingTimeInterval(20))
        )
        let reopenOutcome = try await store.applyReviewRequest(
            documentID: v3.id,
            expectedRevision: "g-3",
            at: t0.addingTimeInterval(21),
            metadata: ReviewSubmissionMetadata(title: "Guide v3", agent: "Codex"),
            isAutomatic: true
        )
        guard case .requested(let v3State) = reopenOutcome else {
            return XCTFail("Expected .requested for new agent revision, got \(reopenOutcome)")
        }
        XCTAssertEqual(v3State.status, .unread)
        XCTAssertTrue(v3State.isPendingInInbox)
        XCTAssertFalse(v3State.isModifiedSinceSubmission)
        XCTAssertTrue(v3State.isAutomaticSubmission)
        XCTAssertEqual(v3State.submissionMetadata?.title, "Guide v3")
    }

    func testDeletionRecreationAndReplacementNeverLeakSubmissionMetadata() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewNoMetadataLeak")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_004_000)

        let idOriginal = FilesystemIdentity(systemNumber: 7, fileNumber: 700)
        let idReplacement = FilesystemIdentity(systemNumber: 7, fileNumber: 701)

        let docA = makeDoc(libraryID: libID, path: "A.md", revision: "a-1", identity: idOriginal)
        let docB = makeDoc(libraryID: libID, path: "B.md", revision: "b-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docA, docB], capturedAt: t0)
        )

        let sensitiveMeta = ReviewSubmissionMetadata(
            title: "Secret Submission",
            message: "Confidential context",
            agent: "Codex",
            session: ReviewSessionReference(provider: "codex", id: "12345678-1234-1234-1234-123456789abc")
        )
        _ = try await store.applyReviewRequest(
            documentID: docA.id,
            expectedRevision: "a-1",
            at: t0.addingTimeInterval(1),
            metadata: sensitiveMeta,
            isAutomatic: false
        )
        _ = try await store.applyReviewRequest(
            documentID: docB.id,
            expectedRevision: "b-1",
            at: t0.addingTimeInterval(2),
            metadata: sensitiveMeta,
            isAutomatic: true
        )

        let seededB = try await XCTUnwrapAsync(store.documentState(for: docB.id))
        XCTAssertEqual(seededB.lastReviewRequestedRevision, "b-1")
        XCTAssertEqual(seededB.submissionMetadata, sensitiveMeta)
        XCTAssertTrue(seededB.isAutomaticSubmission)

        // 1. Delete B, then recreate unrelated file at B.md -> ZERO metadata or submission leaks!
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docA], capturedAt: t0.addingTimeInterval(5))
        )
        let deletedB = try await XCTUnwrapAsync(store.documentState(for: docB.id))
        XCTAssertEqual(deletedB.presence, .deleted)
        XCTAssertNil(deletedB.submissionMetadata)
        XCTAssertFalse(deletedB.isAutomaticSubmission)
        XCTAssertFalse(deletedB.isModifiedSinceSubmission)

        let recreatedB = makeDoc(libraryID: libID, path: "B.md", revision: "b-new")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docA, recreatedB], capturedAt: t0.addingTimeInterval(10))
        )
        let recreatedBState = try await XCTUnwrapAsync(store.documentState(for: recreatedB.id))
        XCTAssertEqual(recreatedBState.status, .baseline)
        XCTAssertFalse(recreatedBState.isPendingInInbox)
        XCTAssertNil(recreatedBState.submissionMetadata)
        XCTAssertNil(recreatedBState.lastReviewRequestedRevision)
        XCTAssertFalse(recreatedBState.isAutomaticSubmission)
        XCTAssertFalse(recreatedBState.isModifiedSinceSubmission)

        // 2. Move A -> Archive/A.md and place unrelated file at A.md -> Archive/A.md keeps metadata,
        //    new A.md starts clean with ZERO leaked metadata!
        let movedA = makeDoc(libraryID: libID, path: "Archive/A.md", revision: "a-1", identity: idOriginal)
        let unrelatedA = makeDoc(libraryID: libID, path: "A.md", revision: "a-unrelated", identity: idReplacement)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [movedA, unrelatedA, recreatedB],
                capturedAt: t0.addingTimeInterval(15)
            )
        )

        let movedAState = try await XCTUnwrapAsync(store.documentState(for: movedA.id))
        XCTAssertEqual(movedAState.status, .unread)
        XCTAssertEqual(movedAState.submissionMetadata, sensitiveMeta)
        XCTAssertTrue(movedAState.isCurrentRevisionReviewRequested)

        let unrelatedAState = try await XCTUnwrapAsync(store.documentState(for: unrelatedA.id))
        XCTAssertEqual(unrelatedAState.status, .baseline)
        XCTAssertFalse(unrelatedAState.isPendingInInbox)
        XCTAssertNil(unrelatedAState.submissionMetadata)
        XCTAssertNil(unrelatedAState.lastReviewRequestedRevision)
        XCTAssertFalse(unrelatedAState.isModifiedSinceSubmission)
    }

    func testSubmissionMetadataAndModifiedStatePersistAcrossRestart() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewPersistMetadata")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_760_006_000)
        let docV1 = makeDoc(libraryID: libID, path: "Architecture.md", revision: "arch-1")
        let docV2 = makeDoc(libraryID: libID, path: "Architecture.md", revision: "arch-2")
        let metadata = ReviewSubmissionMetadata(
            title: "Architecture Update",
            message: "Refined caching layer.",
            agent: "Codex",
            session: ReviewSessionReference(provider: "codex", id: "99999999-8888-7777-6666-555555555555")
        )

        do {
            let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libID, documents: [docV1], capturedAt: t0))
            _ = try await store.applyReviewRequest(
                documentID: docV1.id,
                expectedRevision: "arch-1",
                at: t0.addingTimeInterval(1),
                metadata: metadata,
                isAutomatic: true
            )
            _ = try await store.reconcile(
                ReviewLibrarySnapshot(libraryID: libID, documents: [docV2], capturedAt: t0.addingTimeInterval(5))
            )
        }

        let reloaded = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let state = try await XCTUnwrapAsync(reloaded.documentState(for: docV2.id))
        XCTAssertEqual(state.status, .unread)
        XCTAssertTrue(state.isPendingInInbox)
        XCTAssertTrue(state.isAutomaticSubmission)
        XCTAssertTrue(state.isModifiedSinceSubmission)
        XCTAssertFalse(state.isCurrentRevisionReviewRequested)
        XCTAssertEqual(state.submissionMetadata, metadata)
        XCTAssertEqual(state.lastReviewRequestedRevision, "arch-1")
    }

    func testFreshStoreLeavesEarlierInboxJSONAloneAndRestoresPersonalRead() async throws {
        let directory = try makeTempDirectory(prefix: "ReviewFreshWorkspace")
        defer { try? FileManager.default.removeItem(at: directory) }
        let previous = directory.appendingPathComponent("state.json")
        let sentinel = Data("earlier workspace".utf8)
        try sentinel.write(to: previous)
        let oldFolder = directory.appendingPathComponent("snapshots", isDirectory: true)
        try FileManager.default.createDirectory(at: oldFolder, withIntermediateDirectories: false)
        let oldSnapshot = oldFolder.appendingPathComponent("\(UUID().uuidString).utf8")
        try sentinel.write(to: oldSnapshot)
        let libraryID = UUID()
        let doc = makeDoc(libraryID: libraryID, path: "Plan.md", revision: "rev1")
        let original = try ReviewInboxStore(storageDirectoryURL: directory)
        XCTAssertEqual(original.stateFileURL.lastPathComponent, "review.sqlite")
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.stateFileURL.path))
        try await original.reconcile(.init(libraryID: libraryID, documents: [doc]))
        _ = try await original.markRead(documentID: doc.id, expectedRevision: "rev1", sourceText: "# Plan")
        let reopened = try ReviewInboxStore(storageDirectoryURL: directory)
        let record = await reopened.documentState(for: doc.id)
        let source = await reopened.retainedLastReadSource(for: doc.id)
        XCTAssertEqual(record?.status, .baseline)
        XCTAssertEqual(record?.lastReadRevision, "rev1")
        XCTAssertEqual(source?.text, "# Plan")
        XCTAssertEqual(try Data(contentsOf: previous), sentinel)
        XCTAssertEqual(try Data(contentsOf: oldSnapshot), sentinel)
    }

    func testContentMoveRequiresObservedAbsenceAndExclusionExpiresOnlyAfterACompleteListing() async throws {
        let directory = try makeTempDirectory(prefix: "InboxExclusion")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = UUID()
        let a = makeDoc(libraryID: library, path: "Private/A.md", revision: "same")
        let b = makeDoc(libraryID: library, path: "B.md", revision: "same")
        func inventory(_ doc: ReviewSnapshotDocument) -> LibrarySnapshot {
            let id = doc.id
            let item = DocumentItem(id: id, title: doc.title, fileName: id.fileName, relativePath: id.relativePath,
                                    directoryPath: "", format: id.format, fileSize: 0, modifiedAt: nil)
            return LibrarySnapshot(libraryID: library, rootPath: "/Synthetic", capturedAt: Date(),
                                   documents: [id: DocumentSnapshot(item: item, revision: doc.contentRevision, filesystemIdentity: nil)])
        }
        let before = inventory(a)
        var after = inventory(b)
        let move = LibraryReconciler.reconcile(previous: before, current: after)
        XCTAssertEqual(move.renamed, [a.id: b.id])
        after.unlistedFolders = ["Private"]
        XCTAssertTrue(LibraryReconciler.reconcile(previous: before, current: after).renamed.isEmpty)
        after.unlistedFolders = []
        after.scannedExclusions = ["Private"]
        XCTAssertTrue(LibraryReconciler.reconcile(previous: before, current: after).renamed.isEmpty)

        let store = try ReviewInboxStore(storageDirectoryURL: directory)
        try await store.reconcile(.init(libraryID: library, documents: [a]))
        _ = try await store.applyReviewRequest(documentID: a.id, expectedRevision: "same", metadata: .init(title: "Original"))
        // Even an older scanner's content match cannot transfer this submission.
        let excluded = ReviewLibrarySnapshot(libraryID: library, documents: [b], renames: move.renamed, activeExclusions: ["Private"])
        let result = try await store.reconcile(excluded)
        XCTAssertTrue(result.renamedDocuments.isEmpty)
        let reopened = try ReviewInboxStore(storageDirectoryURL: directory)
        let copy = await reopened.documentState(for: b.id)
        XCTAssertEqual(copy?.status, .baseline)
        try await reopened.reconcile(.init(libraryID: library, documents: [b], unlistedFolders: ["Private"], activeExclusions: []))
        try await reopened.reconcile(.init(libraryID: library, documents: [a, b], activeExclusions: []))
        let restored = await reopened.documentState(for: a.id)
        XCTAssertEqual(restored?.submissionMetadata?.title, "Original")
        try await reopened.reconcile(excluded)
        let missing = try await reopened.reconcile(.init(libraryID: library, documents: [b], activeExclusions: []))
        XCTAssertEqual(missing.deletedDocuments, [a.id])
        try await reopened.reconcile(.init(libraryID: library, documents: [a, b], activeExclusions: []))
        let replacement = await reopened.documentState(for: a.id)
        XCTAssertEqual(replacement?.status, .baseline)
        XCTAssertNil(replacement?.submissionMetadata)
    }

    func testSurvivingHardLinkPreventsOfflineReviewTransfer() async throws {
        let directory = try makeTempDirectory(prefix: "InboxLinks")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = UUID()
        let identity = FilesystemIdentity(systemNumber: 1, fileNumber: 42)
        func doc(_ path: String) -> ReviewSnapshotDocument {
            makeDoc(libraryID: library, path: path, revision: "same", identity: identity)
        }
        let a = doc("A.md"), b = doc("B.md"), keep = doc("Keep.md")
        let store = try ReviewInboxStore(storageDirectoryURL: directory)
        try await store.reconcile(.init(libraryID: library, documents: [a, keep]))
        _ = try await store.applyReviewRequest(documentID: a.id, expectedRevision: "same", metadata: .init(title: "Original"))
        let result = try await store.reconcile(.init(libraryID: library, documents: [b, keep]))
        XCTAssertTrue(result.renamedDocuments.isEmpty)
        let reopened = try ReviewInboxStore(storageDirectoryURL: directory)
        let survivor = await reopened.documentState(for: b.id)
        XCTAssertEqual(survivor?.status, .baseline)
        XCTAssertNil(survivor?.submissionMetadata)
    }

    func testLegacySubmissionsReceiveDistinctDurableTargetsBeforeSwap() async throws {
        let directory = try makeTempDirectory(prefix: "InboxLegacyTargets")
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = UUID()
        let a = makeDoc(libraryID: library, path: "A.md", revision: "same")
        let b = makeDoc(libraryID: library, path: "B.md", revision: "same")
        let store = try ReviewInboxStore(storageDirectoryURL: directory)
        try await store.reconcile(.init(libraryID: library, documents: [a, b]))
        let db = try XCTUnwrap(ReviewDatabase.open(at: store.stateFileURL, create: false))
        let legacy = PersistedSubmission(id: nil, revision: "same", generation: 0, date: Date(), reason: .reviewRequested, metadata: nil)
        try db.run("UPDATE documents SET submission = ?", [try db.encoded(legacy)])
        let first = try ReviewInboxStore(storageDirectoryURL: directory)
        let original = await first.documentState(for: a.id)
        let target = try XCTUnwrap(original?.inboxTarget)
        XCTAssertNotNil(target.submissionID)
        let other = try ReviewInboxStore(storageDirectoryURL: directory)
        try await other.reconcile(.init(libraryID: library, documents: [a, b], renames: [a.id: b.id, b.id: a.id]))
        let stale = try await first.markReviewed(documentID: a.id, expected: target)
        XCTAssertNotNil(stale.rejection)
        let moved = try await first.markReviewed(documentID: b.id, expected: target)
        XCTAssertTrue(moved.isApplied)
    }

    func testConcurrentStoreCannotReviewReusedPathButTargetFollowsUniqueMove() async throws {
        for revision in ["same", "different"] {
            let directory = try makeTempDirectory(prefix: "InboxReuse")
            defer { try? FileManager.default.removeItem(at: directory) }
            let library = UUID()
            let identity = FilesystemIdentity(systemNumber: 1, fileNumber: 42)
            let a = makeDoc(libraryID: library, path: "A.md", revision: "same", identity: identity)
            let b = makeDoc(libraryID: library, path: "B.md", revision: "same", identity: identity)
            let replacement = makeDoc(libraryID: library, path: "A.md", revision: revision, identity: .init(systemNumber: 1, fileNumber: 43))
            let reader = try ReviewInboxStore(storageDirectoryURL: directory)
            try await reader.reconcile(.init(libraryID: library, documents: [a]))
            let date = Date(timeIntervalSince1970: 100)
            _ = try await reader.applyReviewRequest(documentID: a.id, expectedRevision: "same", at: date)
            let original = await reader.documentState(for: a.id)
            let target = try XCTUnwrap(original?.inboxTarget)
            let writer = try ReviewInboxStore(storageDirectoryURL: directory)
            try await writer.reconcile(.init(libraryID: library, documents: [b, replacement]))
            _ = try await writer.applyReviewRequest(documentID: a.id, expectedRevision: revision, at: date)
            let stale = try await reader.markReviewed(documentID: a.id, expected: target)
            XCTAssertNotNil(stale.rejection)
            let pending = await reader.documentState(for: a.id)
            XCTAssertEqual(pending?.isPendingInInbox, true)
            XCTAssertNotEqual(pending?.submissionID, target.submissionID)
            let moved = try await reader.markReviewed(documentID: b.id, expected: target)
            XCTAssertTrue(moved.isApplied)
            let reviewed = try await writer.markReviewed(documentID: a.id, expected: XCTUnwrap(pending?.inboxTarget))
            XCTAssertTrue(reviewed.isApplied)
            let staleUndo = try await reader.markUnreviewed(documentID: a.id, expected: target)
            XCTAssertNotNil(staleUndo.rejection)
            let reopened = try ReviewInboxStore(storageDirectoryURL: directory)
            let state = await reopened.documentState(for: a.id)
            XCTAssertEqual(state?.status, .reviewed)
        }
    }

    func testHistoryLimitsByEventTimeBeforeAndAfterReopen() async throws {
        let directory = try makeTempDirectory(prefix: "InboxHistory")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try ReviewInboxStore(storageDirectoryURL: directory)
        let library = UUID()
        let a = makeDoc(libraryID: library, path: "A.md", revision: "same")
        try await store.reconcile(.init(libraryID: library, documents: [a], capturedAt: Date(timeIntervalSince1970: 0)))
        let latest = Date(timeIntervalSince1970: 20)
        _ = try await store.markRead(documentID: a.id, expectedRevision: "same", at: latest)
        _ = try await store.applyReviewRequest(documentID: a.id, expectedRevision: "same", at: Date(timeIntervalSince1970: 10))
        let reopened = try ReviewInboxStore(storageDirectoryURL: directory)
        for current in [store, reopened] {
            let history = await current.history(documentID: a.id, limit: 1)
            XCTAssertEqual(history.map(\.kind), [.markedRead(revision: "same")])
        }
        _ = try await store.markReviewed(documentID: a.id, expectedRevision: "same", at: latest)
        let tied = await store.history(documentID: a.id, limit: 2)
        XCTAssertEqual(tied.map(\.kind), [.markedReviewed(revision: "same"), .markedRead(revision: "same")])
    }

    func testDecodedRetentionPolicyUsesInitializerBounds() throws {
        let negative = Data("""
        {"maxBytesPerDocument":-1,"maxTotalBytes":-2,"maxSnapshotCount":-3,"maxHistoryEvents":-4,"maxSnapshotAge":-5}
        """.utf8)
        let decoded = try JSONDecoder().decode(ReviewRetentionPolicy.self, from: negative)
        XCTAssertEqual(decoded, ReviewRetentionPolicy(maxBytesPerDocument: 0, maxTotalBytes: 0, maxSnapshotCount: 0, maxHistoryEvents: 0, maxSnapshotAge: 0))
        for policy in [ReviewRetentionPolicy.default, ReviewRetentionPolicy(maxHistoryEvents: 7, maxSnapshotAge: 2.5)] {
            XCTAssertEqual(try JSONDecoder().decode(ReviewRetentionPolicy.self, from: JSONEncoder().encode(policy)), policy)
        }
    }

    // MARK: - Async Unwrap Helper

    private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }
}

/// Legacy fixtures specify the expected bytes only. Capture generations here for setup
/// so production callers always have to supply the full displayed target.
extension ReviewInboxStore {
    private func fixtureTarget(_ id: DocumentID, revision: String) -> ReviewInboxTarget {
        let state = documentState(for: id)
        return .init(revision: revision, revisionGeneration: state?.revisionGeneration ?? 0, submittedGeneration: state?.submittedGeneration, submissionID: state?.submissionID)
    }

    func markReviewed(documentID: DocumentID, expectedRevision: String, at date: Date = Date()) throws -> ReviewActionResult {
        try markReviewed(documentID: documentID, expected: fixtureTarget(documentID, revision: expectedRevision), at: date)
    }

    func markUnreviewed(documentID: DocumentID, expectedRevision: String, at date: Date = Date()) throws -> ReviewActionResult {
        try markUnreviewed(documentID: documentID, expected: fixtureTarget(documentID, revision: expectedRevision), at: date)
    }
}
