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
        _ = try await inbox.apply(.read(sourceText: first.sourceText), to: id, expectedRevision: first.contentRevision)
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

        _ = try await scan("B")
        let stale = await inbox.reviewPending(rows)
        XCTAssertEqual(stale.stale, 1)
        let reverted = try await scan("A")
        let current = await inbox.documentState(for: id)
        let latest = try XCTUnwrap(current)
        XCTAssertNotEqual(latest.revisionGeneration, authority.revisionGeneration)
        let refused = try await revisions.apply(.approve, to: reverted, state: latest, expected: authority)
        XCTAssertNotNil(refused)
        let after = await revisions.reviewSnapshot(for: latest)
        XCTAssertFalse(after.approvalStatus.isApproved)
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
        try await annotations.apply(.delete(note), in: id)
        let remaining = try await comments.threads(for: id)
        XCTAssertEqual(remaining.map(\.isResolved), [true])
        let deleted = try await notes.notes(for: id)
        XCTAssertTrue(deleted.isEmpty)
    }
}
