import Foundation
import NeonInkCore
import XCTest

final class M2IntegrationAdaptersTests: XCTestCase {
    func testUnavailableComparisonExplainsWhyTheEarlierVersionIsMissing() {
        let id = DocumentID(libraryID: UUID(), relativePath: "Note.md")
        func message(_ reason: RetainedSourceUnavailableReason?) -> String? {
            DocumentChangeComparisonContext(
                documentID: id, title: "Note", relativePath: id.relativePath, format: id.format,
                priorRevision: "a", currentRevision: "b", priorText: nil, currentText: "New",
                priorCapturedAt: nil, unavailableReason: reason, detectedWhileOpen: false
            ).unavailableDescription
        }
        XCTAssertEqual(message(.exceedsPerDocumentLimit(actualBytes: 2, limitBytes: 1)), "The earlier version was too large to keep for comparison.")
        XCTAssertEqual(message(.exceedsTotalBudget(actualBytes: 2, budgetBytes: 1)), "Neon Ink didn’t have enough space to keep the earlier version for comparison.")
        XCTAssertEqual(message(.evictedForBudget), "Neon Ink removed the earlier version to make room for newer versions.")
        for reason: RetainedSourceUnavailableReason? in [.missingFromStorage, .notCaptured, nil] {
            XCTAssertEqual(message(reason), "Neon Ink doesn’t have the earlier version to compare.")
        }
    }

    private func document(
        id: DocumentID, title: String, format: DocumentFormat,
        presence: ReviewDocumentPresence = .present, inboxReason: ReviewInboxReason? = .reviewRequested,
        currentRevision: String, revisionGeneration: UInt64 = 1,
        lastReadRevision: String? = nil, lastReadAt: Date? = nil,
        lastReviewedRevision: String? = nil, lastReviewedAt: Date? = nil,
        lastReviewRequestedRevision: String? = nil, lastReviewRequestedAt: Date? = nil,
        firstSeenAt: Date, lastChangedAt: Date? = nil, renamedFrom: DocumentID? = nil,
        isCurrentRevisionRead: Bool = false, isCurrentRevisionReviewed: Bool = false,
        isCurrentRevisionReviewRequested: Bool = true, status: ReviewRevisionStatus,
        submissionMetadata: ReviewSubmissionMetadata? = nil,
        isModifiedSinceSubmission: Bool = false, isAutomaticSubmission: Bool = false
    ) -> ReviewDocumentState {
        ReviewDocumentState(
            id: id, title: title, format: format, fileSize: 0, modifiedAt: nil, filesystemIdentity: nil,
            presence: presence, origin: .baseline, inboxReason: inboxReason, currentRevision: currentRevision,
            previousRevision: nil, baselineRevision: nil, revisionGeneration: revisionGeneration,
            lastReadRevision: lastReadRevision, lastReadAt: lastReadAt,
            lastReviewedRevision: lastReviewedRevision, lastReviewedAt: lastReviewedAt,
            lastReviewRequestedRevision: lastReviewRequestedRevision, lastReviewRequestedAt: lastReviewRequestedAt,
            submittedGeneration: status == .baseline ? nil : (isModifiedSinceSubmission ? 1 : revisionGeneration),
            firstSeenAt: firstSeenAt, lastSeenAt: firstSeenAt, lastChangedAt: lastChangedAt, renamedFrom: renamedFrom,
            lastRenamedAt: nil, deletedAt: nil, excludedAt: nil, retainedReadSource: nil, retainedSourceUnavailableReason: nil,
            isCurrentRevisionRead: isCurrentRevisionRead, isCurrentRevisionReviewed: isCurrentRevisionReviewed,
            isCurrentRevisionReviewRequested: isCurrentRevisionReviewRequested, status: status, submissionMetadata: submissionMetadata,
            isModifiedSinceSubmission: isModifiedSinceSubmission, isAutomaticSubmission: isAutomaticSubmission
        )
    }

    func testAdapterExcludesBaselineAndNonPresentDocuments() {
        let libID = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_765_000_000)

