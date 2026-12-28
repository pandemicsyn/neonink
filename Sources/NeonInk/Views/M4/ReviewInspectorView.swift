import Foundation
import NeonInkCore
import NeonInkRendering
import SwiftUI

// MARK: - ReviewInspectorView

/// Compact, macOS-native M4 review inspector for Markdown documents and HTML files.
///
/// Designed for a 310–360pt reader inspector rail using `ThemePaletteColors`, Dynamic Type
/// semantic fonts, and flat hairline-delimited sections. Owns no `AppStore` or storage
/// dependencies: callers pass immutable `ReviewInspectorState` and handle `ReviewInspectorAction`.
public struct ReviewInspectorView: View {
    private let colors: ThemePaletteColors
    private let state: ReviewInspectorState
    private let draftSession: ReviewInspectorDraftSession
    private let onAction: (ReviewInspectorAction) -> Void
    private let researchSelection: (() -> Void)?
    private let previewSaved: (() -> Void)?
    private let compareLastRead: (() -> Void)?

    private let captureAnchor: ((ReviewSelectionContext) async -> TextQuoteAnchor?)?
    private let markOriginal: ((TextQuoteAnchor?) -> Void)?
    @State private var conversion: ReviewComposerDraft?
    @State private var filter: ReviewInspectorFilter = .all
    @State private var showResolvedThreads = false
    @State private var activeEditor: ReviewEditorFocus?

