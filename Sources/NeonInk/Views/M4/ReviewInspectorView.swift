import Foundation
import NeonInkCore
import SwiftUI

// MARK: - ReviewInspectorView

/// Compact, macOS-native M4 review inspector for Markdown documents and HTML reports.
///
/// Designed for a 310–360pt reader inspector rail using `ThemePaletteColors`, Dynamic Type
/// semantic fonts, and flat hairline-delimited sections. Owns no `AppStore` or storage
/// dependencies: callers pass immutable `ReviewInspectorState` and handle `ReviewInspectorAction`.
public struct ReviewInspectorView: View {
    private let colors: ThemePaletteColors
    private let state: ReviewInspectorState
    private let draftSession: ReviewInspectorDraftSession
    private let onAction: (ReviewInspectorAction) -> Void

    @State private var filter: ReviewInspectorFilter = .all
    @State private var showResolvedThreads = false
    @State private var activeEditor: ReviewEditorFocus?

    public init(
        colors: ThemePaletteColors,
        state: ReviewInspectorState,
        draftSession: ReviewInspectorDraftSession,
        onAction: @escaping (ReviewInspectorAction) -> Void
    ) {
        self.colors = colors
        self.state = state
        self.draftSession = draftSession
        self.onAction = onAction
    }

    private var draftStore: ReviewInspectorDraftStore {
        get { draftSession.draftStore }
        nonmutating set { draftSession.draftStore = newValue }
    }

