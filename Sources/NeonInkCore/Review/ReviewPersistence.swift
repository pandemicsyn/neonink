import Foundation

// MARK: - Private Inbox records

struct PersistedRetainedSource: Equatable, Hashable, Sendable {
    var revision: String
    var fileName: String
    var byteCount: Int
    var capturedAt: Date
    var digest: String

    var metadata: RetainedSourceMetadata {
        RetainedSourceMetadata(revision: revision, byteCount: byteCount, capturedAt: capturedAt)
    }
}

struct PersistedSubmission: Codable, Equatable, Sendable {
    // Older submission blobs have no ID. Every new submission receives one.
    var id: UUID?
    let revision: String
    var generation: UInt64
    var date: Date
    var reason: ReviewInboxReason
    var metadata: ReviewSubmissionMetadata?

    var isAutomatic: Bool { reason == .newDocument || reason == .changed }
}

struct PersistedDocumentRecord: Equatable, Sendable {
    var id: DocumentID
    var title: String
    var format: DocumentFormat
    var fileSize: Int64
    var modifiedAt: Date?
    var filesystemIdentity: FilesystemIdentity?
    var presence: ReviewDocumentPresence
    var origin: ReviewDocumentOrigin

    var currentRevision: String
    var previousRevision: String?
    var baselineRevision: String?
    var revisionGeneration: UInt64

    var lastReadRevision: String?
    var lastReadGeneration: UInt64?
    var lastReadAt: Date?
    var lastReviewedRevision: String?
    var lastReviewedGeneration: UInt64?
    var lastReviewedAt: Date?

    var submission: PersistedSubmission?

    var firstSeenAt: Date
    var lastSeenAt: Date
    var lastChangedAt: Date?
    var renamedFrom: DocumentID?
    var lastRenamedAt: Date?
    var deletedAt: Date?
    var excludedAt: Date?

    var retainedSource: PersistedRetainedSource?
    var retainedSourceUnavailableReason: RetainedSourceUnavailableReason?

    init(_ document: ReviewSnapshotDocument, origin: ReviewDocumentOrigin, at timestamp: Date) {
        self.id = document.id
        self.title = document.title
        self.format = document.format
        self.fileSize = document.fileSize
        self.modifiedAt = document.modifiedAt
        self.filesystemIdentity = document.filesystemIdentity
        self.presence = .present
        self.origin = origin
        self.currentRevision = document.contentRevision
        self.baselineRevision = origin == .baseline ? document.contentRevision : nil
        self.revisionGeneration = 0
        self.firstSeenAt = timestamp
        self.lastSeenAt = timestamp
        self.lastChangedAt = origin == .baseline ? nil : timestamp
    }

    /// Same-path scans only need to compare the fields supplied by the scanner.
    /// A new observation time alone does not require a durable edit.
    func matchesObservation(_ document: ReviewSnapshotDocument) -> Bool {
        currentRevision == document.contentRevision && modifiedAt == document.modifiedAt
            && fileSize == document.fileSize && filesystemIdentity == document.filesystemIdentity
            && title == document.title && id.relativePath.utf8.elementsEqual(document.id.relativePath.utf8)
    }

    /// Changes to dates and filesystem identity alone retain the revision authority.
    mutating func observe(_ document: ReviewSnapshotDocument, at timestamp: Date) -> Bool {
        id = document.id
        title = document.title
        format = document.format
        fileSize = document.fileSize
        modifiedAt = document.modifiedAt
        filesystemIdentity = document.filesystemIdentity
        presence = .present
        lastSeenAt = timestamp
        deletedAt = nil
        excludedAt = nil
        return observeRevision(document.contentRevision, at: timestamp)
    }

    mutating func observeRevision(_ revision: String, at timestamp: Date) -> Bool {
        guard currentRevision != revision else { return false }
        previousRevision = currentRevision
        currentRevision = revision
        revisionGeneration &+= 1
        lastChangedAt = timestamp
        return true
    }

