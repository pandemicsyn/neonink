import Foundation

/// Closed author identity for messages in a shared comment thread.
///
/// Only explicit `.human` and `.agent` identities are accepted; untrusted arbitrary author
/// names are rejected during decoding.
public enum SharedCommentAuthor: String, Codable, Hashable, CaseIterable, Sendable {
    case human
    case agent
}

/// A single message in a `SharedCommentThread`.
public struct SharedCommentMessage: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let body: String
    public let author: SharedCommentAuthor
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        body: String,
        author: SharedCommentAuthor,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.body = body
        self.author = author
        self.createdAt = createdAt
    }
}

/// A shared review comment thread anchored to a passage in a document.
///
/// Stored exclusively in `SharedCommentStore`, physically separated from `PrivateNoteStore`.
public struct SharedCommentThread: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var documentID: DocumentID
    public var anchor: TextQuoteAnchor
    public var messages: [SharedCommentMessage]
    public let createdAt: Date
    public var updatedAt: Date
    public var isResolved: Bool
    public var resolvedAt: Date?

    public init(
        id: UUID = UUID(),
        documentID: DocumentID,
        anchor: TextQuoteAnchor,
        messages: [SharedCommentMessage],
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        isResolved: Bool = false,
        resolvedAt: Date? = nil
    ) {
        self.id = id
        self.documentID = documentID
        self.anchor = anchor
        self.messages = messages
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.isResolved = isResolved
        self.resolvedAt = isResolved ? (resolvedAt ?? updatedAt ?? createdAt) : nil
    }
}
