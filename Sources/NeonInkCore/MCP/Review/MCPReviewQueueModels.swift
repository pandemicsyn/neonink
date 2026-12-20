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
        fileGeneration: String?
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

/// Compact per-field fingerprints stored inside `PersistedMCPReviewReceipt` so receipt files stay
/// tiny (no prose, URLs, provider names, or session identifiers duplicated on disk) while accurately
/// supporting metadata enrichment detection, provider-only session follow-up, explicit-preserving
/// merges, and deduplication of retries/subsets.
struct PersistedMCPReviewMetadataHashes: Codable, Equatable, Sendable {
    let title: String?
    let message: String?
    let agent: String?
    let sessionProvider: String?
    let sessionID: String?
    // Decode-only compatibility for receipts persisted before per-component session hashing.
    let legacySession: String?
    let legacySessionHasIdentity: Bool?

    var isEmpty: Bool {
        title == nil
            && message == nil
            && agent == nil
            && sessionProvider == nil
            && sessionID == nil
            && legacySession == nil
    }

    init(
        title: String? = nil,
        message: String? = nil,
        agent: String? = nil,
        sessionProvider: String? = nil,
        sessionID: String? = nil,
        legacySession: String? = nil,
        legacySessionHasIdentity: Bool? = nil
    ) {
        self.title = title
        self.message = message
        self.agent = agent
        self.sessionProvider = sessionProvider
        self.sessionID = sessionID
        let hasModernSession = sessionProvider != nil || sessionID != nil
        self.legacySession = hasModernSession ? nil : legacySession
        self.legacySessionHasIdentity = (hasModernSession || legacySession == nil)
            ? nil
            : legacySessionHasIdentity
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            title: try container.decodeIfPresent(String.self, forKey: .title),
            message: try container.decodeIfPresent(String.self, forKey: .message),
            agent: try container.decodeIfPresent(String.self, forKey: .agent),
            sessionProvider: try container.decodeIfPresent(String.self, forKey: .sessionProvider),
            sessionID: try container.decodeIfPresent(String.self, forKey: .sessionID),
            legacySession: try container.decodeIfPresent(String.self, forKey: .legacySession),
            legacySessionHasIdentity: try container.decodeIfPresent(Bool.self, forKey: .legacySessionHasIdentity)
        )
    }

    static func from(_ metadata: ReviewSubmissionMetadata?) -> PersistedMCPReviewMetadataHashes? {
        guard let metadata, !metadata.isEmpty else {
            return nil
        }
        let hashes = PersistedMCPReviewMetadataHashes(
            title: metadata.title.map { hashTitle($0) },
            message: metadata.message.map { hashMessage($0) },
            agent: metadata.agent.map { hashAgent($0) },
            sessionProvider: metadata.session?.provider.map { hashSessionProvider($0) },
            sessionID: metadata.session?.id.map { hashSessionID($0) }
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

        let novelTitle = filterNovelText(
            existingHash: existing?.title,
            incoming: incoming.title,
            hash: hashTitle,
            preserveExisting: preserveExisting
        )
        let novelMessage = filterNovelText(
            existingHash: existing?.message,
            incoming: incoming.message,
            hash: hashMessage,
            preserveExisting: preserveExisting
        )
        let novelAgent = filterNovelText(
            existingHash: existing?.agent,
            incoming: incoming.agent,
            hash: hashAgent,
            preserveExisting: preserveExisting
        )
        let novelSession = incoming.session.flatMap { session in
            filterNovelSession(existing: existing, incoming: session, preserveExisting: preserveExisting)
        }

        let filtered = ReviewSubmissionMetadata(
            title: novelTitle,
            message: novelMessage,
            agent: novelAgent,
            session: novelSession
        )
        return filtered.isEmpty ? nil : filtered
    }

    static func filterNovelSession(
        existing: PersistedMCPReviewMetadataHashes?,
        incoming session: ReviewSessionReference,
        preserveExisting: Bool
    ) -> ReviewSessionReference? {
        guard !session.isEmpty else {
            return nil
        }

        let incomingProviderHash = session.provider.map { hashSessionProvider($0) }
        let incomingIDHash = session.id.map { hashSessionID($0) }

        guard let existing,
              existing.sessionProvider != nil || existing.sessionID != nil || existing.legacySession != nil else {
            return session
        }

        if let legacySession = existing.legacySession,
           existing.sessionProvider == nil,
           existing.sessionID == nil {
            let incomingHasIdentity = incomingIDHash != nil
            if preserveExisting {
                guard existing.legacySessionHasIdentity != true, incomingHasIdentity else {
                    return nil
                }
                if let provider = session.provider {
                    let providerOnly = ReviewSessionReference(provider: provider)
                    return hashLegacySession(providerOnly) == legacySession ? session : nil
                }
                return session
            }
            if existing.legacySessionHasIdentity == true && !incomingHasIdentity {
                return nil
            }
            return hashLegacySession(session) != legacySession ? session : nil
        }

        let merged = mergeModernSessionHashes(
            existingProvider: existing.sessionProvider,
            existingID: existing.sessionID,
            incomingProvider: incomingProviderHash,
            incomingID: incomingIDHash,
            preserveExisting: preserveExisting
        )
        let changed = merged.provider != existing.sessionProvider
            || merged.id != existing.sessionID
        return changed ? session : nil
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

        let mergedTitle = preserveExisting ? (existing.title ?? incoming.title) : (incoming.title ?? existing.title)
        let mergedMessage = preserveExisting
            ? (existing.message ?? incoming.message)
            : (incoming.message ?? existing.message)
        let mergedAgent = preserveExisting ? (existing.agent ?? incoming.agent) : (incoming.agent ?? existing.agent)

        var mergedSessionProvider = existing.sessionProvider
        var mergedSessionID = existing.sessionID
        var mergedLegacySession = existing.legacySession
        var mergedLegacyHasIdentity = existing.legacySessionHasIdentity

        let incomingHasModernSession = incoming.sessionProvider != nil || incoming.sessionID != nil
        if incomingHasModernSession {
            if existing.legacySession != nil,
               existing.sessionProvider == nil,
               existing.sessionID == nil {
                let shouldUpgradeLegacy: Bool
                if preserveExisting {
                    shouldUpgradeLegacy = existing.legacySessionHasIdentity != true && incoming.sessionID != nil
                } else {
                    shouldUpgradeLegacy = incoming.sessionID != nil || existing.legacySessionHasIdentity != true
                }
                if shouldUpgradeLegacy {
                    mergedSessionProvider = incoming.sessionProvider
                    mergedSessionID = incoming.sessionID
                    mergedLegacySession = nil
                    mergedLegacyHasIdentity = nil
                }
            } else {
                let mergedSession = mergeModernSessionHashes(
                    existingProvider: existing.sessionProvider,
                    existingID: existing.sessionID,
                    incomingProvider: incoming.sessionProvider,
                    incomingID: incoming.sessionID,
                    preserveExisting: preserveExisting
                )
                mergedSessionProvider = mergedSession.provider
                mergedSessionID = mergedSession.id
                mergedLegacySession = nil
                mergedLegacyHasIdentity = nil
            }
        } else if existing.sessionProvider == nil,
                  existing.sessionID == nil,
                  existing.legacySession == nil,
                  incoming.legacySession != nil {
            mergedLegacySession = incoming.legacySession
            mergedLegacyHasIdentity = incoming.legacySessionHasIdentity
        }

        let merged = PersistedMCPReviewMetadataHashes(
            title: mergedTitle,
            message: mergedMessage,
            agent: mergedAgent,
            sessionProvider: mergedSessionProvider,
            sessionID: mergedSessionID,
            legacySession: mergedLegacySession,
            legacySessionHasIdentity: mergedLegacyHasIdentity
        )
        return merged.isEmpty ? nil : merged
    }

    private static func filterNovelText(
        existingHash: String?,
        incoming: String?,
        hash: (String) -> String,
        preserveExisting: Bool
    ) -> String? {
        guard let incoming else {
            return nil
        }
        if preserveExisting {
            return existingHash == nil ? incoming : nil
        }
        return hash(incoming) != existingHash ? incoming : nil
    }

    /// Mirrors `ReviewSessionReference.merge(existing:incoming:preserveExisting:)` over hashed
    /// `(provider, id)` components so receipt novelty checks and receipt merges stay identical to
    /// canonical session merging without storing cleartext.
    private static func mergeModernSessionHashes(
        existingProvider: String?,
        existingID: String?,
        incomingProvider: String?,
        incomingID: String?,
        preserveExisting: Bool
    ) -> (provider: String?, id: String?) {
        guard incomingProvider != nil || incomingID != nil else {
            return (existingProvider, existingID)
        }
        guard existingProvider != nil || existingID != nil else {
            return (incomingProvider, incomingID)
        }

        if preserveExisting {
            if let existingID {
                if existingProvider == nil,
                   let incomingProvider,
                   incomingID == nil || incomingID == existingID {
                    return (incomingProvider, existingID)
                }
                return (existingProvider, existingID)
            }

            if let incomingID,
               incomingProvider == nil || incomingProvider == existingProvider {
                return (existingProvider, incomingID)
            }
            return (existingProvider, nil)
        }

        if let incomingID {
            if incomingProvider == nil,
               let existingProvider,
               existingID == nil || existingID == incomingID {
                return (existingProvider, incomingID)
            }
            return (incomingProvider, incomingID)
        }

        if let existingID {
            if existingProvider == nil, let incomingProvider {
                return (incomingProvider, existingID)
            }
            return (existingProvider, existingID)
        }

        return (incomingProvider, nil)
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

    static func hashSessionProvider(_ value: String) -> String {
        hashField("session_provider", value: value)
    }

    static func hashSessionID(_ value: String) -> String {
        hashField("session_id", value: value)
    }

    static func hashLegacySession(_ session: ReviewSessionReference) -> String? {
        guard !session.isEmpty else { return nil }
        let payload = "\(session.provider ?? "")\0\(session.id ?? "")\0\(session.url ?? "")"
        return hashField("session", value: payload)
    }

    private static func hashField(_ field: String, value: String) -> String {
        let digest = DocumentRevisionHasher.sha256Hex(data: Data("\(field)\0\(value)".utf8))
        return String(digest.prefix(16))
    }

    private enum CodingKeys: String, CodingKey {
        case title
        case message
        case agent
        case sessionProvider = "session_provider"
        case sessionID = "session_id"
        case legacySession = "session"
        case legacySessionHasIdentity = "session_has_identity"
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

    init(
        requestID: String,
        libraryID: UUID,
        path: String,
        revision: String,
        resolution: MCPReviewRequestResolution,
        completedAt: Date,
        isAutomatic: Bool = false,
        metadataHashes: PersistedMCPReviewMetadataHashes? = nil,
        fileGeneration: String? = nil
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
                incoming: PersistedMCPReviewMetadataHashes.from(request.metadata),
                preserveExisting: preserveExistingExplicit
            ),
            fileGeneration: request.fileGeneration ?? self.fileGeneration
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
    }
}
