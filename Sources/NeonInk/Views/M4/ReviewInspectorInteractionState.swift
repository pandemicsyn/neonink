import Foundation
import Observation

// MARK: - Filter & Partitioning

/// Filter scope for annotations listed inside `ReviewInspectorView`.
public enum ReviewInspectorFilter: String, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case all
    case shared
    case privateNotes
    case needsAttention

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .all: return "All"
        case .shared: return "Shared"
        case .privateNotes: return "Private"
        case .needsAttention: return "Attention"
        }
    }
}

/// Partitioned view rows keeping active review items prominent and resolved threads tucked cleanly below.
public struct ReviewInspectorPartition: Equatable, Sendable {
    public let activeItems: [ReviewAnnotationItem]
    public let resolvedThreads: [ReviewSharedThreadItem]

    public var isEmpty: Bool {
        activeItems.isEmpty && resolvedThreads.isEmpty
    }

    public init(
        activeItems: [ReviewAnnotationItem],
        resolvedThreads: [ReviewSharedThreadItem]
    ) {
        self.activeItems = activeItems
        self.resolvedThreads = resolvedThreads
    }
}

/// Pure presentation helpers for filtering, quote truncation, and version-header capabilities.
public enum ReviewInspectorPresentation {
    public static func effectiveFilter(
        _ requested: ReviewInspectorFilter,
        for document: ReviewDocumentContext
    ) -> ReviewInspectorFilter {
        if requested == .needsAttention && document.needsReattachmentCount == 0 {
            return .all
        }
        return requested
    }

    public static func partition(
        document: ReviewDocumentContext,
        filter: ReviewInspectorFilter
    ) -> ReviewInspectorPartition {
        let resolvedFilter = effectiveFilter(filter, for: document)
        var active: [ReviewAnnotationItem] = []
        var resolved: [ReviewSharedThreadItem] = []

        for item in document.items {
            switch resolvedFilter {
            case .all:
                switch item {
                case .privateNote:
                    active.append(item)
                case .sharedThread(let thread):
                    if thread.isResolved {
                        resolved.append(thread)
                    } else {
                        active.append(item)
                    }
                }

            case .shared:
                if case .sharedThread(let thread) = item {
                    if thread.isResolved {
                        resolved.append(thread)
                    } else {
                        active.append(item)
                    }
                }

            case .privateNotes:
                if case .privateNote = item {
                    active.append(item)
                }

            case .needsAttention:
                if item.anchorStatus.needsReattachment {
                    active.append(item)
                }
            }
        }

        return ReviewInspectorPartition(activeItems: active, resolvedThreads: resolved)
    }

    /// Normalizes whitespace and caps long quotes so the 310–360pt inspector never overflows.
    public static func boundedQuote(_ raw: String, maxCharacters: Int = 200) -> String {
        let collapsed = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")

        guard maxCharacters > 1, collapsed.count > maxCharacters else {
            return collapsed
        }

        let endIndex = collapsed.index(collapsed.startIndex, offsetBy: maxCharacters - 1)
        let prefix = collapsed[..<endIndex].trimmingCharacters(in: .whitespaces)
        return "\(prefix)…"
    }

    // MARK: - Version Header Capabilities

    public static func canApproveCurrentRevision(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        document.availability.isAvailable
            && document.version.canApproveCurrentRevision
            && document.version.approval.allowsFreshApproval
            && !operations.isInFlight(pendingVersionOperationID)
    }

    public static func canRevokeApproval(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        guard document.availability.isAvailable,
              !operations.isInFlight(pendingVersionOperationID),
              case .approved(_, _, let canRevoke) = document.version.approval else {
            return false
        }
        return canRevoke
    }

    public static func canCompareWithBaseline(document: ReviewDocumentContext) -> Bool {
        guard document.availability.isAvailable,
              let baseline = document.version.baseline else {
            return false
        }
        return baseline.canCompare
    }

    public static func canAdvanceBaselineToCurrent(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        document.availability.isAvailable
            && document.version.canAdvanceBaselineToCurrent
            && !operations.isInFlight(pendingVersionOperationID)
    }

    public static func canSelectBaselineOption(
        _ option: ReviewBaselineOption,
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        document.availability.isAvailable
            && option.canSelect
            && !option.isSelected
            && !operations.isInFlight(pendingVersionOperationID)
    }