    public init(
        colors: ThemePaletteColors,
        state: ReviewInspectorState,
        draftSession: ReviewInspectorDraftSession,
        researchSelection: (() -> Void)? = nil,
        previewSaved: (() -> Void)? = nil,
        captureAnchor: ((ReviewSelectionContext) async -> TextQuoteAnchor?)? = nil,
        markOriginal: ((TextQuoteAnchor?) -> Void)? = nil,
        compareLastRead: (() -> Void)? = nil,
        onAction: @escaping (ReviewInspectorAction) -> Void
    ) {
        self.colors = colors
        self.state = state
        self.draftSession = draftSession
        self.onAction = onAction
        self.researchSelection = researchSelection
        self.previewSaved = previewSaved
        self.compareLastRead = compareLastRead
        self.captureAnchor = captureAnchor
        self.markOriginal = markOriginal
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
            } else if state.isLoadingDocument {
                ProgressView("Loading review…").controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                noDocumentEmptyState
            }
        }
        .background(colors.sidebarBackground.swiftUIColor)
        .onChange(of: state.document?.documentID) {
            conversion = nil
            showResolvedThreads = false
            activeEditor = nil
            filter = .all
        }
        .sheet(isPresented: Binding(get: { conversion != nil }, set: { if !$0 { conversion = nil } })) {
            if let document = state.document, let draft = conversion,
               draft.capturedSelection?.documentID == document.documentID {
                // The exact anchor, or the last typed characters, can arrive just after the sheet was requested.
                let current = draftStore.bucket(for: document.documentID).composer
                reviewConversion(ReviewInspectorPresentation.draftToConfirm(opened: draft, current: current), for: document)
            }
        }
        .onKeyPress(.escape) {
            // The sheet's keys arrive here too. Leave them to its Keep Private button.
            conversion == nil ? handleEscapeKey() : .ignored
        }
    }

    // MARK: - Top Title Bar

    private var inspectorTitleBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let document = state.document {
                HStack(spacing: 6) {
                    if document.format == .html { HTMLFileIcon() }
                    Text("Review \(document.fileName)").font(.headline).lineLimit(2).truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader).help(document.fileName)
                    Spacer(minLength: 2)
                    if state.isLoading { ProgressView().controlSize(.mini) }
                }
                if !document.location.isEmpty {
                    Text(document.location).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(2).truncationMode(.middle).help(document.location)
                }
                if let previewSaved {
                    Label("Saved version · \(document.version.currentRevision.displayLabel)", systemImage: "doc")
                        .font(.callout)
                    Button("Preview Saved Version", action: previewSaved)
                        .help("Return to the saved version before making a review decision. Your changes are preserved.")
                }
            } else { Text("Review").font(.headline) }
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
               ReviewInspectorPresentation.shouldShowTopLevelBanner(
                   for: failure, partition: partition, showResolvedThreads: showResolvedThreads, bucket: bucket
               ) {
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
            hairlineDivider
            if previewSaved == nil {
                ReviewVersionHeaderSection(
                    document: document,
                    compact: bucket.composer.isExpanded || state.activeSelectionForCurrentDocument != nil,
                    operations: state.operations,
                    pendingVersionOperationID: bucket.pendingVersionOperationID,
                    pendingAction: bucket.pendingVersionAction,
                    colors: colors,
                    palette: palette,
                    compareLastRead: compareLastRead,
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
            }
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

        if !bucket.composer.isExpanded, bucket.discardedComposer != nil, !bucket.composer.hasUnsentText {
            HStack {
                Text("Changes discarded")
                Spacer()
                Button("Undo Discard") {
                    draftStore.undoDiscard(for: document.documentID)
                    activeEditor = .composer
                }
            }
            .font(.callout).controlSize(.small).padding(10)
        }
        if bucket.composer.isExpanded {
            ReviewDraftContent {
                composerPanel(document: document, draft: draftStore.bucket(for: document.documentID).composer,
                              activeSelection: activeSelection, failure: composerFailure)
            }
            .task(id: bucket.composer.capturedSelection) {
                guard let selection = bucket.composer.capturedSelection, bucket.composer.anchor == nil,
                      let anchor = await captureAnchor?(selection), !Task.isCancelled else { return }
                draftStore.rememberAnchor(anchor, for: selection)
            }
            .onChange(of: bucket.composer.capturedSelection == activeSelection ? nil : bucket.composer.anchor, initial: true) {
                markOriginal?(bucket.composer.capturedSelection == activeSelection ? nil : bucket.composer.anchor)
            }
            .onDisappear { markOriginal?(nil) }
            .task(id: draftSession.requestedPrivateNoteFocus) {
                guard !Task.isCancelled, draftSession.requestedPrivateNoteFocus == document.documentID else { return }
                draftSession.requestedPrivateNoteFocus = nil
                activeEditor = .composer
            }
        } else if bucket.composer.hasUnsentText {
            VStack(alignment: .leading, spacing: 6) {
                Label(bucket.composer.audience == .privateNote ? "Unsaved private note" : "Unsent comment",
                      systemImage: bucket.composer.audience == .privateNote ? "lock" : "person.2")
                    .font(.callout.weight(.medium))
                Text(bucket.composer.capturedQuote ?? "").lineLimit(1).font(.caption)
                HStack {
                    Button("Resume") {
                        draftStore.resumeComposer(for: document.documentID)
                        activeEditor = .composer
                    }
                    Spacer()
                    Button("Discard", role: .destructive) { draftStore.discardComposer(for: document.documentID) }
                }.controlSize(.small)
            }.padding(12)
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
            .padding(.leading, 9)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(colors.accent.swiftUIColor)
                    .frame(width: 2)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Selected passage: \(preview)")

            selectionActions(document: document, selection: selection)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(colors.windowBackground.swiftUIColor.opacity(0.35))
    }

    func selectionActions(document: ReviewDocumentContext, selection: ReviewSelectionContext) -> PassageActions {
        PassageActions(document: document, canResearch: researchSelection != nil) { intent in
            switch intent {
            case .research:
                researchSelection?()
            case .highlight:
                onAction(.createAnnotation(.init(operationID: UUID(), documentID: document.documentID,
                                                 revision: selection.revision, selectionID: selection.selectionID,
                                                 audience: .privateNote, body: "")))
            case .privateNote, .sharedComment:
                draftStore.openComposer(for: document.documentID, selection: selection,
                                        audience: intent == .privateNote ? .privateNote : .sharedComment)
                activeEditor = .composer
            }
        }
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
        let submitTitle = draft.audience == .privateNote
            ? draftStore.composerSubmitTitle(for: document.documentID)
            : ReviewInspectorPresentation.shareTitle(for: document)

        let bodyBinding = Binding<String>(
            // Fast typing can arrive before the next render. Read the live text, not this render’s copy.
            get: { draftStore.bucket(for: document.documentID).composer.body },
            set: { text in draftSession.updateText { $0.updateComposerBody(text, for: document.documentID) } }
        )

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                audienceSelector(
                    selected: draft.audience,
                    canCreatePrivateNote: document.canCreatePrivateNote,
                    canCreateSharedComment: document.canCreateSharedComment && draft.capturedSelection != nil,
                    isDisabled: isInFlight
                ) { chosen in
                    // Review the text as typed, even if this view hasn’t rendered it yet.
                    let current = draftStore.bucket(for: document.documentID).composer
                    if !draftStore.setComposerAudience(chosen, for: document.documentID),
                       chosen == .sharedComment, current.hasUnsentText, current.capturedSelection?.documentID == document.documentID {
                        conversion = current
                    }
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
                .help("Collapse editor")
                .accessibilityLabel("Collapse editor")
            }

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

            quoteComparison(draft, selection: activeSelection, document: document)
                .disabled(isInFlight)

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
                isFocused: focus(.composer)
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

            VStack(alignment: .leading, spacing: 6) {
                Label(draft.audience == .privateNote ? "Private to you" : "Not saved yet · Private",
                      systemImage: "lock.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                HStack {
                    if draft.hasUnsentText {
                        Button("Discard", role: .destructive) {
                            draftStore.discardComposer(for: document.documentID)
                            activeEditor = nil
                            if let failure { onAction(.dismissError(failureID: failure.id)) }
                        }.buttonStyle(.plain).font(.caption).disabled(isInFlight)
                    }
                    Spacer(minLength: 2)
                    submitComposerButton(
                        title: submitTitle,
                        audience: draft.audience,
                        isInFlight: isInFlight,
                        canSubmit: canSubmit,
                        bindSubmitShortcut: activeEditor == .composer
                    )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor.opacity(0.4))
    }

    private func reviewConversion(_ draft: ReviewComposerDraft, for document: ReviewDocumentContext) -> some View {
        let passageIsCurrent = draft.anchor != nil && draft.capturedSelection?.revision == document.version.currentRevision
        return VStack(alignment: .leading, spacing: 14) {
            Label("Turn this private note into a comment?", systemImage: "lock").font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(ReviewInspectorPresentation.sharingDisclosure(for: document))
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let anchor = draft.anchor {
                        Text(anchor.quote).foregroundStyle(colors.blockquoteText.swiftUIColor)
                            .padding(.leading, 9)
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1).fill(colors.accent.swiftUIColor).frame(width: 2)
                                    .accessibilityHidden(true)
                            }
                            .accessibilityLabel("Quoted passage: \(anchor.quote)")
                    }
                    if !passageIsCurrent {
                        Text(draft.anchor == nil
                            ? "The full passage is unavailable. Keep this private and select the passage again."
                            : "This file changed after you selected the passage. Keep this private and select it again.")
                            .foregroundStyle(.secondary)
                    }
                    Text(draft.body).accessibilityLabel("Unsaved private note: \(draft.body)")
                }
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(12)
            }
            .frame(maxHeight: 240)
            .background(colors.windowBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Spacer()
                Button("Keep Private") { conversion = nil }.keyboardShortcut(.cancelAction)
                // No Return shortcut. A keystroke meant for the note must not answer this.
                Button("Continue as Comment") {
                    // If the text changed after this was drawn, stay open and show the latest version.
                    if draftStore.setComposerAudience(.sharedComment, for: document.documentID, reviewedDraft: draft) {
                        conversion = nil
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!document.canCreateSharedComment || !passageIsCurrent ||
                    draftStore.bucket(for: document.documentID).composer != draft)
            }
        }.padding(20).frame(width: 430)
    }

    @ViewBuilder
    private func quoteComparison(_ draft: ReviewComposerDraft, selection: ReviewSelectionContext?,
                                 document: ReviewDocumentContext) -> some View {
        let changed = draft.capturedSelection == nil || selection != draft.capturedSelection
        let canKeep = draft.anchor != nil && draft.capturedSelection?.revision == document.version.currentRevision
        VStack(alignment: .leading, spacing: 6) {
            excerpt(changed ? "Original" : "Selection", text: draft.capturedQuote ?? "",
                    attached: !changed || draft.keepOriginal && canKeep)
            if changed {
                if let selection {
                    excerpt("New selection", text: selection.quote, attached: false)
                }
                if !canKeep {
                    Text("Select the passage again to attach your text.").font(.caption).foregroundStyle(palette.warning)
                }
                if !draft.keepOriginal || !canKeep {
                    Button("Keep Original Quote") { draftStore.keepOriginalQuote(in: state) }.disabled(!canKeep)
                }
                if selection != nil {
                    Button("Use New Selection") { draftStore.useCurrentSelection(state: state) }
                }
            }
        }.controlSize(.small)
    }

    private func excerpt(_ title: String, text: String, attached: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(attached ? "\(title) · Attached" : title, systemImage: attached ? "paperclip" : "text.cursor")
                .font(.caption.weight(.semibold))
            Text(ReviewInspectorPresentation.boundedQuote(text, maxCharacters: 180))
                .font(.callout).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(colors.blockquoteText.swiftUIColor)
        .accessibilityElement(children: .combine)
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
            return "Once you save, agents with access to this library can read this comment."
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
        if partition.isEmpty, bucket.displacedText.isEmpty, bucket.composer.isExpanded || state.activeSelectionForCurrentDocument != nil {
            Spacer(minLength: 0)
        } else if partition.isEmpty, bucket.displacedText.isEmpty {
            annotationsEmptyState(document: document, activeFilter: activeFilter)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if !bucket.displacedText.isEmpty {
                        DisclosureGroup("Drafts from a previous file") {
                            Text("Copy any text you want to keep before you quit Neon Ink.").font(.caption)
                            ForEach(bucket.displacedText.indices, id: \.self) { index in
                                hairlineDivider
                                Text(verbatim: bucket.displacedText[index]).textSelection(.enabled)
                            }
                        }.padding(10)
                    }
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

            Text("Open a Markdown note or HTML file to compare revisions, keep private notes, or share feedback.")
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

    private func handleEscapeKey() -> KeyPress.Result {
        guard let documentID = state.document?.documentID else {
            return .ignored
        }
        guard let dismissed = draftStore.dismissOnEscape(
            for: documentID,
            focusedEditor: activeEditor,
            operations: state.operations
        ) else { return .ignored }
        if dismissed == .editor { activeEditor = nil }
        return .handled
    }
}
