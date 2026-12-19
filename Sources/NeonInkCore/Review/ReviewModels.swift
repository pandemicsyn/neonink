import Foundation

// MARK: - Snapshot Input Models

/// A single visible Markdown or HTML document observed during a successful full library scan.
public struct ReviewSnapshotDocument: Hashable, Sendable {
    public let id: DocumentID
    public let title: String
    public let format: DocumentFormat
    /// Opaque content revision identifier (for example, a content digest).
    public let contentRevision: String
    public let fileSize: Int64
    public let modifiedAt: Date?
    /// Optional filesystem identity (device + inode) used to detect offline renames across restarts.
    public let filesystemIdentity: FilesystemIdentity?

    public init(
        id: DocumentID,
        title: String,
        format: DocumentFormat? = nil,
        contentRevision: String,
        fileSize: Int64 = 0,
        modifiedAt: Date? = nil,
        filesystemIdentity: FilesystemIdentity? = nil
    ) {
        self.id = id
        self.title = title
        self.format = format ?? id.format
        self.contentRevision = contentRevision
        self.fileSize = max(0, fileSize)
        self.modifiedAt = modifiedAt
        self.filesystemIdentity = filesystemIdentity
    }
}

/// A complete, successful scan snapshot for a single library.
public struct ReviewLibrarySnapshot: Equatable, Sendable {
    public let libraryID: UUID
    /// All visible (non-excluded) Markdown and HTML documents currently in the library.
    public let documents: [ReviewSnapshotDocument]
    /// Explicit rename mapping (`previousDocumentID -> currentDocumentID`) within `libraryID`.
    public let renames: [DocumentID: DocumentID]
    /// Optional explicit set of previously tracked documents known to be excluded in this scan.
    public let excludedDocumentIDs: Set<DocumentID>
    /// Optional active exclusion names or path patterns (such as `LibraryRecord.exclusions`)
    /// used to classify missing previously tracked documents as `.excluded` instead of `.deleted`.
    public let activeExclusions: [String]?
    public let capturedAt: Date

    public init(
        libraryID: UUID,
        documents: [ReviewSnapshotDocument],
        renames: [DocumentID: DocumentID] = [:],
        excludedDocumentIDs: Set<DocumentID> = [],
        activeExclusions: [String]? = nil,
        capturedAt: Date = Date()
    ) {
        self.libraryID = libraryID
        self.documents = documents
        self.renames = renames
        self.excludedDocumentIDs = excludedDocumentIDs
        self.activeExclusions = activeExclusions
        self.capturedAt = capturedAt
    }
}

// MARK: - Presence, Status & Library State

public enum ReviewDocumentPresence: String, Codable, Equatable, Hashable, Sendable {
    case present
    case deleted
    case excluded
    case disconnected
}

public enum ReviewDocumentOrigin: String, Codable, Equatable, Hashable, Sendable {
    /// Observed during the library's initial silent baseline scan.
    case baseline
    /// Added after the library's initial baseline scan.
    case addedAfterBaseline
}

public enum ReviewInboxReason: String, Codable, Equatable, Hashable, Sendable {
    /// Added after the library's initial baseline scan.
    case newDocument
    /// Content revision changed after baseline, last read, or prior review.
    case changed
    /// Recreated at a previously deleted path.
    case recreated
    /// Explicitly submitted for review via MCP (for example, an unchanged or baseline file).
    case reviewRequested
}

/// Per-document review status for its latest known revision.
public enum ReviewRevisionStatus: String, Codable, Equatable, Hashable, Sendable {
    /// Observed during the initial baseline and unchanged since baseline.
    case baseline
    /// Post-baseline arrival or change; current revision is neither read nor reviewed.
    case unread
    /// Post-baseline arrival or change; current revision has been read, but not yet marked reviewed.
    case readPendingReview
    /// Current revision has been explicitly marked reviewed.
    case reviewed
}

public enum ReviewLibraryConnectionState: Codable, Equatable, Hashable, Sendable {
    case connected
    case disconnected(reason: String?, since: Date)

    public var isConnected: Bool {
        if case .connected = self {
            return true
        }
        return false
    }
}