    public static func canMarkRead(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        document.availability.isAvailable
            && document.version.canMarkRead
            && document.version.readingStatus == .unread
            && !operations.isInFlight(pendingVersionOperationID)
    }

    public static func canMarkInboxReviewed(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        document.availability.isAvailable
            && document.version.canMarkInboxReviewed
            && document.version.inboxReviewStatus == .pendingReview
            && !operations.isInFlight(pendingVersionOperationID)
    }

    public static func canReopenInboxReview(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        document.availability.isAvailable
            && document.version.canReopenInboxReview
            && document.version.inboxReviewStatus == .reviewed
            && !operations.isInFlight(pendingVersionOperationID)
    }

    public static func approvalHelpText(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> String {
        if operations.isInFlight(pendingVersionOperationID) {
            return "Updating revision review status…"
        }
        if !document.availability.isAvailable {
            return document.availability.bannerMessage ?? "Document is currently unavailable."
        }
        switch document.version.approval {
        case .approved(let rev, _, _):
            return "Revision \(rev.displayLabel) is already approved."
        case .notApproved:
            return document.version.canApproveCurrentRevision
                ? "Explicitly approve revision \(document.version.currentRevision.displayLabel) as a human reviewer."
                : "Approval is currently disabled for this document."
        case .invalidatedByChange:
            return "Approve revision \(document.version.currentRevision.displayLabel) after reviewing the latest changes."
        case .staleRevision(let detail):
            return detail
        case .unavailable(let reason):
            return reason
        }
    }

    public static func compareHelpText(document: ReviewDocumentContext) -> String {
        if !document.availability.isAvailable {
            return document.availability.bannerMessage ?? "Document is currently unavailable."
        }
        guard let baseline = document.version.baseline else {
            return "Choose or capture a baseline to compare revisions."
        }
        if let reason = baseline.comparisonUnavailableReason, !baseline.canCompare {
            return reason
        }
        return "Compare \(baseline.label) (\(baseline.revision.displayLabel)) with \(document.version.currentRevision.displayLabel)."
    }
}

// MARK: - Per-Document Draft & Confirmation State

/// Draft state for the inline new-annotation composer, defaulting to private.
public struct ReviewComposerDraft: Equatable, Sendable {
    public var isExpanded: Bool
    public var audience: ReviewAnnotationAudience
    public var body: String
    public var capturedQuote: String?
    public var capturedLocationLabel: String?
    public var pendingOperationID: UUID?

    public init(
        isExpanded: Bool = false,
        audience: ReviewAnnotationAudience = .privateNote,
        body: String = "",
        capturedQuote: String? = nil,
        capturedLocationLabel: String? = nil,
        pendingOperationID: UUID? = nil
    ) {
        self.isExpanded = isExpanded
        self.audience = audience
        self.body = body
        self.capturedQuote = capturedQuote
        self.capturedLocationLabel = capturedLocationLabel
        self.pendingOperationID = pendingOperationID
    }

    public var hasUnsentText: Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Draft state for editing an existing private note inline.
public struct ReviewNoteEditDraft: Equatable, Sendable {
    public var body: String
    public var originalBody: String
    public var pendingOperationID: UUID?

    public init(
        body: String,
        originalBody: String,
        pendingOperationID: UUID? = nil
    ) {
        self.body = body
        self.originalBody = originalBody
        self.pendingOperationID = pendingOperationID
    }
}

/// Draft state for replying inside a specific shared comment thread.
public struct ReviewReplyDraft: Equatable, Sendable {
    public var isExpanded: Bool
    public var body: String
    public var pendingOperationID: UUID?

    public init(
        isExpanded: Bool = false,
        body: String = "",
        pendingOperationID: UUID? = nil
    ) {
        self.isExpanded = isExpanded
        self.body = body
        self.pendingOperationID = pendingOperationID
    }

