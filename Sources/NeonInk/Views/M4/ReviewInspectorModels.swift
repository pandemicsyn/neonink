import Foundation
import NeonInkCore
import NeonInkKit

// MARK: - Revision comparisons

public enum DocumentComparisonPair: Sendable, Equatable {
    case lastRead, reviewBaseline, draft
}

/// Snapshot of a requested pair. Presenting it never moves the pinned baseline or marks a revision read.
public struct ReviewBaselineSheet: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let pair: DocumentComparisonPair
    public let title: String
    public let relativePath: String
    public let format: DocumentFormat
    public let priorText: String
    public let currentText: String
    public let priorRevisionID: String?
    public let currentRevisionID: String?
    public let priorLabel: String
    public let currentLabel: String

    public init(
        id: UUID = UUID(),
        pair: DocumentComparisonPair = .reviewBaseline,
        title: String,
        relativePath: String,
        format: DocumentFormat,
        priorText: String,
        currentText: String,
        priorRevisionID: String? = nil,
        currentRevisionID: String? = nil,
        priorLabel: String,
        currentLabel: String
    ) {
        self.id = id
        self.pair = pair
        self.title = title
        self.relativePath = relativePath
        self.format = format
        self.priorText = priorText
        self.currentText = currentText
        self.priorRevisionID = priorRevisionID
        self.currentRevisionID = currentRevisionID
        self.priorLabel = priorLabel
        self.currentLabel = currentLabel
    }
}

// MARK: - Revision Identity & Document Availability

/// Exact document revision coordinates pairing content revision hash with monotonic generation.
///
/// Pairing both values ensures content reverts (`A -> B -> A`) remain distinct revisions so
/// approvals, baselines, and selections never silently bind to a different revision incarnation.
public struct ReviewRevisionToken: Equatable, Hashable, Sendable {
    public let revision: String
    public let revisionGeneration: UInt64
    public let shortLabel: String

    public init(
        revision: String,
        revisionGeneration: UInt64,
        shortLabel: String? = nil
    ) {
        self.revision = revision
        self.revisionGeneration = revisionGeneration
        if let shortLabel, !shortLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            self.shortLabel = shortLabel
        } else {
            let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
            self.shortLabel = trimmed.count > 7 ? String(trimmed.prefix(7)) : trimmed
        }
    }

    public var displayLabel: String {
        shortLabel.isEmpty ? "rev \(revisionGeneration)" : shortLabel
    }
}

/// Availability of the open document for review mutations.
public enum ReviewDocumentAvailability: Equatable, Hashable, Sendable {
    case available
    case staleOnDisk(detail: String)
    case unavailable(reason: String)

    public var isAvailable: Bool {
        if case .available = self {
            return true
        }
        return false
    }

    public var bannerMessage: String? {
        switch self {
        case .available:
            return nil
        case .staleOnDisk(let detail):
            return detail
        case .unavailable(let reason):
            return reason
        }
    }
}

// MARK: - Version, Baseline & Approval Models

/// Summary of the currently pinned review baseline for the open document.
public struct ReviewBaselineSummary: Equatable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let revision: ReviewRevisionToken
    public let capturedAtLabel: String?
    public let hasChangesSinceBaseline: Bool
    public let revertedToBaselineContent: Bool
    public let canCompare: Bool
    public let comparisonUnavailableReason: String?

    public init(
        id: String,
        label: String,
        revision: ReviewRevisionToken,
        capturedAtLabel: String? = nil,
        hasChangesSinceBaseline: Bool,
        revertedToBaselineContent: Bool = false,
        canCompare: Bool,
        comparisonUnavailableReason: String? = nil
    ) {
        self.id = id
        self.label = label
        self.revision = revision
        self.capturedAtLabel = capturedAtLabel
        self.hasChangesSinceBaseline = hasChangesSinceBaseline
        self.revertedToBaselineContent = revertedToBaselineContent
        self.canCompare = canCompare
        self.comparisonUnavailableReason = comparisonUnavailableReason
    }
}

/// Selectable reviewed baseline candidate offered in the version header baseline picker.
public struct ReviewBaselineOption: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let revision: ReviewRevisionToken
    public let detail: String?
    public let isSelected: Bool
    public let canSelect: Bool

    public init(
        id: String,
        title: String,
        revision: ReviewRevisionToken,
        detail: String? = nil,
        isSelected: Bool = false,
        canSelect: Bool = true
    ) {
        self.id = id
        self.title = title
        self.revision = revision
        self.detail = detail
        self.isSelected = isSelected
        self.canSelect = canSelect
    }
}