public struct ReviewLibraryState: Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let isBaselined: Bool
    public let connectionState: ReviewLibraryConnectionState
    public let baselineEstablishedAt: Date?
    public let lastReconciledAt: Date?
    public let trackedDocumentCount: Int
    public let presentDocumentCount: Int
    public let pendingInboxCount: Int
    public let unreadCount: Int
    public let readPendingReviewCount: Int
    public let retainedSourceCount: Int
    public let retainedSourceBytes: Int

    public init(
        libraryID: UUID,
        isBaselined: Bool,
        connectionState: ReviewLibraryConnectionState,
        baselineEstablishedAt: Date?,
        lastReconciledAt: Date?,
        trackedDocumentCount: Int,
        presentDocumentCount: Int,
        pendingInboxCount: Int,
        unreadCount: Int,
        readPendingReviewCount: Int,
        retainedSourceCount: Int,
        retainedSourceBytes: Int
    ) {
        self.libraryID = libraryID
        self.isBaselined = isBaselined
        self.connectionState = connectionState
        self.baselineEstablishedAt = baselineEstablishedAt
        self.lastReconciledAt = lastReconciledAt
        self.trackedDocumentCount = trackedDocumentCount
        self.presentDocumentCount = presentDocumentCount
        self.pendingInboxCount = pendingInboxCount
        self.unreadCount = unreadCount
        self.readPendingReviewCount = readPendingReviewCount
        self.retainedSourceCount = retainedSourceCount
        self.retainedSourceBytes = retainedSourceBytes
    }
}

// MARK: - Bounded Last-Read Source Retention

public struct ReviewRetentionPolicy: Codable, Equatable, Hashable, Sendable {
    /// Maximum UTF-8 byte count for a single retained last-read source snapshot.
    public let maxBytesPerDocument: Int
    /// Maximum aggregate UTF-8 bytes retained across all libraries.
    public let maxTotalBytes: Int
    /// Maximum number of retained source snapshots across all libraries.
    public let maxSnapshotCount: Int
    /// Maximum durable history events retained in the store.
    public let maxHistoryEvents: Int
    /// Optional maximum age (in seconds) for retained source snapshots; `nil` disables age expiry.
    public let maxSnapshotAge: TimeInterval?

    public static let `default` = ReviewRetentionPolicy(
        maxBytesPerDocument: 512 * 1024,
        maxTotalBytes: 32 * 1024 * 1024,
        maxSnapshotCount: 500,
        maxHistoryEvents: 2_000,
        maxSnapshotAge: nil
    )

    public init(
        maxBytesPerDocument: Int = 512 * 1024,
        maxTotalBytes: Int = 32 * 1024 * 1024,
        maxSnapshotCount: Int = 500,
        maxHistoryEvents: Int = 2_000,
        maxSnapshotAge: TimeInterval? = nil
    ) {
        self.maxBytesPerDocument = max(0, maxBytesPerDocument)
        self.maxTotalBytes = max(0, maxTotalBytes)
        self.maxSnapshotCount = max(0, maxSnapshotCount)
        self.maxHistoryEvents = max(0, maxHistoryEvents)
        self.maxSnapshotAge = maxSnapshotAge.map { max(0, $0) }
    }
}

public enum RetainedSourceUnavailableReason: Codable, Equatable, Hashable, Sendable {
    case notCaptured
    case exceedsPerDocumentLimit(actualBytes: Int, limitBytes: Int)
    case exceedsTotalBudget(actualBytes: Int, budgetBytes: Int)
    case evictedForBudget
    case expired
    case clearedByUser
    case documentUnavailable(ReviewDocumentPresence)
    case missingFromStorage
}

public struct RetainedSourceMetadata: Codable, Equatable, Hashable, Sendable {
    public let revision: String
    public let byteCount: Int
    public let capturedAt: Date

    public init(revision: String, byteCount: Int, capturedAt: Date) {
        self.revision = revision
        self.byteCount = byteCount
        self.capturedAt = capturedAt
    }
}

public struct RetainedReadSource: Equatable, Hashable, Sendable {
    public let documentID: DocumentID
    public let revision: String
    public let text: String
    public let byteCount: Int
    public let capturedAt: Date
    /// `true` when this retained snapshot still matches the document's current revision;
    /// `false` when newer revisions have arrived since the user last read the document.
    public let matchesCurrentRevision: Bool

    public init(
        documentID: DocumentID,
        revision: String,
        text: String,
        byteCount: Int,
        capturedAt: Date,
        matchesCurrentRevision: Bool
    ) {
        self.documentID = documentID
        self.revision = revision
        self.text = text
        self.byteCount = byteCount
        self.capturedAt = capturedAt
        self.matchesCurrentRevision = matchesCurrentRevision
    }
}

public struct ReviewRetentionUsage: Equatable, Hashable, Sendable {
    public let snapshotCount: Int
    public let totalBytes: Int
    public let policy: ReviewRetentionPolicy