    public var hasUnsentText: Bool {
        !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Explicit reattachment confirmation state scoped to one annotation within a document.
public struct ReviewReattachDraft: Equatable, Sendable {
    public let target: ReviewAnnotationTarget
    public var pendingOperationID: UUID?

    public init(target: ReviewAnnotationTarget, pendingOperationID: UUID? = nil) {
        self.target = target
        self.pendingOperationID = pendingOperationID
    }
}

/// Explicit delete confirmation state scoped to one annotation within a document.
public struct ReviewDeleteConfirmation: Equatable, Sendable {
    public let target: ReviewAnnotationTarget
    public var pendingOperationID: UUID?

    public init(target: ReviewAnnotationTarget, pendingOperationID: UUID? = nil) {
        self.target = target
        self.pendingOperationID = pendingOperationID
    }
}

/// Per-document draft isolation container.
public struct ReviewDocumentDraftBucket: Equatable, Sendable {
    public var composer: ReviewComposerDraft
    public var noteEdits: [UUID: ReviewNoteEditDraft]
    public var replies: [UUID: ReviewReplyDraft]
    public var activeReattach: ReviewReattachDraft?
    public var pendingDelete: ReviewDeleteConfirmation?
    public var pendingResolutionOperationIDs: [UUID: UUID]
    public var pendingVersionOperationID: UUID?

    public init(
        composer: ReviewComposerDraft = ReviewComposerDraft(),
        noteEdits: [UUID: ReviewNoteEditDraft] = [:],
        replies: [UUID: ReviewReplyDraft] = [:],
        activeReattach: ReviewReattachDraft? = nil,
        pendingDelete: ReviewDeleteConfirmation? = nil,
        pendingResolutionOperationIDs: [UUID: UUID] = [:],
        pendingVersionOperationID: UUID? = nil
    ) {
        self.composer = composer
        self.noteEdits = noteEdits
        self.replies = replies
        self.activeReattach = activeReattach
        self.pendingDelete = pendingDelete
        self.pendingResolutionOperationIDs = pendingResolutionOperationIDs
        self.pendingVersionOperationID = pendingVersionOperationID
    }

    public var isEmpty: Bool {
        !composer.isExpanded
            && composer.audience == .privateNote
            && composer.body.isEmpty
            && composer.pendingOperationID == nil
            && noteEdits.isEmpty
            && replies.isEmpty
            && activeReattach == nil
            && pendingDelete == nil
            && pendingResolutionOperationIDs.isEmpty
            && pendingVersionOperationID == nil
    }
}

// MARK: - Pure Interaction & Draft Store

/// Pure, document-scoped draft and confirmation coordinator for `ReviewInspectorView`.
///
/// Guarantees:
/// - New annotations always default to `.privateNote` (never implicit sharing).
/// - Drafts are partitioned strictly by `documentID` so entered text can never apply to another document.
/// - Submitting an action never erases entered text; drafts clear only when `reconcile(with:)`
///   observes the matching `operationID` in `state.operations.completedOperationIDs`.
/// - Failed actions clear only the in-flight marker so the reviewer can adjust and retry safely.
public struct ReviewInspectorDraftStore: Equatable, Sendable {
    public private(set) var buckets: [String: ReviewDocumentDraftBucket]

    public init(buckets: [String: ReviewDocumentDraftBucket] = [:]) {
        self.buckets = buckets
    }

    public func bucket(for documentID: String) -> ReviewDocumentDraftBucket {
        buckets[documentID] ?? ReviewDocumentDraftBucket()
    }

    // MARK: - Document Switching

    /// Clears non-in-flight transient confirmation panels on the outgoing document while preserving
    /// any unsent text drafts safely under `oldDocumentID`.
    public mutating func handleDocumentChange(from oldDocumentID: String?, to newDocumentID: String?) {
        guard let oldDocumentID, oldDocumentID != newDocumentID else {
            return
        }
        guard var oldBucket = buckets[oldDocumentID] else {
            return
        }
        if let reattach = oldBucket.activeReattach, reattach.pendingOperationID == nil {
            oldBucket.activeReattach = nil
        }
        if let delete = oldBucket.pendingDelete, delete.pendingOperationID == nil {
            oldBucket.pendingDelete = nil
        }
        storeBucket(oldBucket, for: oldDocumentID)
    }

    // MARK: - Composer (Private by Default)

    public mutating func openComposer(
        for documentID: String,
        selection: ReviewSelectionContext,
        audience: ReviewAnnotationAudience = .privateNote
    ) {
        guard selection.documentID == documentID, selection.hasNonEmptyQuote else {
            return
        }
        var current = bucket(for: documentID)
        let preserveExistingPrivateDraft = current.composer.isExpanded
            && current.composer.audience == .privateNote
            && current.composer.hasUnsentText
            && audience == .sharedComment
        current.composer.isExpanded = true
        if !preserveExistingPrivateDraft {
            current.composer.audience = audience
        }
        current.composer.capturedQuote = selection.quote
        current.composer.capturedLocationLabel = selection.sectionHeading ?? selection.locationLabel
        storeBucket(current, for: documentID)
    }

    public mutating func setComposerAudience(_ audience: ReviewAnnotationAudience, for documentID: String) {
        var current = bucket(for: documentID)
        current.composer.audience = audience
        storeBucket(current, for: documentID)
    }

    public mutating func updateComposerBody(_ body: String, for documentID: String) {
        var current = bucket(for: documentID)
        current.composer.body = body
        storeBucket(current, for: documentID)
    }

    public mutating func cancelComposer(
        for documentID: String,
        operations: ReviewInspectorOperationState = .idle
    ) {
        var current = bucket(for: documentID)
        guard !operations.isInFlight(current.composer.pendingOperationID) else {
            return
        }
        current.composer = ReviewComposerDraft()
        storeBucket(current, for: documentID)
    }

    public func isComposerInFlight(
        for documentID: String,
        operations: ReviewInspectorOperationState
    ) -> Bool {
        operations.isInFlight(bucket(for: documentID).composer.pendingOperationID)
    }

    public func composerSubmitTitle(for documentID: String) -> String {
        let draft = bucket(for: documentID).composer
        switch draft.audience {
        case .privateNote:
            return draft.hasUnsentText ? "Save Private Note" : "Save Highlight"
        case .sharedComment:
            return "Share Comment"
        }
    }

    public func canSubmitComposer(state: ReviewInspectorState) -> Bool {
        guard let document = state.document,
              document.availability.isAvailable,
              state.activeSelectionForCurrentDocument != nil else {
            return false
        }
        let draft = bucket(for: document.documentID).composer
        guard draft.isExpanded, !state.operations.isInFlight(draft.pendingOperationID) else {
            return false
        }
        switch draft.audience {
        case .privateNote:
            return document.canCreatePrivateNote
        case .sharedComment:
            return document.canCreateSharedComment && draft.hasUnsentText
        }
    }

    public mutating func prepareCreateAnnotationAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard canSubmitComposer(state: state),
              let document = state.document,
              let selection = state.activeSelectionForCurrentDocument else {
            return nil
        }

        var current = bucket(for: document.documentID)
        current.composer.pendingOperationID = operationID
        current.composer.capturedQuote = selection.quote
        current.composer.capturedLocationLabel = selection.sectionHeading ?? selection.locationLabel
        storeBucket(current, for: document.documentID)

        let trimmedBody = current.composer.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return .createAnnotation(
            ReviewCreateAnnotationRequest(
                operationID: operationID,
                documentID: document.documentID,
                revision: document.version.currentRevision,
                selectionID: selection.selectionID,
                audience: current.composer.audience,
                body: trimmedBody
            )
        )
    }

    // MARK: - Private Note Editing

    public mutating func beginEditingNote(_ note: ReviewPrivateNoteItem, documentID: String) {
        var current = bucket(for: documentID)
        if current.noteEdits[note.id] == nil {
            current.noteEdits[note.id] = ReviewNoteEditDraft(
                body: note.body,
                originalBody: note.body
            )
        }
        storeBucket(current, for: documentID)
    }

    public mutating func updateNoteEditBody(_ body: String, noteID: UUID, documentID: String) {
        var current = bucket(for: documentID)
        guard var edit = current.noteEdits[noteID] else {
            return
        }
        edit.body = body
        current.noteEdits[noteID] = edit
        storeBucket(current, for: documentID)
    }

    public mutating func cancelNoteEdit(
        noteID: UUID,
        documentID: String,
        operations: ReviewInspectorOperationState = .idle
    ) {
        var current = bucket(for: documentID)
        if let edit = current.noteEdits[noteID], operations.isInFlight(edit.pendingOperationID) {
            return
        }
        current.noteEdits.removeValue(forKey: noteID)
        storeBucket(current, for: documentID)
    }

    public func canSubmitNoteEdit(
        note: ReviewPrivateNoteItem,
        state: ReviewInspectorState
    ) -> Bool {
        guard let document = state.document,
              document.availability.isAvailable,
              note.canEdit,
              let edit = bucket(for: document.documentID).noteEdits[note.id],
              !state.operations.isInFlight(edit.pendingOperationID) else {
            return false
        }
        let trimmedNew = edit.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOriginal = edit.originalBody.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedNew != trimmedOriginal
    }

    public mutating func prepareEditPrivateNoteAction(
        note: ReviewPrivateNoteItem,
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard canSubmitNoteEdit(note: note, state: state),
              let document = state.document else {
            return nil
        }

        var current = bucket(for: document.documentID)
        guard var edit = current.noteEdits[note.id] else {
            return nil
        }
        edit.pendingOperationID = operationID
        current.noteEdits[note.id] = edit
        storeBucket(current, for: document.documentID)

        let trimmedBody = edit.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return .editPrivateNote(
            ReviewEditPrivateNoteRequest(
                operationID: operationID,
                documentID: document.documentID,
                noteID: note.id,
                body: trimmedBody
            )
        )
    }

    // MARK: - Shared Thread Replies

    public mutating func openReply(for threadID: UUID, documentID: String) {
        var current = bucket(for: documentID)
        var reply = current.replies[threadID] ?? ReviewReplyDraft()
        reply.isExpanded = true
        current.replies[threadID] = reply
        storeBucket(current, for: documentID)
    }

    public mutating func updateReplyBody(_ body: String, threadID: UUID, documentID: String) {
        var current = bucket(for: documentID)
        var reply = current.replies[threadID] ?? ReviewReplyDraft(isExpanded: true)
        reply.isExpanded = true
        reply.body = body
        current.replies[threadID] = reply
        storeBucket(current, for: documentID)
    }

    public mutating func cancelReply(
        for threadID: UUID,
        documentID: String,
        operations: ReviewInspectorOperationState = .idle
    ) {
        var current = bucket(for: documentID)
        if let reply = current.replies[threadID], operations.isInFlight(reply.pendingOperationID) {
            return
        }
        current.replies.removeValue(forKey: threadID)
        storeBucket(current, for: documentID)
    }

    public func canSubmitReply(
        thread: ReviewSharedThreadItem,
        state: ReviewInspectorState
    ) -> Bool {
        guard let document = state.document,
              document.availability.isAvailable,
              thread.canReply,
              let reply = bucket(for: document.documentID).replies[thread.id],
              reply.isExpanded,
              reply.hasUnsentText,
              !state.operations.isInFlight(reply.pendingOperationID) else {
            return false
        }
        return true
    }

    public mutating func prepareReplyAction(
        thread: ReviewSharedThreadItem,
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard canSubmitReply(thread: thread, state: state),
              let document = state.document else {
            return nil
        }

        var current = bucket(for: document.documentID)
        guard var reply = current.replies[thread.id] else {
            return nil
        }
        reply.pendingOperationID = operationID
        current.replies[thread.id] = reply
        storeBucket(current, for: document.documentID)

        let trimmedBody = reply.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return .replyToThread(
            ReviewReplyRequest(
                operationID: operationID,
                documentID: document.documentID,
                threadID: thread.id,
                body: trimmedBody
            )
        )
    }

    // MARK: - Thread Resolution

    public func canToggleResolution(
        thread: ReviewSharedThreadItem,
        state: ReviewInspectorState
    ) -> Bool {
        guard let document = state.document,
              document.availability.isAvailable,
              thread.canToggleResolution else {
            return false
        }
        let pendingOp = bucket(for: document.documentID).pendingResolutionOperationIDs[thread.id]
        return !state.operations.isInFlight(pendingOp)
    }

    public mutating func prepareToggleResolutionAction(
        thread: ReviewSharedThreadItem,
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard canToggleResolution(thread: thread, state: state),
              let document = state.document else {
            return nil
        }
        var current = bucket(for: document.documentID)
        current.pendingResolutionOperationIDs[thread.id] = operationID
        storeBucket(current, for: document.documentID)

        return .setThreadResolved(
            operationID: operationID,
            documentID: document.documentID,
            threadID: thread.id,
            isResolved: !thread.isResolved
        )
    }

    // MARK: - Explicit Reattachment

    public mutating func beginReattach(
        target: ReviewAnnotationTarget,
        documentID: String,
        operations: ReviewInspectorOperationState = .idle
    ) {
        var current = bucket(for: documentID)
        if let existing = current.activeReattach, operations.isInFlight(existing.pendingOperationID) {
            return
        }
        if let delete = current.pendingDelete, !operations.isInFlight(delete.pendingOperationID) {
            current.pendingDelete = nil
        }
        current.activeReattach = ReviewReattachDraft(target: target)
        storeBucket(current, for: documentID)
    }

    public mutating func cancelReattach(
        documentID: String,
        operations: ReviewInspectorOperationState = .idle
    ) {
        var current = bucket(for: documentID)
        if let existing = current.activeReattach, operations.isInFlight(existing.pendingOperationID) {
            return
        }
        current.activeReattach = nil
        storeBucket(current, for: documentID)
    }

    public func isReattaching(target: ReviewAnnotationTarget, documentID: String) -> Bool {
        bucket(for: documentID).activeReattach?.target == target
    }

    public func canConfirmReattach(
        target: ReviewAnnotationTarget,
        state: ReviewInspectorState
    ) -> Bool {
        guard let document = state.document,
              document.availability.isAvailable,
              state.activeSelectionForCurrentDocument != nil,
              let reattach = bucket(for: document.documentID).activeReattach,
              reattach.target == target,
              !state.operations.isInFlight(reattach.pendingOperationID),
              canReattachItem(target, in: document) else {
            return false
        }
        return true
    }

    public mutating func prepareReattachAction(
        target: ReviewAnnotationTarget,
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard canConfirmReattach(target: target, state: state),
              let document = state.document,
              let selection = state.activeSelectionForCurrentDocument else {
            return nil
        }

        var current = bucket(for: document.documentID)
        current.activeReattach = ReviewReattachDraft(target: target, pendingOperationID: operationID)
        storeBucket(current, for: document.documentID)

        return .reattachAnnotation(
            ReviewReattachRequest(
                operationID: operationID,
                documentID: document.documentID,
                target: target,
                selectionID: selection.selectionID,
                revision: document.version.currentRevision
            )
        )
    }

    // MARK: - Delete with Explicit Confirmation

    public mutating func requestDeleteConfirmation(
        target: ReviewAnnotationTarget,
        documentID: String,
        operations: ReviewInspectorOperationState = .idle
    ) {
        var current = bucket(for: documentID)
        if let delete = current.pendingDelete, operations.isInFlight(delete.pendingOperationID) {
            return
        }
        if let reattach = current.activeReattach, !operations.isInFlight(reattach.pendingOperationID) {
            current.activeReattach = nil
        }
        current.pendingDelete = ReviewDeleteConfirmation(target: target)
        storeBucket(current, for: documentID)
    }

    public mutating func cancelDeleteConfirmation(
        documentID: String,
        operations: ReviewInspectorOperationState = .idle
    ) {
        var current = bucket(for: documentID)
        if let delete = current.pendingDelete, operations.isInFlight(delete.pendingOperationID) {
            return
        }
        current.pendingDelete = nil
        storeBucket(current, for: documentID)
    }

    public func isAwaitingDeleteConfirmation(target: ReviewAnnotationTarget, documentID: String) -> Bool {
        bucket(for: documentID).pendingDelete?.target == target
    }

    public func canConfirmDelete(
        target: ReviewAnnotationTarget,
        state: ReviewInspectorState
    ) -> Bool {
        guard let document = state.document,
              document.availability.isAvailable,
              let confirmation = bucket(for: document.documentID).pendingDelete,
              confirmation.target == target,
              !state.operations.isInFlight(confirmation.pendingOperationID),
              canDeleteItem(target, in: document) else {
            return false
        }
        return true
    }

    public mutating func prepareConfirmDeleteAction(
        target: ReviewAnnotationTarget,
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard canConfirmDelete(target: target, state: state),
              let document = state.document else {
            return nil
        }

        var current = bucket(for: document.documentID)
        current.pendingDelete = ReviewDeleteConfirmation(target: target, pendingOperationID: operationID)
        storeBucket(current, for: document.documentID)

        return .deleteAnnotation(
            operationID: operationID,
            documentID: document.documentID,
            target: target
        )
    }

    // MARK: - Version Header Actions (Explicit, Non-Automatic)

    public mutating func recordVersionOperation(_ operationID: UUID, for documentID: String) {
        var current = bucket(for: documentID)
        current.pendingVersionOperationID = operationID
        storeBucket(current, for: documentID)
    }

    public mutating func prepareApproveCurrentRevisionAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard ReviewInspectorPresentation.canApproveCurrentRevision(
            document: document,
            operations: state.operations,
            pendingVersionOperationID: pendingOp
        ) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID)
        return .approveCurrentRevision(
            operationID: operationID,
            documentID: document.documentID,
            revision: document.version.currentRevision
        )
    }

