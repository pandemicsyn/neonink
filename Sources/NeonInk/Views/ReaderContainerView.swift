import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct ReaderContainerView: View {
    @Bindable var store: AppStore
    @Environment(\.openWindow) private var openWindow
    let reviewDraftSession: ReviewInspectorDraftSession
    @AppStorage(HTMLPreviewPreferences.javaScriptEnabledKey) private var runsPreviewScripts = HTMLPreviewPreferences.defaultJavaScriptEnabled
    @State private var isolatedHTMLState: IsolatedHTMLPreviewState = .idle
    private var readerContainerWidth: CGFloat { store.readerContainerWidth }
    @State private var passageActionHandlerID: UUID?
    @State private var deferredRecovery: RecoveryKey?
    @State private var showsBannerDetails = false

    private struct RecoveryKey: Equatable {
        let id: DocumentID
        let revision: String
    }

    init(store: AppStore, reviewDraftSession: ReviewInspectorDraftSession) {
        self.store = store
        self.reviewDraftSession = reviewDraftSession
    }

    var outlineHiddenForSource: Bool {
        store.showSourceView && !store.sourceEditor.isEditing
    }

    private var shouldShowInspectorPanel: Bool {
        guard store.currentDocumentID != nil else { return false }
        return store.showOutline && !store.isDistractionFree
    }

    private var isReviewPanelVisible: Bool {
        store.passageResearch == nil && shouldShowInspectorPanel && store.selectedInspectorTab == .review
    }

    var reviewResearchAction: (() -> Void)? {
        guard isReviewPanelVisible, !store.sourceEditor.isEditing, store.canResearchSelection else { return nil }
        return { [store] in
            guard !store.sourceEditor.isEditing else { return }
            store.researchSelection()
        }
    }

    private var isCompactToolbar: Bool {
        ReaderWorkspaceLayout.isCompactToolbar(containerWidth: readerContainerWidth)
    }

    private func makeReviewSummary() -> ReaderWorkspaceReviewSummary {
        ReaderWorkspaceReviewSummary(state: store.documentReview.state)
    }

    private func makeWorkspaceCapabilities() -> ReaderWorkspaceCapabilities {
        ReaderWorkspaceCapabilities(
            hasDocument: store.currentDocumentID != nil && store.loadedDocument != nil,
            documentFormat: store.loadedDocument?.format,
            isEditing: store.sourceEditor.isEditing,
            canBeginEditing: store.sourceEditor.canBeginEditing,
            canReturnToReaderState: store.sourceEditor.paneState?.canReturnToReader ?? true,
            hasRecoverableDraft: store.sourceEditor.hasRecoverableDraft,
            isDistractionFree: store.isDistractionFree,
            showInspector: store.passageResearch == nil && store.showOutline,
            isReviewTabSelected: store.selectedInspectorTab == .review,
            hasActionableSelection: store.passageSelection.hasActionableSelection,
            hasActiveReviewSelection: store.documentReview.state.activeSelectionForCurrentDocument != nil,
            hasEditorConflict: store.sourceEditor.paneState?.conflict != nil
        )
    }

    private var inspectorWidth: CGFloat {
        ReaderWorkspaceLayout.inspectorWidth(
            isReviewTab: store.selectedInspectorTab == .review,
            containerWidth: readerContainerWidth
        )
    }

    private var isViewingIsolatedHTML: Bool {
        guard store.isViewingIsolatedHTML else { return false }
        if case .failed = isolatedHTMLState {
            return false
        }
        return true
    }

    private var previewStatus: String {
        runsPreviewScripts ? "JavaScript On" : "JavaScript Off"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let download = store.documentDownload {
                DocumentDownloadNotice(store: store, download: download).id(download.request.id)
            } else if let choice = store.pendingLinkChoice, let target = choice.inlineImageDownload {
                InlineImageDownload(store: store, choice: choice, target: target).id(choice.id).zIndex(1)
            }
            if store.isPresentingWhatsNew {
                whatsNewContainer(colors: store.activeColors)
                    .background(store.activeColors.readerBackground.swiftUIColor)
            } else {
                workspace
            }
        }
        // The split view also measures this column when very narrow, where a
        // long notice wraps into a tall strip. Without a minimum of zero, that
        // height pushes every column out of the window.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
    }

    private func whatsNewContainer(colors: ThemePaletteColors) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .accessibilityHidden(true)

                    Text("What’s New")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)

                    if let versionLabel = store.whatsNewVersionDisplayLabel {
                        Text(versionLabel)
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(colors.readerBackground.swiftUIColor.opacity(0.85))
                            )
                            .overlay(
                                Capsule()
                                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
                            )
                    }
                }

                Spacer(minLength: 8)

                Button {
                    store.closeWhatsNew()
                } label: {
                    Label(
                        store.currentDocumentID == nil ? "Close" : "Back to Document",
                        systemImage: store.currentDocumentID == nil ? "xmark" : "arrow.uturn.backward"
                    )
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(colors.readerBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
                .help(store.currentDocumentID == nil ? "Close What’s New" : "Return to your document at the same reading position")
                .accessibilityLabel(store.currentDocumentID == nil ? "Close What’s New" : "Back to Document")
                .accessibilityIdentifier("reader.whatsNew.close")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(colors.windowBackground.swiftUIColor)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if let loaded = store.whatsNewDocument {
                let freshRendered = store.currentRenderedWhatsNewDocument(for: loaded)
                SelectableReaderView(
                    documentID: loaded.id,
                    documentURL: loaded.fileURL,
                    renderedDocument: freshRendered,
                    renderedDocumentBinding: store.whatsNewRenderedDocumentBinding,
                    sourceText: loaded.sourceText,
                    sourceRevision: loaded.contentRevision,
                    documentFormat: .markdown,
                    isSourceMode: loaded.forcesSourceFallback,
                    themeSnapshot: store.activeThemeSnapshot,
                    findMatches: [],
                    activeFindMatchIndex: 0,
                    findRevision: 0,
                    scrollTarget: nil,
                    scrollRequestRevision: 0,
                    onContentWidthChange: { width in
                        guard store.isPresentingWhatsNew else { return }
                        store.startWhatsNewRender(for: loaded, contentWidth: width)
                    },
                    onReadingPositionChange: { _, _ in },
                    onLinkTap: { target in
                        store.handleWhatsNewLinkTap(target)
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    if store.isWhatsNewRenderPending {
                        ReaderAurora(accent: colors.accent.swiftUIColor, label: "Loading release notes")
                    }
                }
            } else if let error = store.whatsNewErrorMessage {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)

                    Text(error)
                        .font(.system(size: 13))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(24)
            } else {
                ReaderAurora(accent: colors.accent.swiftUIColor, label: "Loading release notes")
            }
        }
    }

    private var workspace: some View {
        let colors = store.activeColors
        let capabilities = makeWorkspaceCapabilities()
        let reviewSummary = makeReviewSummary()
        let isCompactToolbar = self.isCompactToolbar

        return VStack(spacing: 0) {
            if let receipt = store.readerReviewReceipt {
                HStack {
                    Label("Reviewed in Inbox · \(receipt.fileName)", systemImage: "checkmark.circle")
                        .lineLimit(1).truncationMode(.middle)
                    InboxUndoButton(receipt: receipt, reopen: store.reopenInboxEntryReview)
                    Spacer(minLength: 4)
                    if store.isReviewInboxSelected, let next = store.nextInboxTarget {
                        Button("Open next · \(next.title)") {
                            guard store.nextInboxTarget?.id == next.id else { return }
                            store.openDocument(next.documentID, keepMiddlePane: true)
                        }.lineLimit(1).help(next.relativePath)
                    }
                }.padding(10).background(colors.sidebarBackground.swiftUIColor)
                Divider()
            }

            if let preview = store.themes.livePreviewOverride {
                livePreviewBanner(preview: preview, colors: colors)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if store.noteDrafts.active == nil { workspaceNotice(colors: colors) }

            if !capabilities.shouldDisplayEditorPane,
               let loaded = store.loadedDocument,
               let fallbackReason = loaded.fallbackReason {
                fallbackBanner(loaded: loaded, reason: fallbackReason, colors: colors)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if capabilities.showsRecoverableDraftCue, let disk = store.loadedDocument,
               store.currentDocumentComparison != nil || store.sourceEditor.draftAndDiskDiverged {
                let key = RecoveryKey(id: disk.id, revision: disk.contentRevision)
                if deferredRecovery != key {
                    DraftRecoveryBanner(store: store) { deferredRecovery = key }
                        .background(colors.sidebarBackground.swiftUIColor)
                    Divider()
                }
            } else if capabilities.showsRecoverableDraftCue {
                ReaderRecoverableDraftBanner(
                    colors: colors,
                    isCompact: isCompactToolbar,
                    onResumeEditing: { store.sourceEditor.beginEditing() }
                )
                Divider()
            } else if store.sourceEditor.paneState?.conflict == nil,
                      let comparison = store.readerChangeNotice {
                changesSinceLastReadBanner(comparison: comparison, colors: colors)
                Divider()
            }

            if !capabilities.shouldDisplayEditorPane, store.find.isPresented {
                ReaderFindBar(find: store.find, colors: colors, readerContainerWidth: readerContainerWidth)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            HStack(spacing: 0) {
                if capabilities.shouldDisplayEditorPane {
                    editorWorkspaceBody(colors: colors)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        readerBody(colors: colors)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .overlay {
                                if let id = store.currentDocumentID, isReaderPending {
                                    ReaderAurora(accent: colors.accent.swiftUIColor).id(id)
                                }
                            }

                        if store.documentReview.undoableHighlight != nil {
                            HStack {
                                Label("Private highlight saved", systemImage: "highlighter")
                                Button("Undo") { store.documentReview.undoHighlight() }
                                    .accessibilityLabel("Undo highlight")
                                Spacer()
                                Button("Dismiss", systemImage: "xmark") { store.documentReview.dismissHighlightReceipt() }
                                    .labelStyle(.iconOnly).buttonStyle(.plain)
                            }.controlSize(.small).font(.callout).padding(.horizontal, 14).padding(.vertical, 6)
                        }
                        if capabilities.showsPassageCaptureBar, store.passageResearch == nil {
                            Rectangle()
                                .fill(colors.border.swiftUIColor)
                                .frame(height: 1)

                            ReaderPassageCaptureBar(
                                document: store.documentReview.state.document,
                                canResearch: store.canResearchSelection,
                                previewText: store.passageSelection.selectionSummary.previewText,
                                isCompact: isCompactToolbar,
                                colors: colors,
                                onAction: { store.passageSelection.requestSelectionAction($0) }
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if let research = store.passageResearch, !store.researchCoversReader {
                    Divider()
                    ResearchInspector(store: store, research: research)
                        .frame(width: min(380, readerContainerWidth - 400))
                        .id(ObjectIdentifier(research))
                } else if store.passageResearch == nil, shouldShowInspectorPanel {
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(width: 1)

                    inspectorPanel(colors: colors)
                        .frame(width: inspectorWidth)
                }
            }
        }
        .background(colors.readerBackground.swiftUIColor)
        .overlay {
            ReaderHandoffStage(handoff: store.readerHandoff, isPagePending: isReaderPending)
                .accessibilityHidden(true)
        }
        .disabled(store.researchCoversReader)
        .accessibilityHidden(store.researchCoversReader)
        .overlay {
            if let research = store.passageResearch, store.researchCoversReader {
                ResearchInspector(store: store, research: research)
                    .id(ObjectIdentifier(research))
            }
        }
        .opacity(store.noteDrafts.active == nil ? 1 : 0)
        .disabled(store.noteDrafts.active != nil)
        .accessibilityHidden(store.noteDrafts.active != nil)
        .overlay {
            if let draft = store.noteDrafts.active {
                VStack(spacing: 0) {
                    workspaceNotice(colors: colors)
                    NoteDraftView(store: store, draft: draft).id(draft.id)
                }
                .background(colors.readerBackground.swiftUIColor)
            }
        }
        .toolbar {
            ReaderTitleBar(store: store, capabilities: capabilities, summary: reviewSummary, previewStatus: isViewingIsolatedHTML ? previewStatus : nil)
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - readerContainerWidth) >= 1 {
                store.readerContainerWidth = newWidth
            }
        }
        .task(id: store.loadedDocument?.id) {
            await store.presentDefaultMarkdownMode()
        }
        .onChange(of: store.currentDocumentID) { _, _ in
            store.closeResearch(restore: false)
            isolatedHTMLState = .idle
        }
        .onChange(of: store.sourceEditor.mode) { old, new in
            store.linkFeedback.clear()
            if old != .read || new != .source { store.passageResearch?.cancelCitation() }
        }
        .onChange(of: store.noteDrafts.active?.id) { _, id in
            if id != nil { store.closeResearch(restore: false) }
        }
        .onChange(of: store.presentationMode) { _, mode in
            if !mode.isIsolatedHTML {
                isolatedHTMLState = .idle
            }
        }
        .task(id: isReviewPanelVisible) {
            guard isReviewPanelVisible,
                  store.loadedDocument?.id == store.currentDocumentID else {
                return
            }
            await store.documentReview.reviewDidBecomeVisible()
        }
        .onAppear {
            guard passageActionHandlerID == nil else { return }
            let store = self.store
            let controller = store.passageSelection
            let draftSession = reviewDraftSession
            passageActionHandlerID = controller.addEventHandler { [weak store, weak draftSession] event in
                guard let store, let draftSession else { return }
                Self.handlePassageSelectionActionEvent(
                    event,
                    store: store,
                    draftSession: draftSession
                )
            }
        }
        .onDisappear {
            store.closeResearch(restore: false)
            if let handlerID = passageActionHandlerID {
                store.passageSelection.removeEventHandler(handlerID)
                passageActionHandlerID = nil
            }
        }
        .onAppear {
            reviewDraftSession.sync(with: store.documentReview.state)
        }
        .onChange(of: store.documentReview.state.document?.documentID) { oldID, newID in
            reviewDraftSession.handleDocumentChange(from: oldID, to: newID)
            // SwiftUI can coalesce submission and reset into a single idle operations snapshot.
            reviewDraftSession.reconcile(with: store.documentReview.state)
        }
        .onChange(of: store.documentReview.state.operations) { _, _ in
            reviewDraftSession.reconcile(with: store.documentReview.state)
        }
    }

    // MARK: - Banners

    private func livePreviewBanner(preview: ResolvedThemeSnapshot, colors: ThemePaletteColors) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "eye.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            Text("Previewing “\(preview.theme.name)”")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            Spacer(minLength: 8)

            Button {
                store.themes.endLivePreview()
            } label: {
                Text("Done Previewing")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.windowBackground.swiftUIColor)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(colors.accent.swiftUIColor)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Done Previewing")
            .accessibilityHint("Return to your active theme")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(colors.accent.swiftUIColor.opacity(0.14))
    }

    /// App-wide warnings, including a cancelled Quit, must remain visible
    /// when a private draft covers the document and its accessibility tree.
    @ViewBuilder private func workspaceNotice(colors: ThemePaletteColors) -> some View {
        if let banner = store.statusBanner {
            statusBannerView(banner: banner, colors: colors)
            Rectangle().fill(colors.border.swiftUIColor).frame(height: 1)
        }
    }

    private func statusBannerView(banner: StatusBanner, colors: ThemePaletteColors) -> some View {
        let isWarning = (banner.kind == .warning)
        let tint: Color = isWarning ? colors.windowBackground.warningText.swiftUIColor : colors.accent.swiftUIColor

        return HStack(spacing: 10) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            if let action = banner.action {
                // Keep the button on screen when the message needs more than one line.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        bannerMessage(banner, colors: colors)
                        Spacer(minLength: 8)
                        bannerAction(action, tint: tint)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        bannerMessage(banner, colors: colors)
                        bannerAction(action, tint: tint)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                bannerMessage(banner, colors: colors)
                Spacer(minLength: 8)
            }

            if let detail = banner.detail {
                Button("Details") {
                    showsBannerDetails.toggle()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)
                .help(detail)
                .popover(isPresented: $showsBannerDetails, arrowEdge: .bottom) {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 280, alignment: .leading)
                        .padding(12)
                        .textSelection(.enabled)
                        .onAppear { store.banners.setDetailsVisible(true, forBanner: banner.id) }
                        .onDisappear { store.banners.setDetailsVisible(false, forBanner: banner.id) }
                }
            }

            Button {
                showsBannerDetails = false
                store.banners.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notification")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(tint.opacity(0.12))
        .onChange(of: banner.id) { _, _ in showsBannerDetails = false }
    }

    private func bannerMessage(_ banner: StatusBanner, colors: ThemePaletteColors) -> some View {
        Text(banner.message)
            .font(.system(size: 12))
            .foregroundStyle(colors.text.swiftUIColor)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bannerAction(_ action: StatusBanner.Action, tint: Color) -> some View {
        Button(action.title) { action.perform() }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(tint)
            .fixedSize()
    }

    private func fallbackBanner(
        loaded: LoadedDocument,
        reason: DocumentFallbackReason,
        colors: ThemePaletteColors
    ) -> some View {
        let warnTint = colors.windowBackground.warningText.swiftUIColor
        let messageContent = HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(warnTint)
                .accessibilityHidden(true)

            Text(reason.bannerMessage(for: loaded.format, isTruncatedExcerpt: loaded.isTruncatedExcerpt))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)
        }

        let actions = HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([loaded.fileURL])
            } label: {
                fallbackBannerButtonLabel("Show in Finder", systemImage: "finder", colors: colors)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Show in Finder")
            .accessibilityHint("Show this file in Finder without modifying it")

            Button {
                NSWorkspace.shared.open(loaded.fileURL)
            } label: {
                fallbackBannerButtonLabel("Open in Default App", systemImage: "arrow.up.forward.app", colors: colors)
            }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel("Open in Default App")
            .accessibilityHint("Open this file in its default macOS application")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                messageContent
                Spacer(minLength: 8)
                actions
            }

            VStack(alignment: .leading, spacing: 8) {
                messageContent
                actions
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(warnTint.opacity(0.12))
    }

    static func reviewActionLabel(for state: ReviewDocumentState) -> String {
        state.isModifiedSinceSubmission
            ? "Mark the submitted revision reviewed in Inbox. Later edits will stay unreviewed."
            : "Mark the current revision reviewed in Inbox."
    }

    private func changesSinceLastReadBanner(
        comparison: DocumentChangeComparisonContext,
        colors: ThemePaletteColors
    ) -> some View {
        let isUnreadCurrent = (store.currentDocumentReviewState?.isCurrentRevisionRead == false)
        let reviewState = store.currentDocumentReviewState

        let message: String = {
            let lead = comparison.detectedWhileOpen
                ? "File changed while open (\(comparison.priorRevisionShortLabel) → \(comparison.currentRevisionShortLabel))."
                : "Changed since your last read (\(comparison.priorRevisionShortLabel) → \(comparison.currentRevisionShortLabel))."
            if let unavailable = comparison.unavailableDescription {
                return "\(lead) \(unavailable)"
            }
            return lead
        }()

        let leadContent = HStack(alignment: .center, spacing: 8) {
            Image(systemName: "clock.arrow.2.circlepath")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            Text(comparison.detectedWhileOpen ? "File changed while open" : "Changed since last read")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .help(message)
                .accessibilityLabel(message)
        }

        let dismissButton = Button {
            store.dismissReaderChangeNotice()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Dismiss changes banner")
        .accessibilityLabel("Dismiss changes banner")

        let actionButtons = HStack(spacing: 6) {
            if comparison.canDisplayDiff {
                Button {
                    store.isDocumentChangesPresented = true
                } label: {
                    Label("Compare with Last Read Version", systemImage: "doc.text.magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(colors.accent.swiftUIColor.opacity(0.14))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(colors.accent.swiftUIColor.opacity(0.4), lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("View bounded source diff since your last read (⇧⌘D)")
                .accessibilityLabel("Compare Changes Since Last Read")
            }

            if isUnreadCurrent {
                Button {
                    store.markCurrentDocumentRead()
                } label: {
                    Text("Mark Read")
                        .font(.system(size: 11, weight: .medium))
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
                .help("Mark the reloaded revision as read without marking it reviewed")
                .accessibilityLabel("Mark current revision as read")
            }

            if let reviewState, reviewState.isPendingInInbox,
               reviewState.id == comparison.documentID, reviewState.currentRevision == comparison.currentRevision {
                Button {
                    store.markCurrentDocumentReviewed(reviewState)
                } label: {
                    Label("Mark Reviewed", systemImage: "checkmark.circle")
                        .font(.system(size: 11, weight: .medium))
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
                .help(Self.reviewActionLabel(for: reviewState) + " This doesn’t approve the document.")
                .accessibilityLabel(Self.reviewActionLabel(for: reviewState))
            }
        }
        .fixedSize()

        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 10) {
                leadContent
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    actionButtons
                    dismissButton
                }
                .fixedSize()
            }

            VStack(alignment: .leading, spacing: 7) {
                HStack(alignment: .center, spacing: 8) {
                    leadContent
                    Spacer(minLength: 8)
                    dismissButton
                }
                actionButtons
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(colors.accent.swiftUIColor.opacity(0.10))
    }

    // MARK: - Editor Body

    @ViewBuilder
    private func editorWorkspaceBody(colors: ThemePaletteColors) -> some View {
        if let paneState = store.sourceEditor.paneState {
            let citationID = store.passageResearch?.pending?.id
            EditorPane(
                text: Binding(
                    get: { store.sourceEditor.text },
                    set: { store.sourceEditor.text = $0 }
                ),
                selection: Binding(
                    get: { store.sourceEditor.selection },
                    set: { store.sourceEditor.selection = $0 }
                ),
                state: paneState,
                themeSnapshot: store.activeThemeSnapshot,
                actions: store.sourceEditor.paneActions,
                previewDocument: store.sourceEditor.livePreviewDocument,
                onOpenLink: { store.handleLinkTap(rawHref: $0) },
                controller: store.sourceEditor
            )
            .environment(\.completionSource, store.completionSource(for: store.currentDocumentID))
            .task(id: citationID) {
                if let citationID { await store.insertPendingCitation(id: citationID) }
            }
            .onDisappear { store.passageResearch?.cancelCitation() }
        } else {
            ReaderAurora(accent: colors.accent.swiftUIColor, label: "Preparing Markdown editor") {
                store.sourceEditor.returnToReader()
            }
            .background(colors.readerBackground.swiftUIColor)
        }
    }

    enum PrivateComposerOpenOutcome: Equatable {
        case opened
        case alreadyOpenWithUnsentDraft
        case unavailable
        case awaitingSelection
    }

    @MainActor
    static func openPrivateNoteComposerIfEligible(
        in draftSession: ReviewInspectorDraftSession,
        state: ReviewInspectorState,
        audience: ReviewAnnotationAudience = .privateNote
    ) -> PrivateComposerOpenOutcome {
        guard let document = state.document else {
            return .awaitingSelection
        }
        guard audience == .privateNote ? document.canCreatePrivateNote : document.canCreateSharedComment else {
            return .unavailable
        }
        guard let selection = state.activeSelectionForCurrentDocument,
              selection.documentID == document.documentID,
              selection.hasNonEmptyQuote else {
            return .awaitingSelection
        }
        guard !draftSession.draftStore.isComposerInFlight(
            for: document.documentID,
            operations: state.operations
        ) else {
            return .unavailable
        }

        var updated = draftSession.draftStore
        let existingComposer = updated.bucket(for: document.documentID).composer
        if existingComposer.hasUnsentText {
            if !existingComposer.isExpanded {
                updated.resumeComposer(for: document.documentID)
                draftSession.draftStore = updated
                draftSession.requestedPrivateNoteFocus = document.documentID
            }
            return .alreadyOpenWithUnsentDraft
        }

        updated.openComposer(
            for: document.documentID,
            selection: selection,
            audience: audience
        )
        if updated != draftSession.draftStore {
            draftSession.draftStore = updated
        }
        draftSession.requestedPrivateNoteFocus = document.documentID
        return .opened
    }

    @MainActor
    static func handlePassageSelectionActionEvent(
        _ event: PassageBridgeEvent,
        store: AppStore,
        draftSession: ReviewInspectorDraftSession
    ) {
        guard !store.sourceEditor.isEditing,
              case .selectionActionRequested(let intent, _) = event,
              intent != .highlight else { return }
        if intent == .research {
            store.researchSelection()
            return
        }
        let audience: ReviewAnnotationAudience = intent == .sharedComment ? .sharedComment : .privateNote
        if openPrivateNoteComposerIfEligible(in: draftSession, state: store.documentReview.state, audience: audience) == .awaitingSelection {
            Task { @MainActor [weak store, weak draftSession] in
                guard let store, let draftSession, !store.sourceEditor.isEditing else { return }
                _ = openPrivateNoteComposerIfEligible(in: draftSession, state: store.documentReview.state, audience: audience)
            }
        }
    }

    // MARK: - Reader Body

    private var isReaderPending: Bool {
        guard let loaded = store.loadedDocument else { return store.isLoadingDocument }
        switch store.presentationMode {
        case .richMarkdown:
            return store.openingMode != nil || store.isRenderingDocument && store.currentRenderedDocument(for: loaded) == nil
        case .isolatedHTML:
            return isolatedHTMLState == .idle || isolatedHTMLState == .preparing
        case .source, .empty:
            return false
        }
    }

    @ViewBuilder
    private func readerBody(colors: ThemePaletteColors) -> some View {
        if store.currentDocumentID == nil {
            if let state = store.restingReader {
                ReaderRestingView(store: store, state: state)
            } else {
                Color.clear
            }
        } else if let loaded = store.loadedDocument {
            switch store.presentationMode {
            case .isolatedHTML:
                if let lib = store.library(for: loaded.id.libraryID) {
                    IsolatedHTMLPreviewView(
                        documentURL: loaded.fileURL,
                        libraryRootURL: lib.rootURL,
                        library: lib,
                        contentRevision: loaded.contentRevision,
                        themeSnapshot: store.activeThemeSnapshot,
                        passageSelectionController: store.passageSelection,
                        onBlockedNavigation: { store.showBanner($0, kind: .warning) },
                        onMissingAssets: { store.showBanner($0, detail: $1, kind: .warning) },
                        onViewSource: {
                            store.setShowSourceView(true)
                        },
                        onStateChange: { newState in
                            isolatedHTMLState = newState
                        },
                        onDocumentNavigationDidFinish: { finishedURL, finishedRevision in
                            store.handleIsolatedHTMLNavigationDidFinish(
                                url: finishedURL,
                                contentRevision: finishedRevision,
                                for: loaded.id
                            )
                        }
                    )
                } else {
                    selectableReaderBody(loaded: loaded, isSourceMode: true)
                }
            case .richMarkdown:
                if loaded.onlyHiddenComments, store.openingMode == nil {
                    ContentUnavailableView("This note only contains comments", systemImage: "text.bubble",
                                           description: Text("Switch to Live or Source to see and edit them."))
                } else if store.openingMode == nil {
                    selectableReaderBody(loaded: loaded, isSourceMode: false)
                } else {
                    colors.readerBackground.swiftUIColor
                }
            case .source:
                selectableReaderBody(loaded: loaded, isSourceMode: true)
            case .empty:
                Color.clear
            }
        } else if let id = store.currentDocumentID,
                  store.offlineLibraryIDs.contains(id.libraryID) || !(store.isLoadingDocument || store.documentDownload != nil) {
            UnloadedNoteView(store: store, id: id)
        } else {
            colors.readerBackground.swiftUIColor
        }
    }

    private func selectableReaderBody(
        loaded: LoadedDocument,
        isSourceMode: Bool
    ) -> some View {
        let freshRenderedDocument = isSourceMode ? nil : store.currentRenderedDocument(for: loaded)
        return SelectableReaderView(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: freshRenderedDocument,
            renderedDocumentBinding: isSourceMode ? nil : store.renderedDocumentBinding,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            documentFormat: loaded.format,
            isSourceMode: isSourceMode,
            themeSnapshot: store.activeThemeSnapshot,
            foldState: store.folds,
            findMatches: store.find.matches,
            activeFindMatchIndex: store.find.currentIndex,
            findRevision: store.find.revision,
            isBacklinkHighlight: store.find.isBacklinkHighlight,
            scrollTarget: store.pendingScrollTarget,
            scrollRequestRevision: store.scrollRequestRevision,
            passageSelectionController: store.passageSelection,
            mermaidSnapshotService: freshRenderedDocument?.mermaidDiagrams.isEmpty == false
                ? MermaidReaderController.defaultService(for: store.persistence.fileURL) : nil,
            diagramViewer: { [weak store, openWindow] origin in
                guard let store else { return MermaidDiagramZoomWindowController() }
                return store.diagramWindows.viewer(for: origin) { [weak store] in
                    openWindow(id: NeonInkSceneID.mainWindow)
                    Task { @MainActor in await store?.showDiagramInDocument(origin) }
                }
            },
            tagLibrary: store.libraryLabel(for: loaded.id.libraryID),
            onContentWidthChange: { width in
                guard !store.isPresentingWhatsNew, store.loadedDocument?.id == loaded.id else { return }
                store.reRenderPreservingAnchor(contentWidth: width)
            },
            onReadingInteraction: { [token = store.activeLoadToken] in
                store.readerDidScroll(loaded.id, token: token, source: isSourceMode)
            },
            onReadingPositionChange: { offset, fraction in
                guard store.loadedDocument?.id == loaded.id, store.loadedDocument?.contentRevision == loaded.contentRevision,
                      isSourceMode == store.showSourceView,
                      isSourceMode || store.currentRenderedDocument(for: loaded)?.attributedString === freshRenderedDocument?.attributedString else { return }
                store.reportReadingPosition(characterOffset: offset, scrollFraction: fraction)
            },
            onJump: { offset, lineY in
                guard let freshRenderedDocument, store.loadedDocument?.id == loaded.id,
                      store.loadedDocument?.contentRevision == loaded.contentRevision else { return }
                store.readerDidJump(to: offset, lineY: lineY, in: freshRenderedDocument)
            },
            onLinkTap: { rawHref in
                store.handleLinkTap(rawHref: rawHref)
            }
        )
    }

    private func fallbackBannerButtonLabel(
        _ title: String,
        systemImage: String,
        colors: ThemePaletteColors
    ) -> some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: 11, weight: .medium))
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

    // MARK: - Right Inspector (Outline + Backlinks + Review)

    private func inspectorPanel(
        colors: ThemePaletteColors
    ) -> some View {
        let headings = outlineHiddenForSource ? [] : (store.loadedDocument?.outline ?? [])

        return VStack(alignment: .leading, spacing: 0) {
            Picker("Inspector", selection: Binding(
                get: { store.selectedInspectorTab },
                set: { store.selectInspector($0, pin: true) }
            )) {
                ForEach(ReaderInspectorTab.allCases) { tab in
                    Text(tab.displayName).tag(tab)
                }
            }
            .pickerStyle(.segmented).labelsHidden()
            .accessibilityLabel("Inspector")
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(colors.sidebarBackground.swiftUIColor)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            switch store.selectedInspectorTab {
            case .outline:
                outlineContent(headings: headings, colors: colors)
            case .backlinks:
                BacklinksPanelView(
                    targetDocumentID: store.currentDocumentID,
                    targetDocumentTitle: store.currentDocumentID.flatMap { docID in
                        store.documentsByLibrary[docID.libraryID]?.first(where: { $0.id == docID })?.title
                    },
                    state: store.backlinksState,
                    location: { store.displayLocation($0) },
                    colors: colors,
                    onOpenBacklink: { mention in
                        store.openBacklink(mention)
                    },
                    onRefresh: {
                        store.refreshBacklinksForCurrentDocument()
                    }
                )
            case .review:
                if let session = SharedCommentRecovery.Session(store: store) {
                    SharedCommentRecovery(store: store, session: session)
                        .id(session)
                }
                ReviewInspectorView(
                    colors: colors,
                    state: store.documentReview.state,
                    draftSession: reviewDraftSession,
                    researchSelection: reviewResearchAction,
                    previewSaved: store.sourceEditor.isEditing ? { store.sourceEditor.returnToReader() } : nil,
                    captureAnchor: { await store.documentReview.draftAnchor(for: $0) },
                    markOriginal: { store.documentReview.markDraftQuote($0) },
                    compareLastRead: store.canCompareCurrentDocumentChanges ? { store.isDocumentChangesPresented = true } : nil,
                    onAction: { action in
                        store.documentReview.send(action)
                    }
                )
            }
        }
        .background(colors.sidebarBackground.swiftUIColor)
    }

    @ViewBuilder
    private func outlineContent(headings: [OutlineHeading], colors: ThemePaletteColors) -> some View {
        if headings.isEmpty {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)
                Text(outlineHiddenForSource ? "Outline hidden in source view" : "No headings")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .multilineTextAlignment(.center)
                Text(
                    outlineHiddenForSource
                        ? "Switch back to rendered Markdown to navigate by heading."
                        : "Markdown headings in this document will appear here."
                )
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 185)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(14)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(headings) { heading in
                            let isActive = (store.activeHeadingID == heading.id)
                            let indent = CGFloat(max(0, min(heading.level - 1, 5))) * 11

                            Button {
                                store.jumpToHeading(heading)
                            } label: {
                                HStack(spacing: 6) {
                                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                                        .fill(isActive ? colors.accent.swiftUIColor : Color.clear)
                                        .frame(width: 3, height: 14)
                                        .accessibilityHidden(true)

                                    Text(heading.title)
                                        .font(
                                            .system(
                                                size: heading.level <= 2 ? 12 : 11,
                                                weight: isActive ? .semibold : (heading.level == 1 ? .medium : .regular)
                                            )
                                        )
                                        .foregroundStyle(
                                            isActive
                                                ? colors.text.swiftUIColor
                                                : colors.mutedText.swiftUIColor
                                        )
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                        .padding(.leading, indent)

                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isActive ? colors.selection.swiftUIColor : Color.clear)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Heading level \(heading.level): \(heading.title)")
                            .accessibilityHint("Jump to section \(heading.title)")
                            .accessibilityAddTraits(isActive ? .isSelected : [])
                        }
                    }
                    .padding(8)
                }
                .onChange(of: store.activeHeadingID, initial: true) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
            }
        }
    }
}