/// Explicit human approval state for the exact current revision.
///
/// Approval is strictly distinct from reading status, inbox review status, and thread resolution.
public enum ReviewApprovalPresentation: Equatable, Hashable, Sendable {
    case approved(revision: ReviewRevisionToken, approvedAtLabel: String?, canRevoke: Bool)
    case notApproved
    case invalidatedByChange(previousRevisionLabel: String, approvedAtLabel: String?, detail: String?)
    case staleRevision(detail: String)
    case unavailable(reason: String)

    public var isApproved: Bool {
        if case .approved = self {
            return true
        }
        return false
    }

    public var isInvalidated: Bool {
        if case .invalidatedByChange = self {
            return true
        }
        return false
    }

    /// True only when the exact current revision is eligible to receive a fresh human approval.
    public var allowsFreshApproval: Bool {
        switch self {
        case .notApproved, .invalidatedByChange:
            return true
        case .approved, .staleRevision, .unavailable:
            return false
        }
    }
}

/// Per-revision reading status, tracked independently of inbox review and formal approval.
public enum ReviewReadingStatus: Equatable, Hashable, Sendable {
    case untracked
    case unread
    case read
}

/// Per-revision inbox review status, tracked independently of reading status and formal approval.
public enum ReviewInboxStatus: Equatable, Hashable, Sendable {
    case untracked
    case pendingReview
    case reviewed
}

/// Compact version header presentation state.
public struct ReviewVersionSummary: Equatable, Hashable, Sendable {
    public let currentRevision: ReviewRevisionToken
    public let baseline: ReviewBaselineSummary?
    public let baselineOptions: [ReviewBaselineOption]
    public let canAdvanceBaselineToCurrent: Bool
    public let approval: ReviewApprovalPresentation
    public let canApproveCurrentRevision: Bool
    public let readingStatus: ReviewReadingStatus
    public let inboxReviewStatus: ReviewInboxStatus
    public let canMarkRead: Bool
    public let canMarkInboxReviewed: Bool
    public let canReopenInboxReview: Bool

    public init(
        currentRevision: ReviewRevisionToken,
        baseline: ReviewBaselineSummary? = nil,
        baselineOptions: [ReviewBaselineOption] = [],
        canAdvanceBaselineToCurrent: Bool = false,
        approval: ReviewApprovalPresentation = .notApproved,
        canApproveCurrentRevision: Bool = true,
        readingStatus: ReviewReadingStatus = .untracked,
        inboxReviewStatus: ReviewInboxStatus = .untracked,
        canMarkRead: Bool = false,
        canMarkInboxReviewed: Bool = false,
        canReopenInboxReview: Bool = false
    ) {
        self.currentRevision = currentRevision
        self.baseline = baseline
        self.baselineOptions = baselineOptions
        self.canAdvanceBaselineToCurrent = canAdvanceBaselineToCurrent
        self.approval = approval
        self.canApproveCurrentRevision = canApproveCurrentRevision
        self.readingStatus = readingStatus
        self.inboxReviewStatus = inboxReviewStatus
        self.canMarkRead = canMarkRead
        self.canMarkInboxReviewed = canMarkInboxReviewed
        self.canReopenInboxReview = canReopenInboxReview
    }

    public var showsReadingOrInboxRow: Bool {
        readingStatus != .untracked
            || inboxReviewStatus != .untracked
            || canMarkRead
            || canMarkInboxReviewed
            || canReopenInboxReview
    }
}

// MARK: - Selection & Annotation Models

/// Bounded excerpt describing the reader's current text selection for annotation or reattachment.
public struct ReviewSelectionContext: Equatable, Hashable, Sendable {
    public let selectionID: String
    public let documentID: String
    public let revision: ReviewRevisionToken
    public let quote: String
    public let sectionHeading: String?
    public let locationLabel: String?

    public init(
        selectionID: String,
        documentID: String,
        revision: ReviewRevisionToken,
        quote: String,
        sectionHeading: String? = nil,
        locationLabel: String? = nil
    ) {
        self.selectionID = selectionID
        self.documentID = documentID
        self.revision = revision
        self.quote = quote
        self.sectionHeading = sectionHeading
        self.locationLabel = locationLabel
    }