    public init(snapshotCount: Int, totalBytes: Int, policy: ReviewRetentionPolicy) {
        self.snapshotCount = snapshotCount
        self.totalBytes = totalBytes
        self.policy = policy
    }
}

// MARK: - Document State & Queries

public struct ReviewDocumentState: Identifiable, Equatable, Hashable, Sendable {
    public let id: DocumentID
    public let title: String
    public let format: DocumentFormat
    public let fileSize: Int64
    public let modifiedAt: Date?
    public let filesystemIdentity: FilesystemIdentity?
    public let presence: ReviewDocumentPresence
    public let origin: ReviewDocumentOrigin
    public let inboxReason: ReviewInboxReason?

    public let currentRevision: String
    public let previousRevision: String?
    public let baselineRevision: String?
    public let revisionGeneration: UInt64

    public let lastReadRevision: String?
    public let lastReadAt: Date?
    public let lastReviewedRevision: String?
    public let lastReviewedAt: Date?
    public let lastReviewRequestedRevision: String?
    public let lastReviewRequestedAt: Date?

    public let firstSeenAt: Date
    public let lastSeenAt: Date
    public let lastChangedAt: Date?
    public let renamedFrom: DocumentID?
    public let lastRenamedAt: Date?
    public let deletedAt: Date?
    public let excludedAt: Date?

    public let retainedReadSource: RetainedSourceMetadata?
    public let retainedSourceUnavailableReason: RetainedSourceUnavailableReason?

    /// `true` when the current revision (at its current generation) has been read.
    public let isCurrentRevisionRead: Bool
    /// `true` when the current revision (at its current generation) has been explicitly marked reviewed.
    public let isCurrentRevisionReviewed: Bool
    /// `true` when the current revision (at its current generation) has an explicit MCP review request.
    public let isCurrentRevisionReviewRequested: Bool
    /// Derived revision status independent of presence.
    public let status: ReviewRevisionStatus

    /// `true` when the document is currently present and requires review (`.unread` or `.readPendingReview`).
    public var isPendingInInbox: Bool {
        presence == .present && (status == .unread || status == .readPendingReview)
    }

    /// `true` when the document is currently present and has an unread post-baseline arrival or change.
    public var isUnreadInInbox: Bool {
        presence == .present && status == .unread
    }

    /// `true` when a retained last-read source snapshot is stored for this document.
    public var hasRetainedReadSource: Bool {
        retainedReadSource != nil
    }

    /// `true` when the document has been read previously and newer changes have arrived since then.
    public var hasChangesSinceLastRead: Bool {
        lastReadRevision != nil && !isCurrentRevisionRead
    }

    /// `true` when a retained last-read source exists for comparing against the current revision after a change.
    public var canDiffSinceLastRead: Bool {
        hasRetainedReadSource && hasChangesSinceLastRead
    }

    public init(
        id: DocumentID,
        title: String,
        format: DocumentFormat,
        fileSize: Int64,
        modifiedAt: Date?,
        filesystemIdentity: FilesystemIdentity?,
        presence: ReviewDocumentPresence,
        origin: ReviewDocumentOrigin,
        inboxReason: ReviewInboxReason?,
        currentRevision: String,
        previousRevision: String?,
        baselineRevision: String?,
        revisionGeneration: UInt64,
        lastReadRevision: String?,
        lastReadAt: Date?,
        lastReviewedRevision: String?,
        lastReviewedAt: Date?,
        lastReviewRequestedRevision: String? = nil,
        lastReviewRequestedAt: Date? = nil,
        firstSeenAt: Date,
        lastSeenAt: Date,
        lastChangedAt: Date?,
        renamedFrom: DocumentID?,
        lastRenamedAt: Date?,
        deletedAt: Date?,
        excludedAt: Date?,
        retainedReadSource: RetainedSourceMetadata?,
        retainedSourceUnavailableReason: RetainedSourceUnavailableReason?,
        isCurrentRevisionRead: Bool,
        isCurrentRevisionReviewed: Bool,
        isCurrentRevisionReviewRequested: Bool = false,
        status: ReviewRevisionStatus
    ) {
        self.id = id
        self.title = title
        self.format = format
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.filesystemIdentity = filesystemIdentity
        self.presence = presence
        self.origin = origin
        self.inboxReason = inboxReason
        self.currentRevision = currentRevision
        self.previousRevision = previousRevision
        self.baselineRevision = baselineRevision
        self.revisionGeneration = revisionGeneration
        self.lastReadRevision = lastReadRevision
        self.lastReadAt = lastReadAt
        self.lastReviewedRevision = lastReviewedRevision
        self.lastReviewedAt = lastReviewedAt
        self.lastReviewRequestedRevision = lastReviewRequestedRevision
        self.lastReviewRequestedAt = lastReviewRequestedAt
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
        self.lastChangedAt = lastChangedAt
        self.renamedFrom = renamedFrom
        self.lastRenamedAt = lastRenamedAt
        self.deletedAt = deletedAt
        self.excludedAt = excludedAt
        self.retainedReadSource = retainedReadSource
        self.retainedSourceUnavailableReason = retainedSourceUnavailableReason
        self.isCurrentRevisionRead = isCurrentRevisionRead
        self.isCurrentRevisionReviewed = isCurrentRevisionReviewed
        self.isCurrentRevisionReviewRequested = isCurrentRevisionReviewRequested
        self.status = status
    }
}

