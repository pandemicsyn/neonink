import Foundation

public struct MCPMoveDocumentRequest: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let destinationPath: String
    public let expectedRevision: String
    public let preview: Bool
    public let previewID: String?
    public let allowUnrepairedLinks: Bool
    public let meta: ReviewSubmissionMetadata?

    public init(
        libraryID: UUID, path: String, destinationPath: String, expectedRevision: String,
        preview: Bool = true, previewID: String? = nil, allowUnrepairedLinks: Bool = false,
        meta: ReviewSubmissionMetadata? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.destinationPath = destinationPath
        self.expectedRevision = expectedRevision
        self.preview = preview
        self.previewID = previewID
        self.allowUnrepairedLinks = allowUnrepairedLinks
        self.meta = meta
    }
}

/// Only the referring path and proposed change cross the wire. Never serialize
/// the native plan, skipped paths, filesystem identities or repair errors.
public struct MCPMoveDocumentResponse: Codable, Equatable, Sendable {
    public struct LinkChange: Codable, Equatable, Sendable {
        public enum Effect: String, Codable, Sendable { case broken, changed }
        public let path: String
        public let link: String
        public let effect: Effect
        public let replacement: String?

        public init(path: String, link: String, effect: Effect, replacement: String?) {
            self.path = path
            self.link = link
            self.effect = effect
            self.replacement = replacement
        }
    }

    public struct Repair: Codable, Equatable, Sendable {
        public let path: String
        public let resultingRevision: String
        public let reviewQueued: Bool
        public let reviewWarning: String?

        public init(path: String, resultingRevision: String, reviewQueued: Bool, reviewWarning: String?) {
            self.path = path
            self.resultingRevision = resultingRevision
            self.reviewQueued = reviewQueued
            self.reviewWarning = reviewWarning
        }

        private enum CodingKeys: String, CodingKey {
            case path
            case resultingRevision = "resulting_revision"
            case reviewQueued = "review_queued"
            case reviewWarning = "review_warning"
        }
    }

    public let libraryID: String
    public let path: String
    public let destinationPath: String
    public let resultingRevision: String
    public let preview: Bool
    public let applied: Bool
    public let previewID: String
    public let linkChanges: [LinkChange]
    public let skippedCount: Int
    public let requiresLinkConsent: Bool
    public let repairs: [Repair]
    public let remainingRepairs: [String]

    public init(
        request: MCPMoveDocumentRequest, previewID: String, linkChanges: [LinkChange], skippedCount: Int,
        repairs: [Repair] = [], remainingRepairs: [String] = []
    ) {
        self.libraryID = request.libraryID.uuidString.lowercased()
        self.path = request.path
        self.destinationPath = request.destinationPath
        self.resultingRevision = request.expectedRevision
        self.preview = request.preview
        self.applied = !request.preview
        self.previewID = previewID
        self.linkChanges = linkChanges
        self.skippedCount = skippedCount
        self.requiresLinkConsent = skippedCount > 0 || linkChanges.contains { $0.replacement == nil }
        self.repairs = repairs
        self.remainingRepairs = remainingRepairs
    }

    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path, preview, applied, repairs
        case destinationPath = "destination_path"
        case resultingRevision = "resulting_revision"
        case previewID = "preview_id"
        case linkChanges = "link_changes"
        case skippedCount = "skipped_count"
        case requiresLinkConsent = "requires_link_consent"
        case remainingRepairs = "remaining_repairs"
    }
}
