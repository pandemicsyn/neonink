import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewAuthorityRecoveryTests: XCTestCase {
    private let library = UUID()

    private func document(_ path: String, _ revision: String = "original") -> ReviewSnapshotDocument {
        .init(id: .init(libraryID: library, relativePath: path), title: path, contentRevision: revision)
    }

    func testExcludedRevertKeepsRecoveredGenerationUntilTheNoteReturnsForApproval() async throws {
        let root = try makeTempDirectory(prefix: "ReviewExcludedAuthority")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try ReviewInboxStore(storageDirectoryURL: root.appendingPathComponent("Inbox"))
        let reviews = try RevisionReviewStore(stateURL: root.appendingPathComponent("state.json"))
        let note = document("Plan.md")
        let visible = ReviewLibrarySnapshot(libraryID: library, documents: [note])
        try await inbox.reconcile(visible, stageRenames: true)
        let original = DocumentRevisionAuthority(revision: "original", revisionGeneration: 41)
        let approvalResult = try await reviews.approveByHuman(documentID: note.id, expected: original, current: original,
                                                              at: Date(timeIntervalSince1970: 1_700_000_000))
        guard case .approved(let approval) = approvalResult else {
            return XCTFail("Expected the original revision to be approved, got \(approvalResult)")
        }

        // The private store observed both changes while the Inbox was unavailable.
        let edited = DocumentRevisionAuthority(revision: "edit", revisionGeneration: 42)
        let observedEdit = try await reviews.observeRevision(documentID: note.id, current: edited)
        XCTAssertEqual(observedEdit, .observed(edited))
        let reverted = DocumentRevisionAuthority(revision: "original", revisionGeneration: 43)
        let observedRevert = try await reviews.observeRevision(documentID: note.id, current: reverted)
        XCTAssertEqual(observedRevert, .observed(reverted))
        let surviving = await reviews.reconciliationMetadata(in: library)
        let excluded = ReviewLibrarySnapshot(libraryID: library, documents: [], activeExclusions: ["Plan.md"])
        let summary = try await inbox.reconcile(excluded, stageRenames: true, initialChanges: nil, previous: nil, surviving: surviving)
        XCTAssertEqual(summary.excludedDocuments, [note.id])

        let reopened = try ReviewInboxStore(storageDirectoryURL: inbox.storageDirectoryURL)
        let hidden = await reopened.documentState(for: note.id)
        XCTAssertEqual(hidden?.presence, .excluded)
        XCTAssertEqual(hidden?.revisionGeneration, 43)
        let needsRecovery = await reopened.needsAuthorityRecovery(for: library)
        XCTAssertFalse(needsRecovery)
        let restored = try await reopened.reconcile(visible)
        XCTAssertEqual(restored.restoredDocuments, [note.id])
        let state = await reopened.documentState(for: note.id)
        let current = try XCTUnwrap(state)
        XCTAssertEqual(DocumentRevisionAuthority(reviewState: current), reverted)
        let status = await reviews.currentApprovalStatus(for: current)
        XCTAssertEqual(status, .invalidatedByChange(previousApproval: approval, current: reverted))
        let before = await reviews.isRevisionApproved(for: current)
        XCTAssertFalse(before)
        try await reviews.approveByHuman(for: current, expected: reverted)
        let after = await reviews.isRevisionApproved(for: current)
        XCTAssertTrue(after)
    }

    func testRenumberingCurrentRevisionPreservesReadReviewAndSubmissionAcrossRestart() async throws {
        let root = try makeTempDirectory(prefix: "ReviewCurrentAuthority")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try ReviewInboxStore(storageDirectoryURL: root)
        let pending = document("Pending.md"), reviewed = document("Reviewed.md")
        let snapshot = ReviewLibrarySnapshot(libraryID: library, documents: [pending, reviewed])
        try await inbox.reconcile(snapshot, stageRenames: true)
        let metadata = ReviewSubmissionMetadata(message: "Check the rollout")
        let firstRead = Date(timeIntervalSince1970: 1_700_000_000)
        let laterRead = firstRead.addingTimeInterval(1)
        for note in snapshot.documents {
            let request = try await inbox.applyReviewRequest(documentID: note.id, expectedRevision: "original", metadata: metadata)
            _ = try await inbox.markRead(documentID: note.id, expectedRevision: "original", sourceText: "original", at: firstRead)
            if note.id == reviewed.id {
                _ = try await inbox.markReviewed(documentID: note.id, expected: XCTUnwrap(request.documentState?.inboxTarget))
            }
        }
        let history = await inbox.history()
        let current = RevisionReviewStore.ReconciliationMetadata(isDeleted: false, latestAuthority: .init(revision: "original", revisionGeneration: 5))
        try await inbox.reconcile(snapshot, stageRenames: true, initialChanges: nil, previous: nil,
                                  surviving: [pending.id: current, reviewed.id: current])

        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        for note in snapshot.documents {
            let saved = await reopened.documentState(for: note.id)
            let state = try XCTUnwrap(saved)
            let wasReviewed = note.id == reviewed.id
            XCTAssertEqual(state.revisionGeneration, 5)
            XCTAssertEqual(state.submittedGeneration, 5)
            XCTAssertEqual(state.submissionMetadata, metadata)
            XCTAssertTrue(state.isCurrentRevisionRead)
            XCTAssertTrue(state.isCurrentRevisionReviewRequested)
            XCTAssertFalse(state.isModifiedSinceSubmission)
            XCTAssertEqual(state.isCurrentRevisionReviewed, wasReviewed)
            XCTAssertEqual(state.status, wasReviewed ? .reviewed : .readPendingReview)
            let retained = await reopened.retainedLastReadSource(for: note.id)
            XCTAssertEqual(retained?.matchesCurrentRevision, true)
            let repeated = try await reopened.applyReviewRequest(documentID: note.id, expectedRevision: "original", metadata: metadata)
            XCTAssertEqual(repeated, wasReviewed ? .alreadyReviewed(state) : .alreadyRequested(state))
            let repeatedRead = try await reopened.markRead(documentID: note.id, expectedRevision: "original", at: laterRead)
            XCTAssertTrue(repeatedRead.isApplied)
            let reread = await reopened.documentState(for: note.id)
            XCTAssertEqual(reread?.lastReadAt, laterRead)
        }
        let after = await reopened.history()
        XCTAssertEqual(after, history)
    }

    func testAlignmentNeverPromotesReceiptsFromBeforeAnEditRevertOrDeletion() async throws {
        let root = try makeTempDirectory(prefix: "ReviewOlderAuthority")
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try ReviewInboxStore(storageDirectoryURL: root)
        let edited = document("Edited.md"), reverted = document("Reverted.md"), recreated = document("Recreated.md")
        let initial = ReviewLibrarySnapshot(libraryID: library, documents: [edited, reverted, recreated])
        try await inbox.reconcile(initial, stageRenames: true)
        for note in initial.documents {
            let request = try await inbox.applyReviewRequest(documentID: note.id, expectedRevision: "original")
            let read = try await inbox.markRead(documentID: note.id, expectedRevision: "original")
            let reviewed = try await inbox.markReviewed(documentID: note.id, expected: XCTUnwrap(request.documentState?.inboxTarget))
            XCTAssertTrue(read.isApplied)
            XCTAssertTrue(reviewed.isApplied)
            XCTAssertEqual(reviewed.documentState?.isCurrentRevisionRead, true)
            XCTAssertEqual(reviewed.documentState?.isCurrentRevisionReviewed, true)
        }
        try await inbox.reconcile(.init(libraryID: library, documents: [edited, document("Reverted.md", "edit"), recreated]))
        let current = ReviewLibrarySnapshot(libraryID: library, documents: [document("Edited.md", "edit"), reverted, recreated])
        let prior = DocumentRevisionAuthority(revision: "original", revisionGeneration: 5)
        try await inbox.reconcile(current, stageRenames: true, initialChanges: nil, previous: nil, surviving: [
            edited.id: .init(isDeleted: false, latestAuthority: prior),
            reverted.id: .init(isDeleted: false, latestAuthority: prior),
            recreated.id: .init(isDeleted: true, latestAuthority: prior)
        ])
        let reopened = try ReviewInboxStore(storageDirectoryURL: root)
        for note in current.documents {
            let state = await reopened.documentState(for: note.id)
            XCTAssertEqual(state?.revisionGeneration, note.id == reverted.id ? 5 : 6)
            XCTAssertEqual(state?.submittedGeneration, 0)
            XCTAssertEqual(state?.isCurrentRevisionRead, false)
            XCTAssertEqual(state?.isCurrentRevisionReviewed, false)
            XCTAssertEqual(state?.isCurrentRevisionReviewRequested, false)
            XCTAssertEqual(state?.isModifiedSinceSubmission, true)
            if note.id != recreated.id {
                XCTAssertEqual(state?.lastReadRevision, "original")
                XCTAssertEqual(state?.lastReviewedRevision, "original")
            }
        }
    }
}
