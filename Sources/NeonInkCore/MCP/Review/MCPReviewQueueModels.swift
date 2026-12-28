import Foundation

/// A durable review request submitted for a specific document revision.
///
/// Encoded with `snake_case` keys for consistency with the MCP wire contract.
public struct MCPReviewRequest: Codable, Equatable, Hashable, Identifiable, Sendable {
    public let id: String
    public let libraryID: UUID
    public let path: String
    public let revision: String
    public let requestedAt: Date
    public let metadata: ReviewSubmissionMetadata?
    public let isAutomatic: Bool
    let attemptID: String?
    let fileGeneration: String?
    let fileIdentity: String?

    public var documentID: DocumentID {
        DocumentID(libraryID: libraryID, relativePath: path)
    }

    public init(
        id: String? = nil,
        libraryID: UUID,
        path: String,
        revision: String,
        requestedAt: Date = Date(),
        metadata: ReviewSubmissionMetadata? = nil,
        isAutomatic: Bool = false
    ) {
        self.init(
            id: id,
            libraryID: libraryID,
            path: path,
            revision: revision,
            requestedAt: requestedAt,
            metadata: metadata,
            isAutomatic: isAutomatic,
            attemptID: nil,
            fileGeneration: nil
        )
    }

    init(
        id: String? = nil,
        libraryID: UUID,
        path: String,
        revision: String,
        requestedAt: Date = Date(),
        metadata: ReviewSubmissionMetadata? = nil,
        isAutomatic: Bool = false,
        attemptID: String?,
        fileGeneration: String?,
        fileIdentity: String? = nil
    ) {
        self.id = id ?? Self.makeRequestID(libraryID: libraryID, path: path, revision: revision)
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.requestedAt = requestedAt
        self.metadata = metadata.flatMap { $0.isEmpty ? nil : $0 }
        self.isAutomatic = isAutomatic
        self.attemptID = attemptID
        self.fileGeneration = fileGeneration
        self.fileIdentity = fileIdentity
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.libraryID = try container.decode(UUID.self, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.requestedAt = try container.decode(Date.self, forKey: .requestedAt)
        let decodedMetadata = try container.decodeIfPresent(ReviewSubmissionMetadata.self, forKey: .metadata)
        self.metadata = decodedMetadata.flatMap { $0.isEmpty ? nil : $0 }
        self.isAutomatic = try container.decodeIfPresent(Bool.self, forKey: .isAutomatic) ?? false
        self.attemptID = try container.decodeIfPresent(String.self, forKey: .attemptID)
        self.fileGeneration = try container.decodeIfPresent(String.self, forKey: .fileGeneration)
        self.fileIdentity = try container.decodeIfPresent(String.self, forKey: .fileIdentity)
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
        case metadata
        case isAutomatic = "is_automatic"
        case attemptID = "attempt_id"
        case fileGeneration = "file_generation"
        case fileIdentity = "file_identity"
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
    /// The library or document is temporarily unreadable, including during an iCloud download.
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

/// Compact per-field fingerprints stored inside `PersistedMCPReviewReceipt` so receipt files stay
/// tiny (no prose, URLs, provider names, or session identifiers duplicated on disk) while accurately
/// supporting metadata enrichment detection, explicit-preserving
/// merges, and deduplication of retries/subsets.
struct PersistedMCPReviewMetadataHashes: Codable, Equatable, Sendable {
    let title: String?
    let message: String?
    let agent: String?
    let sessionPair: String?

    private enum CodingKeys: String, CodingKey {
        case title, message, agent
        case sessionPair = "session_pair"
    }

    var isEmpty: Bool {
        title == nil && message == nil && agent == nil && sessionPair == nil
    }

    static func from(_ metadata: ReviewSubmissionMetadata?) -> PersistedMCPReviewMetadataHashes? {
        guard let metadata, !metadata.isEmpty else {
            return nil
        }
        let hashes = PersistedMCPReviewMetadataHashes(
            title: metadata.title.map { hashTitle($0) },
            message: metadata.message.map { hashMessage($0) },
            agent: metadata.agent.map { hashAgent($0) },
            sessionPair: metadata.session.map(hashSession)
        )
        return hashes.isEmpty ? nil : hashes
    }

    /// Returns only the fields from `incoming` that add new context relative to `existing`.
    ///
    /// When `preserveExisting` is `true` (used when a late automatic submission arrives for a
    /// generation already acknowledged explicitly), populated fields in `existing` are never
    /// overwritten — only genuinely missing context is returned.
    static func filterNovelFields(
        existing: PersistedMCPReviewMetadataHashes?,
        incoming: ReviewSubmissionMetadata?,
        preserveExisting: Bool
    ) -> ReviewSubmissionMetadata? {
        guard let incoming, !incoming.isEmpty else {
            return nil
        }

        let novelTitle = filterNovelField(
            existingHash: existing?.title,
            incoming: incoming.title,
            hash: hashTitle,
            preserveExisting: preserveExisting
        )
        let novelMessage = filterNovelField(
            existingHash: existing?.message,
            incoming: incoming.message,
            hash: hashMessage,
            preserveExisting: preserveExisting
        )
        let novelAgent = filterNovelField(
            existingHash: existing?.agent,
            incoming: incoming.agent,
            hash: hashAgent,
            preserveExisting: preserveExisting
        )
        let novelSession = filterNovelField(
            existingHash: existing?.sessionPair,
            incoming: incoming.session,
            hash: hashSession,
            preserveExisting: preserveExisting
        )

        let filtered = ReviewSubmissionMetadata(
            title: novelTitle,
            message: novelMessage,
            agent: novelAgent,
            session: novelSession
        )
        return filtered.isEmpty ? nil : filtered
    }

    static func merge(
        existing: PersistedMCPReviewMetadataHashes?,
        incoming: PersistedMCPReviewMetadataHashes?,
        preserveExisting: Bool = false
    ) -> PersistedMCPReviewMetadataHashes? {
        guard let incoming, !incoming.isEmpty else {
            return existing.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let existing, !existing.isEmpty else {
            return incoming
        }

        let preferred = preserveExisting ? existing : incoming
        let fallback = preserveExisting ? incoming : existing
        return PersistedMCPReviewMetadataHashes(
            title: preferred.title ?? fallback.title,
            message: preferred.message ?? fallback.message,
            agent: preferred.agent ?? fallback.agent,
            sessionPair: preferred.sessionPair ?? fallback.sessionPair
        )
    }

    private static func filterNovelField<Value>(
        existingHash: String?,
        incoming: Value?,
        hash: (Value) -> String,
        preserveExisting: Bool
    ) -> Value? {
        guard let incoming else {
            return nil
        }
        if preserveExisting {
            return existingHash == nil ? incoming : nil
        }
        return hash(incoming) != existingHash ? incoming : nil
    }

    static func hashTitle(_ value: String) -> String {
        hashField("title", value: value)
    }

    static func hashMessage(_ value: String) -> String {
        hashField("message", value: value)
    }

    static func hashAgent(_ value: String) -> String {
        hashField("agent", value: value)
    }

    private static func hashSession(_ session: ReviewSessionReference) -> String {
        hashField("session_pair", value: "\(session.provider)\0\(session.id)")
    }

    private static func hashField(_ field: String, value: String) -> String {
        let digest = DocumentRevisionHasher.sha256Hex(data: Data("\(field)\0\(value)".utf8))
        return String(digest.prefix(16))
    }
}

struct PersistedMCPReviewReceipt: Codable, Equatable, Sendable {
    let requestID: String
    let libraryID: UUID
    let path: String
    let revision: String
    let resolution: MCPReviewRequestResolution
    let completedAt: Date
    let isAutomatic: Bool
    let metadataHashes: PersistedMCPReviewMetadataHashes?
    let fileGeneration: String?
    let fileIdentity: String?

    init(
        requestID: String,
        libraryID: UUID,
        path: String,
        revision: String,
        resolution: MCPReviewRequestResolution,
        completedAt: Date,
        isAutomatic: Bool = false,
        metadataHashes: PersistedMCPReviewMetadataHashes? = nil,
        fileGeneration: String? = nil,
        fileIdentity: String? = nil
    ) {
        self.requestID = requestID
        self.libraryID = libraryID
        self.path = path
        self.revision = revision
        self.resolution = resolution
        self.completedAt = completedAt
        self.isAutomatic = isAutomatic
        self.metadataHashes = metadataHashes.flatMap { $0.isEmpty ? nil : $0 }
        self.fileGeneration = fileGeneration
        self.fileIdentity = fileIdentity
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.requestID = try container.decode(String.self, forKey: .requestID)
        self.libraryID = try container.decode(UUID.self, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.resolution = try container.decode(MCPReviewRequestResolution.self, forKey: .resolution)
        self.completedAt = try container.decode(Date.self, forKey: .completedAt)
        self.isAutomatic = try container.decodeIfPresent(Bool.self, forKey: .isAutomatic) ?? false
        let decodedHashes = try container.decodeIfPresent(
            PersistedMCPReviewMetadataHashes.self,
            forKey: .metadataHashes
        )
        self.metadataHashes = decodedHashes.flatMap { $0.isEmpty ? nil : $0 }
        self.fileGeneration = try container.decodeIfPresent(String.self, forKey: .fileGeneration)
        self.fileIdentity = try container.decodeIfPresent(String.self, forKey: .fileIdentity)
    }

    func isEnrichedBy(_ metadata: ReviewSubmissionMetadata?) -> Bool {
        PersistedMCPReviewMetadataHashes.filterNovelFields(
            existing: metadataHashes,
            incoming: metadata,
            preserveExisting: false
        ) != nil
    }

    func missingFields(from metadata: ReviewSubmissionMetadata?) -> ReviewSubmissionMetadata? {
        PersistedMCPReviewMetadataHashes.filterNovelFields(
            existing: metadataHashes,
            incoming: metadata,
            preserveExisting: true
        )
    }

    func merged(
        with request: MCPReviewRequest,
        resolution: MCPReviewRequestResolution,
        appliedMetadata: ReviewSubmissionMetadata?,
        completedAt: Date
    ) -> PersistedMCPReviewReceipt {
        let preserveExistingExplicit = !self.isAutomatic && request.isAutomatic
        return PersistedMCPReviewReceipt(
            requestID: request.id,
            libraryID: request.libraryID,
            path: request.path,
            revision: request.revision,
            resolution: resolution,
            completedAt: max(self.completedAt, completedAt),
            isAutomatic: self.isAutomatic && request.isAutomatic,
            metadataHashes: PersistedMCPReviewMetadataHashes.merge(
                existing: self.metadataHashes,
                incoming: PersistedMCPReviewMetadataHashes.from(appliedMetadata ?? request.metadata),
                preserveExisting: preserveExistingExplicit
            ),
            fileGeneration: request.fileGeneration ?? self.fileGeneration,
            fileIdentity: request.fileIdentity ?? self.fileIdentity
        )
    }

    private enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case libraryID = "library_id"
        case path
        case revision
        case resolution
        case completedAt = "completed_at"
        case isAutomatic = "is_automatic"
        case metadataHashes = "metadata_hashes"
        case fileGeneration = "file_generation"
        case fileIdentity = "file_identity"
    }
}
