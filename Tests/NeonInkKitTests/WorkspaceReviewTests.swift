import Foundation
import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class WorkspaceReviewTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testInboxAndApprovalStaySeparateAcrossEditsAndReverts() async throws {
        let library = try LibraryRecord(displayName: "Notes", rootPath: temporaryDirectory().path)
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let storage = try temporaryDirectory()
        let inbox = try ReviewInboxStore(storageDirectoryURL: storage)
        let revisions = try RevisionReviewStore(stateURL: storage.appendingPathComponent("state.json"))

        func scan(_ text: String) async throws -> LoadedDocument {
            try Data(text.utf8).write(to: URL(fileURLWithPath: library.rootPath).appendingPathComponent(id.relativePath))
            let document = try await WorkspaceDocument.read(id, in: library).document
            let record = ReviewSnapshotDocument(
                id: id, title: "Plan", format: id.format, contentRevision: document.contentRevision,
                fileSize: document.fileSizeBytes, modifiedAt: nil, filesystemIdentity: nil
            )
            _ = try await inbox.reconcile(ReviewLibrarySnapshot(libraryID: library.id, documents: [record]))
            return document
        }

        let first = try await scan("A")
        let request = MCPReviewRequest(libraryID: library.id, path: id.relativePath, revision: first.contentRevision)
        let submitted = try await inbox.applyValidatedSubmission(request)
        XCTAssertEqual(submitted?.changed, true)
        _ = try await inbox.markRead(documentID: id, expectedRevision: first.contentRevision, sourceText: first.sourceText)
        let pending = await inbox.documentState(for: id)
        let state = try XCTUnwrap(pending)
        XCTAssertTrue(state.isPendingInInbox)
        let rows = ReviewInboxPresentationAdapter.makeRowItems(from: [state], libraryNamesByID: [library.id: "Notes"])
        let reviewed = await inbox.reviewPending(rows)
        XCTAssertEqual(reviewed.applied, 1)
        let duplicate = try await inbox.applyValidatedSubmission(request)
        XCTAssertEqual(duplicate?.resolution, .alreadyReviewed)
        let before = await revisions.reviewSnapshot(for: state)
        XCTAssertFalse(before.approvalStatus.isApproved)
        let authority = DocumentRevisionAuthority(reviewState: state)
        let rejection = try await revisions.apply(.approve, to: first, state: state, expected: authority)
        XCTAssertNil(rejection)
        let approved = await revisions.reviewSnapshot(for: state)
        XCTAssertTrue(approved.approvalStatus.isApproved)

        let revoked = try await revisions.apply(.revoke, to: first, state: state, expected: authority)
        XCTAssertNil(revoked)
        let unapproved = await revisions.reviewSnapshot(for: state)
        XCTAssertFalse(unapproved.approvalStatus.isApproved)
        let advanced = try await revisions.apply(.advance, to: first, state: state, expected: authority)
        XCTAssertNil(advanced)
        let advancedBaseline = await revisions.baselineSnapshot(for: id)
        let baseline = try XCTUnwrap(advancedBaseline)
        XCTAssertEqual(baseline.text, "A")
        XCTAssertEqual(baseline.metadata.authority, authority)
        let afterAdvance = await revisions.reviewSnapshot(for: state)
        XCTAssertFalse(afterAdvance.approvalStatus.isApproved)
        let restored = try await revisions.apply(.approve, to: first, state: state, expected: authority)
        XCTAssertNil(restored)
        let reapproved = await revisions.reviewSnapshot(for: state)
        XCTAssertTrue(reapproved.approvalStatus.isApproved)

        let otherID = DocumentID(libraryID: library.id, relativePath: "other.md")
        try Data("A".utf8).write(to: URL(fileURLWithPath: library.rootPath).appendingPathComponent(otherID.relativePath))
        let other = try await WorkspaceDocument.read(otherID, in: library).document
        let mismatch = try await revisions.apply(.approve, to: other, state: state, expected: authority)
        XCTAssertEqual(mismatch, .documentMismatch(expected: id, actual: otherID))
        let second = try await scan("B")
        let drift = try await revisions.apply(.approve, to: second, state: state, expected: authority)
        guard case .staleRevision = drift else { return XCTFail("Accepted different loaded bytes") }
        let deferred = try await inbox.applyValidatedSubmission(request)
        XCTAssertNil(deferred)
        let stale = await inbox.reviewPending(rows)
        XCTAssertEqual(stale.stale, 1)
        let reverted = try await scan("A")
        let revertedBulk = await inbox.reviewPending(rows)
        XCTAssertEqual(revertedBulk.stale, 1)
        XCTAssertEqual(revertedBulk.applied, 0)
        let current = await inbox.documentState(for: id)
        let latest = try XCTUnwrap(current)
        XCTAssertNotEqual(latest.revisionGeneration, authority.revisionGeneration)
        let refused = try await revisions.apply(.approve, to: reverted, state: latest, expected: authority)
        XCTAssertNotNil(refused)
        let after = await revisions.reviewSnapshot(for: latest)
        XCTAssertFalse(after.approvalStatus.isApproved)
    }

    func testLateAutomaticSubmissionKeepsTheExplicitSessionInALegacyReceipt() async throws {
        let library = try LibraryRecord(displayName: "Notes", rootPath: temporaryDirectory().path)
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        try Data("A".utf8).write(to: URL(fileURLWithPath: library.rootPath).appendingPathComponent(id.relativePath))
        let revision = try await WorkspaceDocument.read(id, in: library).document.contentRevision
        let storage = try temporaryDirectory()
        let inbox = try ReviewInboxStore(storageDirectoryURL: storage)
        let queue = MCPReviewQueue(stateURL: storage.appendingPathComponent("state.json"))
        _ = try await inbox.reconcile(ReviewLibrarySnapshot(libraryID: library.id, documents: [ReviewSnapshotDocument(
            id: id, title: "Plan", format: id.format, contentRevision: revision,
            fileSize: 1, modifiedAt: nil, filesystemIdentity: nil
        )]))

        func submit(_ metadata: ReviewSubmissionMetadata, automatic: Bool) throws -> Bool {
            try queue.submit(
                library: library, path: id.relativePath, revision: revision, requestedAt: Date(),
                metadata: metadata, isAutomatic: automatic
            )
        }
        // The app passes the metadata kept by the Inbox to the receipt in the same way.
        func deliver() async throws -> (request: MCPReviewRequest, changed: Bool, metadata: ReviewSubmissionMetadata?) {
            let pending = try queue.pendingRequests()
            XCTAssertEqual(pending.count, 1)
            let request = try XCTUnwrap(pending.first)
            let result = try await inbox.applyValidatedSubmission(request)
            let applied = try XCTUnwrap(result)
            try queue.complete(request, resolution: applied.resolution, appliedMetadata: applied.appliedMetadata)
            return (request, applied.changed, applied.appliedMetadata)
        }

        let original = ReviewSubmissionMetadata(
            session: ReviewSessionReference(provider: "codex", id: "11111111-1111-4111-8111-111111111111")
        )
        let replacement = ReviewSubmissionMetadata(
            session: ReviewSessionReference(provider: "claude", id: "22222222-2222-4222-8222-222222222222")
        )
        XCTAssertTrue(try submit(original, automatic: false))
        let first = try await deliver()
        XCTAssertTrue(first.changed)

        // Older receipts have no fingerprint for the provider and ID together.
        let receiptURL = queue.acknowledgedDirectoryURL.appendingPathComponent("\(first.request.id).json")
        var receipt = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: receiptURL)) as? [String: Any])
        receipt["metadata_hashes"] = ["session_provider": "old", "session_id": "old", "session": "legacy"]
        try JSONSerialization.data(withJSONObject: receipt).write(to: receiptURL)

        XCTAssertTrue(try submit(replacement, automatic: true))
        let late = try await deliver()
        XCTAssertFalse(late.changed)
        XCTAssertEqual(late.metadata, original)
        XCTAssertFalse(try submit(original, automatic: false), "The session already in the Inbox must not be queued again.")
        XCTAssertTrue(try submit(replacement, automatic: false), "An explicit change of session must be queued.")
    }

    func testPrivateEditsNeverEnterSharedThread() async throws {
        let url = try temporaryDirectory().appendingPathComponent("state.json")
        let notes = PrivateNoteStore(stateURL: url)
        let comments = SharedCommentStore(stateURL: url)
        let annotations = WorkspaceAnnotations(notes: notes, comments: comments)
        let id = DocumentID(libraryID: UUID(), relativePath: "plan.md")
        let anchor = try XCTUnwrap(TextQuoteAnchor.capture(
            in: "Plan", range: NSRange(location: 0, length: 4), surface: .markdownSource, revision: "A"
        ))
        let note = try await annotations.create(in: id, audience: .privateNote, anchor: anchor, body: "")
        let thread = try await annotations.create(in: id, audience: .sharedComment, anchor: anchor, body: "Question")
        try await annotations.apply(.editPrivateNote(note.id, body: "Private"), in: id)
        try await annotations.apply(.reply(thread.id, body: " Answer "), in: id)
        let privateNotes = try await notes.notes(for: id)
        XCTAssertEqual(privateNotes.map(\.body), ["Private"])
        let shared = try await comments.threads(for: id)
        XCTAssertEqual(shared.flatMap(\.messages).map(\.body), ["Question", "Answer"])
        XCTAssertEqual(shared.first?.messages.last?.author, .human)
        XCTAssertEqual(shared.first?.isResolved, false)
        try await annotations.apply(.setResolved(thread.id, true), in: id)
        let moved = try XCTUnwrap(TextQuoteAnchor.capture(
            in: "Changed", range: NSRange(location: 0, length: 7), surface: .markdownSource, revision: "B"
        ))
        try await annotations.apply(.reattach(note, moved), in: id)
        let updated = try await notes.notes(for: id)
        XCTAssertEqual(updated.first?.anchor, moved)
        try await annotations.apply(.delete(note), in: id)
        let remaining = try await comments.threads(for: id)
        XCTAssertEqual(remaining.map(\.isResolved), [true])
        let deleted = try await notes.notes(for: id)
        XCTAssertTrue(deleted.isEmpty)
        XCTAssertEqual(remaining.first?.anchor, anchor)
        try await annotations.apply(.setResolved(thread.id, false), in: id)
        try await annotations.apply(.reattach(thread, moved), in: id)
        let reopened = try await comments.threads(for: id)
        XCTAssertEqual(reopened.first?.isResolved, false)
        XCTAssertEqual(reopened.first?.anchor, moved)
        try await annotations.apply(.delete(thread), in: id)
        let empty = try await comments.threads(for: id)
        XCTAssertTrue(empty.isEmpty)
    }
}
