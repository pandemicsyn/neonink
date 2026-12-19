import Foundation

/// A durable cross-process review request submitted for a specific document revision.
///
/// Encoded with `snake_case` keys for consistency with the MCP wire contract.
public struct MCPReviewRequest: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let requestedAt: Date

    public var documentID: DocumentID {
        DocumentID(libraryID: libraryID, relativePath: path)
    }

    public var format: DocumentFormat? {
        DocumentFormat.from(fileExtension: (path as NSString).pathExtension)
    }

    public init(
        id: String? = nil,
        libraryID: UUID,
        path: String,
        revision: String,
        requestedAt: Date = Date()
    ) {
        self.id = id ?? Self.makeRequestID(libraryID: libraryID, path: path, revision: revision)
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.requestedAt = requestedAt
    }

    /// Deterministic deduplication identifier bound to `(libraryID, path, revision)`.
    public static func makeRequestID(libraryID: UUID, path: String, revision: String) -> String {
        let normalizedPath = path.precomposedStringWithCanonicalMapping
        let payload = "\(libraryID.uuidString.lowercased())\0\(normalizedPath)\0\(revision)"
        return DocumentRevisionHasher.sha256Hex(data: Data(payload.utf8))
    }

    private enum CodingKeys: String, CodingKey {
        case id = "request_id"
        case libraryID = "library_id"
        case path
        case revision
        case requestedAt = "requested_at"
    }
}

/// Resolution recorded when the app consumes a pending `MCPReviewRequest`.
public enum MCPReviewRequestResolution: String, Codable, Equatable, Hashable, Sendable {
    /// Request was accepted into `ReviewInboxStore` (newly surfaced or deduplicated).
    case applied
    /// Target revision was already explicitly reviewed by the user; left reviewed.
    case alreadyReviewed = "already_reviewed"
    /// Target file was missing, excluded, non-regular, or had moved to a different revision.
    case stale
}

/// Result of validating a pending `MCPReviewRequest` against the current library files on disk.
public enum MCPReviewDiskValidation: Equatable, Hashable, Sendable {
    /// The file exists inside the library, is a non-excluded regular Markdown or HTML file,
    /// and its exact byte SHA-256 matches `request.revision`.
    case matchesCurrentDisk
    /// The file is missing, excluded, non-regular/symlink, unsupported, or has moved to another revision.
    case stale(currentDiskRevision: String?)
    /// The library root directory itself is currently unavailable or unreadable.
    case libraryUnavailable
}

/// Errors thrown by `MCPReviewQueue`.
///
/// Intentionally omits host filesystem paths and private library root metadata.
public enum MCPReviewQueueError: Error, LocalizedError, Equatable, Sendable {
    case invalidRelativePath
    case unsupportedDocumentFormat
    case excludedPath
    case invalidRevisionFormat
    case storageFailure(operation: String)

    public var errorDescription: String? {
        switch self {
        case .invalidRelativePath:
            return "Review request path must be a normalized relative path without traversal."
        case .unsupportedDocumentFormat:
            return "Review requests are only supported for Markdown and HTML documents."
        case .excludedPath:
            return "Review request path is excluded from the library."
        case .invalidRevisionFormat:
            return "Review request revision must be a lowercase 64-character SHA-256 hex digest."
        case .storageFailure(let operation):
            return "Review request queue \(operation) failed."
        }
    }
}

struct PersistedMCPReviewReceipt: Codable, Equatable, Sendable {
    let requestID: String
    let libraryID: UUID
    let path: String
    let revision: String
    let resolution: MCPReviewRequestResolution
    let completedAt: Date

    private enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case libraryID = "library_id"
        case path
        case revision
        case resolution
        case completedAt = "completed_at"
    }
}