    /// SQLite compares path bytes. Swift compares strings by canonical equivalence.
    func matchesStorage(_ other: PersistedDocumentRecord) -> Bool {
        self == other && id.relativePath.utf8.elementsEqual(other.id.relativePath.utf8)
    }

    var hasSubmission: Bool { submission != nil }

    var isCurrentRevisionRead: Bool {
        lastReadRevision == currentRevision && lastReadGeneration == revisionGeneration
    }

    var isCurrentRevisionReviewed: Bool {
        lastReviewedRevision == currentRevision && lastReviewedGeneration == revisionGeneration
    }

    var isCurrentRevisionSubmitted: Bool {
        submission?.revision == currentRevision && submission?.generation == revisionGeneration
    }

    var isCurrentRevisionReviewRequested: Bool {
        submission?.reason == .reviewRequested && isCurrentRevisionSubmitted
    }

    var isModifiedSinceSubmission: Bool {
        hasSubmission && !isCurrentRevisionSubmitted
    }

    /// `true` when the active submission has been reviewed at its exact `(revision, generation)`
    /// or superseded by a review recorded at a strictly newer generation. An older review never satisfies
    /// a newer submission, even when content reverts to the same revision hash.
    var isSubmissionReviewed: Bool {
        guard let submission, let lastReviewedRevision, let lastReviewedGeneration else { return false }
        return lastReviewedGeneration > submission.generation
            || (lastReviewedRevision == submission.revision && lastReviewedGeneration == submission.generation)
    }

    var status: ReviewRevisionStatus {
        guard hasSubmission else {
            return .baseline
        }
        if isSubmissionReviewed {
            return .reviewed
        }
        if isCurrentRevisionRead {
            return .readPendingReview
        }
        return .unread
    }

    var isPendingInInbox: Bool {
        presence == .present && (status == .unread || status == .readPendingReview)
    }

    func toPublicState() -> ReviewDocumentState {
        ReviewDocumentState(
            id: id,
            title: title,
            format: format,
            fileSize: fileSize,
            modifiedAt: modifiedAt,
            filesystemIdentity: filesystemIdentity,
            presence: presence,
            origin: origin,
            inboxReason: submission?.reason,
            currentRevision: currentRevision,
            previousRevision: previousRevision,
            baselineRevision: baselineRevision,
            revisionGeneration: revisionGeneration,
            lastReadRevision: lastReadRevision,
            lastReadAt: lastReadAt,
            lastReviewedRevision: lastReviewedRevision,
            lastReviewedAt: lastReviewedAt,
            lastReviewRequestedRevision: submission?.revision,
            lastReviewRequestedAt: submission?.date,
            submittedGeneration: submission?.generation,
            submissionID: submission?.id,
            firstSeenAt: firstSeenAt,
            lastSeenAt: lastSeenAt,
            lastChangedAt: lastChangedAt,
            renamedFrom: renamedFrom,
            lastRenamedAt: lastRenamedAt,
            deletedAt: deletedAt,
            excludedAt: excludedAt,
            retainedReadSource: retainedSource?.metadata,
            retainedSourceUnavailableReason: retainedSourceUnavailableReason,
            isCurrentRevisionRead: isCurrentRevisionRead,
            isCurrentRevisionReviewed: isCurrentRevisionReviewed,
            isCurrentRevisionReviewRequested: isCurrentRevisionReviewRequested,
            status: status,
            submissionMetadata: submission?.metadata,
            isModifiedSinceSubmission: isModifiedSinceSubmission,
            isAutomaticSubmission: submission?.isAutomatic ?? false
        )
    }
}

struct PersistedLibraryRecord: Codable, Equatable {
    let libraryID: UUID
    var isBaselined = false
    var connectionState: ReviewLibraryConnectionState = .connected
    var baselineEstablishedAt: Date?
    var lastReconciledAt: Date?
    /// Committed with each move imported from the registry, even after the
    /// downstream stores have drained their queue and acknowledged the move.
    var lastWorkspaceMove: UUID?
    /// A live transaction may have committed even when it returned an error.
    /// Keep this marker separate so it cannot overwrite an unretired import.
    var lastPublishedMove: UUID?
    /// A crash after draining the queue must still force authority repair.
    var needsAuthorityRecovery: Bool?
}

