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
    private let externalDraftSession: ReviewInspectorDraftSession?
    private let onAction: (ReviewInspectorAction) -> Void

    @State private var localDraftSession: ReviewInspectorDraftSession
    @State private var filter: ReviewInspectorFilter = .all
    @State private var showResolvedThreads = false
    @State private var activeEditor: ReviewEditorFocus?

    public init(
        colors: ThemePaletteColors,
        state: ReviewInspectorState,
        draftSession: ReviewInspectorDraftSession? = nil,
        onAction: @escaping (ReviewInspectorAction) -> Void
    ) {
        self.colors = colors
        self.state = state
        self.externalDraftSession = draftSession
        _localDraftSession = State(initialValue: draftSession ?? ReviewInspectorDraftSession())
        self.onAction = onAction
    }

    private var draftSession: ReviewInspectorDraftSession {
        externalDraftSession ?? localDraftSession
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
        .onAppear {
            draftSession.sync(with: state)
        }
        .onChange(of: state.document?.documentID) { oldID, newID in
            draftSession.handleDocumentChange(from: oldID, to: newID)
            activeEditor = nil
            filter = .all
        }
        .onChange(of: state.operations) { _, _ in
            draftSession.reconcile(with: state)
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
        let bucket = draftStore.bucket(for: document.documentID)
        let activeFailure = state.operations.failure(forDocumentID: document.documentID)
        let effectiveFilter = ReviewInspectorPresentation.effectiveFilter(filter, for: document)
        let partition = ReviewInspectorPresentation.partition(document: document, filter: effectiveFilter)

        return VStack(alignment: .leading, spacing: 0) {
            ReviewVersionHeaderSection(
                document: document,
                operations: state.operations,
                pendingVersionOperationID: bucket.pendingVersionOperationID,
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
            composerPanel(
                document: document,
                draft: bucket.composer,
                activeSelection: activeSelection,
                failure: composerFailure
            )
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
            activeSelection?.quote ?? draft.capturedQuote ?? "",
            maxCharacters: 180
        )
        let locationText = activeSelection?.sectionHeading
            ?? activeSelection?.locationLabel
            ?? draft.capturedLocationLabel

        let bodyBinding = Binding<String>(
            get: { draft.body },
            set: { draftStore.updateComposerBody($0, for: document.documentID) }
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

            if activeSelection == nil {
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
                    bindCommandReturn: activeEditor == .composer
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
        bindCommandReturn: Bool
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
        .help("\(title) (⌘⏎)")
        .accessibilityLabel(title)

        if bindCommandReturn {
            button.keyboardShortcut(.return, modifiers: .command)
        } else {
            button
        }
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
        let isSelected = (state.selectedAnnotation == item.id)

        switch item {
        case .privateNote(let note):
            let editDraft = bucket.noteEdits[note.id]
            let rowFailure = activeFailure?.scope == .privateNote(note.id) ? activeFailure : nil
            let isReattachingNote = draftStore.isReattaching(target: note.target, documentID: document.documentID)
            let isConfirmingDeleteNote = draftStore.isAwaitingDeleteConfirmation(
                target: note.target,
                documentID: document.documentID
            )

            ReviewPrivateNoteRow(
                note: note,
                document: document,
                activeSelection: state.activeSelectionForCurrentDocument,
                isSelected: isSelected,
                editDraft: editDraft,
                isEditInFlight: state.operations.isInFlight(editDraft?.pendingOperationID),
                canSubmitEdit: draftStore.canSubmitNoteEdit(note: note, state: state),
                isReattaching: isReattachingNote,
                isReattachInFlight: isReattachingNote
                    && state.operations.isInFlight(bucket.activeReattach?.pendingOperationID),
                canConfirmReattach: draftStore.canConfirmReattach(target: note.target, state: state),
                isConfirmingDelete: isConfirmingDeleteNote,
                isDeleteInFlight: isConfirmingDeleteNote
                    && state.operations.isInFlight(bucket.pendingDelete?.pendingOperationID),
                canConfirmDelete: draftStore.canConfirmDelete(target: note.target, state: state),
                failure: rowFailure,
                colors: colors,
                palette: palette,
                isEditFocused: Binding(
                    get: { activeEditor == .privateNoteEdit(note.id) },
                    set: { focused in
                        if focused {
                            activeEditor = .privateNoteEdit(note.id)
                        } else if activeEditor == .privateNoteEdit(note.id) {
                            activeEditor = nil
                        }
                    }
                ),
                onNavigate: {
                    onAction(.navigateToAnnotation(documentID: document.documentID, target: note.target))
                },
                onBeginEdit: {
                    draftStore.beginEditingNote(note, documentID: document.documentID)
                    activeEditor = .privateNoteEdit(note.id)
                },
                onUpdateEditBody: { newText in
                    draftStore.updateNoteEditBody(newText, noteID: note.id, documentID: document.documentID)
                },
                onCancelEdit: {
                    draftStore.cancelNoteEdit(
                        noteID: note.id,
                        documentID: document.documentID,
                        operations: state.operations
                    )
                    if activeEditor == .privateNoteEdit(note.id) {
                        activeEditor = nil
                    }
                },
                onSaveEdit: {
                    if let action = draftStore.prepareEditPrivateNoteAction(note: note, state: state) {
                        onAction(action)
                    }
                },
                onBeginReattach: {
                    draftStore.beginReattach(
                        target: note.target,
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onCancelReattach: {
                    draftStore.cancelReattach(
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onConfirmReattach: {
                    if let action = draftStore.prepareReattachAction(target: note.target, state: state) {
                        onAction(action)
                    }
                },
                onRequestDelete: {
                    draftStore.requestDeleteConfirmation(
                        target: note.target,
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onCancelDelete: {
                    draftStore.cancelDeleteConfirmation(
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onConfirmDelete: {
                    if let action = draftStore.prepareConfirmDeleteAction(target: note.target, state: state) {
                        onAction(action)
                    }
                },
                onDismissFailure: { failureID in
                    onAction(.dismissError(failureID: failureID))
                }
            )

        case .sharedThread(let thread):
            let replyDraft = bucket.replies[thread.id]
            let rowFailure = activeFailure?.scope == .sharedThread(thread.id) ? activeFailure : nil
            let isResolutionInFlight = state.operations.isInFlight(
                bucket.pendingResolutionOperationIDs[thread.id]
            )
            let isReattachingThread = draftStore.isReattaching(target: thread.target, documentID: document.documentID)
            let isConfirmingDeleteThread = draftStore.isAwaitingDeleteConfirmation(
                target: thread.target,
                documentID: document.documentID
            )

            ReviewSharedThreadRow(
                thread: thread,
                document: document,
                activeSelection: state.activeSelectionForCurrentDocument,
                isSelected: isSelected,
                replyDraft: replyDraft,
                isReplyInFlight: state.operations.isInFlight(replyDraft?.pendingOperationID),
                canSubmitReply: draftStore.canSubmitReply(thread: thread, state: state),
                isResolutionInFlight: isResolutionInFlight,
                canToggleResolution: draftStore.canToggleResolution(thread: thread, state: state),
                isReattaching: isReattachingThread,
                isReattachInFlight: isReattachingThread
                    && state.operations.isInFlight(bucket.activeReattach?.pendingOperationID),
                canConfirmReattach: draftStore.canConfirmReattach(target: thread.target, state: state),
                isConfirmingDelete: isConfirmingDeleteThread,
                isDeleteInFlight: isConfirmingDeleteThread
                    && state.operations.isInFlight(bucket.pendingDelete?.pendingOperationID),
                canConfirmDelete: draftStore.canConfirmDelete(target: thread.target, state: state),
                failure: rowFailure,
                colors: colors,
                palette: palette,
                isReplyFocused: Binding(
                    get: { activeEditor == .threadReply(thread.id) },
                    set: { focused in
                        if focused {
                            activeEditor = .threadReply(thread.id)
                        } else if activeEditor == .threadReply(thread.id) {
                            activeEditor = nil
                        }
                    }
                ),
                onNavigate: {
                    onAction(.navigateToAnnotation(documentID: document.documentID, target: thread.target))
                },
                onOpenReply: {
                    draftStore.openReply(for: thread.id, documentID: document.documentID)
                    activeEditor = .threadReply(thread.id)
                },
                onUpdateReplyBody: { newText in
                    draftStore.updateReplyBody(newText, threadID: thread.id, documentID: document.documentID)
                },
                onCancelReply: {
                    draftStore.cancelReply(
                        for: thread.id,
                        documentID: document.documentID,
                        operations: state.operations
                    )
                    if activeEditor == .threadReply(thread.id) {
                        activeEditor = nil
                    }
                },
                onSendReply: {
                    if let action = draftStore.prepareReplyAction(thread: thread, state: state) {
                        onAction(action)
                    }
                },
                onToggleResolved: {
                    if let action = draftStore.prepareToggleResolutionAction(thread: thread, state: state) {
                        onAction(action)
                    }
                },
                onBeginReattach: {
                    draftStore.beginReattach(
                        target: thread.target,
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onCancelReattach: {
                    draftStore.cancelReattach(
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onConfirmReattach: {
                    if let action = draftStore.prepareReattachAction(target: thread.target, state: state) {
                        onAction(action)
                    }
                },
                onRequestDelete: {
                    draftStore.requestDeleteConfirmation(
                        target: thread.target,
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onCancelDelete: {
                    draftStore.cancelDeleteConfirmation(
                        documentID: document.documentID,
                        operations: state.operations
                    )
                },
                onConfirmDelete: {
                    if let action = draftStore.prepareConfirmDeleteAction(target: thread.target, state: state) {
                        onAction(action)
                    }
                },
                onDismissFailure: { failureID in
                    onAction(.dismissError(failureID: failureID))
                }
            )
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
        let bucket = draftStore.bucket(for: documentID)

        if let pendingDelete = bucket.pendingDelete,
           !state.operations.isInFlight(pendingDelete.pendingOperationID) {
            draftStore.cancelDeleteConfirmation(documentID: documentID, operations: state.operations)
            return .handled
        }

        if let activeReattach = bucket.activeReattach,
           !state.operations.isInFlight(activeReattach.pendingOperationID) {
            draftStore.cancelReattach(documentID: documentID, operations: state.operations)
            return .handled
        }

        if bucket.composer.isExpanded,
           !bucket.composer.hasUnsentText,
           !state.operations.isInFlight(bucket.composer.pendingOperationID) {
            draftStore.cancelComposer(for: documentID, operations: state.operations)
            activeEditor = nil
            return .handled
        }

        return .ignored
    }
}

// MARK: - Private Focus & Palette Helpers

private enum ReviewEditorFocus: Hashable {
    case composer
    case privateNoteEdit(UUID)
    case threadReply(UUID)
}

private struct ReviewInspectorPalette {
    let colors: ThemePaletteColors

    var isDarkSurface: Bool {
        colors.sidebarBackground.relativeLuminance < 0.35
    }

    var accentForeground: Color {
        colors.accent.relativeLuminance > 0.45 ? Color.black : Color.white
    }

    var approved: Color {
        isDarkSurface
            ? Color(.sRGB, red: 0.38, green: 0.82, blue: 0.52, opacity: 1)
            : Color(.sRGB, red: 0.12, green: 0.54, blue: 0.28, opacity: 1)
    }

    var warning: Color {
        isDarkSurface
            ? Color(.sRGB, red: 0.96, green: 0.72, blue: 0.28, opacity: 1)
            : Color(.sRGB, red: 0.72, green: 0.41, blue: 0.04, opacity: 1)
    }

    var destructive: Color {
        isDarkSurface
            ? Color(.sRGB, red: 0.96, green: 0.45, blue: 0.42, opacity: 1)
            : Color(.sRGB, red: 0.76, green: 0.18, blue: 0.16, opacity: 1)
    }

    var destructiveButtonFill: Color {
        isDarkSurface
            ? Color(.sRGB, red: 0.80, green: 0.22, blue: 0.20, opacity: 1)
            : Color(.sRGB, red: 0.74, green: 0.16, blue: 0.14, opacity: 1)
    }
}

// MARK: - Version & Approval Header Section

private struct ReviewVersionHeaderSection: View {
    let document: ReviewDocumentContext
    let operations: ReviewInspectorOperationState
    let pendingVersionOperationID: UUID?
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    let onCompare: () -> Void
    let onSelectBaseline: (ReviewBaselineOption) -> Void
    let onAdvanceBaseline: () -> Void
    let onApprove: () -> Void
    let onRevokeApproval: () -> Void
    let onMarkRead: () -> Void
    let onMarkInboxReviewed: () -> Void
    let onReopenInboxReview: () -> Void

    private var isVersionBusy: Bool {
        operations.isInFlight(pendingVersionOperationID)
    }

    private var canApprove: Bool {
        ReviewInspectorPresentation.canApproveCurrentRevision(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
    }

    private var canRevoke: Bool {
        ReviewInspectorPresentation.canRevokeApproval(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
    }

    private var canCompare: Bool {
        ReviewInspectorPresentation.canCompareWithBaseline(document: document)
    }

    private var canAdvanceBaseline: Bool {
        ReviewInspectorPresentation.canAdvanceBaselineToCurrent(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
    }

    private var hasBaselineMenuChoices: Bool {
        !document.version.baselineOptions.isEmpty || canAdvanceBaseline
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            approvalRow
            baselineAndCompareRow
            if document.version.showsReadingOrInboxRow {
                readingAndInboxRow
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor.opacity(0.45))
    }

    private var approvalRow: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(alignment: .top, spacing: 7) {
                Image(systemName: approvalSymbolName)
                    .font(.subheadline)
                    .foregroundStyle(approvalTint)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(approvalTitle)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(approvalTitleColor)

                    if let subtitle = approvalSubtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(
                                document.version.approval.isInvalidated
                                    ? palette.warning
                                    : colors.mutedText.swiftUIColor
                            )
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 6)

            if case .approved = document.version.approval {
                if canRevoke {
                    Button {
                        onRevokeApproval()
                    } label: {
                        Text(isVersionBusy ? "Updating…" : "Revoke")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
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
                    .disabled(isVersionBusy)
                    .help("Revoke your approval for revision \(document.version.currentRevision.displayLabel)")
                    .accessibilityLabel("Revoke approval for revision \(document.version.currentRevision.displayLabel)")
                }
            } else {
                Button {
                    onApprove()
                } label: {
                    HStack(spacing: 4) {
                        if isVersionBusy {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text(isVersionBusy ? "Approving…" : "Approve")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(
                        canApprove
                            ? palette.accentForeground
                            : colors.mutedText.swiftUIColor.opacity(0.55)
                    )
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                canApprove
                                    ? colors.accent.swiftUIColor
                                    : colors.windowBackground.swiftUIColor
                            )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(
                                canApprove ? Color.clear : colors.border.swiftUIColor,
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(!canApprove)
                .help(
                    ReviewInspectorPresentation.approvalHelpText(
                        document: document,
                        operations: operations,
                        pendingVersionOperationID: pendingVersionOperationID
                    )
                )
                .accessibilityLabel("Approve revision \(document.version.currentRevision.displayLabel)")
            }
        }
    }

    private var baselineAndCompareRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    baselinePickerMenu
                    Spacer(minLength: 6)
                    compareButton
                }

                VStack(alignment: .leading, spacing: 6) {
                    baselinePickerMenu
                    compareButton
                }
            }

            if let detail = baselineStatusCaption {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(
                        document.version.baseline?.hasChangesSinceBaseline == true
                            ? colors.text.swiftUIColor.opacity(0.82)
                            : colors.mutedText.swiftUIColor
                    )
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var compareButton: some View {
        Button {
            onCompare()
        } label: {
            Label("Compare", systemImage: "doc.text.magnifyingglass")
                .font(.caption.weight(.medium))
                .foregroundStyle(
                    canCompare
                        ? colors.accent.swiftUIColor
                        : colors.mutedText.swiftUIColor.opacity(0.5)
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            canCompare
                                ? colors.accent.swiftUIColor.opacity(0.12)
                                : colors.windowBackground.swiftUIColor.opacity(0.6)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(
                            canCompare
                                ? colors.accent.swiftUIColor.opacity(0.32)
                                : colors.border.swiftUIColor,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(!canCompare)
        .help(ReviewInspectorPresentation.compareHelpText(document: document))
        .accessibilityLabel("Compare with baseline")
    }

    @ViewBuilder
    private var baselinePickerMenu: some View {
        let labelTitle: String = {
            if let baseline = document.version.baseline {
                return "\(baseline.label) · \(baseline.revision.displayLabel)"
            }
            return "Choose baseline"
        }()

        if hasBaselineMenuChoices {
            Menu {
                ForEach(document.version.baselineOptions) { option in
                    let enabled = ReviewInspectorPresentation.canSelectBaselineOption(
                        option,
                        document: document,
                        operations: operations,
                        pendingVersionOperationID: pendingVersionOperationID
                    )
                    Button {
                        onSelectBaseline(option)
                    } label: {
                        if option.isSelected {
                            Label("\(option.title) (\(option.revision.displayLabel))", systemImage: "checkmark")
                        } else {
                            Text("\(option.title) (\(option.revision.displayLabel))")
                        }
                    }
                    .disabled(!enabled)
                }

                if !document.version.baselineOptions.isEmpty && canAdvanceBaseline {
                    Divider()
                }

                if canAdvanceBaseline {
                    Button("Set Current (\(document.version.currentRevision.displayLabel)) as Baseline") {
                        onAdvanceBaseline()
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                    Text(labelTitle)
                        .font(.caption)
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                .padding(.horizontal, 7)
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
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .disabled(isVersionBusy || !document.availability.isAvailable)
            .help("Choose reviewed baseline for comparison")
            .accessibilityLabel("Reviewed baseline: \(labelTitle)")
        } else {
            HStack(spacing: 4) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)
                Text(labelTitle)
                    .font(.caption)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
            }
            .accessibilityLabel("Reviewed baseline: \(labelTitle)")
        }
    }

    private var readingAndInboxRow: some View {
        let canMarkRead = ReviewInspectorPresentation.canMarkRead(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
        let canMarkReviewed = ReviewInspectorPresentation.canMarkInboxReviewed(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )
        let canReopenReview = ReviewInspectorPresentation.canReopenInboxReview(
            document: document,
            operations: operations,
            pendingVersionOperationID: pendingVersionOperationID
        )

        return VStack(alignment: .leading, spacing: 6) {
            Rectangle()
                .fill(colors.border.swiftUIColor.opacity(0.45))
                .frame(height: 1)

            HStack(spacing: 6) {
                Text(readingAndInboxSummaryText)
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                HStack(spacing: 8) {
                    if canMarkRead {
                        Button("Mark Read", action: onMarkRead)
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(colors.link.swiftUIColor)
                            .help("Mark this revision read without marking it reviewed or approved")
                            .accessibilityHint("Marks the current revision as read without changing inbox review or approval")
                    }

                    if canMarkReviewed {
                        Button("Mark Reviewed", action: onMarkInboxReviewed)
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(colors.link.swiftUIColor)
                            .help("Clear this revision from the review inbox without approving it")
                            .accessibilityHint("Marks the current revision reviewed in your inbox without approving it")
                    } else if canReopenReview {
                        Button("Reopen Review", action: onReopenInboxReview)
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .help("Return this revision to your review inbox")
                    }
                }
                .fixedSize()
            }
        }
    }

    private var approvalSymbolName: String {
        switch document.version.approval {
        case .approved:
            return "checkmark.seal.fill"
        case .notApproved:
            return "checkmark.circle"
        case .invalidatedByChange, .staleRevision:
            return "exclamationmark.triangle.fill"
        case .unavailable:
            return "exclamationmark.circle"
        }
    }

    private var approvalTint: Color {
        switch document.version.approval {
        case .approved:
            return palette.approved
        case .notApproved, .unavailable:
            return colors.mutedText.swiftUIColor
        case .invalidatedByChange, .staleRevision:
            return palette.warning
        }
    }

    private var approvalTitle: String {
        switch document.version.approval {
        case .approved:
            return "Approved"
        case .notApproved:
            return "Not approved"
        case .invalidatedByChange:
            return "Approval invalidated"
        case .staleRevision:
            return "Revision outdated"
        case .unavailable:
            return "Approval unavailable"
        }
    }

    private var approvalTitleColor: Color {
        switch document.version.approval {
        case .approved:
            return palette.approved
        case .invalidatedByChange, .staleRevision:
            return palette.warning
        case .notApproved, .unavailable:
            return colors.text.swiftUIColor
        }
    }

    private var approvalSubtitle: String? {
        switch document.version.approval {
        case .approved(let rev, let approvedAtLabel, _):
            if let approvedAtLabel, !approvedAtLabel.isEmpty {
                return "Rev \(rev.displayLabel) · \(approvedAtLabel)"
            }
            return "Exact rev \(rev.displayLabel)"
        case .notApproved:
            return "Human approval applies to rev \(document.version.currentRevision.displayLabel) only"
        case .invalidatedByChange(let previousRev, let approvedAtLabel, let detail):
            if let detail, !detail.isEmpty {
                return detail
            }
            let suffix = approvedAtLabel.map { " (\($0))" } ?? ""
            return "Changed since approved rev \(previousRev)\(suffix)"
        case .staleRevision(let detail):
            return detail
        case .unavailable(let reason):
            return reason
        }
    }

    private var baselineStatusCaption: String? {
        guard let baseline = document.version.baseline else {
            return nil
        }
        if !baseline.canCompare, let reason = baseline.comparisonUnavailableReason, !reason.isEmpty {
            return reason
        }
        if baseline.revertedToBaselineContent {
            return "Matches \(baseline.revision.displayLabel) text in a newer revision"
        }
        if baseline.hasChangesSinceBaseline {
            return "Changed since \(baseline.revision.displayLabel)"
        }
        if let captured = baseline.capturedAtLabel, !captured.isEmpty {
            return "Matches baseline · \(captured)"
        }
        return "Matches baseline revision"
    }

    private var readingAndInboxSummaryText: String {
        var parts: [String] = []
        switch document.version.readingStatus {
        case .unread: parts.append("Unread")
        case .read: parts.append("Read")
        case .untracked: break
        }
        switch document.version.inboxReviewStatus {
        case .pendingReview: parts.append("Inbox: Needs review")
        case .reviewed: parts.append("Inbox: Reviewed")
        case .untracked: break
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Private Note Row

private struct ReviewPrivateNoteRow: View {
    let note: ReviewPrivateNoteItem
    let document: ReviewDocumentContext
    let activeSelection: ReviewSelectionContext?
    let isSelected: Bool
    let editDraft: ReviewNoteEditDraft?
    let isEditInFlight: Bool
    let canSubmitEdit: Bool
    let isReattaching: Bool
    let isReattachInFlight: Bool
    let canConfirmReattach: Bool
    let isConfirmingDelete: Bool
    let isDeleteInFlight: Bool
    let canConfirmDelete: Bool
    let failure: ReviewInspectorFailure?
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    @Binding var isEditFocused: Bool

    let onNavigate: () -> Void
    let onBeginEdit: () -> Void
    let onUpdateEditBody: (String) -> Void
    let onCancelEdit: () -> Void
    let onSaveEdit: () -> Void
    let onBeginReattach: () -> Void
    let onCancelReattach: () -> Void
    let onConfirmReattach: () -> Void
    let onRequestDelete: () -> Void
    let onCancelDelete: () -> Void
    let onConfirmDelete: () -> Void
    let onDismissFailure: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Top metadata row
            HStack(spacing: 6) {
                Label(note.isHighlightOnly ? "Highlight" : "Private", systemImage: "lock.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)

                if let badge = note.anchorStatus.badgeLabel {
                    ReviewAnchorBadge(label: badge, tint: palette.warning)
                }

                Spacer(minLength: 4)

                Text(note.timestampLabel)
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)

                overflowMenu
            }

            // Quoted passage + jump
            ReviewQuoteLinkRow(
                quote: note.quote,
                anchorStatus: note.anchorStatus,
                barColor: note.anchorStatus.needsReattachment
                    ? palette.warning
                    : colors.blockquoteBar.swiftUIColor,
                canNavigate: note.canNavigate && !note.anchorStatus.isMissing,
                colors: colors,
                onNavigate: onNavigate
            )

            // Missing / ambiguous inline alert + quick reattach button
            if note.anchorStatus.needsReattachment && !isReattaching {
                ReviewAnchorWarningBar(
                    status: note.anchorStatus,
                    canReattach: note.canReattach && document.availability.isAvailable,
                    tint: palette.warning,
                    colors: colors,
                    onReattach: onBeginReattach
                )
            }

            // Explicit reattachment confirmation bar
            if isReattaching {
                ReviewReattachStrip(
                    kindLabel: note.isHighlightOnly ? "highlight" : "private note",
                    activeSelection: activeSelection,
                    canConfirm: canConfirmReattach,
                    isInFlight: isReattachInFlight,
                    colors: colors,
                    palette: palette,
                    onCancel: onCancelReattach,
                    onConfirm: onConfirmReattach
                )
            }

            // Body or Inline Edit
            if let editDraft {
                inlineNoteEditor(draft: editDraft)
            } else if note.isHighlightOnly {
                Text("Highlight only · Private to you")
                    .font(.caption)
                    .italic()
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            } else {
                Text(note.body)
                    .font(.callout)
                    .foregroundStyle(colors.text.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if let failure {
                ReviewInlineBanner(
                    systemImage: "exclamationmark.circle.fill",
                    message: failure.message,
                    tint: palette.destructive,
                    colors: colors,
                    compact: true
                ) {
                    onDismissFailure(failure.id)
                }
            }

            if isConfirmingDelete {
                ReviewDeleteConfirmationStrip(
                    prompt: note.isHighlightOnly
                        ? "Delete this private highlight?"
                        : "Delete this private note?",
                    isInFlight: isDeleteInFlight,
                    canConfirm: canConfirmDelete,
                    colors: colors,
                    palette: palette,
                    onCancel: onCancelDelete,
                    onConfirm: onConfirmDelete
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isSelected ? colors.selection.swiftUIColor.opacity(0.45) : Color.clear)
    }

    private var overflowMenu: some View {
        Menu {
            if note.canEdit && document.availability.isAvailable {
                Button(note.isHighlightOnly ? "Add Note Text…" : "Edit Note…") {
                    onBeginEdit()
                }
            }

            if note.canReattach && document.availability.isAvailable {
                Button("Reattach to Selection…") {
                    onBeginReattach()
                }
            }

            if note.canDelete && document.availability.isAvailable {
                Divider()
                Button("Delete…", role: .destructive) {
                    onRequestDelete()
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Private note actions")
    }

    private func inlineNoteEditor(draft: ReviewNoteEditDraft) -> some View {
        let binding = Binding<String>(
            get: { draft.body },
            set: { onUpdateEditBody($0) }
        )

        return VStack(alignment: .leading, spacing: 6) {
            ReviewInlineTextEditor(
                text: binding,
                placeholder: "Write a private note, or leave blank for highlight only…",
                accessibilityLabel: "Edit private note",
                isDisabled: isEditInFlight,
                colors: colors,
                isFocused: $isEditFocused
            )

            HStack(spacing: 8) {
                Button("Cancel", action: onCancelEdit)
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .disabled(isEditInFlight)

                Spacer(minLength: 4)

                saveEditButton
            }
        }
    }

    @ViewBuilder
    private var saveEditButton: some View {
        let button = Button(action: onSaveEdit) {
            HStack(spacing: 4) {
                if isEditInFlight {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(isEditInFlight ? "Saving…" : "Save")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(
                canSubmitEdit ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor.opacity(0.5)
            )
            .padding(.horizontal, 9)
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
        .disabled(!canSubmitEdit)
        .help("Save private note (⌘⏎)")

        if isEditFocused {
            button.keyboardShortcut(.return, modifiers: .command)
        } else {
            button
        }
    }
}

// MARK: - Shared Comment Thread Row

private struct ReviewSharedThreadRow: View {
    let thread: ReviewSharedThreadItem
    let document: ReviewDocumentContext
    let activeSelection: ReviewSelectionContext?
    let isSelected: Bool
    let replyDraft: ReviewReplyDraft?
    let isReplyInFlight: Bool
    let canSubmitReply: Bool
    let isResolutionInFlight: Bool
    let canToggleResolution: Bool
    let isReattaching: Bool
    let isReattachInFlight: Bool
    let canConfirmReattach: Bool
    let isConfirmingDelete: Bool
    let isDeleteInFlight: Bool
    let canConfirmDelete: Bool
    let failure: ReviewInspectorFailure?
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    @Binding var isReplyFocused: Bool

    let onNavigate: () -> Void
    let onOpenReply: () -> Void
    let onUpdateReplyBody: (String) -> Void
    let onCancelReply: () -> Void
    let onSendReply: () -> Void
    let onToggleResolved: () -> Void
    let onBeginReattach: () -> Void
    let onCancelReattach: () -> Void
    let onConfirmReattach: () -> Void
    let onRequestDelete: () -> Void
    let onCancelDelete: () -> Void
    let onConfirmDelete: () -> Void
    let onDismissFailure: (UUID) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Top metadata row
            HStack(spacing: 6) {
                Label(
                    thread.isResolved ? "Shared · Resolved" : "Shared",
                    systemImage: thread.isResolved
                        ? "checkmark.bubble"
                        : "bubble.left.and.text.bubble.right"
                )
                .font(.caption2.weight(.semibold))
                .foregroundStyle(
                    thread.isResolved
                        ? colors.mutedText.swiftUIColor
                        : colors.accent.swiftUIColor
                )

                if let badge = thread.anchorStatus.badgeLabel {
                    ReviewAnchorBadge(label: badge, tint: palette.warning)
                }

                Spacer(minLength: 4)

                Text(thread.updatedAtLabel)
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)

                overflowMenu
            }

            // Quoted passage + jump
            ReviewQuoteLinkRow(
                quote: thread.quote,
                anchorStatus: thread.anchorStatus,
                barColor: thread.anchorStatus.needsReattachment
                    ? palette.warning
                    : (thread.isResolved ? colors.border.swiftUIColor : colors.accent.swiftUIColor),
                canNavigate: thread.canNavigate && !thread.anchorStatus.isMissing,
                colors: colors,
                onNavigate: onNavigate
            )

            // Missing / ambiguous inline alert + quick reattach button
            if thread.anchorStatus.needsReattachment && !isReattaching {
                ReviewAnchorWarningBar(
                    status: thread.anchorStatus,
                    canReattach: thread.canReattach && document.availability.isAvailable,
                    tint: palette.warning,
                    colors: colors,
                    onReattach: onBeginReattach
                )
            }

            if isReattaching {
                ReviewReattachStrip(
                    kindLabel: "shared thread",
                    activeSelection: activeSelection,
                    canConfirm: canConfirmReattach,
                    isInFlight: isReattachInFlight,
                    colors: colors,
                    palette: palette,
                    onCancel: onCancelReattach,
                    onConfirm: onConfirmReattach
                )
            }

            // Conversation messages (Human vs Agent clearly distinguished)
            VStack(alignment: .leading, spacing: 8) {
                ForEach(thread.messages) { message in
                    threadMessageView(message: message)
                }
            }
            .padding(.top, 1)

            // Quiet inline footer actions (Reply + Resolve/Reopen)
            HStack(spacing: 12) {
                if thread.canReply && document.availability.isAvailable && replyDraft?.isExpanded != true {
                    Button {
                        onOpenReply()
                    } label: {
                        Label("Reply", systemImage: "arrowshape.turn.up.left")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reply to shared thread")
                }

                if thread.canToggleResolution {
                    Button {
                        onToggleResolved()
                    } label: {
                        HStack(spacing: 4) {
                            if isResolutionInFlight {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Image(systemName: thread.isResolved ? "arrow.uturn.backward.circle" : "checkmark.circle")
                                    .font(.caption)
                            }
                            Text(thread.isResolved ? "Reopen" : "Resolve")
                                .font(.caption.weight(.medium))
                        }
                        .foregroundStyle(
                            canToggleResolution
                                ? (thread.isResolved ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                                : colors.mutedText.swiftUIColor.opacity(0.45)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canToggleResolution)
                    .help(
                        thread.isResolved
                            ? "Reopen this shared thread"
                            : "Resolve this shared thread (does not approve the document)"
                    )
                    .accessibilityHint(
                        thread.isResolved
                            ? "Reopens this shared comment thread"
                            : "Resolves this thread without approving the revision"
                    )
                }

                Spacer(minLength: 0)
            }

            // Inline Reply Composer
            if let replyDraft, replyDraft.isExpanded {
                inlineReplyComposer(draft: replyDraft)
            }

            if let failure {
                ReviewInlineBanner(
                    systemImage: "exclamationmark.circle.fill",
                    message: failure.message,
                    tint: palette.destructive,
                    colors: colors,
                    compact: true
                ) {
                    onDismissFailure(failure.id)
                }
            }

            if isConfirmingDelete {
                let messageSummary = thread.messages.count == 1
                    ? "1 message"
                    : "\(thread.messages.count) messages"
                ReviewDeleteConfirmationStrip(
                    prompt: "Delete this shared thread (\(messageSummary))?",
                    isInFlight: isDeleteInFlight,
                    canConfirm: canConfirmDelete,
                    colors: colors,
                    palette: palette,
                    onCancel: onCancelDelete,
                    onConfirm: onConfirmDelete
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(isSelected ? colors.selection.swiftUIColor.opacity(0.45) : Color.clear)
    }

    private func threadMessageView(message: ReviewThreadMessageItem) -> some View {
        let isAgent = (message.author == .agent)

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                if isAgent {
                    Image(systemName: "sparkles")
                        .font(.caption2)
                        .foregroundStyle(colors.link.swiftUIColor)
                        .accessibilityHidden(true)
                }

                Text(message.author.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(
                        isAgent
                            ? colors.link.swiftUIColor
                            : colors.text.swiftUIColor
                    )

                Text(message.timestampLabel)
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)

                Spacer(minLength: 0)
            }

            Text(message.body)
                .font(.callout)
                .foregroundStyle(
                    thread.isResolved
                        ? colors.text.swiftUIColor.opacity(0.8)
                        : colors.text.swiftUIColor
                )
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.leading, isAgent ? 8 : 0)
        .overlay(alignment: .leading) {
            if isAgent {
                RoundedRectangle(cornerRadius: 1)
                    .fill(colors.link.swiftUIColor.opacity(0.45))
                    .frame(width: 2)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(message.author.displayName), \(message.timestampLabel): \(message.body)")
    }

    private func inlineReplyComposer(draft: ReviewReplyDraft) -> some View {
        let binding = Binding<String>(
            get: { draft.body },
            set: { onUpdateReplyBody($0) }
        )

        return VStack(alignment: .leading, spacing: 6) {
            ReviewInlineTextEditor(
                text: binding,
                placeholder: "Reply to shared thread…",
                accessibilityLabel: "Reply to shared thread",
                isDisabled: isReplyInFlight,
                colors: colors,
                isFocused: $isReplyFocused
            )

            HStack(spacing: 8) {
                Button("Cancel", action: onCancelReply)
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .disabled(isReplyInFlight)

                Spacer(minLength: 4)

                sendReplyButton
            }
        }
        .padding(.top, 2)
    }

    @ViewBuilder
    private var sendReplyButton: some View {
        let button = Button(action: onSendReply) {
            HStack(spacing: 4) {
                if isReplyInFlight {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(isReplyInFlight ? "Sending…" : "Reply")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(
                canSubmitReply
                    ? palette.accentForeground
                    : colors.mutedText.swiftUIColor.opacity(0.55)
            )
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        canSubmitReply
                            ? colors.accent.swiftUIColor
                            : colors.windowBackground.swiftUIColor
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(canSubmitReply ? Color.clear : colors.border.swiftUIColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!canSubmitReply)
        .help("Send reply to shared thread (⌘⏎)")

        if isReplyFocused {
            button.keyboardShortcut(.return, modifiers: .command)
        } else {
            button
        }
    }

    private var overflowMenu: some View {
        Menu {
            if thread.canToggleResolution && document.availability.isAvailable {
                Button(thread.isResolved ? "Reopen Thread" : "Resolve Thread") {
                    onToggleResolved()
                }
                .disabled(!canToggleResolution)
            }

            if thread.canReattach && document.availability.isAvailable {
                Button("Reattach to Selection…") {
                    onBeginReattach()
                }
            }

            if thread.canDelete && document.availability.isAvailable {
                Divider()
                Button("Delete Thread…", role: .destructive) {
                    onRequestDelete()
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.caption)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Shared thread actions")
    }
}

// MARK: - Shared Compact Subcomponents

private struct ReviewAnchorBadge: View {
    let label: String
    let tint: Color

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule()
                    .fill(tint.opacity(0.14))
            )
    }
}

private struct ReviewQuoteLinkRow: View {
    let quote: String
    let anchorStatus: ReviewAnchorStatus
    let barColor: Color
    let canNavigate: Bool
    let colors: ThemePaletteColors
    let onNavigate: () -> Void

    @State private var isHovered = false

    private var boundedQuote: String {
        ReviewInspectorPresentation.boundedQuote(quote, maxCharacters: 180)
    }

    var body: some View {
        Button {
            if canNavigate {
                onNavigate()
            }
        } label: {
            HStack(alignment: .top, spacing: 7) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(barColor)
                    .frame(width: 2)
                    .accessibilityHidden(true)

                Text(boundedQuote)
                    .font(.caption)
                    .foregroundStyle(
                        anchorStatus.isMissing
                            ? colors.mutedText.swiftUIColor
                            : colors.blockquoteText.swiftUIColor
                    )
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if canNavigate {
                    Image(systemName: "arrow.up.right")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(
                            isHovered
                                ? colors.accent.swiftUIColor
                                : colors.mutedText.swiftUIColor.opacity(0.65)
                        )
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canNavigate)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(
            canNavigate
                ? "Jump to quoted passage in document"
                : "Quoted passage is missing in this revision"
        )
        .accessibilityLabel("Quoted passage: \(boundedQuote)")
        .accessibilityHint(
            canNavigate
                ? "Navigates to this passage in the reader"
                : "Cannot navigate until reattached to a passage"
        )
    }
}

private struct ReviewAnchorWarningBar: View {
    let status: ReviewAnchorStatus
    let canReattach: Bool
    let tint: Color
    let colors: ThemePaletteColors
    let onReattach: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(.caption2)
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            Text(status.detailMessage ?? "Passage needs reattachment.")
                .font(.caption2)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if canReattach {
                Button("Reattach…", action: onReattach)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .fixedSize()
                    .accessibilityHint("Choose a new text selection to reattach this annotation")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(tint.opacity(0.10))
        )
    }
}

private struct ReviewReattachStrip: View {
    let kindLabel: String
    let activeSelection: ReviewSelectionContext?
    let canConfirm: Bool
    let isInFlight: Bool
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Reattach \(kindLabel) to current selection")
                .font(.caption.weight(.semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            if let selection = activeSelection {
                let preview = ReviewInspectorPresentation.boundedQuote(selection.quote, maxCharacters: 140)
                Text("“\(preview)”")
                    .font(.caption2)
                    .foregroundStyle(colors.blockquoteText.swiftUIColor)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Select a passage in the document, then confirm here.")
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .disabled(isInFlight)

                Spacer(minLength: 4)

                Button(action: onConfirm) {
                    HStack(spacing: 4) {
                        if isInFlight {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text(isInFlight ? "Reattaching…" : "Attach Here")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(
                        canConfirm
                            ? palette.accentForeground
                            : colors.mutedText.swiftUIColor.opacity(0.55)
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(canConfirm ? colors.accent.swiftUIColor : colors.windowBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(canConfirm ? Color.clear : colors.border.swiftUIColor, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canConfirm)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.warning.opacity(0.45), lineWidth: 1)
        )
    }
}

private struct ReviewDeleteConfirmationStrip: View {
    let prompt: String
    let isInFlight: Bool
    let canConfirm: Bool
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(prompt)
                .font(.caption)
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button("Cancel", action: onCancel)
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .disabled(isInFlight)

            Button(action: onConfirm) {
                HStack(spacing: 4) {
                    if isInFlight {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(isInFlight ? "Deleting…" : "Delete")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(palette.destructiveButtonFill.opacity(canConfirm ? 1.0 : 0.45))
                )
            }
            .buttonStyle(.plain)
            .disabled(!canConfirm)
            .accessibilityLabel("Confirm delete")
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.destructive.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.destructive.opacity(0.35), lineWidth: 1)
        )
    }
}

private struct ReviewInlineTextEditor: View {
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    let isDisabled: Bool
    let colors: ThemePaletteColors
    @Binding var isFocused: Bool

    @FocusState private var fieldFocused: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.callout)
                    .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.75))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            TextEditor(text: $text)
                .font(.callout)
                .foregroundStyle(colors.text.swiftUIColor)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
                .frame(minHeight: 58, maxHeight: 112)
                .disabled(isDisabled)
                .focused($fieldFocused)
                .accessibilityLabel(accessibilityLabel)
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(
                    fieldFocused
                        ? colors.accent.swiftUIColor.opacity(0.65)
                        : colors.border.swiftUIColor,
                    lineWidth: 1
                )
        )
        .onAppear {
            if isFocused {
                fieldFocused = true
            }
        }
        .onChange(of: isFocused) { _, desired in
            if fieldFocused != desired {
                fieldFocused = desired
            }
        }
        .onChange(of: fieldFocused) { _, current in
            if isFocused != current {
                isFocused = current
            }
        }
    }
}

private struct ReviewInlineBanner: View {
    let systemImage: String
    let message: String
    let tint: Color
    let colors: ThemePaletteColors
    var compact: Bool = false
    let onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(message)
                .font(.caption)
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(.horizontal, compact ? 8 : 12)
        .padding(.vertical, compact ? 6 : 8)
        .background {
            if compact {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tint.opacity(0.12))
            } else {
                tint.opacity(0.11)
            }
        }
    }
}
