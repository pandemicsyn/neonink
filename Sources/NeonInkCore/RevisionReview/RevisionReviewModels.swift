import Foundation

// MARK: - Revision Authority & Human-Only Approval Models

/// Exact revision coordinates pairing a document's content revision SHA with
/// `ReviewDocumentState.revisionGeneration`.
///
/// Pairing both values guarantees that a content revert (`A -> B -> A`) produces a distinct
/// authority because `revisionGeneration` advances on every observed change, preventing
/// stale approvals or baselines from silently matching a later incarnation of identical bytes.
public struct DocumentRevisionAuthority: Codable, Equatable, Hashable, Sendable {
    public let revision: String
    public let revisionGeneration: UInt64

    public init(revision: String, revisionGeneration: UInt64) {
        self.revision = revision
        self.revisionGeneration = revisionGeneration
    }

    public init(reviewState: ReviewDocumentState) {
        self.revision = reviewState.currentRevision
        self.revisionGeneration = reviewState.revisionGeneration
    }

    var isValidRevision: Bool {
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed == revision
    }
}

/// Identifies who granted an approval. Only `.human` is representable and accepted on decode.
public enum RevisionApprovalActor: String, Codable, Equatable, Hashable, Sendable {
    case human

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard raw == Self.human.rawValue else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Only human approvals are permitted; found '\(raw)'."
            )
        }
        self = .human
    }
}

/// Why a document's pinned review baseline was captured.
public enum RevisionBaselineTrigger: String, Codable, Equatable, Hashable, Sendable {
    /// Captured automatically when the reviewer started reviewing the document.
    case reviewStarted
    /// Captured automatically when the reviewer left a comment on the document.
    case commentCreated
    /// Replaced explicitly by the reviewer advancing the baseline to the current revision.
    case explicitAdvance
}

// MARK: - Bounded Snapshot Retention Policy & Usage

/// Bounded disk retention limits for persisted review-baseline source snapshots stored
/// strictly outside user libraries.
public struct RevisionReviewRetentionPolicy: Codable, Equatable, Hashable, Sendable {
    /// Maximum UTF-8 byte count retained for a single document's review baseline snapshot.
    public let maxBytesPerDocument: Int
    /// Maximum aggregate UTF-8 bytes retained across all libraries.
    public let maxTotalBytes: Int
    /// Maximum number of retained review baseline snapshots across all libraries.
    public let maxSnapshotCount: Int
    /// Optional maximum age (in seconds) for retained snapshots; `nil` disables age expiry.
    public let maxSnapshotAge: TimeInterval?

    public static let `default` = RevisionReviewRetentionPolicy(
        maxBytesPerDocument: 512 * 1024,
        maxTotalBytes: 32 * 1024 * 1024,
        maxSnapshotCount: 500,
        maxSnapshotAge: nil
    )

    public init(
        maxBytesPerDocument: Int = 512 * 1024,
        maxTotalBytes: Int = 32 * 1024 * 1024,
        maxSnapshotCount: Int = 500,
        maxSnapshotAge: TimeInterval? = nil
    ) {
        self.maxBytesPerDocument = max(0, maxBytesPerDocument)
        self.maxTotalBytes = max(0, maxTotalBytes)
        self.maxSnapshotCount = max(0, maxSnapshotCount)
        self.maxSnapshotAge = maxSnapshotAge.map { max(0, $0) }
    }
}

public struct RevisionReviewRetentionUsage: Equatable, Hashable, Sendable {
    public let snapshotCount: Int
    public let totalBytes: Int
    public let policy: RevisionReviewRetentionPolicy

    public init(snapshotCount: Int, totalBytes: Int, policy: RevisionReviewRetentionPolicy) {
        self.snapshotCount = snapshotCount
        self.totalBytes = totalBytes
        self.policy = policy
    }
}

// MARK: - Baseline Metadata, Snapshots & Comparisons

public enum RevisionBaselineSnapshotUnavailableReason: Codable, Equatable, Hashable, Sendable {
    case noBaselineSet
    case notCaptured
    case exceedsPerDocumentLimit(actualBytes: Int, limitBytes: Int)
    case exceedsTotalBudget(actualBytes: Int, budgetBytes: Int)
    case evictedForBudget
    case expired
    case clearedByUser
    case missingFromStorage
    case corruptedSnapshot
    case documentUnavailable(ReviewDocumentPresence)
    case staleAuthority(provided: DocumentRevisionAuthority, lastObserved: DocumentRevisionAuthority)
}

/// Durable metadata describing the pinned version under review for a document.
public struct RevisionBaselineMetadata: Equatable, Hashable, Sendable {
    public let documentID: DocumentID
    public let format: DocumentFormat
    public let authority: DocumentRevisionAuthority
    public let trigger: RevisionBaselineTrigger
    public let capturedAt: Date
    public let snapshotByteCount: Int?
    public let snapshotUnavailableReason: RevisionBaselineSnapshotUnavailableReason?

    public var hasRetainedSnapshot: Bool {
        snapshotByteCount != nil && snapshotUnavailableReason == nil
    }