/// Actor-owned projection for the synchronous, nonthrowing query API. Apply a batch only
/// after SQLite commits. Keeping each library in its own object avoids copying a document
/// dictionary when an action still holds a reference to its library.
final class ReviewLibrary {
    var record: PersistedLibraryRecord
    var pendingRenames: [ReviewReconcileSummary] = []
    private(set) var documents: [String: PersistedDocumentRecord] = [:]
    private(set) var candidates: Set<String> = []
    private(set) var retained: Set<String> = []
    private(set) var retainedBytes = 0
    private(set) var excludedPaths = Set<String>()
    private(set) var present = 0
    private(set) var disconnected = 0
    private(set) var unread = 0
    private(set) var readPending = 0
    private(set) var reviewed = 0

    init(_ record: PersistedLibraryRecord) {
        self.record = record
    }

    func remove(_ path: String) {
        if let old = documents.removeValue(forKey: path) { account(old, delta: -1) }
    }

    func put(_ document: PersistedDocumentRecord) {
        if let old = documents.updateValue(document, forKey: document.id.relativePath) { account(old, delta: -1) }
        account(document, delta: 1)
    }

    func saw(_ path: String, at date: Date) {
        documents[path]?.lastSeenAt = date
    }

    private func account(_ document: PersistedDocumentRecord, delta: Int) {
        let path = document.id.relativePath
        if let source = document.retainedSource {
            if delta > 0 { retained.insert(path) } else { retained.remove(path) }
            retainedBytes += delta * source.byteCount
        }
        switch document.presence {
        case .present:
            present += delta
            if document.hasSubmission || document.lastReadRevision != nil {
                if delta > 0 { candidates.insert(path) } else { candidates.remove(path) }
            }
            switch document.status {
            case .unread: unread += delta
            case .readPendingReview: readPending += delta
            case .reviewed: reviewed += delta
            case .baseline: break
            }
        case .disconnected: disconnected += delta
        case .excluded:
            if delta > 0 { excludedPaths.insert(path) } else { excludedPaths.remove(path) }
        case .deleted: break
        }
    }

    var publicState: ReviewLibraryState {
        ReviewLibraryState(
            libraryID: record.libraryID,
            isBaselined: record.isBaselined,
            connectionState: record.connectionState,
            baselineEstablishedAt: record.baselineEstablishedAt,
            lastReconciledAt: record.lastReconciledAt,
            trackedDocumentCount: documents.count,
            presentDocumentCount: present,
            pendingInboxCount: unread + readPending,
            unreadCount: unread,
            readPendingReviewCount: readPending,
            retainedSourceCount: retained.count,
            retainedSourceBytes: retainedBytes
        )
    }
}

/// Only the records touched by one operation. A move can both vacate and refill a path.
struct ReviewChanges {
    var library: PersistedLibraryRecord?
    var documents: [DocumentID: PersistedDocumentRecord] = [:]
    var removed: Set<DocumentID> = []
    var history: [ReviewHistoryEvent] = []
    var enqueue: ReviewReconcileSummary?
    var dequeue: (libraryID: UUID, operationID: UUID)?
    var stagedSource: (fileName: String, data: Data)?

    var isEmpty: Bool {
        library == nil && documents.isEmpty && removed.isEmpty && history.isEmpty && enqueue == nil && dequeue == nil
    }
}

/// Deterministic work counts for the most recent action. Never record titles, paths or content.
struct ReviewPersistenceWork: Equatable, Sendable {
    var documentsVisited = 0
    var documentsWritten = 0
    var historyInserted = 0
    var historyRemoved = 0
    var retentionCandidates = 0
    var snapshotsStaged = 0
    var commits = 0
    var fullScanSteps = 0
    var sorts = 0
}