public enum ReviewInboxFilter: Equatable, Hashable, Sendable {
    /// Active pending review items (`presence == .present`, status `.unread` or `.readPendingReview`).
    case pending
    /// Active unread items only (`presence == .present`, status `.unread`).
    case unreadOnly
    /// Active items read for their current revision but not yet reviewed (`presence == .present`, status `.readPendingReview`).
    case readPendingReviewOnly
    /// Active reviewed items (`presence == .present`, status `.reviewed`).
    case reviewed
    /// All currently present tracked documents (including baseline).
    case allPresent
    /// All tracked documents regardless of presence (including deleted, excluded, and disconnected).
    case allTracked
}

public struct ReviewInboxCounts: Equatable, Hashable, Sendable {
    public let pending: Int
    public let unread: Int
    public let readPendingReview: Int
    public let reviewed: Int
    public let totalPresent: Int
    public let disconnected: Int

    public init(
        pending: Int,
        unread: Int,
        readPendingReview: Int,
        reviewed: Int,
        totalPresent: Int,
        disconnected: Int
    ) {
        self.pending = pending
        self.unread = unread
        self.readPendingReview = readPendingReview
        self.reviewed = reviewed
        self.totalPresent = totalPresent
        self.disconnected = disconnected
    }
}

// MARK: - Reconciliation Results & History

public struct ReviewRenamedDocument: Equatable, Hashable, Sendable {
    public let from: DocumentID
    public let to: DocumentID
    public let matchedByFilesystemIdentity: Bool
    public let contentChanged: Bool

    public init(
        from: DocumentID,
        to: DocumentID,
        matchedByFilesystemIdentity: Bool,
        contentChanged: Bool
    ) {
        self.from = from
        self.to = to
        self.matchedByFilesystemIdentity = matchedByFilesystemIdentity
        self.contentChanged = contentChanged
    }
}

/// Summary of state transitions applied during a single `reconcile(_:)` pass.
/// Note: Documents that were renamed *and* had a content revision change appear in both
/// `renamedDocuments` (with `contentChanged == true`) and `changedDocuments`.
public struct ReviewReconcileSummary: Equatable, Sendable {
    public let libraryID: UUID
    public let wasInitialBaseline: Bool
    public let reconnectedFromDisconnected: Bool
    public let baselinedDocuments: [DocumentID]
    public let addedDocuments: [DocumentID]
    public let changedDocuments: [DocumentID]
    public let renamedDocuments: [ReviewRenamedDocument]
    public let deletedDocuments: [DocumentID]
    public let excludedDocuments: [DocumentID]
    public let restoredDocuments: [DocumentID]
    public let unchangedCount: Int
    public let reconciledAt: Date

    public init(
        libraryID: UUID,
        wasInitialBaseline: Bool,
        reconnectedFromDisconnected: Bool,
        baselinedDocuments: [DocumentID],
        addedDocuments: [DocumentID],
        changedDocuments: [DocumentID],
        renamedDocuments: [ReviewRenamedDocument],
        deletedDocuments: [DocumentID],
        excludedDocuments: [DocumentID],
        restoredDocuments: [DocumentID],
        unchangedCount: Int,
        reconciledAt: Date
    ) {
        self.libraryID = libraryID
        self.wasInitialBaseline = wasInitialBaseline
        self.reconnectedFromDisconnected = reconnectedFromDisconnected
        self.baselinedDocuments = baselinedDocuments
        self.addedDocuments = addedDocuments
        self.changedDocuments = changedDocuments
        self.renamedDocuments = renamedDocuments
        self.deletedDocuments = deletedDocuments
        self.excludedDocuments = excludedDocuments
        self.restoredDocuments = restoredDocuments
        self.unchangedCount = unchangedCount
        self.reconciledAt = reconciledAt
    }
}