    public mutating func prepareRevokeApprovalAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard ReviewInspectorPresentation.canRevokeApproval(
            document: document,
            operations: state.operations,
            pendingVersionOperationID: pendingOp
        ) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID)
        return .revokeApproval(
            operationID: operationID,
            documentID: document.documentID,
            revision: document.version.currentRevision
        )
    }

    public mutating func prepareSelectBaselineAction(
        option: ReviewBaselineOption,
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard ReviewInspectorPresentation.canSelectBaselineOption(
            option,
            document: document,
            operations: state.operations,
            pendingVersionOperationID: pendingOp
        ) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID)
        return .selectBaseline(
            operationID: operationID,
            documentID: document.documentID,
            baselineID: option.id
        )
    }

    public mutating func prepareAdvanceBaselineAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard ReviewInspectorPresentation.canAdvanceBaselineToCurrent(
            document: document,
            operations: state.operations,
            pendingVersionOperationID: pendingOp
        ) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID)
        return .advanceBaselineToCurrent(
            operationID: operationID,
            documentID: document.documentID,
            revision: document.version.currentRevision
        )
    }

    public mutating func prepareMarkReadAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard ReviewInspectorPresentation.canMarkRead(
            document: document,
            operations: state.operations,
            pendingVersionOperationID: pendingOp
        ) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID)
        return .markRevisionRead(
            operationID: operationID,
            documentID: document.documentID,
            revision: document.version.currentRevision
        )
    }

    public mutating func prepareMarkInboxReviewedAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard ReviewInspectorPresentation.canMarkInboxReviewed(
            document: document,
            operations: state.operations,
            pendingVersionOperationID: pendingOp
        ) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID)
        return .markInboxReviewed(
            operationID: operationID,
            documentID: document.documentID,
            revision: document.version.currentRevision
        )
    }

    public mutating func prepareReopenInboxReviewAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard ReviewInspectorPresentation.canReopenInboxReview(
            document: document,
            operations: state.operations,
            pendingVersionOperationID: pendingOp
        ) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID)
        return .reopenInboxReview(
            operationID: operationID,
            documentID: document.documentID,
            revision: document.version.currentRevision
        )
    }

    // MARK: - Reconciliation Against Controller Operations

    /// Reconciles all document buckets against `state.operations`.
    ///
    /// Drafts clear strictly on observed completion (`completedOperationIDs`). Failed operations
    /// release only their pending lock so entered text stays intact for editing or retry.
    public mutating func reconcile(with state: ReviewInspectorState) {
        let completed = state.operations.completedOperationIDs
        let failedOpID = state.operations.failure?.operationID

        let documentIDs = Array(buckets.keys)
        for documentID in documentIDs {
            guard var current = buckets[documentID] else { continue }

            // 1. Composer
            if let opID = current.composer.pendingOperationID {
                if completed.contains(opID) {
                    current.composer = ReviewComposerDraft()
                } else if failedOpID == opID {
                    current.composer.pendingOperationID = nil
                }
            }

            // 2. Private note edits
            for (noteID, var edit) in current.noteEdits {
                if let opID = edit.pendingOperationID {
                    if completed.contains(opID) {
                        current.noteEdits.removeValue(forKey: noteID)
                    } else if failedOpID == opID {
                        edit.pendingOperationID = nil
                        current.noteEdits[noteID] = edit
                    }
                }
            }

            // 3. Thread replies
            for (threadID, var reply) in current.replies {
                if let opID = reply.pendingOperationID {
                    if completed.contains(opID) {
                        current.replies.removeValue(forKey: threadID)
                    } else if failedOpID == opID {
                        reply.pendingOperationID = nil
                        current.replies[threadID] = reply
                    }
                }
            }

            // 4. Active reattachment
            if var reattach = current.activeReattach, let opID = reattach.pendingOperationID {
                if completed.contains(opID) {
                    current.activeReattach = nil
                } else if failedOpID == opID {
                    reattach.pendingOperationID = nil
                    current.activeReattach = reattach
                }
            }

            // 5. Pending delete confirmation
            if var delete = current.pendingDelete, let opID = delete.pendingOperationID {
                if completed.contains(opID) {
                    current.pendingDelete = nil
                    switch delete.target.kind {
                    case .privateNote:
                        current.noteEdits.removeValue(forKey: delete.target.id)
                    case .sharedComment:
                        current.replies.removeValue(forKey: delete.target.id)
                        current.pendingResolutionOperationIDs.removeValue(forKey: delete.target.id)
                    }
                } else if failedOpID == opID {
                    delete.pendingOperationID = nil
                    current.pendingDelete = delete
                }
            }

            // 6. Thread resolution operations
            for (threadID, opID) in current.pendingResolutionOperationIDs {
                if completed.contains(opID) || failedOpID == opID {
                    current.pendingResolutionOperationIDs.removeValue(forKey: threadID)
                }
            }

            // 7. Version header operation
            if let opID = current.pendingVersionOperationID {
                if completed.contains(opID) || failedOpID == opID {
                    current.pendingVersionOperationID = nil
                }
            }

            storeBucket(current, for: documentID)
        }
    }

    // MARK: - Helpers

    private mutating func storeBucket(_ bucket: ReviewDocumentDraftBucket, for documentID: String) {
        if bucket.isEmpty {
            buckets.removeValue(forKey: documentID)
        } else {
            buckets[documentID] = bucket
        }
    }

    private func canReattachItem(_ target: ReviewAnnotationTarget, in document: ReviewDocumentContext) -> Bool {
        for item in document.items where item.id == target {
            switch item {
            case .privateNote(let note): return note.canReattach
            case .sharedThread(let thread): return thread.canReattach
            }
        }
        return false
    }

    private func canDeleteItem(_ target: ReviewAnnotationTarget, in document: ReviewDocumentContext) -> Bool {
        for item in document.items where item.id == target {
            switch item {
            case .privateNote(let note): return note.canDelete
            case .sharedThread(let thread): return thread.canDelete
            }
        }
        return false
    }
}