    public var hasNonEmptyQuote: Bool {
        !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Explicit audience choice for creating or identifying annotations.
///
/// Always defaults to `.privateNote` so feedback is never implicitly shared with agents.
public typealias ReviewAnnotationAudience = NeonInkKit.ReviewAnnotationAudience
public typealias ReviewAnnotationTarget = NeonInkKit.ReviewAnnotationTarget

public extension ReviewAnnotationAudience {
    var shortLabel: String {
        switch self {
        case .privateNote: return "Private"
        case .sharedComment: return "Shared"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .privateNote: return "Private note or highlight"
        case .sharedComment: return "Shared comment"
        }
    }
}

/// Anchor resolution health across document revisions.
public enum ReviewAnchorStatus: Equatable, Hashable, Sendable {
    case attached(locationLabel: String? = nil)
    case ambiguous(matchCount: Int, detail: String? = nil)
    case missing(detail: String? = nil)
    case unavailable(detail: String)

    public var isMissing: Bool {
        if case .missing = self {
            return true
        }
        return false
    }

    public var isAmbiguous: Bool {
        if case .ambiguous = self {
            return true
        }
        return false
    }

    public var needsReattachment: Bool {
        isMissing || isAmbiguous
    }

    public var badgeLabel: String? {
        switch self {
        case .attached:
            return nil
        case .ambiguous(let matchCount, _):
            return matchCount > 1 ? "\(matchCount) possible matches" : "Multiple matches"
        case .unavailable:
            return "Unavailable"
        case .missing:
            return "Missing"
        }
    }

    public var detailMessage: String? {
        switch self {
        case .attached(let locationLabel):
            return locationLabel
        case .ambiguous(let matchCount, let detail):
            if let detail, !detail.isEmpty {
                return detail
            }
            return matchCount > 1
                ? "Passage matches \(matchCount) places in this revision."
                : "Passage has multiple plausible matches in this revision."
        case .unavailable(let detail):
            return detail
        case .missing(let detail):
            if let detail, !detail.isEmpty {
                return detail
            }
            return "We couldn’t find this passage in this version."
        }
    }
}

/// Human-only private note or highlight rendered inside the review inspector.
public struct ReviewPrivateNoteItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let quote: String
    public let body: String
    public let anchorStatus: ReviewAnchorStatus
    public let anchoredRevisionLabel: String?
    public let timestampLabel: String
    public let canNavigate: Bool
    public let canEdit: Bool
    public let canReattach: Bool
    public let canDelete: Bool

    public var isHighlightOnly: Bool {
        body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var target: ReviewAnnotationTarget {
        ReviewAnnotationTarget(id: id, kind: .privateNote)
    }

    public init(
        id: UUID,
        quote: String,
        body: String = "",
        anchorStatus: ReviewAnchorStatus = .attached(),
        anchoredRevisionLabel: String? = nil,
        timestampLabel: String,
        canNavigate: Bool = true,
        canEdit: Bool = true,
        canReattach: Bool = true,
        canDelete: Bool = true
    ) {
        self.id = id
        self.quote = quote
        self.body = body
        self.anchorStatus = anchorStatus
        self.anchoredRevisionLabel = anchoredRevisionLabel
        self.timestampLabel = timestampLabel
        self.canNavigate = canNavigate
        self.canEdit = canEdit
        self.canReattach = canReattach
        self.canDelete = canDelete
    }
}

/// Closed author role for messages inside a shared comment thread.
public enum ReviewMessageAuthor: String, Equatable, Hashable, Sendable {
    case human
    case agent

    public var displayName: String {
        switch self {
        case .human: return "You"
        case .agent: return "Agent"
        }
    }
}

/// Single message inside a shared comment thread.
public struct ReviewThreadMessageItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let author: ReviewMessageAuthor
    public let body: String
    public let timestampLabel: String

    public init(
        id: UUID,
        author: ReviewMessageAuthor,
        body: String,
        timestampLabel: String
    ) {
        self.id = id
        self.author = author
        self.body = body
        self.timestampLabel = timestampLabel
    }
}

/// Explicitly shared comment thread between human reviewer and authorized agents.
public struct ReviewSharedThreadItem: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let quote: String
    public let messages: [ReviewThreadMessageItem]
    public let anchorStatus: ReviewAnchorStatus
    public let anchoredRevisionLabel: String?
    public let isResolved: Bool
    public let resolvedAtLabel: String?
    public let updatedAtLabel: String
    public let canNavigate: Bool
    public let canReply: Bool
    public let canToggleResolution: Bool
    public let canReattach: Bool
    public let canDelete: Bool

