import Foundation
import NeonInkCore
import NeonInkKit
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
}

/// Pure presentation helpers for filtering, quote truncation, and version-header capabilities.
public enum ReviewInspectorPresentation {
    static func shouldShowTopLevelBanner(
        for failure: ReviewInspectorFailure,
        partition: ReviewInspectorPartition,
        showResolvedThreads: Bool,
        bucket: ReviewDocumentDraftBucket
    ) -> Bool {
        switch failure.scope {
        case .general, .version:
            return true
        case .composer:
            return !bucket.composer.isExpanded
        case .privateNote(let noteID):
            return !partition.activeItems.contains { $0.id == ReviewAnnotationTarget(id: noteID, kind: .privateNote) }
        case .sharedThread(let threadID):
            let target = ReviewAnnotationTarget(id: threadID, kind: .sharedComment)
            return !partition.activeItems.contains { $0.id == target }
                && !(showResolvedThreads && partition.resolvedThreads.contains { $0.target == target })
        }
    }

    static func comparisonLabel(for version: ReviewVersionSummary, hasMenu: Bool) -> String? {
        if let baseline = version.baseline, !hasMenu || baseline.revision.revision != version.currentRevision.revision {
            return "\(baseline.label) · \(baseline.revision.displayLabel)"
        }
        return hasMenu ? "Comparison options" : nil
    }