        let baselineDoc = document(
            id: DocumentID(libraryID: libID, relativePath: "notes/local-only.md"),
            title: "Local Edit",
            format: .markdown,
            presence: .present,
            inboxReason: nil,
            currentRevision: "rev-local-2",
            firstSeenAt: baseDate,
            lastChangedAt: baseDate.addingTimeInterval(30),
            isCurrentRevisionReviewRequested: false,
            status: .baseline
        )
        let deletedSubmittedDoc = document(
            id: DocumentID(libraryID: libID, relativePath: "plans/removed.md"),
            title: "Removed Plan",
            format: .markdown,
            presence: .deleted,
            currentRevision: "rev-del",
            lastReviewRequestedRevision: "rev-del",
            lastReviewRequestedAt: baseDate.addingTimeInterval(60),
            firstSeenAt: baseDate,
            status: .unread
        )
        let activeSubmission = document(
            id: DocumentID(libraryID: libID, relativePath: "plans/migration.md"),
            title: "Migration Plan",
            format: .markdown,
            currentRevision: "rev-sub-1",
            lastReviewRequestedRevision: "rev-sub-1",
            lastReviewRequestedAt: baseDate.addingTimeInterval(90),
            firstSeenAt: baseDate,
            status: .unread,
            isAutomaticSubmission: true
        )

        let rows = ReviewInboxPresentationAdapter.makeRowItems(
            from: [baselineDoc, deletedSubmittedDoc, activeSubmission],
            libraryNamesByID: [libID: "Project"]
        )