    private var palette: ReviewInspectorPalette {
        ReviewInspectorPalette(colors: colors)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            inspectorTitleBar

            hairlineDivider

            if let document = state.document {
                documentInspectorContent(document: document)
            } else {
                noDocumentEmptyState
            }
        }
        .background(colors.sidebarBackground.swiftUIColor)
        .onChange(of: state.document?.documentID) {
            showResolvedThreads = false
            activeEditor = nil
            filter = .all
        }
        .onKeyPress(.escape) {
            handleEscapeKey()
        }
    }

    // MARK: - Top Title Bar

    private var inspectorTitleBar: some View {
        HStack(spacing: 6) {
            Text("REVIEW")
                .font(.caption2.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            if state.isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Refreshing review state")
            }

            if let document = state.document {
                if document.format == .html {
                    Text(document.format.badgeLabel)
                        .font(.caption2.weight(.semibold).monospaced())
                        .foregroundStyle(colors.link.swiftUIColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(colors.link.swiftUIColor.opacity(0.14))
                        )
                        .accessibilityLabel("HTML report")
                }

                Text(document.version.currentRevision.displayLabel)
                    .font(.caption2.monospaced())
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .accessibilityLabel("Current revision \(document.version.currentRevision.displayLabel)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: - Open Document Content

    private func documentInspectorContent(document: ReviewDocumentContext) -> some View {
        let bucket = draftSession.layoutStore.bucket(for: document.documentID)
        let activeFailure = state.operations.failure(forDocumentID: document.documentID)
        let effectiveFilter = ReviewInspectorPresentation.effectiveFilter(filter, for: document)
        let partition = ReviewInspectorPresentation.partition(document: document, filter: effectiveFilter)

        return VStack(alignment: .leading, spacing: 0) {
            ReviewVersionHeaderSection(
                document: document,
                operations: state.operations,
                pendingVersionOperationID: bucket.pendingVersionOperationID,
                pendingAction: bucket.pendingVersionAction,
                colors: colors,
                palette: palette,
                onCompare: {
                    onAction(
                        .compareWithBaseline(
                            documentID: document.documentID,
                            baselineID: document.version.baseline?.id,
                            currentRevision: document.version.currentRevision
                        )
                    )
                },
                onSelectBaseline: { option in
                    if let action = draftStore.prepareSelectBaselineAction(option: option, state: state) {
                        onAction(action)
                    }
                },
                onAdvanceBaseline: {
                    if let action = draftStore.prepareAdvanceBaselineAction(state: state) {
                        onAction(action)
                    }
                },
                onApprove: {
                    if let action = draftStore.prepareApproveCurrentRevisionAction(state: state) {
                        onAction(action)
                    }
                },
                onRevokeApproval: {
                    if let action = draftStore.prepareRevokeApprovalAction(state: state) {
                        onAction(action)
                    }
                },
                onMarkRead: {
                    if let action = draftStore.prepareMarkReadAction(state: state) {
                        onAction(action)
                    }
                },
                onMarkInboxReviewed: {
                    if let action = draftStore.prepareMarkInboxReviewedAction(state: state) {
                        onAction(action)
                    }
                },
                onReopenInboxReview: {
                    if let action = draftStore.prepareReopenInboxReviewAction(state: state) {
                        onAction(action)
                    }
                }
            )

            hairlineDivider

            ForEach(state.storageWarnings.indices, id: \.self) { index in
                ReviewInlineBanner(
                    systemImage: "exclamationmark.triangle.fill",
                    message: state.storageWarnings[index],
                    tint: palette.warning, colors: colors, onDismiss: nil
                )
                if let recovery = state.recoveryByWarning[index] {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(recovery.guidance).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Button("Show in Finder") { onAction(.showCorruptedFile(recovery)) }
                    }
                    .padding(10)
                }
                hairlineDivider
            }

            if let availabilityMessage = document.availability.bannerMessage {
                ReviewInlineBanner(
                    systemImage: "exclamationmark.triangle.fill",
                    message: availabilityMessage,
                    tint: palette.warning,
                    colors: colors,
                    onDismiss: nil
                )
                hairlineDivider
            }

            if let failure = activeFailure,
               shouldShowTopLevelBanner(for: failure, document: document, bucket: bucket) {
                ReviewInlineBanner(
                    systemImage: "exclamationmark.circle.fill",
                    message: failure.message,
                    tint: palette.destructive,
                    colors: colors
                ) {
                    onAction(.dismissError(failureID: failure.id))
                }
                hairlineDivider
            }

            selectionAndComposerSection(
                document: document,
                bucket: bucket,
                composerFailure: activeFailure?.scope == .composer ? activeFailure : nil
            )

            hairlineDivider

            filterStrip(document: document, activeFilter: effectiveFilter)

            hairlineDivider

            annotationsScrollArea(
                document: document,
                bucket: bucket,
                partition: partition,
                activeFilter: effectiveFilter,
                activeFailure: activeFailure
            )
        }
    }

    // MARK: - Selection & Composer

    @ViewBuilder
    private func selectionAndComposerSection(
        document: ReviewDocumentContext,
        bucket: ReviewDocumentDraftBucket,
        composerFailure: ReviewInspectorFailure?
    ) -> some View {
        let activeSelection = state.activeSelectionForCurrentDocument

        if bucket.composer.isExpanded {
            ReviewDraftContent {
                composerPanel(document: document, draft: draftStore.bucket(for: document.documentID).composer,
                              activeSelection: activeSelection, failure: composerFailure)
            }
        } else if let selection = activeSelection {
            compactSelectionStrip(document: document, selection: selection)
        } else if !document.items.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "text.cursor")
                    .font(.caption)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Select a passage to add a private note or shared comment.")
                    .font(.caption)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func compactSelectionStrip(
        document: ReviewDocumentContext,
        selection: ReviewSelectionContext
    ) -> some View {
        let preview = ReviewInspectorPresentation.boundedQuote(selection.quote, maxCharacters: 160)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 7) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(colors.accent.swiftUIColor)
                    .frame(width: 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    if let location = selection.sectionHeading ?? selection.locationLabel, !location.isEmpty {
                        Text(location)
                            .font(.caption2)
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Selected passage: \(preview)")

            HStack(spacing: 8) {
                Button {
                    draftStore.openComposer(
                        for: document.documentID,
                        selection: selection,
                        audience: .privateNote
                    )
                    activeEditor = .composer
                } label: {
                    Label("Private Note", systemImage: "lock.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(colors.windowBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!document.canCreatePrivateNote)
                .help("Start a private note or highlight (never shared with agents)")
                .accessibilityHint("Opens private note composer on the current selection")

                Button {
                    draftStore.openComposer(
                        for: document.documentID,
                        selection: selection,
                        audience: .sharedComment
                    )
                    activeEditor = .composer
                } label: {
                    Label("Share…", systemImage: "bubble.left.and.text.bubble.right")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(
                            document.canCreateSharedComment
                                ? colors.accent.swiftUIColor
                                : colors.mutedText.swiftUIColor.opacity(0.5)
                        )
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.plain)
                .disabled(!document.canCreateSharedComment)
                .help(
                    document.canCreateSharedComment
                        ? "Write a comment explicitly shared with authorized agents"
                        : (document.sharedAudienceNotice ?? "Shared comments are unavailable for this document")
                )
                .accessibilityHint("Opens shared comment composer for agent review")

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(colors.windowBackground.swiftUIColor.opacity(0.35))
    }

    private func composerPanel(
        document: ReviewDocumentContext,
        draft: ReviewComposerDraft,
        activeSelection: ReviewSelectionContext?,
        failure: ReviewInspectorFailure?
    ) -> some View {
        let isInFlight = draftStore.isComposerInFlight(
            for: document.documentID,
            operations: state.operations
        )
        let canSubmit = draftStore.canSubmitComposer(state: state)
        let submitTitle = draftStore.composerSubmitTitle(for: document.documentID)
        let quoteText = ReviewInspectorPresentation.boundedQuote(
            draft.capturedQuote ?? "",
            maxCharacters: 180
        )
        let locationText = draft.capturedLocationLabel

        let bodyBinding = Binding<String>(
            get: { draft.body },
            set: { text in draftSession.updateText { $0.updateComposerBody(text, for: document.documentID) } }
        )

        return VStack(alignment: .leading, spacing: 8) {
            // Explicit Audience Segmented Control (Private by Default)
            HStack(spacing: 6) {
                audienceSelector(
                    selected: draft.audience,
                    canCreatePrivateNote: document.canCreatePrivateNote,
                    canCreateSharedComment: document.canCreateSharedComment,
                    isDisabled: isInFlight
                ) { chosen in
                    draftStore.setComposerAudience(chosen, for: document.documentID)
                }

                Spacer(minLength: 4)

                Button {
                    draftStore.cancelComposer(for: document.documentID, operations: state.operations)
                    if activeEditor == .composer {
                        activeEditor = nil
                    }
                    if let failure {
                        onAction(.dismissError(failureID: failure.id))
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isInFlight)
                .help("Cancel annotation draft")
                .accessibilityLabel("Cancel annotation draft")
            }

            // Explicit Audience Clarity Caption
            HStack(spacing: 5) {
                Image(systemName: draft.audience == .privateNote ? "lock.fill" : "person.2")
                    .font(.caption2)
                    .foregroundStyle(
                        draft.audience == .privateNote
                            ? colors.mutedText.swiftUIColor
                            : colors.accent.swiftUIColor
                    )
                    .accessibilityHidden(true)

                Text(audienceNoticeText(for: draft.audience, document: document))
                    .font(.caption2)
                    .foregroundStyle(
                        draft.audience == .sharedComment && !document.canCreateSharedComment
                            ? palette.warning
                            : colors.mutedText.swiftUIColor
                    )
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)

            // Quoted Passage Preview
            if !quoteText.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(
                            draft.audience == .privateNote
                                ? colors.blockquoteBar.swiftUIColor
                                : colors.accent.swiftUIColor
                        )
                        .frame(width: 2)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(quoteText)
                            .font(.caption)
                            .foregroundStyle(colors.blockquoteText.swiftUIColor)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)

                        if let locationText, !locationText.isEmpty {
                            Text(locationText)
                                .font(.caption2)
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .lineLimit(1)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Quoted passage: \(quoteText)")
            }

            if let activeSelection, activeSelection != draft.capturedSelection {
                Text("Selection changed. Your draft still quotes the passage above.")
                    .font(.caption2)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Use current selection") {
                    draftStore.useCurrentSelection(state: state)
                }
                .disabled(isInFlight)
                .help(ReviewInspectorPresentation.boundedQuote(activeSelection.quote))
                .controlSize(.small)
            } else if activeSelection == nil {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.caption2)
                        .foregroundStyle(palette.warning)
                        .accessibilityHidden(true)

                    Text("Select a passage in this document to attach your draft.")
                        .font(.caption2)
                        .foregroundStyle(palette.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Multi-line Note / Comment Input
            ReviewInlineTextEditor(
                text: bodyBinding,
                placeholder: draft.audience == .privateNote
                    ? "Add a private note, or leave blank to save a highlight…"
                    : "Write feedback to share with agents…",
                accessibilityLabel: draft.audience == .privateNote
                    ? "Private note message"
                    : "Shared comment message",
                isDisabled: isInFlight,
                colors: colors,
                isFocused: Binding(
                    get: { activeEditor == .composer },
                    set: { isFocused in
                        if isFocused {
                            activeEditor = .composer
                        } else if activeEditor == .composer {
                            activeEditor = nil
                        }
                    }
                )
            )

            if let failure {
                ReviewInlineBanner(
                    systemImage: "exclamationmark.circle.fill",
                    message: failure.message,
                    tint: palette.destructive,
                    colors: colors,
                    compact: true
                ) {
                    onAction(.dismissError(failureID: failure.id))
                }
            }

            // Explicit Submit / Cancel Row
            HStack(spacing: 8) {
                Button("Cancel") {
                    draftStore.cancelComposer(for: document.documentID, operations: state.operations)
                    if activeEditor == .composer {
                        activeEditor = nil
                    }
                    if let failure {
                        onAction(.dismissError(failureID: failure.id))
                    }
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .disabled(isInFlight)

                Spacer(minLength: 4)

                submitComposerButton(
                    title: submitTitle,
                    audience: draft.audience,
                    isInFlight: isInFlight,
                    canSubmit: canSubmit,
                    bindSubmitShortcut: activeEditor == .composer
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor.opacity(0.4))
    }

    @ViewBuilder
    private func submitComposerButton(
        title: String,
        audience: ReviewAnnotationAudience,
        isInFlight: Bool,
        canSubmit: Bool,
        bindSubmitShortcut: Bool
    ) -> some View {
        let button = Button {
            if let action = draftStore.prepareCreateAnnotationAction(state: state) {
                onAction(action)
            }
        } label: {
            HStack(spacing: 5) {
                if isInFlight {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(isInFlight ? "Saving…" : title)
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(
                canSubmit
                    ? (audience == .sharedComment ? palette.accentForeground : colors.text.swiftUIColor)
                    : colors.mutedText.swiftUIColor.opacity(0.55)
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        canSubmit
                            ? (
                                audience == .sharedComment
                                    ? colors.accent.swiftUIColor
                                    : colors.windowBackground.swiftUIColor
                            )
                            : colors.windowBackground.swiftUIColor.opacity(0.5)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        canSubmit && audience == .sharedComment
                            ? Color.clear
                            : colors.border.swiftUIColor,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(!canSubmit)
        .help("\(title) (⇧⌘⏎)")
        .accessibilityLabel(title)

        button.reviewSubmitShortcut(when: bindSubmitShortcut)
    }

    private func audienceSelector(
        selected: ReviewAnnotationAudience,
        canCreatePrivateNote: Bool,
        canCreateSharedComment: Bool,
        isDisabled: Bool,
        onSelect: @escaping (ReviewAnnotationAudience) -> Void
    ) -> some View {
        HStack(spacing: 2) {
            ForEach(ReviewAnnotationAudience.allCases, id: \.self) { audience in
                let isSelected = (selected == audience)
                let optionAllowed = audience == .privateNote ? canCreatePrivateNote : canCreateSharedComment
                Button {
                    onSelect(audience)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: audience == .privateNote ? "lock.fill" : "bubble.left.and.text.bubble.right")
                            .font(.caption2)
                            .accessibilityHidden(true)
                        Text(audience.shortLabel)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                    }
                    .foregroundStyle(
                        isSelected
                            ? (audience == .sharedComment ? colors.accent.swiftUIColor : colors.text.swiftUIColor)
                            : colors.mutedText.swiftUIColor.opacity(optionAllowed ? 1.0 : 0.45)
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isSelected ? colors.selection.swiftUIColor : Color.clear)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isDisabled || (!optionAllowed && !isSelected))
                .accessibilityLabel(audience.accessibilityLabel)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
    }

    private func audienceNoticeText(
        for audience: ReviewAnnotationAudience,
        document: ReviewDocumentContext
    ) -> String {
        switch audience {
        case .privateNote:
            return "Private to you · Never visible to agents"
        case .sharedComment:
            if let notice = document.sharedAudienceNotice, !notice.isEmpty {
                return notice
            }
            return "Shared with authorized agents on this library"
        }
    }

    // MARK: - Filter Strip

    private func filterStrip(
        document: ReviewDocumentContext,
        activeFilter: ReviewInspectorFilter
    ) -> some View {
        let visibleFilters: [ReviewInspectorFilter] = document.needsReattachmentCount > 0
            ? [.all, .shared, .privateNotes, .needsAttention]
            : [.all, .shared, .privateNotes]

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(visibleFilters) { option in
                    let isSelected = (activeFilter == option)
                    let count = countForFilter(option, document: document)
                    let isAttention = (option == .needsAttention)

                    Button {
                        filter = option
                    } label: {
                        HStack(spacing: 4) {
                            Text(option.title)
                                .font(.caption.weight(isSelected ? .semibold : .medium))
                            Text("\(count)")
                                .font(.caption2.monospacedDigit())
                                .opacity(isSelected ? 0.95 : 0.75)
                        }
                        .foregroundStyle(
                            isSelected
                                ? (isAttention ? palette.warning : colors.accent.swiftUIColor)
                                : (isAttention ? palette.warning.opacity(0.9) : colors.mutedText.swiftUIColor)
                        )
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? colors.selection.swiftUIColor : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(option.title), \(count)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    private func countForFilter(_ option: ReviewInspectorFilter, document: ReviewDocumentContext) -> Int {
        switch option {
        case .all: return document.items.count
        case .shared: return document.totalSharedThreadCount
        case .privateNotes: return document.privateNoteCount
        case .needsAttention: return document.needsReattachmentCount
        }
    }

    // MARK: - Annotations Feed

    @ViewBuilder
    private func annotationsScrollArea(
        document: ReviewDocumentContext,
        bucket: ReviewDocumentDraftBucket,
        partition: ReviewInspectorPartition,
        activeFilter: ReviewInspectorFilter,
        activeFailure: ReviewInspectorFailure?
    ) -> some View {
        if partition.isEmpty {
            annotationsEmptyState(document: document, activeFilter: activeFilter)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(partition.activeItems) { item in
                        annotationRow(
                            item: item,
                            document: document,
                            bucket: bucket,
                            activeFailure: activeFailure
                        )

                        hairlineDivider
                    }

                    if !partition.resolvedThreads.isEmpty {
                        resolvedSection(
                            threads: partition.resolvedThreads,
                            document: document,
                            bucket: bucket,
                            activeFailure: activeFailure
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func annotationRow(
        item: ReviewAnnotationItem,
        document: ReviewDocumentContext,
        bucket: ReviewDocumentDraftBucket,
        activeFailure: ReviewInspectorFailure?
    ) -> some View {
        let target = item.id
        let reattaching = bucket.activeReattach?.target == target
        let deleting = bucket.pendingDelete?.target == target
        let store = draftSession.layoutStore
        let row = ReviewRowState(
            activeSelection: state.activeSelectionForCurrentDocument,
            isSelected: state.selectedAnnotation == target,
            isReattaching: reattaching,
            isReattachInFlight: reattaching && state.operations.isInFlight(bucket.activeReattach?.pendingOperationID),
            canConfirmReattach: reattaching && store.canConfirmReattach(target: target, state: state),
            isConfirmingDelete: deleting,
            isDeleteInFlight: deleting && state.operations.isInFlight(bucket.pendingDelete?.pendingOperationID),
            canConfirmDelete: deleting && store.canConfirmDelete(target: target, state: state)
        )
        let handle: (ReviewRowAction) -> Void = { action in
            handleRowAction(action, item: item, documentID: document.documentID)
        }
        switch item {
        case .privateNote(let note):
            ReviewPrivateNoteRow(
                note: note, document: document, row: row, state: state, session: draftSession,
                editDraft: bucket.noteEdits[note.id],
                isEditInFlight: state.operations.isInFlight(bucket.noteEdits[note.id]?.pendingOperationID),
                failure: activeFailure?.scope == .privateNote(note.id) ? activeFailure : nil,
                colors: colors, palette: palette, isEditFocused: focus(.privateNoteEdit(note.id)), send: handle
            )
        case .sharedThread(let thread):
            ReviewSharedThreadRow(
                thread: thread, document: document, row: row, state: state, session: draftSession,
                replyDraft: bucket.replies[thread.id],
                isReplyInFlight: state.operations.isInFlight(bucket.replies[thread.id]?.pendingOperationID),
                isResolutionInFlight: state.operations.isInFlight(bucket.pendingResolutionOperationIDs[thread.id]),
                canToggleResolution: store.canToggleResolution(thread: thread, state: state),
                failure: activeFailure?.scope == .sharedThread(thread.id) ? activeFailure : nil,
                colors: colors, palette: palette, isReplyFocused: focus(.threadReply(thread.id)), send: handle
            )
        }
    }

    private func focus(_ editor: ReviewEditorFocus) -> Binding<Bool> {
        Binding(get: { activeEditor == editor }, set: { focused in
            if focused { activeEditor = editor }
            else if activeEditor == editor { activeEditor = nil }
        })
    }

    private func handleRowAction(_ action: ReviewRowAction, item: ReviewAnnotationItem, documentID: String) {
        let target = item.id
        let operations = state.operations
        switch action {
        case .navigate: onAction(.navigateToAnnotation(documentID: documentID, target: target))
        case .beginReattach: draftStore.beginReattach(target: target, documentID: documentID, operations: operations)
        case .cancelReattach: draftStore.cancelReattach(documentID: documentID, operations: operations)
        case .confirmReattach:
            if let request = draftStore.prepareReattachAction(target: target, state: state) { onAction(request) }
        case .requestDelete: draftStore.requestDeleteConfirmation(target: target, documentID: documentID, operations: operations)
        case .cancelDelete: draftStore.cancelDeleteConfirmation(documentID: documentID, operations: operations)
        case .confirmDelete:
            if let request = draftStore.prepareConfirmDeleteAction(target: target, state: state) { onAction(request) }
        case .dismissFailure(let id): onAction(.dismissError(failureID: id))
        case .begin:
            switch item {
            case .privateNote(let note):
                draftStore.beginEditingNote(note, documentID: documentID)
                activeEditor = .privateNoteEdit(note.id)
            case .sharedThread(let thread):
                draftStore.openReply(for: thread.id, documentID: documentID)
                activeEditor = .threadReply(thread.id)
            }
        case .cancel:
            switch item {
            case .privateNote(let note):
                draftStore.cancelNoteEdit(noteID: note.id, documentID: documentID, operations: operations)
                if activeEditor == .privateNoteEdit(note.id) { activeEditor = nil }
            case .sharedThread(let thread):
                draftStore.cancelReply(for: thread.id, documentID: documentID, operations: operations)
                if activeEditor == .threadReply(thread.id) { activeEditor = nil }
            }
        case .submit:
            switch item {
            case .privateNote(let note):
                if let request = draftStore.prepareEditPrivateNoteAction(note: note, state: state) { onAction(request) }
            case .sharedThread(let thread):
                if let request = draftStore.prepareReplyAction(thread: thread, state: state) { onAction(request) }
            }
        case .toggleResolved:
            if case .sharedThread(let thread) = item,
               let request = draftStore.prepareToggleResolutionAction(thread: thread, state: state) { onAction(request) }
        }
    }

    private func resolvedSection(
        threads: [ReviewSharedThreadItem],
        document: ReviewDocumentContext,
        bucket: ReviewDocumentDraftBucket,
        activeFailure: ReviewInspectorFailure?
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showResolvedThreads.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: showResolvedThreads ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 10)
                        .accessibilityHidden(true)

                    Text("Resolved")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)

                    Text("\(threads.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(colors.mutedText.swiftUIColor)

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Resolved threads, \(threads.count)")
            .accessibilityValue(showResolvedThreads ? "Expanded" : "Collapsed")
            .accessibilityHint("Shows or hides resolved shared comment threads")

            if showResolvedThreads {
                hairlineDivider
                ForEach(threads) { thread in
                    annotationRow(
                        item: .sharedThread(thread),
                        document: document,
                        bucket: bucket,
                        activeFailure: activeFailure
                    )
                    hairlineDivider
                }
            }
        }
    }

    // MARK: - Empty States

    private var noDocumentEmptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "doc.text.magnifyingglass")
                .font(.title2.weight(.light))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            Text("No document open")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            Text("Open a Markdown note or HTML report to compare revisions, keep private notes, or share feedback.")
                .font(.caption)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 250)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    private func annotationsEmptyState(
        document: ReviewDocumentContext,
        activeFilter: ReviewInspectorFilter
    ) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: activeFilter == .privateNotes ? "lock" : "text.bubble")
                .font(.title3.weight(.light))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            Text(emptyTitle(for: activeFilter))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            Text(emptyMessage(for: activeFilter))
                .font(.caption)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 245)

            if activeFilter != .all && !document.items.isEmpty {
                Button("Show All") {
                    filter = .all
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(colors.accent.swiftUIColor)
                .padding(.top, 2)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    private func emptyTitle(for filter: ReviewInspectorFilter) -> String {
        switch filter {
        case .all: return "No notes or comments yet"
        case .shared: return "No shared threads"
        case .privateNotes: return "No private notes"
        case .needsAttention: return "All passages attached"
        }
    }

    private func emptyMessage(for filter: ReviewInspectorFilter) -> String {
        switch filter {
        case .all:
            return "Select a passage in the document to save a private highlight, private note, or shared comment."
        case .shared:
            return "Shared comments stay distinct from private notes and let authorized agents respond in context."
        case .privateNotes:
            return "Private highlights and notes stay on this Mac and are never shared with agents."
        case .needsAttention:
            return "Every private note and shared comment matches its passage in the current revision."
        }
    }

    // MARK: - Helpers

    private var hairlineDivider: some View {
        Rectangle()
            .fill(colors.border.swiftUIColor.opacity(0.7))
            .frame(height: 1)
    }

    private func shouldShowTopLevelBanner(
        for failure: ReviewInspectorFailure,
        document: ReviewDocumentContext,
        bucket: ReviewDocumentDraftBucket
    ) -> Bool {
        switch failure.scope {
        case .general, .version:
            return true
        case .composer:
            return !bucket.composer.isExpanded
        case .privateNote(let noteID):
            return !document.items.contains { $0.id == ReviewAnnotationTarget(id: noteID, kind: .privateNote) }
        case .sharedThread(let threadID):
            return !document.items.contains { $0.id == ReviewAnnotationTarget(id: threadID, kind: .sharedComment) }
        }
    }

    private func handleEscapeKey() -> KeyPress.Result {
        guard let documentID = state.document?.documentID else {
            return .ignored
        }
        let focusedNoteEditID: UUID? = if case .privateNoteEdit(let id) = activeEditor { id } else { nil }
        let focusedReplyThreadID: UUID? = if case .threadReply(let id) = activeEditor { id } else { nil }

        guard let dismissed = draftStore.dismissOnEscape(
            for: documentID,
            focusedNoteEditID: focusedNoteEditID,
            focusedReplyThreadID: focusedReplyThreadID,
            operations: state.operations
        ) else {
            return .ignored
        }

        switch dismissed {
        case .composer where activeEditor == .composer:
            activeEditor = nil
        case .noteEdit(let noteID) where activeEditor == .privateNoteEdit(noteID):
            activeEditor = nil
        case .reply(let threadID) where activeEditor == .threadReply(threadID):
            activeEditor = nil
        default:
            break
        }
        return .handled
    }
}

// MARK: - Editor Focus

private enum ReviewEditorFocus: Hashable {
    case composer
    case privateNoteEdit(UUID)
    case threadReply(UUID)
}