    public init(
        documentID: DocumentID,
        format: DocumentFormat,
        authority: DocumentRevisionAuthority,
        trigger: RevisionBaselineTrigger,
        capturedAt: Date,
        snapshotByteCount: Int?,
        snapshotUnavailableReason: RevisionBaselineSnapshotUnavailableReason?
    ) {
        self.documentID = documentID
        self.format = format
        self.authority = authority
        self.trigger = trigger
        self.capturedAt = capturedAt
        self.snapshotByteCount = snapshotByteCount
        self.snapshotUnavailableReason = snapshotUnavailableReason
    }
}

/// Verified persisted source snapshot for a document's pinned review baseline.
public struct RevisionBaselineSnapshot: Equatable, Hashable, Sendable {
    public let metadata: RevisionBaselineMetadata
    public let text: String
    public let byteCount: Int

    public init(metadata: RevisionBaselineMetadata, text: String, byteCount: Int) {
        self.metadata = metadata
        self.text = text
        self.byteCount = byteCount
    }
}

/// Result of comparing a document's current revision against its pinned review baseline
/// using `DocumentDiffEngine`.
public struct RevisionBaselineComparison: Equatable, Sendable {
    public let documentID: DocumentID
    public let format: DocumentFormat
    public let baseline: RevisionBaselineMetadata?
    public let current: DocumentRevisionAuthority
    public let baselineText: String?
    public let currentText: String
    public let diff: DocumentDiffResult?
    public let unavailableReason: RevisionBaselineSnapshotUnavailableReason?

    /// `true` when `diff` was produced from a verified baseline snapshot.
    public var canDisplayDiff: Bool {
        diff != nil && unavailableReason == nil
    }

    /// `true` only when both content revision SHA and `revisionGeneration` match the baseline.
    public var matchesBaselineAuthority: Bool {
        guard let baseline else { return false }
        return baseline.authority == current
    }

    /// `true` when a baseline exists and `current` differs in either SHA or `revisionGeneration`.
    public var hasChangesSinceBaseline: Bool {
        guard let baseline else { return false }
        return baseline.authority != current
    }

    /// `true` when content returned to the baseline's exact SHA at a later `revisionGeneration`
    /// (for example after an `A -> B -> A` edit sequence).
    public var revertedToBaselineContent: Bool {
        guard let baseline else { return false }
        return baseline.authority.revision == current.revision
            && baseline.authority.revisionGeneration != current.revisionGeneration
    }

    public init(
        documentID: DocumentID,
        format: DocumentFormat,
        baseline: RevisionBaselineMetadata?,
        current: DocumentRevisionAuthority,
        baselineText: String?,
        currentText: String,
        diff: DocumentDiffResult?,
        unavailableReason: RevisionBaselineSnapshotUnavailableReason?
    ) {
        self.documentID = documentID
        self.format = format
        self.baseline = baseline
        self.current = current
        self.baselineText = baselineText
        self.currentText = currentText
        self.diff = diff
        self.unavailableReason = unavailableReason
    }
}

// MARK: - Approval Records & Queries

/// Durable record of a human-only approval bound to a single `(DocumentID, revision, revisionGeneration)`.
public struct RevisionApprovalRecord: Codable, Equatable, Hashable, Sendable {
    public let documentID: DocumentID
    public let authority: DocumentRevisionAuthority
    public let approvedBy: RevisionApprovalActor
    public let approvedAt: Date

    public init(
        documentID: DocumentID,
        authority: DocumentRevisionAuthority,
        approvedBy: RevisionApprovalActor = .human,
        approvedAt: Date
    ) {
        self.documentID = documentID
        self.authority = authority
        self.approvedBy = approvedBy
        self.approvedAt = approvedAt
    }
}

/// Explicit evaluation of whether a document's exact still-current revision is approved.
///
/// Approval is strictly distinct from read status, inbox reviewed status, thread resolution,
/// and agent review-request submission status. Any later observed content change — including
/// `A -> B -> A` reverts where `revisionGeneration` increments — invalidates prior approval.
public enum CurrentRevisionApprovalStatus: Equatable, Hashable, Sendable {
    /// The exact still-current `(revision, revisionGeneration)` has an active human approval.
    case approved(RevisionApprovalRecord)
    /// No approval exists for this document.
    case notApproved
    /// A prior revision or earlier generation was approved, and a later change invalidated it.
    case invalidatedByChange(previousApproval: RevisionApprovalRecord, current: DocumentRevisionAuthority)
    /// The supplied authority is stale relative to a newer revision already observed by the store.
    case staleAuthority(provided: DocumentRevisionAuthority, lastObserved: DocumentRevisionAuthority)
    /// The document is not currently present (deleted, excluded, or disconnected).
    case documentUnavailable(ReviewDocumentPresence)

    /// `true` strictly when the exact current revision holds an active human approval.
    public var isApproved: Bool {
        if case .approved = self {
            return true
        }
        return false
    }

    /// The active human approval record when `.approved`, or `nil` otherwise.
    public var activeApproval: RevisionApprovalRecord? {
        if case .approved(let record) = self {
            return record
        }
        return nil
    }

