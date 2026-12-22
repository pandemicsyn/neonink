import Foundation
import NeonInkCore

public enum ReviewAnnotationAudience: String, CaseIterable, Equatable, Hashable, Sendable {
    case privateNote
    case sharedComment
}

/// Stable identifier pairing an annotation UUID with its explicit kind.
public struct ReviewAnnotationTarget: Equatable, Hashable, Sendable {
    public let id: UUID
    public let kind: ReviewAnnotationAudience

    public init(id: UUID, kind: ReviewAnnotationAudience) {
        self.id = id
        self.kind = kind
    }
}

/// Human operations on a document verified by the caller. Only shared threads accept replies.
public struct WorkspaceAnnotations: Sendable {
    private let notes: PrivateNoteStore
    private let comments: SharedCommentStore

    public init(notes: PrivateNoteStore, comments: SharedCommentStore) {
        self.notes = notes
        self.comments = comments
    }

    public func create(
        in id: DocumentID, audience: ReviewAnnotationAudience, anchor: TextQuoteAnchor, body: String
    ) async throws -> ReviewAnnotationTarget {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        switch audience {
        case .privateNote:
            let note = try await notes.createNote(documentID: id, anchor: anchor, body: text)
            return ReviewAnnotationTarget(id: note.id, kind: .privateNote)
        case .sharedComment:
            let thread = try await comments.startThread(documentID: id, anchor: anchor, body: text)
            return ReviewAnnotationTarget(id: thread.id, kind: .sharedComment)
        }
    }

    public enum Change: Sendable {
        case editPrivateNote(UUID, body: String)
        case reply(UUID, body: String)
        case setResolved(UUID, Bool)
        case reattach(ReviewAnnotationTarget, TextQuoteAnchor)
        case delete(ReviewAnnotationTarget)
    }

    public func apply(_ change: Change, in id: DocumentID) async throws {
        switch change {
        case .editPrivateNote(let note, let body):
            _ = try await notes.updateNote(documentID: id, noteID: note, body: body)
        case .reply(let thread, let body):
            _ = try await comments.reply(documentID: id, threadID: thread, body: body.trimmingCharacters(in: .whitespacesAndNewlines), author: .human)
        case .setResolved(let thread, let resolved):
            if resolved {
                _ = try await comments.resolveThread(documentID: id, threadID: thread)
            } else {
                _ = try await comments.reopenThread(documentID: id, threadID: thread)
            }
        case .reattach(let target, let anchor):
            switch target.kind {
            case .privateNote:
                _ = try await notes.reattachAnchor(documentID: id, noteID: target.id, anchor: anchor)
            case .sharedComment:
                _ = try await comments.reattachAnchor(documentID: id, threadID: target.id, anchor: anchor)
            }
        case .delete(let target):
            switch target.kind {
            case .privateNote:
                try await notes.deleteNote(documentID: id, noteID: target.id)
            case .sharedComment:
                try await comments.deleteThread(documentID: id, threadID: target.id)
            }
        }
    }
}