    public var target: ReviewAnnotationTarget {
        ReviewAnnotationTarget(id: id, kind: .sharedComment)
    }

    public init(
        id: UUID,
        quote: String,
        messages: [ReviewThreadMessageItem],
        anchorStatus: ReviewAnchorStatus = .attached(),
        anchoredRevisionLabel: String? = nil,
        isResolved: Bool = false,
        resolvedAtLabel: String? = nil,
        updatedAtLabel: String,
        canNavigate: Bool = true,
        canReply: Bool = true,
        canToggleResolution: Bool = true,
        canReattach: Bool = true,
        canDelete: Bool = true
    ) {
        self.id = id
        self.quote = quote
        self.messages = messages
        self.anchorStatus = anchorStatus
        self.anchoredRevisionLabel = anchoredRevisionLabel
        self.isResolved = isResolved
        self.resolvedAtLabel = resolvedAtLabel
        self.updatedAtLabel = updatedAtLabel
        self.canNavigate = canNavigate
        self.canReply = canReply
        self.canToggleResolution = canToggleResolution
        self.canReattach = canReattach
        self.canDelete = canDelete
    }
}

/// Tagged union preserving controller-chosen ordering while keeping private notes and shared threads distinct.
public enum ReviewAnnotationItem: Identifiable, Equatable, Hashable, Sendable {
    case privateNote(ReviewPrivateNoteItem)
    case sharedThread(ReviewSharedThreadItem)

    public var id: ReviewAnnotationTarget {
        switch self {
        case .privateNote(let note): return note.target
        case .sharedThread(let thread): return thread.target
        }
    }

    public var audience: ReviewAnnotationAudience {
        id.kind
    }

    public var anchorStatus: ReviewAnchorStatus {
        switch self {
        case .privateNote(let note): return note.anchorStatus
        case .sharedThread(let thread): return thread.anchorStatus
        }
    }

    public var isResolvedSharedThread: Bool {
        if case .sharedThread(let thread) = self {
            return thread.isResolved
        }
        return false
    }
}

// MARK: - Document Context, Operations & Top-Level Inspector State

/// Immutable presentation model for the currently open document inside the review inspector.
public struct ReviewDocumentContext: Equatable, Hashable, Sendable {
    public let documentID: String
    public let title: String
    public let format: DocumentFormat
    public let availability: ReviewDocumentAvailability
    public let version: ReviewVersionSummary
    public let items: [ReviewAnnotationItem]
    public let canCreatePrivateNote: Bool
    public let canCreateSharedComment: Bool
    public let sharedAudienceNotice: String?
    public let fileName: String
    public let location: String
    public let agentAccessEnabled: Bool

    public init(
        documentID: String,
        title: String,
        format: DocumentFormat = .markdown,
        availability: ReviewDocumentAvailability = .available,
        version: ReviewVersionSummary,
        items: [ReviewAnnotationItem] = [],
        canCreatePrivateNote: Bool = true,
        canCreateSharedComment: Bool = true,
        sharedAudienceNotice: String? = nil,
        fileName: String? = nil,
        location: String = "",
        agentAccessEnabled: Bool = false
    ) {
        self.documentID = documentID
        self.title = title
        self.format = format
        self.availability = availability
        self.version = version
        self.items = items
        self.canCreatePrivateNote = canCreatePrivateNote
        self.canCreateSharedComment = canCreateSharedComment
        self.sharedAudienceNotice = sharedAudienceNotice
        self.fileName = fileName ?? title
        self.location = location
        self.agentAccessEnabled = agentAccessEnabled
    }

    public var privateNoteCount: Int {
        items.reduce(into: 0) { count, item in
            if case .privateNote = item { count += 1 }
        }
    }

    public var openSharedThreadCount: Int {
        items.reduce(into: 0) { count, item in
            if case .sharedThread(let thread) = item, !thread.isResolved { count += 1 }
        }
    }

    public var resolvedSharedThreadCount: Int {
        items.reduce(into: 0) { count, item in
            if case .sharedThread(let thread) = item, thread.isResolved { count += 1 }
        }
    }