// MARK: - Window-Scoped Observable Draft Session

/// Window-scoped, in-memory owner for `ReviewInspectorDraftStore`.
///
/// Keeps unsent per-document private note, shared comment, reply, and edit drafts alive across
/// inspector tab switches, inspector hiding, and distraction-free transitions within the same
/// window without persisting draft text to disk.
@MainActor
@Observable
public final class ReviewInspectorDraftSession {
    public var draftStore: ReviewInspectorDraftStore
    @ObservationIgnored private var lastObservedDocumentID: String?

    public init(draftStore: ReviewInspectorDraftStore = ReviewInspectorDraftStore()) {
        self.draftStore = draftStore
    }

    /// Synchronizes document transitions and operation completions even while `ReviewInspectorView`
    /// is unmounted (for example on Outline/Backlinks tabs, hidden inspector, or distraction-free mode).
    public func sync(with state: ReviewInspectorState) {
        let currentDocumentID = state.document?.documentID
        if let previous = lastObservedDocumentID, previous != currentDocumentID {
            handleDocumentChange(from: previous, to: currentDocumentID)
        }
        if currentDocumentID != nil {
            lastObservedDocumentID = currentDocumentID
        }
        reconcile(with: state)
    }

    public func handleDocumentChange(from oldDocumentID: String?, to newDocumentID: String?) {
        var updated = draftStore
        updated.handleDocumentChange(from: oldDocumentID, to: newDocumentID)
        if updated != draftStore {
            draftStore = updated
        }
        if newDocumentID != nil {
            lastObservedDocumentID = newDocumentID
        }
    }

    public func reconcile(with state: ReviewInspectorState) {
        var updated = draftStore
        updated.reconcile(with: state)
        if updated != draftStore {
            draftStore = updated
        }
    }
}
