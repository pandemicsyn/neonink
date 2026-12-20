import Foundation

/// A human-only private note or highlight anchored to a passage in a document.
///
/// Private notes live exclusively in `PrivateNoteStore`, physically separated from
/// `SharedCommentStore` and outside user libraries, and are never implicitly converted
/// into shared comments.
public struct PrivateNote: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public var documentID: DocumentID
    public var anchor: TextQuoteAnchor
    public var body: String
    public let createdAt: Date
    public var updatedAt: Date

    /// `true` when this private annotation is a highlight with no note text.
    public var isHighlightOnly: Bool {
        body.isEmpty
    }

    public init(
        id: UUID = UUID(),
        documentID: DocumentID,
        anchor: TextQuoteAnchor,
        body: String = "",
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.documentID = documentID
        self.anchor = anchor
        self.body = body
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}