    public var totalSharedThreadCount: Int {
        openSharedThreadCount + resolvedSharedThreadCount
    }

    public var needsReattachmentCount: Int {
        items.reduce(into: 0) { count, item in
            if item.anchorStatus.needsReattachment { count += 1 }
        }
    }
}

/// Scope for surfacing a pending error inline near the control that triggered it.
public enum ReviewInspectorErrorScope: Equatable, Hashable, Sendable {
    case general
    case version
    case composer
    case privateNote(UUID)
    case sharedThread(UUID)
}

/// Controller-supplied failure details correlated by `operationID` and `documentID`.
public struct ReviewInspectorFailure: Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public let operationID: UUID?
    public let documentID: String?
    public let scope: ReviewInspectorErrorScope
    public let message: String

    public init(
        id: UUID = UUID(),
        operationID: UUID? = nil,
        documentID: String? = nil,
        scope: ReviewInspectorErrorScope = .general,
        message: String
    ) {
        self.id = id
        self.operationID = operationID
        self.documentID = documentID
        self.scope = scope
        self.message = message
    }
}

/// Tracks in-flight, completed, and failed operations so drafts are only cleared on verified success.
public struct ReviewInspectorOperationState: Equatable, Hashable, Sendable {
    public let inFlightOperationIDs: Set<UUID>
    public let completedOperationIDs: Set<UUID>
    public let failure: ReviewInspectorFailure?

    public static let idle = ReviewInspectorOperationState()

    public init(
        inFlightOperationIDs: Set<UUID> = [],
        completedOperationIDs: Set<UUID> = [],
        failure: ReviewInspectorFailure? = nil
    ) {
        self.inFlightOperationIDs = inFlightOperationIDs
        self.completedOperationIDs = completedOperationIDs
        self.failure = failure
    }

    public var hasInFlightOperations: Bool {
        !inFlightOperationIDs.isEmpty
    }

    public func isInFlight(_ operationID: UUID?) -> Bool {
        guard let operationID else { return false }
        return inFlightOperationIDs.contains(operationID)
    }

    public func isCompleted(_ operationID: UUID?) -> Bool {
        guard let operationID else { return false }
        return completedOperationIDs.contains(operationID)
    }

    public func failure(forDocumentID documentID: String) -> ReviewInspectorFailure? {
        guard let failure else { return nil }
        if let failureDocID = failure.documentID, failureDocID != documentID {
            return nil
        }
        return failure
    }
}

public enum ReviewStorageRecovery: Hashable, Sendable {
    case privateNotes
    case sharedComments

    var guidance: String {
        let scope = switch self {
        case .privateNotes: "notes.json holds private notes and highlights across all libraries."
        case .sharedComments: "threads.json contains shared comments for all libraries. Pause agent access before restoring comments. Check the backup before sharing again."
        }
        return scope + " If a newer Neon Ink wrote this file, update first. To start empty, quit Neon Ink, move only this file to a private folder outside your libraries, then reopen the app. Keep the original for recovery."
    }
}

/// Immutable root presentation state passed into `ReviewInspectorView`.
public struct ReviewInspectorState: Equatable, Hashable, Sendable {
    public internal(set) var document: ReviewDocumentContext?
    public internal(set) var currentSelection: ReviewSelectionContext?
    public internal(set) var selectedAnnotation: ReviewAnnotationTarget?
    public internal(set) var isLoading: Bool
    public internal(set) var operations: ReviewInspectorOperationState

    public internal(set) var storageWarnings: [String]
    var recoveryByWarning: [Int: ReviewStorageRecovery] = [:]

    public static let empty = ReviewInspectorState()

    public init(
        document: ReviewDocumentContext? = nil,
        currentSelection: ReviewSelectionContext? = nil,
        selectedAnnotation: ReviewAnnotationTarget? = nil,
        isLoading: Bool = false,
        operations: ReviewInspectorOperationState = .idle,
        storageWarnings: [String] = []
    ) {
        self.document = document
        self.currentSelection = currentSelection
        self.selectedAnnotation = selectedAnnotation
        self.isLoading = isLoading
        self.operations = operations
        self.storageWarnings = storageWarnings
    }

    /// Returns `currentSelection` strictly when it belongs to the active document's exact current revision.
    public var activeSelectionForCurrentDocument: ReviewSelectionContext? {
        guard let document,
              document.availability.isAvailable,
              let selection = currentSelection,
              selection.documentID == document.documentID,
              selection.revision == document.version.currentRevision,
              selection.hasNonEmptyQuote else {
            return nil
        }
        return selection
    }
}