public enum ReviewHistoryEventKind: Codable, Equatable, Hashable, Sendable {
    case libraryBaselined(documentCount: Int)
    case libraryDisconnected(reason: String?)
    case libraryReconnected
    case documentAdded(revision: String)
    case documentChanged(fromRevision: String, toRevision: String)
    case documentRenamed(from: DocumentID, to: DocumentID, matchedByFilesystemIdentity: Bool, contentChanged: Bool)
    case documentDeleted(lastRevision: String)
    case documentExcluded(lastRevision: String)
    case documentRestoredFromExcluded(revision: String, contentChanged: Bool)
    case documentRecreated(revision: String)
    case markedRead(revision: String)
    case markedUnread(revision: String)
    case markedReviewed(revision: String)
    case markedUnreviewed(revision: String)
    case reviewRequested(revision: String)
}

public struct ReviewHistoryEvent: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let libraryID: UUID
    public let documentID: DocumentID?
    public let documentFormat: DocumentFormat?
    public let timestamp: Date
    public let kind: ReviewHistoryEventKind

    public init(
        id: UUID = UUID(),
        libraryID: UUID,
        documentID: DocumentID?,
        documentFormat: DocumentFormat?,
        timestamp: Date,
        kind: ReviewHistoryEventKind
    ) {
        self.id = id
        self.libraryID = libraryID
        self.documentID = documentID
        self.documentFormat = documentFormat
        self.timestamp = timestamp
        self.kind = kind
    }
}

// MARK: - Action Results & Errors

public enum ReviewActionRejection: Equatable, Hashable, Sendable {
    case unknownDocument(DocumentID)
    case staleRevision(documentID: DocumentID, expectedRevision: String, currentRevision: String)
    case documentUnavailable(documentID: DocumentID, presence: ReviewDocumentPresence)
}

public enum ReviewActionResult: Equatable, Sendable {
    case applied(ReviewDocumentState)
    case rejected(ReviewActionRejection)

    public var isApplied: Bool {
        if case .applied = self {
            return true
        }
        return false
    }

    public var documentState: ReviewDocumentState? {
        if case .applied(let state) = self {
            return state
        }
        return nil
    }

    public var rejection: ReviewActionRejection? {
        if case .rejected(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum ReviewRequestApplicationOutcome: Equatable, Sendable {
    /// Newly surfaced in the inbox (or newly marked review-requested) for this revision.
    case requested(ReviewDocumentState)
    /// Already requested for this exact revision and generation (idempotent deduplication).
    case alreadyRequested(ReviewDocumentState)
    /// This exact revision and generation was already explicitly reviewed; left reviewed.
    case alreadyReviewed(ReviewDocumentState)
    /// Rejected because the document is unknown, unavailable, or at a different revision.
    case rejected(ReviewActionRejection)

    public var documentState: ReviewDocumentState? {
        switch self {
        case .requested(let state),
             .alreadyRequested(let state),
             .alreadyReviewed(let state):
            return state
        case .rejected:
            return nil
        }
    }

    public var rejection: ReviewActionRejection? {
        if case .rejected(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum ReviewStoreError: Error, LocalizedError, Equatable, Sendable {
    case invalidSnapshotLibraryMismatch(expected: UUID, actual: UUID, documentID: DocumentID)
    case duplicateDocumentInSnapshot(DocumentID)
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case corruptedStateFile(path: String, underlyingDescription: String)
    case storageIOFailure(operation: String, path: String, underlyingDescription: String)

    public var errorDescription: String? {
        switch self {
        case .invalidSnapshotLibraryMismatch(let expected, let actual, let docID):
            return "Snapshot for library \(expected) contained document \(docID.relativePath) belonging to library \(actual)."
        case .duplicateDocumentInSnapshot(let docID):
            return "Snapshot contained duplicate entries for document \(docID.relativePath)."
        case .unsupportedSchemaVersion(let found, let supported):
            return "Unsupported review store schema version \(found) (supported up to \(supported))."
        case .corruptedStateFile(let path, let detail):
            return "Review store state file at \(path) could not be decoded: \(detail)"
        case .storageIOFailure(let operation, let path, let detail):
            return "Review store \(operation) failed at \(path): \(detail)"
        }
    }
}