        XCTAssertEqual(rows.map(\.documentID), [activeSubmission.id])
        XCTAssertTrue(rows[0].isAutomaticSubmission)
        XCTAssertEqual(rows[0].title, "Migration Plan")
        XCTAssertEqual(rows[0].libraryName, "Project")
        XCTAssertEqual(rows[0].relativePath, "plans/migration.md")
    }

    func testAdapterDerivesReviewedStateFromStatusSoLaterPersonalEditsNeverReopen() {
        let libID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_765_000_100)
        let t2 = Date(timeIntervalSince1970: 1_765_000_200)
        let t3 = Date(timeIntervalSince1970: 1_765_000_300)

        // Reviewed at rev-submitted, then locally edited on disk to rev-personal-edit.
        // Store keeps status == .reviewed and flags isModifiedSinceSubmission == true,
        // even though currentRevision != lastReviewedRevision and isCurrentRevisionReviewed == false.
        let reviewedThenPersonallyEdited = document(
            id: DocumentID(libraryID: libID, relativePath: "plans/rollout.md"),
            title: "Rollout Plan",
            format: .markdown,
            currentRevision: "rev-personal-edit",
            revisionGeneration: 3,
            lastReadRevision: "rev-submitted",
            lastReadAt: t1,
            lastReviewedRevision: "rev-submitted",
            lastReviewedAt: t2,
            lastReviewRequestedRevision: "rev-submitted",
            lastReviewRequestedAt: t1,
            firstSeenAt: t1,
            lastChangedAt: t3,
            isCurrentRevisionRead: false,
            isCurrentRevisionReviewed: false,
            isCurrentRevisionReviewRequested: false,
            status: .reviewed,
            submissionMetadata: ReviewSubmissionMetadata(
                title: "Rollout checklist",
                message: "Initial agent draft",
                agent: "Codex"
            ),
            isModifiedSinceSubmission: true,
            isAutomaticSubmission: false
        )

        let rows = ReviewInboxPresentationAdapter.makeRowItems(
            from: [reviewedThenPersonallyEdited],
            libraryNamesByID: [libID: "Platform"]
        )
        XCTAssertEqual(rows.count, 1)
        let row = rows[0]

        XCTAssertEqual(row.reviewState, .reviewed, "Reviewed status must remain reviewed after unsent personal edits.")
        XCTAssertTrue(row.isReviewed)
        XCTAssertFalse(row.needsReview)
        XCTAssertTrue(row.isModifiedSinceSubmission)
        XCTAssertEqual(row.submittedRevision, "rev-submitted")
        XCTAssertEqual(row.submittedAt, t1)
        XCTAssertEqual(row.activityTimestamp, t1, "Submission timestamp must be preferred over later local disk change.")
        XCTAssertEqual(row.target.revision, "rev-personal-edit")
        XCTAssertEqual(row.readState, .unread)

        // Counts and filters treat this item strictly as reviewed, never reopened into Needs Review or Unread
        let counts = ReviewInboxPresentation.counts(for: rows)
        XCTAssertEqual(
            counts,
            ReviewInboxPresentationCounts(
                needsReview: 0,
                unreadNeedsReview: 0,
                readNeedsReview: 0,
                reviewed: 1
            )
        )
        XCTAssertTrue(ReviewInboxPresentation.filteredEntries(rows, filter: .needsReview).isEmpty)
        XCTAssertTrue(ReviewInboxPresentation.filteredEntries(rows, filter: .unread).isEmpty)
        XCTAssertEqual(ReviewInboxPresentation.filteredEntries(rows, filter: .reviewed).map(\.id), [row.id])

        // Tooltip and VoiceOver never falsely claim the reviewed document was never opened
        XCTAssertTrue(row.hasChangesSinceLastRead)
        XCTAssertFalse(row.statusIndicatorHelpText.localizedCaseInsensitiveContains("without opening"))
        XCTAssertFalse(row.accessibleStatusDescription.localizedCaseInsensitiveContains("without opening"))
        XCTAssertTrue(row.accessibleStatusDescription.contains("previously read"))
    }

    func testStoreLifecycleReviewedOriginalPersonalEditsZeroPendingUnreadAndFreshSubmission() async throws {
        let storageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkAdapterLifecycle-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "plans/rollout.md")
        let t0 = Date(timeIntervalSince1970: 1_765_010_000)

        // 1. Baseline scan: zero Inbox rows, zero pending, zero unread.
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [
                    ReviewSnapshotDocument(id: docID, title: "Rollout Plan", contentRevision: "rev-base")
                ],
                capturedAt: t0
            )
        )
        let baselineRows = await ReviewInboxPresentationAdapter.makeRowItems(
            from: store.documents(in: libID, filter: .allPresent),
            libraryNamesByID: [libID: "Platform"]
        )
        XCTAssertTrue(baselineRows.isEmpty)

        // 2. Original agent submission enters Inbox as pending + unread.
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [
                    ReviewSnapshotDocument(id: docID, title: "Rollout Plan", contentRevision: "rev-sub-1")
                ],
                capturedAt: t0.addingTimeInterval(10)
            )
        )
        let sub1Outcome = try await store.applyReviewRequest(
            documentID: docID,
            expectedRevision: "rev-sub-1",
            at: t0.addingTimeInterval(11),
            metadata: ReviewSubmissionMetadata(
                title: "Initial rollout plan",
                message: "Ready for review.",
                agent: "Codex"
            )
        )
        guard case .requested = sub1Outcome else {
            return XCTFail("Expected .requested for initial submission, got \(sub1Outcome)")
        }

        let pendingRows = await ReviewInboxPresentationAdapter.makeRowItems(
            from: store.documents(in: libID, filter: .allPresent),
            libraryNamesByID: [libID: "Platform"]
        )
        let pendingStoreCounts = await store.counts(in: libID)
        let pendingPresentationCounts = ReviewInboxPresentation.counts(for: pendingRows)
        XCTAssertEqual(pendingStoreCounts.pending, 1)
        XCTAssertEqual(pendingStoreCounts.unread, 1)
        XCTAssertEqual(pendingPresentationCounts.needsReview, 1)
        XCTAssertEqual(pendingPresentationCounts.unreadNeedsReview, 1)
        XCTAssertEqual(ReviewInboxPresentation.filteredEntries(pendingRows, filter: .unread).map(\.documentID), [docID])

        // 3. Reviewer opens (reads) the original submission, then marks it reviewed.
        let readResult = try await store.markRead(
            documentID: docID,
            expectedRevision: "rev-sub-1",
            sourceText: "# Rollout Plan\n\nInitial draft.\n",
            at: t0.addingTimeInterval(20)
        )
        XCTAssertTrue(readResult.isApplied)

        let readPendingRows = await ReviewInboxPresentationAdapter.makeRowItems(
            from: store.documents(in: libID, filter: .allPresent),
            libraryNamesByID: [libID: "Platform"]
        )
        let readPendingCounts = ReviewInboxPresentation.counts(for: readPendingRows)
        XCTAssertEqual(readPendingCounts.needsReview, 1)
        XCTAssertEqual(readPendingCounts.unreadNeedsReview, 0)
        XCTAssertEqual(readPendingCounts.readNeedsReview, 1)

        let reviewResult = try await store.markReviewed(
            documentID: docID,
            expected: XCTUnwrap(readPendingRows.first).target,
            at: t0.addingTimeInterval(30)
        )
        XCTAssertTrue(reviewResult.isApplied)

        // 4. Subsequent personal edits on disk keep zero pending and zero unread, matching store counts,
        //    and tooltips/VoiceOver never claim the reviewed document was never opened.
        for (offset, personalRev) in [(40.0, "rev-personal-1"), (50.0, "rev-personal-2")] {
            _ = try await store.reconcile(
                ReviewLibrarySnapshot(
                    libraryID: libID,
                    documents: [
                        ReviewSnapshotDocument(id: docID, title: "Rollout Plan", contentRevision: personalRev)
                    ],
                    capturedAt: t0.addingTimeInterval(offset)
                )
            )
        }

        let afterPersonalEditStoreCounts = await store.counts(in: libID)
        XCTAssertEqual(afterPersonalEditStoreCounts.pending, 0)
        XCTAssertEqual(afterPersonalEditStoreCounts.unread, 0)
        XCTAssertEqual(afterPersonalEditStoreCounts.readPendingReview, 0)
        XCTAssertEqual(afterPersonalEditStoreCounts.reviewed, 1)

        let afterPersonalEditRows = await ReviewInboxPresentationAdapter.makeRowItems(
            from: store.documents(in: libID, filter: .allPresent),
            libraryNamesByID: [libID: "Platform"]
        )
        XCTAssertEqual(afterPersonalEditRows.count, 1)
        let editedRow = afterPersonalEditRows[0]
        let afterPersonalEditCounts = ReviewInboxPresentation.counts(for: afterPersonalEditRows)
        XCTAssertEqual(
            afterPersonalEditCounts,
            ReviewInboxPresentationCounts(
                needsReview: 0,
                unreadNeedsReview: 0,
                readNeedsReview: 0,
                reviewed: 1
            )
        )
        XCTAssertTrue(ReviewInboxPresentation.filteredEntries(afterPersonalEditRows, filter: .needsReview).isEmpty)
        XCTAssertTrue(ReviewInboxPresentation.filteredEntries(afterPersonalEditRows, filter: .unread).isEmpty)
        XCTAssertEqual(
            ReviewInboxPresentation.filteredEntries(afterPersonalEditRows, filter: .reviewed).map(\.documentID),
            [docID]
        )
        XCTAssertTrue(editedRow.isReviewed)
        XCTAssertTrue(editedRow.isModifiedSinceSubmission)
        XCTAssertTrue(editedRow.hasChangesSinceLastRead)
        XCTAssertFalse(editedRow.statusIndicatorHelpText.localizedCaseInsensitiveContains("without opening"))
        XCTAssertFalse(editedRow.accessibleStatusDescription.localizedCaseInsensitiveContains("without opening"))
        XCTAssertTrue(editedRow.accessibleStatusDescription.contains("previously read"))

        // 5. Fresh agent submission returns the document to Needs Review and Unread.
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [
                    ReviewSnapshotDocument(id: docID, title: "Rollout Plan", contentRevision: "rev-sub-2")
                ],
                capturedAt: t0.addingTimeInterval(60)
            )
        )
        let sub2Outcome = try await store.applyReviewRequest(
            documentID: docID,
            expectedRevision: "rev-sub-2",
            at: t0.addingTimeInterval(61),
            metadata: ReviewSubmissionMetadata(
                title: "Updated rollout plan",
                message: "Incorporated feedback and refreshed timeline.",
                agent: "Codex"
            )
        )
        guard case .requested = sub2Outcome else {
            return XCTFail("Expected .requested for fresh submission, got \(sub2Outcome)")
        }

        let freshStoreCounts = await store.counts(in: libID)
        XCTAssertEqual(freshStoreCounts.pending, 1)
        XCTAssertEqual(freshStoreCounts.unread, 1)
        XCTAssertEqual(freshStoreCounts.reviewed, 0)

        let freshRows = await ReviewInboxPresentationAdapter.makeRowItems(
            from: store.documents(in: libID, filter: .allPresent),
            libraryNamesByID: [libID: "Platform"]
        )
        XCTAssertEqual(freshRows.count, 1)
        let freshRow = freshRows[0]
        let freshCounts = ReviewInboxPresentation.counts(for: freshRows)
        XCTAssertEqual(
            freshCounts,
            ReviewInboxPresentationCounts(
                needsReview: 1,
                unreadNeedsReview: 1,
                readNeedsReview: 0,
                reviewed: 0
            )
        )
        XCTAssertEqual(ReviewInboxPresentation.filteredEntries(freshRows, filter: .needsReview).map(\.documentID), [docID])
        XCTAssertEqual(ReviewInboxPresentation.filteredEntries(freshRows, filter: .unread).map(\.documentID), [docID])
        XCTAssertTrue(ReviewInboxPresentation.filteredEntries(freshRows, filter: .reviewed).isEmpty)
        XCTAssertTrue(freshRow.needsReview)
        XCTAssertTrue(freshRow.isUnreadPendingReview)
        XCTAssertFalse(freshRow.isModifiedSinceSubmission)
        XCTAssertEqual(freshRow.title, "Updated rollout plan")
        XCTAssertTrue(freshRow.statusIndicatorHelpText.contains("awaiting review"))
        XCTAssertTrue(freshRow.accessibleStatusDescription.contains("Needs review"))
    }

    func testAdapterKeepsReadAndReviewIndependentAndHandlesContentRevertGeneration() {
        let libID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_765_001_000)

        // Content reverted back to "rev-A" at generation 2, so lastReadRevision == currentRevision
        // while isCurrentRevisionRead == false and status == .unread.
        let revertedPending = document(
            id: DocumentID(libraryID: libID, relativePath: "notes/spec.md"),
            title: "Spec",
            format: .markdown,
            currentRevision: "rev-A",
            revisionGeneration: 2,
            lastReadRevision: "rev-A",
            lastReadAt: t1,
            lastReviewedRevision: "rev-A",
            lastReviewedAt: t1,
            lastReviewRequestedRevision: "rev-A",
            lastReviewRequestedAt: t1.addingTimeInterval(60),
            firstSeenAt: t1,
            isCurrentRevisionRead: false,
            isCurrentRevisionReviewed: false,
            status: .unread
        )

        let readPending = document(
            id: DocumentID(libraryID: libID, relativePath: "reports/bench.html"),
            title: "Benchmark",
            format: .html,
            currentRevision: "rev-B",
            lastReadRevision: "rev-B",
            lastReadAt: t1.addingTimeInterval(70),
            lastReviewRequestedRevision: "rev-B",
            lastReviewRequestedAt: t1.addingTimeInterval(50),
            firstSeenAt: t1,
            isCurrentRevisionRead: true,
            isCurrentRevisionReviewed: false,
            status: .readPendingReview
        )

        let unopenedReviewed = document(
            id: DocumentID(libraryID: libID, relativePath: "notes/changelog.md"),
            title: "Changelog",
            format: .markdown,
            currentRevision: "rev-C",
            lastReviewedRevision: "rev-C",
            lastReviewedAt: t1.addingTimeInterval(80),
            lastReviewRequestedRevision: "rev-C",
            lastReviewRequestedAt: t1.addingTimeInterval(40),
            firstSeenAt: t1,
            isCurrentRevisionRead: false,
            isCurrentRevisionReviewed: true,
            status: .reviewed
        )

        let rows = ReviewInboxPresentationAdapter.makeRowItems(
            from: [unopenedReviewed, readPending, revertedPending],
            libraryNamesByID: [libID: "Engineering"]
        )

        // Ordered newest submission timestamp first
        XCTAssertEqual(rows.map(\.documentID), [revertedPending.id, readPending.id, unopenedReviewed.id])

        XCTAssertTrue(rows[0].isUnread)
        XCTAssertTrue(rows[0].needsReview)
        XCTAssertEqual(rows[0].target, ReviewInboxTarget(revision: "rev-A", revisionGeneration: 2, submittedGeneration: 2))
        XCTAssertTrue(rows[0].hasChangesSinceLastRead)

        XCTAssertTrue(rows[1].isRead)
        XCTAssertTrue(rows[1].isReadPendingReview)
        XCTAssertTrue(rows[1].needsReview)
        XCTAssertEqual(rows[1].format, .html)

        XCTAssertTrue(rows[2].isUnread)
        XCTAssertTrue(rows[2].isReviewed)
        XCTAssertFalse(rows[2].needsReview)
    }

    func testAdapterMapsSubmissionMetadataSessionsTimestampsAndDuplicateDisambiguation() {
        let libA = UUID()
        let libB = UUID()
        let tBase = Date(timeIntervalSince1970: 1_765_002_000)
        let codexUUID = "22222222-2222-4222-8222-222222222222"
        let claudeUUID = "550e8400-e29b-41d4-a716-446655440000"

        // Older disk mtime, newer explicit submission timestamp -> must sort first!
        let codexDoc = document(
            id: DocumentID(libraryID: libA, relativePath: "docs/README.md"),
            title: "Repository README",
            format: .markdown,
            currentRevision: "rev-codex-123456789",
            lastReviewRequestedRevision: "rev-codex-123456789",
            lastReviewRequestedAt: tBase.addingTimeInterval(500),
            firstSeenAt: tBase,
            lastChangedAt: tBase.addingTimeInterval(10),
            status: .unread,
            submissionMetadata: ReviewSubmissionMetadata(
                title: " Clarify MCP quickstart ",
                message: "Trimmed setup to three steps and verified copy.",
                agent: "Codex",
                session: ReviewSessionReference(
                    provider: "codex",
                    id: codexUUID
                )
            ),
            isModifiedSinceSubmission: false,
            isAutomaticSubmission: false
        )

        // Newer disk mtime, older submission timestamp -> must sort second!
        let claudeDoc = document(
            id: DocumentID(libraryID: libB, relativePath: "guides/README.md"),
            title: "Guides README",
            format: .markdown,
            currentRevision: "rev-claude-987654321",
            lastReviewRequestedRevision: "rev-claude-987654321",
            lastReviewRequestedAt: tBase.addingTimeInterval(200),
            firstSeenAt: tBase,
            lastChangedAt: tBase.addingTimeInterval(900),
            isCurrentRevisionRead: true,
            status: .readPendingReview,
            submissionMetadata: ReviewSubmissionMetadata(
                title: nil,
                message: "Added HTML report screenshots and failure modes.",
                agent: "Claude Code",
                session: ReviewSessionReference(
                    provider: "claude-code",
                    id: claudeUUID
                )
            ),
            isModifiedSinceSubmission: true,
            isAutomaticSubmission: true
        )

        // Minimal automatic submission with no display metadata and an invalid session ID
        let minimalDoc = document(
            id: DocumentID(libraryID: libB, relativePath: "reports/latency.html"),
            title: "Latency Report",
            format: .html,
            currentRevision: "rev-min-1",
            lastReviewRequestedRevision: "rev-min-1",
            lastReviewRequestedAt: tBase.addingTimeInterval(100),
            firstSeenAt: tBase,
            status: .unread,
            submissionMetadata: ReviewSubmissionMetadata(
                session: ReviewSessionReference(
                    provider: "unknown",
                    id: "bad id"
                )
            ),
            isAutomaticSubmission: true
        )

        let rows = ReviewInboxPresentationAdapter.makeRowItems(
            from: [minimalDoc, claudeDoc, codexDoc],
            libraryNamesByID: [libA: "Core Repo", libB: "Docs Repo"]
        )

        XCTAssertEqual(rows.map(\.documentID), [codexDoc.id, claudeDoc.id, minimalDoc.id])

        // 1. Codex submission prefers submitted title while keeping real file + library + documentTitle
        XCTAssertEqual(rows[0].title, "Clarify MCP quickstart")
        XCTAssertEqual(rows[0].documentTitle, "Repository README")
        XCTAssertEqual(rows[0].submittedTitle, "Clarify MCP quickstart")
        XCTAssertEqual(rows[0].fileName, "README.md")
        XCTAssertEqual(rows[0].relativePath, "docs/README.md")
        XCTAssertEqual(rows[0].libraryName, "Core Repo")
        XCTAssertTrue(rows[0].isDuplicateFileName)
        XCTAssertEqual(rows[0].agentName, "Codex")
        XCTAssertEqual(rows[0].submissionMessage, "Trimmed setup to three steps and verified copy.")
        XCTAssertEqual(rows[0].submittedAt, tBase.addingTimeInterval(500))
        XCTAssertEqual(rows[0].activityTimestamp, tBase.addingTimeInterval(500))
        XCTAssertEqual(
            rows[0].conversationAction?.kind,
            .openInCodex(url: URL(string: "codex://threads/\(codexUUID)")!)
        )

        // 2. Claude Code submission falls back to document title when submitted title absent
        XCTAssertEqual(rows[1].title, "Guides README")
        XCTAssertNil(rows[1].submittedTitle)
        XCTAssertTrue(rows[1].isDuplicateFileName)
        XCTAssertTrue(rows[1].isModifiedSinceSubmission)
        XCTAssertTrue(rows[1].isAutomaticSubmission)
        XCTAssertEqual(rows[1].submittedAt, tBase.addingTimeInterval(200))
        XCTAssertEqual(
            rows[1].conversationAction?.kind,
            .copyClaudeResumeCommand(command: "claude --resume \(claudeUUID)")
        )

        // 3. The invalid session ID leaves the minimal submission without a conversation action
        XCTAssertEqual(rows[2].title, "Latency Report")
        XCTAssertNil(rows[2].agentName)
        XCTAssertNil(rows[2].submissionMessage)
        XCTAssertNil(rows[2].conversationAction)
        XCTAssertFalse(rows[2].isDuplicateFileName)
        XCTAssertEqual(rows[2].format, .html)
    }

    func testAdapterPreservesFullCoreMetadataLengthsAndRejectsMaliciousSessionInputs() {
        let libID = UUID()
        let tBase = Date(timeIntervalSince1970: 1_765_020_000)

        let title160 = String(repeating: "t", count: 160)
        let docTitle160 = String(repeating: "d", count: 160)
        let agent80 = String(repeating: "a", count: 80)
        let message1000 = String(repeating: "m", count: 499) + "\n\n" + String(repeating: "n", count: 499)
        let provider64 = String(repeating: "p", count: 64)
        let sessionID256 = String(repeating: "s", count: 256)

        let fullLengthSource = document(
            id: DocumentID(libraryID: libID, relativePath: "docs/full-lengths.md"),
            title: docTitle160,
            format: .markdown,
            currentRevision: "rev-full",
            lastReviewRequestedRevision: "rev-full",
            lastReviewRequestedAt: tBase.addingTimeInterval(10),
            firstSeenAt: tBase,
            status: .unread,
            submissionMetadata: ReviewSubmissionMetadata(
                title: title160,
                message: message1000,
                agent: agent80,
                session: ReviewSessionReference(provider: provider64, id: sessionID256)
            )
        )

        let maliciousSessionSource = document(
            id: DocumentID(libraryID: libID, relativePath: "docs/malicious.md"),
            title: "Malicious Session",
            format: .markdown,
            currentRevision: "rev-mal",
            lastReviewRequestedRevision: "rev-mal",
            lastReviewRequestedAt: tBase,
            firstSeenAt: tBase,
            status: .unread,
            submissionMetadata: ReviewSubmissionMetadata(
                title: "  \u{202E}Safe **plain** title\u{0007}  ",
                message: "Line 1\r\nLine 2\u{202E}",
                agent: "Agent\u{0000} X",
                session: ReviewSessionReference(
                    provider: "bad provider!",
                    id: "bad; rm -rf /"
                )
            )
        )

        let rows = ReviewInboxPresentationAdapter.makeRowItems(
            from: [maliciousSessionSource, fullLengthSource],
            libraryNamesByID: [libID: "Security"]
        )
        XCTAssertEqual(rows.count, 2)

        let fullRow = rows[0]
        XCTAssertEqual(fullRow.submittedTitle, title160)
        XCTAssertEqual(fullRow.title, title160)
        XCTAssertEqual(fullRow.documentTitle, docTitle160)
        XCTAssertEqual(fullRow.agentName, agent80)
        XCTAssertEqual(fullRow.submissionMessage, message1000)
        XCTAssertEqual(fullRow.conversationAction?.kind, .copySessionID(sessionID: sessionID256))
        XCTAssertEqual(fullRow.conversationAction?.providerLabel, provider64)
        XCTAssertEqual(fullRow.conversationAction?.safeSessionID, sessionID256)

        let maliciousRow = rows[1]
        XCTAssertEqual(maliciousRow.title, "Safe **plain** title")
        XCTAssertEqual(maliciousRow.submissionMessage, "Line 1\nLine 2")
        XCTAssertEqual(maliciousRow.agentName, "Agent X")
        XCTAssertNil(maliciousRow.conversationAction)
    }
}