// MARK: - Compact Action Payloads & Action Enum

public struct ReviewCreateAnnotationRequest: Equatable, Hashable, Sendable {
    public let operationID: UUID
    public let documentID: String
    public let revision: ReviewRevisionToken
    public let selectionID: String
    public let originalAnchor: TextQuoteAnchor?
    /// The complete quote the composer displayed. A matching short preview is insufficient.
    public let expectedSelectionAnchor: TextQuoteAnchor?
    public let audience: ReviewAnnotationAudience
    public let body: String

    public init(
        operationID: UUID,
        documentID: String,
        revision: ReviewRevisionToken,
        selectionID: String,
        originalAnchor: TextQuoteAnchor? = nil,
        expectedSelectionAnchor: TextQuoteAnchor? = nil,
        audience: ReviewAnnotationAudience,
        body: String
    ) {
        self.operationID = operationID
        self.documentID = documentID
        self.revision = revision
        self.selectionID = selectionID
        self.originalAnchor = originalAnchor
        self.expectedSelectionAnchor = expectedSelectionAnchor
        self.audience = audience
        self.body = body
    }
}

public struct ReviewEditPrivateNoteRequest: Equatable, Hashable, Sendable {
    public let operationID: UUID
    public let documentID: String
    public let noteID: UUID
    public let body: String

    public init(
        operationID: UUID,
        documentID: String,
        noteID: UUID,
        body: String
    ) {
        self.operationID = operationID
        self.documentID = documentID
        self.noteID = noteID
        self.body = body
    }
}

public struct ReviewReplyRequest: Equatable, Hashable, Sendable {
    public let operationID: UUID
    public let documentID: String
    public let threadID: UUID
    public let body: String

    public init(
        operationID: UUID,
        documentID: String,
        threadID: UUID,
        body: String
    ) {
        self.operationID = operationID
        self.documentID = documentID
        self.threadID = threadID
        self.body = body
    }
}

public struct ReviewReattachRequest: Equatable, Hashable, Sendable {
    public let operationID: UUID
    public let documentID: String
    public let target: ReviewAnnotationTarget
    public let selectionID: String
    public let revision: ReviewRevisionToken

    public init(
        operationID: UUID,
        documentID: String,
        target: ReviewAnnotationTarget,
        selectionID: String,
        revision: ReviewRevisionToken
    ) {
        self.operationID = operationID
        self.documentID = documentID
        self.target = target
        self.selectionID = selectionID
        self.revision = revision
    }
}

/// Concise, explicit actions emitted by `ReviewInspectorView` to an external controller.
///
/// No action carries whole document models or filesystem contents, and every mutation is
/// scoped to an explicit `documentID` (and `ReviewRevisionToken` where revision-bound).
public enum ReviewInspectorAction: Equatable, Hashable, Sendable {
    case showCorruptedFile(ReviewStorageRecovery)
    case compareWithBaseline(documentID: String, baselineID: String?, currentRevision: ReviewRevisionToken)
    case selectBaseline(operationID: UUID, documentID: String, baselineID: String)
    case advanceBaselineToCurrent(operationID: UUID, documentID: String, revision: ReviewRevisionToken)

    case approveCurrentRevision(operationID: UUID, documentID: String, revision: ReviewRevisionToken)
    case revokeApproval(operationID: UUID, documentID: String, revision: ReviewRevisionToken)

    case markRevisionRead(operationID: UUID, documentID: String, revision: ReviewRevisionToken)
    case markInboxReviewed(operationID: UUID, documentID: String, revision: ReviewRevisionToken)
    case reopenInboxReview(operationID: UUID, documentID: String, revision: ReviewRevisionToken)

    case createAnnotation(ReviewCreateAnnotationRequest)
    case editPrivateNote(ReviewEditPrivateNoteRequest)
    case replyToThread(ReviewReplyRequest)
    case setThreadResolved(operationID: UUID, documentID: String, threadID: UUID, isResolved: Bool)
    case navigateToAnnotation(documentID: String, target: ReviewAnnotationTarget)
    case reattachAnnotation(ReviewReattachRequest)
    case deleteAnnotation(operationID: UUID, documentID: String, target: ReviewAnnotationTarget)

    case dismissError(failureID: UUID)
}