struct ReaderFindBar: View {
    let find: ReaderFindStore
    let colors: ThemePaletteColors
    let readerContainerWidth: CGFloat
    @FocusState private var isFindFieldFocused: Bool

    var body: some View {
        let queryBinding = Binding<String>(
            get: { find.query },
            set: {
                // Losing focus can echo the query after a link jump or Find Next.
                guard find.isPresented, $0 != find.query else { return }
                find.updateQuery($0)
            }
        )

        let matchCounterText: String = {
            if find.query.isEmpty || find.task != nil {
                return ""
            }
            if find.matches.isEmpty {
                return "No matches"
            }
            return "\(find.currentIndex + 1) of \(find.matches.count)"
        }()

        let searchField = HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            TextField("Find in document…", text: queryBinding)
                .textFieldStyle(.plain)
                .autocorrectionDisabled(true)
                .font(.system(size: 12))
                .foregroundStyle(colors.text.swiftUIColor)
                .focused($isFindFieldFocused)
                .onSubmit {
                    find.next()
                }
                .accessibilityLabel("Find query")

            if !find.query.isEmpty {
                Button {
                    find.updateQuery("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear find text")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(minWidth: 160, maxWidth: 320)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(colors.readerBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(
                    isFindFieldFocused ? colors.accent.swiftUIColor.opacity(0.65) : colors.border.swiftUIColor,
                    lineWidth: 1
                )
        )

        let controls = HStack(spacing: 8) {
            if !matchCounterText.isEmpty {
                Text(matchCounterText)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(
                        find.matches.isEmpty
                            ? colors.windowBackground.warningText.swiftUIColor
                            : colors.mutedText.swiftUIColor
                    )
                    .frame(minWidth: 68, alignment: .leading)
                    .accessibilityLabel(matchCounterText)
            }

            Button {
                find.toggleCaseSensitive()
            } label: {
                Text("Aa")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(
                        find.caseSensitive
                            ? colors.accent.swiftUIColor
                            : colors.mutedText.swiftUIColor
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(find.caseSensitive ? colors.selection.swiftUIColor : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(
                                find.caseSensitive
                                    ? colors.accent.swiftUIColor.opacity(0.45)
                                    : colors.border.swiftUIColor,
                                lineWidth: 1
                            )
                    )
            }
            .buttonStyle(.plain)
            .help("Case Sensitive")
            .accessibilityLabel("Case Sensitive")
            .accessibilityValue(find.caseSensitive ? "On" : "Off")
            .accessibilityAddTraits(find.caseSensitive ? .isSelected : [])

            HStack(spacing: 4) {
                Button {
                    find.previous()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            !find.canNavigate
                                ? colors.mutedText.swiftUIColor.opacity(0.4)
                                : colors.text.swiftUIColor
                        )
                        .frame(width: 24, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colors.readerBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!find.canNavigate)
                .help("Previous Match (⇧⏎)")
                .accessibilityLabel("Previous Match")

                Button {
                    find.next()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            !find.canNavigate
                                ? colors.mutedText.swiftUIColor.opacity(0.4)
                                : colors.text.swiftUIColor
                        )
                        .frame(width: 24, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(colors.readerBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .disabled(!find.canNavigate)
                .help("Next Match (⏎)")
                .accessibilityLabel("Next Match")
            }
        }
        .fixedSize()

        let closeButton = Button {
            find.close()
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Close Find (Esc)")
        .accessibilityLabel("Close Find")

        // Keep the field and its AppKit field editor alive across the layout
        // change so selection and marked text survive a window resize.
        let compact = readerContainerWidth < 480
        let layout = compact
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 8))
        return HStack(alignment: compact ? .top : .center, spacing: 8) {
            layout {
                searchField
                controls
            }
            Spacer(minLength: 4)
            closeButton
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.windowBackground.swiftUIColor)
        .onAppear {
            isFindFieldFocused = true
        }
        .onKeyPress(.escape) {
            find.close()
            return .handled
        }
        .onKeyPress(keys: [.return]) { press in
            if press.modifiers.contains(.shift) {
                find.previous()
            } else {
                find.next()
            }
            return .handled
        }
    }
}