    /// The most recent approval record when `.approved` or `.invalidatedByChange`.
    public var lastApproval: RevisionApprovalRecord? {
        switch self {
        case .approved(let record), .invalidatedByChange(let record, _):
            return record
        case .notApproved, .staleAuthority, .documentUnavailable:
            return nil
        }
    }
}

/// Combined read-only summary of a document's pinned review baseline and current approval status.
public struct DocumentRevisionReviewSnapshot: Equatable, Hashable, Sendable {
    public let documentID: DocumentID
    public let currentAuthority: DocumentRevisionAuthority
    public let baseline: RevisionBaselineMetadata?
    public let approvalStatus: CurrentRevisionApprovalStatus

    public var hasChangesSinceBaseline: Bool {
        guard let baseline else { return false }
        return baseline.authority != currentAuthority
    }

    public var hasRevertedToBaselineContent: Bool {
        guard let baseline else { return false }
        return baseline.authority.revision == currentAuthority.revision
            && baseline.authority.revisionGeneration != currentAuthority.revisionGeneration
    }

    public init(
        documentID: DocumentID,
        currentAuthority: DocumentRevisionAuthority,
        baseline: RevisionBaselineMetadata?,
        approvalStatus: CurrentRevisionApprovalStatus
    ) {
        self.documentID = documentID
        self.currentAuthority = currentAuthority
        self.baseline = baseline
        self.approvalStatus = approvalStatus
    }
}

// MARK: - Action Results, Rejections & Errors

public enum RevisionReviewRejection: Equatable, Hashable, Sendable {
    case invalidRevision(String)
    case documentMismatch(expected: DocumentID, actual: DocumentID)
    case documentUnavailable(documentID: DocumentID, presence: ReviewDocumentPresence)
    case staleRevision(
        documentID: DocumentID,
        expected: DocumentRevisionAuthority,
        current: DocumentRevisionAuthority
    )
    case staleAuthority(
        documentID: DocumentID,
        provided: DocumentRevisionAuthority,
        lastObserved: DocumentRevisionAuthority
    )
}

public enum RevisionBaselineCaptureResult: Equatable, Hashable, Sendable {
    /// Captured a new pinned review baseline for the document.
    case captured(RevisionBaselineMetadata)
    /// Preserved the existing original review baseline unchanged.
    case keptExisting(RevisionBaselineMetadata)
    /// Rejected because the document was unavailable or the supplied authority was stale.
    case rejected(RevisionReviewRejection)

    public var baseline: RevisionBaselineMetadata? {
        switch self {
        case .captured(let metadata), .keptExisting(let metadata):
            return metadata
        case .rejected:
            return nil
        }
    }

    public var rejection: RevisionReviewRejection? {
        if case .rejected(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum RevisionBaselineAdvanceResult: Equatable, Hashable, Sendable {
    case advanced(RevisionBaselineMetadata)
    case rejected(RevisionReviewRejection)

    public var baseline: RevisionBaselineMetadata? {
        if case .advanced(let metadata) = self {
            return metadata
        }
        return nil
    }

    public var rejection: RevisionReviewRejection? {
        if case .rejected(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum RevisionApprovalActionResult: Equatable, Hashable, Sendable {
    case approved(RevisionApprovalRecord)
    case rejected(RevisionReviewRejection)

    public var approval: RevisionApprovalRecord? {
        if case .approved(let record) = self {
            return record
        }
        return nil
    }

    public var rejection: RevisionReviewRejection? {
        if case .rejected(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum RevisionApprovalRevocationResult: Equatable, Hashable, Sendable {
    case revoked(previousApproval: RevisionApprovalRecord)
    case notCurrentlyApproved
    case rejected(RevisionReviewRejection)

    public var rejection: RevisionReviewRejection? {
        if case .rejected(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum RevisionObservationResult: Equatable, Hashable, Sendable {
    case observed(DocumentRevisionAuthority)
    case unchanged(DocumentRevisionAuthority)
    case markedDeleted(DocumentID)
    case skippedUnavailable(DocumentID, ReviewDocumentPresence)
    case rejected(RevisionReviewRejection)

    public var rejection: RevisionReviewRejection? {
        if case .rejected(let reason) = self {
            return reason
        }
        return nil
    }
}

public enum RevisionReviewStoreError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchemaVersion(found: Int, supported: Int)
    case corruptedStateFile(path: String, underlyingDescription: String)
    case storageIOFailure(operation: String, path: String, underlyingDescription: String)
    case crossLibraryRenameNotAllowed(from: DocumentID, to: DocumentID)

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchemaVersion(let found, let supported):
            return "Unsupported revision review store schema version \(found) (supported up to \(supported))."
        case .corruptedStateFile(let path, let detail):
            return "Revision review state file at \(path) could not be decoded: \(detail)"
        case .storageIOFailure(let operation, let path, let detail):
            return "Revision review store \(operation) failed at \(path): \(detail)"
        case .crossLibraryRenameNotAllowed(let from, let to):
            return "Cannot rename review state across libraries (\(from.libraryID) -> \(to.libraryID))."
        }
    }
}