    static func hasBaselineMenuChoices(document: ReviewDocumentContext, canAdvanceBaseline: Bool, canCompareLastRead: Bool) -> Bool {
        canCompareLastRead || canAdvanceBaseline || document.version.baselineOptions.contains { $0.canSelect && !$0.isSelected }
    }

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
        let shouldTruncate = maxCharacters > 1
        var result = ""
        if shouldTruncate {
            result.reserveCapacity(min(raw.utf8.count, maxCharacters))
        }
        var upperBound = 0
        var pendingSpace = false
        for character in raw {
            if character.isWhitespace || character.isNewline {
                pendingSpace = !result.isEmpty
                continue
            }
            if pendingSpace {
                result.append(" ")
                upperBound += 1
                pendingSpace = false
            }
            result.append(character)
            upperBound += 1
            // A combining mark after a normalized newline can join the inserted space.
            if shouldTruncate, upperBound > maxCharacters {
                upperBound = result.count
                if upperBound > maxCharacters {
                    return result.prefix(maxCharacters - 1).trimmingCharacters(in: .whitespaces) + "…"
                }
            }
        }
        return result
    }

    // MARK: - Sharing

    static func shareTitle(for document: ReviewDocumentContext) -> String {
        document.agentAccessEnabled ? "Share with Agents" : "Save for future sharing"
    }

    /// Says when sharing starts and with whom, before either button in the confirmation.
    static func sharingDisclosure(for document: ReviewDocumentContext) -> String {
        let library = document.libraryName.isEmpty ? "this library" : "“\(document.libraryName)”"
        let privacy = "Your draft stays private until you choose \(shareTitle(for: document))."
        return document.agentAccessEnabled
            ? "\(privacy) Agents with access to \(library) can then read this quote and your comment."
            : "\(privacy) Agents can’t read \(library) now. If you turn on access later, they can read saved comments."
    }

    /// The confirmation shows and approves the same draft: the latest text for the passage it opened with.
    static func draftToConfirm(opened: ReviewComposerDraft, current: ReviewComposerDraft) -> ReviewComposerDraft {
        opened.capturedSelection == current.capturedSelection ? current : opened
    }

    // MARK: - Version Header Capabilities

    private static func canPerformVersionAction(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?,
        condition: Bool
    ) -> Bool {
        document.availability.isAvailable
            && condition
            && !operations.isInFlight(pendingVersionOperationID)
    }

    public static func canApproveCurrentRevision(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        canPerformVersionAction(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID,
            condition: document.version.canApproveCurrentRevision && document.version.approval.allowsFreshApproval
        )
    }

    public static func canRevokeApproval(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        let canRevoke: Bool = if case .approved(_, _, let revocable) = document.version.approval {
            revocable
        } else {
            false
        }
        return canPerformVersionAction(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID,
            condition: canRevoke
        )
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
        canPerformVersionAction(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID,
            condition: document.version.canAdvanceBaselineToCurrent
        )
    }

    public static func canSelectBaselineOption(
        _ option: ReviewBaselineOption,
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        canPerformVersionAction(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID,
            condition: option.canSelect && !option.isSelected
        )
    }

    public static func canMarkRead(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        canPerformVersionAction(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID,
            condition: document.version.canMarkRead && document.version.readingStatus == .unread
        )
    }

    public static func canMarkInboxReviewed(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        canPerformVersionAction(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID,
            condition: document.version.canMarkInboxReviewed && document.version.inboxReviewStatus == .pendingReview
        )
    }

    public static func canReopenInboxReview(
        document: ReviewDocumentContext,
        operations: ReviewInspectorOperationState,
        pendingVersionOperationID: UUID?
    ) -> Bool {
        canPerformVersionAction(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID,
            condition: document.version.canReopenInboxReview && document.version.inboxReviewStatus == .reviewed
        )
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
                ? "Approve only version \(document.version.currentRevision.displayLabel). A later edit needs new approval."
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
            return "Use the current version to compare it with later edits."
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
    public var capturedSelection: ReviewSelectionContext?
    var anchor: TextQuoteAnchor?
    var keepOriginal = false
    public var capturedQuote: String?
    public var pendingOperationID: UUID?

    public init(
        isExpanded: Bool = false,
        audience: ReviewAnnotationAudience = .privateNote,
        body: String = "",
        capturedQuote: String? = nil,
        pendingOperationID: UUID? = nil
    ) {
        self.isExpanded = isExpanded
        self.audience = audience
        self.body = body
        self.capturedQuote = capturedQuote
        self.pendingOperationID = pendingOperationID
    }

    fileprivate mutating func invalidatePassage() {
        capturedSelection = nil
        anchor = nil
        keepOriginal = false
    }

    fileprivate mutating func capture(_ selection: ReviewSelectionContext) {
        anchor = nil
        keepOriginal = false
        capturedSelection = selection
        capturedQuote = selection.quote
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

    var hasUnsavedChanges: Bool { body != originalBody }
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
}

/// Explicit delete confirmation state scoped to one annotation within a document.
public struct ReviewDeleteConfirmation: Equatable, Sendable {
    public let target: ReviewAnnotationTarget
    public var pendingOperationID: UUID?
}

public enum ReviewVersionActionKind: Sendable, Equatable {
    case approve, revoke, selectBaseline, advanceBaseline, markRead, markReviewed, reopen
}

/// Per-document draft isolation container.
public struct ReviewDocumentDraftBucket: Equatable, Sendable {
    public var composer: ReviewComposerDraft
    var discardedComposer: ReviewComposerDraft?
    // Never attach an earlier occupant’s drafts to the incoming file.
    var displacedText: [String] = []
    public var noteEdits: [UUID: ReviewNoteEditDraft]
    public var replies: [UUID: ReviewReplyDraft]
    public var activeReattach: ReviewReattachDraft?
    public var pendingDelete: ReviewDeleteConfirmation?
    public var pendingResolutionOperationIDs: [UUID: UUID]
    public var pendingVersionOperationID: UUID?
    public var pendingVersionAction: ReviewVersionActionKind?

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
        displacedText.isEmpty && discardedComposer == nil && !composer.isExpanded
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

    mutating func remap(_ moves: [DocumentID: DocumentID]) {
        guard !buckets.isEmpty else { return }
        // Stage every source before writing destinations so chains and swaps work.
        var incoming: [String: ReviewDocumentDraftBucket] = [:]
        for (from, to) in moves {
            let source = DocumentReviewFormatting.documentKey(for: from)
            let target = DocumentReviewFormatting.documentKey(for: to)
            guard buckets[source] != nil || buckets[target] != nil else { continue }
            var draft = buckets.removeValue(forKey: source) ?? ReviewDocumentDraftBucket()
            draft.composer.invalidatePassage()
            draft.discardedComposer?.invalidatePassage()
            if draft.activeReattach?.pendingOperationID == nil { draft.activeReattach = nil }
            if draft.pendingDelete?.pendingOperationID == nil { draft.pendingDelete = nil }
            incoming[target] = draft
        }
        for (target, var draft) in incoming {
            if let displaced = buckets[target] {
                draft.displacedText += displaced.displacedText
                if displaced.composer.hasUnsentText { draft.displacedText.append(displaced.composer.body) }
                if let discarded = displaced.discardedComposer { draft.displacedText.append(discarded.body) }
                draft.displacedText += displaced.noteEdits.values.filter(\.hasUnsavedChanges).map(\.body)
                draft.displacedText += displaced.replies.values.filter(\.hasUnsentText).map(\.body)
            }
            storeBucket(draft, for: target)
        }
    }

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
        guard current.composer.pendingOperationID == nil else { return }
        // A shortcut may reopen a collapsed draft. Never change its audience or
        // passage merely because the selection moved or a different shortcut ran.
        if !current.composer.hasUnsentText {
            current.composer.capture(selection)
            current.composer.audience = audience
        }
        current.composer.isExpanded = true
        storeBucket(current, for: documentID)
    }

    mutating func useCurrentSelection(state: ReviewInspectorState) {
        guard let selection = state.activeSelectionForCurrentDocument,
              var current = buckets[selection.documentID],
              current.composer.isExpanded, current.composer.pendingOperationID == nil else { return }
        current.composer.capture(selection)
        storeBucket(current, for: selection.documentID)
    }

    @discardableResult
    public mutating func setComposerAudience(_ audience: ReviewAnnotationAudience, for documentID: String,
                                             reviewedDraft: ReviewComposerDraft? = nil) -> Bool {
        var current = bucket(for: documentID)
        guard current.composer.isExpanded, current.composer.pendingOperationID == nil else { return false }
        if audience == .sharedComment, current.composer.audience == .privateNote, current.composer.hasUnsentText {
            guard let reviewedDraft, let quote = reviewedDraft.anchor?.quote,
                  let captured = current.composer.anchor,
                  reviewedDraft == current.composer,
                  reviewedDraft.body.utf8.elementsEqual(current.composer.body.utf8),
                  quote.utf16.elementsEqual(captured.quote.utf16) else { return false }
        }
        current.composer.audience = audience
        storeBucket(current, for: documentID)
        return true
    }

    mutating func rememberAnchor(_ anchor: TextQuoteAnchor, for selection: ReviewSelectionContext) {
        var current = bucket(for: selection.documentID)
        guard current.composer.capturedSelection == selection,
              anchor.anchoredRevision == selection.revision.revision else { return }
        current.composer.anchor = anchor
        storeBucket(current, for: selection.documentID)
    }

    mutating func keepOriginalQuote(in state: ReviewInspectorState) {
        guard let document = state.document, var current = buckets[document.documentID],
              current.composer.pendingOperationID == nil,
              current.composer.capturedSelection?.revision == document.version.currentRevision,
              current.composer.anchor != nil else { return }
        current.composer.keepOriginal = true
        storeBucket(current, for: document.documentID)
    }

    mutating func resumeComposer(for id: String) {
        guard var bucket = buckets[id], bucket.composer.hasUnsentText, bucket.composer.pendingOperationID == nil else { return }
        bucket.composer.isExpanded = true
        storeBucket(bucket, for: id)
    }

    mutating func discardComposer(for id: String) {
        guard var bucket = buckets[id], bucket.composer.pendingOperationID == nil else { return }
        if bucket.composer.hasUnsentText { bucket.discardedComposer = bucket.composer }
        bucket.composer = ReviewComposerDraft()
        storeBucket(bucket, for: id)
    }

    mutating func undoDiscard(for id: String) {
        guard var bucket = buckets[id], var previous = bucket.discardedComposer,
              !bucket.composer.hasUnsentText, bucket.composer.pendingOperationID == nil else { return }
        previous.isExpanded = true
        bucket.composer = previous
        bucket.discardedComposer = nil
        storeBucket(bucket, for: id)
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
        if current.composer.hasUnsentText {
            current.composer.isExpanded = false
        } else {
            current.composer = ReviewComposerDraft()
        }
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
        guard let document = state.document, document.availability.isAvailable else { return false }
        let draft = bucket(for: document.documentID).composer
        guard draft.isExpanded, let quote = draft.capturedSelection,
              quote.documentID == document.documentID, quote.revision == document.version.currentRevision,
              quote == state.activeSelectionForCurrentDocument || (draft.keepOriginal && draft.anchor != nil),
              draft.pendingOperationID == nil else { return false }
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
              let selection = bucket(for: document.documentID).composer.capturedSelection else {
            return nil
        }

        var current = bucket(for: document.documentID)
        current.composer.pendingOperationID = operationID

        storeBucket(current, for: document.documentID)

        let trimmedBody = current.composer.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return .createAnnotation(
            ReviewCreateAnnotationRequest(
                operationID: operationID,
                documentID: document.documentID,
                revision: document.version.currentRevision,
                selectionID: selection.selectionID,
                originalAnchor: current.composer.keepOriginal ? current.composer.anchor : nil,
                expectedSelectionAnchor: current.composer.anchor,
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

    public mutating func recordVersionOperation(_ operationID: UUID, for documentID: String, kind: ReviewVersionActionKind? = nil) {
        var current = bucket(for: documentID)
        current.pendingVersionOperationID = operationID
        current.pendingVersionAction = kind
        storeBucket(current, for: documentID)
    }

    private mutating func prepareVersionAction(
        state: ReviewInspectorState,
        operationID: UUID,
        kind: ReviewVersionActionKind,
        isAllowed: (ReviewDocumentContext, ReviewInspectorOperationState, UUID?) -> Bool,
        make: (ReviewDocumentContext, UUID) -> ReviewInspectorAction
    ) -> ReviewInspectorAction? {
        guard let document = state.document else { return nil }
        let pendingOp = bucket(for: document.documentID).pendingVersionOperationID
        guard isAllowed(document, state.operations, pendingOp) else {
            return nil
        }
        recordVersionOperation(operationID, for: document.documentID, kind: kind)
        return make(document, operationID)
    }

    public mutating func prepareApproveCurrentRevisionAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        prepareVersionAction(
            state: state,
            operationID: operationID,
            kind: .approve,
            isAllowed: ReviewInspectorPresentation.canApproveCurrentRevision
        ) { document, opID in
            .approveCurrentRevision(
                operationID: opID,
                documentID: document.documentID,
                revision: document.version.currentRevision
            )
        }
    }

    public mutating func prepareRevokeApprovalAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        prepareVersionAction(
            state: state,
            operationID: operationID,
            kind: .revoke,
            isAllowed: ReviewInspectorPresentation.canRevokeApproval
        ) { document, opID in
            .revokeApproval(
                operationID: opID,
                documentID: document.documentID,
                revision: document.version.currentRevision
            )
        }
    }

    public mutating func prepareSelectBaselineAction(
        option: ReviewBaselineOption,
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        prepareVersionAction(
            state: state,
            operationID: operationID,
            kind: .selectBaseline,
            isAllowed: { document, operations, pendingOp in
                ReviewInspectorPresentation.canSelectBaselineOption(
                    option,
                    document: document,
                    operations: operations,
                    pendingVersionOperationID: pendingOp
                )
            }
        ) { document, opID in
            .selectBaseline(
                operationID: opID,
                documentID: document.documentID,
                baselineID: option.id
            )
        }
    }

    public mutating func prepareAdvanceBaselineAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        prepareVersionAction(
            state: state,
            operationID: operationID,
            kind: .advanceBaseline,
            isAllowed: ReviewInspectorPresentation.canAdvanceBaselineToCurrent
        ) { document, opID in
            .advanceBaselineToCurrent(
                operationID: opID,
                documentID: document.documentID,
                revision: document.version.currentRevision
            )
        }
    }

    public mutating func prepareMarkReadAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        prepareVersionAction(
            state: state,
            operationID: operationID,
            kind: .markRead,
            isAllowed: ReviewInspectorPresentation.canMarkRead
        ) { document, opID in
            .markRevisionRead(
                operationID: opID,
                documentID: document.documentID,
                revision: document.version.currentRevision
            )
        }
    }

    public mutating func prepareMarkInboxReviewedAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        prepareVersionAction(
            state: state,
            operationID: operationID,
            kind: .markReviewed,
            isAllowed: ReviewInspectorPresentation.canMarkInboxReviewed
        ) { document, opID in
            .markInboxReviewed(
                operationID: opID,
                documentID: document.documentID,
                revision: document.version.currentRevision,
                submittedGeneration: document.version.submittedGeneration, submissionID: document.version.submissionID
            )
        }
    }

    public mutating func prepareReopenInboxReviewAction(
        state: ReviewInspectorState,
        operationID: UUID = UUID()
    ) -> ReviewInspectorAction? {
        prepareVersionAction(
            state: state,
            operationID: operationID,
            kind: .reopen,
            isAllowed: ReviewInspectorPresentation.canReopenInboxReview
        ) { document, opID in
            .reopenInboxReview(
                operationID: opID,
                documentID: document.documentID,
                revision: document.version.currentRevision,
                submittedGeneration: document.version.submittedGeneration, submissionID: document.version.submissionID
            )
        }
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
                } else if !state.operations.isInFlight(opID) {
                    // Switching documents can cancel a submission without publishing a failure.
                    current.composer.pendingOperationID = nil
                }
            }

            // 2. Private note edits
            for (noteID, var edit) in current.noteEdits {
                if let opID = edit.pendingOperationID {
                    if completed.contains(opID) {
                        current.noteEdits.removeValue(forKey: noteID)
                    } else if !state.operations.isInFlight(opID) {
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
                    } else if !state.operations.isInFlight(opID) {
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
                } else if !state.operations.isInFlight(opID) {
                    current.activeReattach = nil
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
                } else if !state.operations.isInFlight(opID) {
                    current.pendingDelete = nil
                }
            }

            // 6. Thread resolution operations
            for (threadID, opID) in current.pendingResolutionOperationIDs {
                if !state.operations.isInFlight(opID) {
                    current.pendingResolutionOperationIDs.removeValue(forKey: threadID)
                }
            }

            // 7. Version header operation
            if let opID = current.pendingVersionOperationID {
                if !state.operations.isInFlight(opID) {
                    current.pendingVersionOperationID = nil
                    current.pendingVersionAction = nil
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

    enum EscapeDismissal: Equatable {
        case deleteConfirmation
        case reattach
        case editor
    }

    /// A confirmation takes precedence. Otherwise Escape is local to the
    /// active editor, even when that editor cannot safely be dismissed.
    mutating func dismissOnEscape(
        for documentID: String,
        focusedEditor: ReviewEditorFocus? = nil,
        operations: ReviewInspectorOperationState = .idle
    ) -> EscapeDismissal? {
        let current = bucket(for: documentID)
        if let pendingDelete = current.pendingDelete {
            guard !operations.isInFlight(pendingDelete.pendingOperationID) else { return nil }
            cancelDeleteConfirmation(documentID: documentID, operations: operations)
            return .deleteConfirmation
        }
        if let activeReattach = current.activeReattach {
            guard !operations.isInFlight(activeReattach.pendingOperationID) else { return nil }
            cancelReattach(documentID: documentID, operations: operations)
            return .reattach
        }
        switch focusedEditor {
        case .privateNoteEdit(let id):
            guard let edit = current.noteEdits[id], !edit.hasUnsavedChanges,
                  !operations.isInFlight(edit.pendingOperationID) else { return nil }
            cancelNoteEdit(noteID: id, documentID: documentID, operations: operations)
        case .threadReply(let id):
            guard let reply = current.replies[id], reply.isExpanded, !reply.hasUnsentText,
                  !operations.isInFlight(reply.pendingOperationID) else { return nil }
            cancelReply(for: id, documentID: documentID, operations: operations)
        case .composer, nil:
            guard current.composer.isExpanded, current.composer.pendingOperationID == nil else { return nil }
            cancelComposer(for: documentID, operations: operations)
        }
        return .editor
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

// MARK: - App-Lifetime Observable Draft Session

/// App-lifetime, in-memory owner for `ReviewInspectorDraftStore`.
///
/// Keeps unsent per-document private note, shared comment, reply, and edit drafts alive across
/// inspector tab switches, inspector hiding, distraction-free transitions, and main window
/// close/reopen cycles while the app stays running in the menu bar without persisting draft text
/// to disk.
@MainActor
@Observable
public final class ReviewInspectorDraftSession {
    @ObservationIgnored private var storage: ReviewInspectorDraftStore

    /// The shortcut can run before the inspector and its text editor are mounted.
    var requestedPrivateNoteFocus: String?

    /// The shell observes structural changes. Open editors also observe in-place text writes,
    /// so every keystroke survives unmounting without invalidating the feed or version header.
    var layoutStore: ReviewInspectorDraftStore {
        access(keyPath: \.layoutStore)
        return storage
    }

    public var draftStore: ReviewInspectorDraftStore {
        get {
            access(keyPath: \.draftStore)
            return storage
        }
        set {
            withMutation(keyPath: \.layoutStore) {
                withMutation(keyPath: \.draftStore) { storage = newValue }
            }
        }
    }

    func updateText(_ update: (inout ReviewInspectorDraftStore) -> Void) {
        withMutation(keyPath: \.draftStore) { update(&storage) }
    }

    @ObservationIgnored private var lastObservedDocumentID: String?

    public init(draftStore: ReviewInspectorDraftStore = ReviewInspectorDraftStore()) {
        storage = draftStore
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
        if requestedPrivateNoteFocus != newDocumentID { requestedPrivateNoteFocus = nil }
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

enum ReviewEditorFocus: Hashable {
    case composer
    case privateNoteEdit(UUID)
    case threadReply(UUID)
}
