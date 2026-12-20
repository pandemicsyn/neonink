import AppKit
import NeonInkCore
import SwiftUI

struct ReaderContainerView: View {
    @Bindable var store: AppStore
    let reviewDraftSession: ReviewInspectorDraftSession
    @FocusState private var isFindFieldFocused: Bool
    @AppStorage(HTMLPreviewPreferences.javaScriptEnabledKey) private var runsPreviewScripts = HTMLPreviewPreferences.defaultJavaScriptEnabled
    @State private var isolatedHTMLState: IsolatedHTMLPreviewState = .idle
    @State private var readerContainerWidth: CGFloat = 720
    @State private var passageActionHandlerID: UUID?

    init(store: AppStore, reviewDraftSession: ReviewInspectorDraftSession) {
        self.store = store
        self.reviewDraftSession = reviewDraftSession
    }

    private var currentLibrary: LibraryRecord? {
        guard let docID = store.currentDocumentID else { return nil }
        return store.library(for: docID.libraryID)
    }

    private var shouldShowInspectorPanel: Bool {
        guard store.currentDocumentID != nil else { return false }
        return store.showOutline && !store.isDistractionFree
    }

    private var isReviewPanelVisible: Bool {
        shouldShowInspectorPanel && store.selectedInspectorTab == .review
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
            isStandardSaveEnabled: store.sourceEditor.paneState?.isStandardSaveEnabled ?? false,
            canReturnToReaderState: store.sourceEditor.paneState?.canReturnToReader ?? true,
            hasRecoverableDraft: store.sourceEditor.hasRecoverableDraft,
            isDistractionFree: store.isDistractionFree,
            showInspector: store.showOutline,
            isReviewTabSelected: store.selectedInspectorTab == .review,
            hasActionableSelection: store.passageSelection.hasActionableSelection,
            hasActiveReviewSelection: store.documentReview.state.activeSelectionForCurrentDocument != nil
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

    private var previewHelp: String {
        "Read-only HTML preview. \(previewStatus). Network access is blocked. Change JavaScript in Settings → Appearance."
    }

    private var sourceToggleHelpText: String {
        guard let loaded = store.loadedDocument else {
            return "Show Source View (⌥⌘U)"
        }
        if loaded.forcesSourceFallback {
            return "Source preview only — rendered view is unavailable for this file"
        }
        if loaded.format == .html {
            return store.showSourceView ? "Show Isolated HTML Preview (⌥⌘U)" : "Show Source View (⌥⌘U)"
        }
        return store.showSourceView ? "Show Rendered Reader (⌥⌘U)" : "Show Source View (⌥⌘U)"
    }

    private var sourceToggleAccessibilityHint: String {
        if store.loadedDocument?.forcesSourceFallback == true {
            return "Rendered view is disabled for this file; showing bounded source preview"
        }
        return "Toggle between rendered document and raw source text"
    }

    var body: some View {
        let colors = store.activeColors
        let capabilities = makeWorkspaceCapabilities()
        let reviewSummary = makeReviewSummary()
        let isCompactToolbar = self.isCompactToolbar

        VStack(spacing: 0) {
            toolbar(
                colors: colors,
                capabilities: capabilities,
                reviewSummary: reviewSummary,
                isCompactToolbar: isCompactToolbar
            )

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if let preview = store.livePreviewOverride {
                livePreviewBanner(preview: preview, colors: colors)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let banner = store.statusBanner {
                statusBannerView(banner: banner, colors: colors)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if !capabilities.shouldDisplayEditorPane,
               let loaded = store.loadedDocument,
               let fallbackReason = loaded.fallbackReason {
                fallbackBanner(loaded: loaded, reason: fallbackReason, colors: colors)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if capabilities.showsRecoverableDraftCue {
                ReaderRecoverableDraftBanner(
                    colors: colors,
                    isCompact: isCompactToolbar,
                    onResumeEditing: {
                        store.sourceEditor.beginEditing()
                    }
                )
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if !capabilities.shouldDisplayEditorPane,
               let comparison = store.currentDocumentComparison {
                changesSinceLastReadBanner(comparison: comparison, colors: colors)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if !capabilities.shouldDisplayEditorPane, store.isFindPresented {
                findBar(colors: colors)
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

                        if capabilities.showsPassageCaptureBar {
                            Rectangle()
                                .fill(colors.border.swiftUIColor)
                                .frame(height: 1)

                            ReaderPassageCaptureBar(
                                previewText: store.passageSelection.selectionSummary.previewText,
                                isCompact: isCompactToolbar,
                                colors: colors,
                                onCapturePassage: captureCurrentPassageForReview
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if shouldShowInspectorPanel {
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(width: 1)

                    inspectorPanel(colors: colors, reviewSummary: reviewSummary)
                        .frame(width: inspectorWidth)
                }
            }
        }
        .background(colors.readerBackground.swiftUIColor)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            if abs(newWidth - readerContainerWidth) >= 1 {
                readerContainerWidth = newWidth
            }
        }
        .sheet(
            item: Binding(
                get: { store.documentReview.comparison },
                set: { newValue in
                    if newValue == nil {
                        store.documentReview.dismissComparison()
                    }
                }
            )
        ) { comparison in
            DocumentChangesView(
                title: comparison.title,
                relativePath: comparison.relativePath,
                format: comparison.format,
                priorText: comparison.priorText,
                currentText: comparison.currentText,
                priorLabel: comparison.priorLabel,
                currentLabel: comparison.currentLabel,
                themeSnapshot: store.activeThemeSnapshot,
                onJumpToCurrentLine: { line, utf16Offset in
                    store.documentReview.dismissComparison()
                    if store.sourceEditor.isEditing {
                        if let utf16Offset {
                            store.sourceEditor.selection = EditorSelection(location: utf16Offset, length: 0)
                        }
                    } else {
                        store.jumpFromChangesView(lineNumber: line, utf16Offset: utf16Offset)
                    }
                },
                onClose: {
                    store.documentReview.dismissComparison()
                }
            )
            .frame(minWidth: 760, idealWidth: 920, minHeight: 540, idealHeight: 680)
            .preferredColorScheme(store.preferredSwiftUIColorScheme)
        }
        .onChange(of: store.isFindPresented) { _, presented in
            if presented {
                DispatchQueue.main.async {
                    isFindFieldFocused = true
                }
            }
        }
        .onChange(of: store.currentDocumentID) { _, _ in
            isolatedHTMLState = .idle
        }
        .onChange(of: store.presentationMode) { _, mode in
            if !mode.isIsolatedHTML {
                isolatedHTMLState = .idle
            }
        }
        .onChange(of: store.showSourceView) { _, _ in
            if store.isFindPresented {
                store.recomputeFindMatches()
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
        }
        .onChange(of: store.documentReview.state.operations) { _, _ in
            reviewDraftSession.reconcile(with: store.documentReview.state)
        }
    }

    // MARK: - Top Toolbar

    private func toolbar(
        colors: ThemePaletteColors,
        capabilities: ReaderWorkspaceCapabilities,
        reviewSummary: ReaderWorkspaceReviewSummary,
        isCompactToolbar: Bool
    ) -> some View {
        let attentionTint = colors.windowBackground.warningText.swiftUIColor

        return HStack(spacing: 10) {
            HStack(spacing: 4) {
                toolbarIconButton(
                    systemImage: "chevron.left",
                    isActive: false,
                    isToggle: false,
                    isDisabled: !store.canGoBack,
                    help: "Back (⌘[)",
                    accessibilityLabel: "Back",
                    accessibilityHint: "Return to the previous document in history",
                    colors: colors
                ) {
                    store.goBack()
                }

                toolbarIconButton(
                    systemImage: "chevron.right",
                    isActive: false,
                    isToggle: false,
                    isDisabled: !store.canGoForward,
                    help: "Forward (⌘])",
                    accessibilityLabel: "Forward",
                    accessibilityHint: "Move forward in document history",
                    colors: colors
                ) {
                    store.goForward()
                }
            }

            breadcrumb(
                colors: colors,
                capabilities: capabilities,
                isCompactToolbar: isCompactToolbar
            )
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 4) {
                if capabilities.showsReaderOnlyToolbarControls {
                    toolbarActionButton(
                        title: isCompactToolbar ? nil : "Edit",
                        systemImage: "pencil",
                        isActive: false,
                        isToggle: false,
                        isDisabled: !capabilities.canStartEditing,
                        showsDot: capabilities.showsRecoverableDraftCue,
                        dotTint: colors.accent.swiftUIColor,
                        badgeCount: nil,
                        help: ReaderWorkspaceCopy.editButtonHelp(capabilities: capabilities),
                        accessibilityLabel: ReaderWorkspaceCopy.editButtonAccessibilityLabel(
                            capabilities: capabilities
                        ),
                        accessibilityHint: ReaderWorkspaceCopy.editButtonAccessibilityHint(
                            capabilities: capabilities
                        ),
                        colors: colors
                    ) {
                        store.sourceEditor.beginEditing()
                    }
                    .accessibilityIdentifier("reader.toolbar.editButton")

                    toolbarIconButton(
                        systemImage: "doc.text.magnifyingglass",
                        isActive: store.isDocumentChangesPresented,
                        isToggle: true,
                        isDisabled: !store.canCompareCurrentDocumentChanges,
                        help: "Compare Changes Since Last Read (⇧⌘D)",
                        accessibilityLabel: "Compare Changes Since Last Read",
                        accessibilityHint: "Inspect differences between your last-read revision and the current revision",
                        colors: colors
                    ) {
                        store.isDocumentChangesPresented = true
                    }

                    toolbarIconButton(
                        systemImage: "magnifyingglass",
                        isActive: store.isFindPresented,
                        isToggle: true,
                        isDisabled: !capabilities.canFindInDocument,
                        help: "Find in Document (⌘F)",
                        accessibilityLabel: "Find in Document",
                        accessibilityHint: "Search text in the current document",
                        colors: colors
                    ) {
                        if store.isFindPresented {
                            store.closeFind()
                        } else {
                            store.openFind()
                        }
                    }

                    toolbarIconButton(
                        systemImage: "chevron.left.forwardslash.chevron.right",
                        isActive: store.showSourceView,
                        isToggle: true,
                        isDisabled: !capabilities.canToggleSourceView(
                            storeCanToggleSourceView: store.canToggleSourceView
                        ),
                        help: sourceToggleHelpText,
                        accessibilityLabel: store.showSourceView ? "Rendered View" : "Source View",
                        accessibilityHint: sourceToggleAccessibilityHint,
                        colors: colors
                    ) {
                        store.toggleSourceView()
                    }
                }

                toolbarIconButton(
                    systemImage: "list.bullet.indent",
                    isActive: store.showOutline && !store.isDistractionFree && store.selectedInspectorTab == .outline,
                    isToggle: true,
                    isDisabled: store.currentDocumentID == nil || store.isDistractionFree,
                    help: store.showOutline && store.selectedInspectorTab == .outline ? "Hide Outline (⌥⌘O)" : "Show Outline (⌥⌘O)",
                    accessibilityLabel: "Document Outline",
                    accessibilityHint: "Show or hide the document heading outline inspector",
                    colors: colors
                ) {
                    if store.showOutline && store.selectedInspectorTab == .outline {
                        store.showOutline = false
                    } else {
                        store.selectedInspectorTab = .outline
                        store.showOutline = true
                    }
                }

                toolbarIconButton(
                    systemImage: "link",
                    isActive: store.showOutline && !store.isDistractionFree && store.selectedInspectorTab == .backlinks,
                    isToggle: true,
                    isDisabled: store.currentDocumentID == nil || store.isDistractionFree,
                    help: store.showOutline && store.selectedInspectorTab == .backlinks ? "Hide Backlinks (⌥⌘B)" : "Show Backlinks (⌥⌘B)",
                    accessibilityLabel: "Document Backlinks, \(store.backlinksCount)",
                    accessibilityHint: "Show or hide documents linking to the current note",
                    colors: colors
                ) {
                    if store.showOutline && store.selectedInspectorTab == .backlinks {
                        store.showOutline = false
                    } else {
                        store.selectedInspectorTab = .backlinks
                        store.showOutline = true
                        store.refreshBacklinksForCurrentDocument()
                    }
                }

                toolbarActionButton(
                    title: isCompactToolbar ? nil : "Review",
                    systemImage: "text.bubble",
                    isActive: capabilities.isReviewInspectorVisible,
                    isToggle: true,
                    isDisabled: store.currentDocumentID == nil || store.isDistractionFree,
                    showsDot: reviewSummary.hasAttentionNeeded,
                    dotTint: attentionTint,
                    badgeCount: (!isCompactToolbar && reviewSummary.itemCount > 0) ? reviewSummary.itemCount : nil,
                    help: ReaderWorkspaceCopy.reviewButtonHelp(
                        isActive: capabilities.isReviewInspectorVisible,
                        summary: reviewSummary
                    ),
                    accessibilityLabel: ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: reviewSummary),
                    accessibilityHint: "Show or hide private notes, shared comments, and revision approval",
                    colors: colors
                ) {
                    if store.showOutline && store.selectedInspectorTab == .review {
                        store.showOutline = false
                    } else {
                        store.selectedInspectorTab = .review
                        store.showOutline = true
                    }
                }
                .accessibilityIdentifier("reader.toolbar.reviewButton")

                toolbarIconButton(
                    systemImage: store.isDistractionFree
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right",
                    isActive: store.isDistractionFree,
                    isToggle: true,
                    isDisabled: false,
                    help: store.isDistractionFree ? "Exit Distraction-Free Mode (⇧⌘F)" : "Distraction-Free Mode (⇧⌘F)",
                    accessibilityLabel: store.isDistractionFree ? "Exit Distraction-Free Mode" : "Distraction-Free Mode",
                    accessibilityHint: "Hide navigation panes for focused reading",
                    colors: colors
                ) {
                    store.isDistractionFree.toggle()
                }

                toolbarIconButton(
                    systemImage: "paintpalette",
                    isActive: store.isAppearanceSettingsVisible,
                    isToggle: true,
                    isDisabled: false,
                    help: "Appearance & Themes (⌘,)",
                    accessibilityLabel: "Appearance and Themes",
                    accessibilityHint: "Open theme and typography preferences",
                    colors: colors
                ) {
                    store.requestsAppearanceSettings = true
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(colors.windowBackground.swiftUIColor)
    }

    @ViewBuilder
    private func breadcrumb(
        colors: ThemePaletteColors,
        capabilities: ReaderWorkspaceCapabilities,
        isCompactToolbar: Bool
    ) -> some View {
        if let docID = store.currentDocumentID {
            let libraryName = currentLibrary?.displayName ?? "Library"

            HStack(spacing: 6) {
                Text(libraryName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)

                if capabilities.shouldDisplayEditorPane {
                    Text("Editing Markdown")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                } else {
                    Text(docID.relativePath)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.head)

                    if isViewingIsolatedHTML {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text(isCompactToolbar ? previewStatus : "Isolated HTML · \(previewStatus)")
                                .font(.system(size: 10, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            Capsule()
                                .fill(colors.accent.swiftUIColor.opacity(0.14))
                        )
                        .overlay(
                            Capsule()
                                .stroke(colors.accent.swiftUIColor.opacity(0.35), lineWidth: 1)
                        )
                        .fixedSize()
                        .help(previewHelp)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Document path: \(libraryName), \(docID.relativePath)")
            .accessibilityValue(isViewingIsolatedHTML ? previewHelp : "")
        } else {
            Text("Reader")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
        }
    }

    private func toolbarActionButton(
        title: String?,
        systemImage: String,
        isActive: Bool,
        isToggle: Bool,
        isDisabled: Bool,
        showsDot: Bool,
        dotTint: Color,
        badgeCount: Int?,
        help: String,
        accessibilityLabel: String,
        accessibilityHint: String,
        colors: ThemePaletteColors,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .medium))

                    if showsDot {
                        Circle()
                            .fill(dotTint)
                            .frame(width: 5, height: 5)
                            .offset(x: 3, y: -2)
                            .accessibilityHidden(true)
                    }
                }

                if let title {
                    Text(title)
                        .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                        .lineLimit(1)
                }

                if let badgeCount {
                    Text("\(badgeCount)")
                        .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(
                                    isActive
                                        ? colors.accent.swiftUIColor.opacity(0.16)
                                        : colors.readerBackground.swiftUIColor.opacity(0.8)
                                )
                        )
                }
            }
            .foregroundStyle(
                isDisabled
                    ? colors.mutedText.swiftUIColor.opacity(0.4)
                    : (isActive ? colors.accent.swiftUIColor : colors.text.swiftUIColor)
            )
            .padding(.horizontal, title == nil ? 0 : 7)
            .frame(minWidth: 26, minHeight: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive ? colors.selection.swiftUIColor : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        isActive ? colors.accent.swiftUIColor.opacity(0.45) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .disabled(isDisabled)
        .help(help)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint)
        .accessibilityValue(isToggle ? (isActive ? "On" : "Off") : "")
        .accessibilityAddTraits((isToggle && isActive) ? .isSelected : [])
    }

    private func toolbarIconButton(
        systemImage: String,
        isActive: Bool,
        isToggle: Bool,
        isDisabled: Bool,
        help: String,
        accessibilityLabel: String,
        accessibilityHint: String,
        colors: ThemePaletteColors,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(
                    isDisabled
                        ? colors.mutedText.swiftUIColor.opacity(0.4)
                        : (isActive ? colors.accent.swiftUIColor : colors.text.swiftUIColor)
                )
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? colors.selection.swiftUIColor : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(
                            isActive ? colors.accent.swiftUIColor.opacity(0.45) : Color.clear,
                            lineWidth: 1
                        )
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(help)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint)
        .accessibilityValue(isToggle ? (isActive ? "On" : "Off") : "")
        .accessibilityAddTraits((isToggle && isActive) ? .isSelected : [])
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
                store.endLivePreview()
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

    private func statusBannerView(banner: StatusBanner, colors: ThemePaletteColors) -> some View {
        let isWarning = (banner.kind == .warning)
        let tint: Color = isWarning ? colors.windowBackground.warningText.swiftUIColor : colors.accent.swiftUIColor

        return HStack(spacing: 10) {
            Image(systemName: isWarning ? "exclamationmark.triangle.fill" : "info.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            Text(banner.message)
                .font(.system(size: 12))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            Button {
                store.dismissBanner()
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

            Text(reason.bannerMessage(for: loaded.format))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)
        }

        let actions = HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([loaded.fileURL])
            } label: {
                Label("Reveal in Finder", systemImage: "finder")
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
            .fixedSize()
            .accessibilityLabel("Reveal in Finder")
            .accessibilityHint("Show this file in Finder without modifying it")

            Button {
                NSWorkspace.shared.open(loaded.fileURL)
            } label: {
                Label("Open in Default App", systemImage: "arrow.up.forward.app")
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

    private func changesSinceLastReadBanner(
        comparison: DocumentChangeComparisonContext,
        colors: ThemePaletteColors
    ) -> some View {
        let isUnreadCurrent = (store.currentDocumentReviewState?.isCurrentRevisionRead == false)
        let isPendingReview = (store.currentDocumentReviewState?.isPendingInInbox == true)

        let message: String = {
            let lead = comparison.detectedWhileOpen
                ? "Updated on disk since your last read (\(comparison.priorRevisionShortLabel) → \(comparison.currentRevisionShortLabel))."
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

            Text(comparison.detectedWhileOpen ? "Updated on disk" : "Changed since last read")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .help(message)
                .accessibilityLabel(message)
        }

        let dismissButton = Button {
            store.currentDocumentComparison = nil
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
                    Label("Compare Changes", systemImage: "doc.text.magnifyingglass")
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

            if isPendingReview {
                Button {
                    store.markCurrentDocumentReviewed()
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
                .help("Mark this revision reviewed in Inbox (does not approve the document)")
                .accessibilityLabel("Mark current revision reviewed in Inbox")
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

    // MARK: - Inline Find Bar

    private func findBar(colors: ThemePaletteColors) -> some View {
        let queryBinding = Binding<String>(
            get: { store.findQuery },
            set: { store.updateFindQuery($0) }
        )

        let matchCounterText: String = {
            if store.findQuery.isEmpty {
                return ""
            }
            if store.findMatches.isEmpty {
                return "No matches"
            }
            return "\(store.currentFindMatchIndex + 1) of \(store.findMatches.count)"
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
                    store.nextFindMatch()
                }
                .accessibilityLabel("Find query")

            if !store.findQuery.isEmpty {
                Button {
                    store.updateFindQuery("")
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
                        store.findMatches.isEmpty
                            ? colors.windowBackground.warningText.swiftUIColor
                            : colors.mutedText.swiftUIColor
                    )
                    .frame(minWidth: 68, alignment: .leading)
                    .accessibilityLabel(matchCounterText)
            }

            Button {
                store.toggleFindCaseSensitive()
            } label: {
                Text("Aa")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(
                        store.findCaseSensitive
                            ? colors.accent.swiftUIColor
                            : colors.mutedText.swiftUIColor
                    )
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(store.findCaseSensitive ? colors.selection.swiftUIColor : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(
                                store.findCaseSensitive
                                    ? colors.accent.swiftUIColor.opacity(0.45)
                                    : colors.border.swiftUIColor,
                                lineWidth: 1
                            )
                    )
            }
            .buttonStyle(.plain)
            .help("Case Sensitive")
            .accessibilityLabel("Case Sensitive")
            .accessibilityValue(store.findCaseSensitive ? "On" : "Off")
            .accessibilityAddTraits(store.findCaseSensitive ? .isSelected : [])

            HStack(spacing: 4) {
                Button {
                    store.previousFindMatch()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            store.findMatches.isEmpty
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
                .disabled(store.findMatches.isEmpty)
                .help("Previous Match (⇧⏎)")
                .accessibilityLabel("Previous Match")

                Button {
                    store.nextFindMatch()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            store.findMatches.isEmpty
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
                .disabled(store.findMatches.isEmpty)
                .help("Next Match (⏎)")
                .accessibilityLabel("Next Match")
            }
        }
        .fixedSize()

        let closeButton = Button {
            store.closeFind()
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
            store.closeFind()
            return .handled
        }
        .onKeyPress(keys: [.return]) { press in
            if press.modifiers.contains(.shift) {
                store.previousFindMatch()
            } else {
                store.nextFindMatch()
            }
            return .handled
        }
    }

    // MARK: - Editor Body

    @ViewBuilder
    private func editorWorkspaceBody(colors: ThemePaletteColors) -> some View {
        if let paneState = store.sourceEditor.paneState {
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
                actions: store.sourceEditor.paneActions
            )
        } else {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("Preparing Markdown editor…")
                    .font(.system(size: 13))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                Button("Return to Reader") {
                    store.sourceEditor.returnToReader()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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
        state: ReviewInspectorState
    ) -> PrivateComposerOpenOutcome {
        guard let document = state.document else {
            return .awaitingSelection
        }
        guard document.canCreatePrivateNote else {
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
        if existingComposer.isExpanded && existingComposer.hasUnsentText {
            return .alreadyOpenWithUnsentDraft
        }

        updated.openComposer(
            for: document.documentID,
            selection: selection,
            audience: .privateNote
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
              intent == .privateNote else {
            return
        }
        if openPrivateNoteComposerIfEligible(
            in: draftSession,
            state: store.documentReview.state
        ) == .awaitingSelection {
            Task { @MainActor [weak store, weak draftSession] in
                guard let store, let draftSession, !store.sourceEditor.isEditing else { return }
                _ = openPrivateNoteComposerIfEligible(
                    in: draftSession,
                    state: store.documentReview.state
                )
            }
        }
    }

    func captureCurrentPassageForReview() {
        guard makeWorkspaceCapabilities().canCapturePassageForReview else { return }
        NeonInkCommands.performAnnotateSelectionInReviewCommand(on: store)
        _ = Self.openPrivateNoteComposerIfEligible(
            in: reviewDraftSession,
            state: store.documentReview.state
        )
    }

    // MARK: - Reader Body

    @ViewBuilder
    private func readerBody(colors: ThemePaletteColors) -> some View {
        if store.currentDocumentID == nil {
            emptyReaderState(colors: colors)
        } else if let loaded = store.loadedDocument {
            switch store.presentationMode {
            case .isolatedHTML:
                if let lib = store.library(for: loaded.id.libraryID) {
                    IsolatedHTMLPreviewView(
                        documentURL: loaded.fileURL,
                        libraryRootURL: lib.rootURL,
                        contentRevision: loaded.contentRevision,
                        themeSnapshot: store.activeThemeSnapshot,
                        passageSelectionController: store.passageSelection,
                        onBlockedNavigation: { message in
                            store.showBanner(message, kind: .warning)
                        },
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
                    selectableReaderBody(loaded: loaded, isSourceMode: true, colors: colors)
                }
            case .richMarkdown:
                selectableReaderBody(loaded: loaded, isSourceMode: false, colors: colors)
            case .source:
                selectableReaderBody(loaded: loaded, isSourceMode: true, colors: colors)
            case .empty:
                emptyReaderState(colors: colors)
            }
        } else if store.isLoadingDocument {
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("Loading document…")
                    .font(.system(size: 13))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 10) {
                Image(systemName: "doc.questionmark")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Unable to load document")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text("The file may have been moved, deleted, or become unreadable.")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        }
    }

    private func selectableReaderBody(
        loaded: LoadedDocument,
        isSourceMode: Bool,
        colors: ThemePaletteColors
    ) -> some View {
        let freshRenderedDocument = isSourceMode ? nil : store.currentRenderedDocument(for: loaded)
        return ZStack(alignment: .topTrailing) {
            SelectableReaderView(
                documentID: loaded.id,
                documentURL: loaded.fileURL,
                renderedDocument: freshRenderedDocument,
                renderedDocumentBinding: isSourceMode ? nil : store.renderedDocumentBinding,
                sourceText: loaded.sourceText,
                sourceRevision: loaded.contentRevision,
                documentFormat: loaded.format,
                isSourceMode: isSourceMode,
                themeSnapshot: store.activeThemeSnapshot,
                findMatches: store.findMatches,
                activeFindMatchIndex: store.currentFindMatchIndex,
                findRevision: store.findRevision,
                scrollTarget: store.pendingScrollTarget,
                scrollRequestRevision: store.scrollRequestRevision,
                passageSelectionController: store.passageSelection,
                mermaidSnapshotService: freshRenderedDocument?.mermaidDiagrams.isEmpty == false
                    ? MermaidReaderController.defaultService(for: store.persistence.fileURL) : nil,
                onContentWidthChange: { width in
                    store.reRenderPreservingAnchor(contentWidth: width)
                },
                onReadingPositionChange: { offset, fraction in
                    store.reportReadingPosition(characterOffset: offset, scrollFraction: fraction)
                },
                onLinkTap: { rawHref in
                    store.handleLinkTap(rawHref: rawHref)
                }
            )

            if store.isRenderingDocument && !isSourceMode && freshRenderedDocument == nil {
                ProgressView("Rendering…")
                    .controlSize(.small)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(colors.windowBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(colors.border.swiftUIColor, lineWidth: 1)
                    )
                    .padding(16)
            }
        }
    }

    private func emptyReaderState(colors: ThemePaletteColors) -> some View {
        VStack(spacing: 20) {
            Spacer()

            VStack(spacing: 8) {
                Image(systemName: "book.pages")
                    .font(.system(size: 38, weight: .ultraLight))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Select a document to read")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text("Choose a note from the list, or jump straight to any file with Quick Open.")
                    .font(.system(size: 13))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }

            VStack(alignment: .leading, spacing: 8) {
                shortcutRow(keys: "⌘K", label: "Quick Open by filename", colors: colors)
                shortcutRow(keys: "⌥⌘F", label: "Full-text search across libraries", colors: colors)
                shortcutRow(keys: "⇧⌘I", label: "Inbox", colors: colors)
                shortcutRow(keys: "⌘F", label: "Find in current document", colors: colors)
                shortcutRow(keys: "⌥⌘E", label: "Edit Markdown document", colors: colors)
                shortcutRow(keys: "⌥⌘R", label: "Review notes & comments", colors: colors)
                shortcutRow(keys: "⌘,", label: "Appearance & Themes", colors: colors)
                shortcutRow(keys: "⇧⌘F", label: "Toggle Distraction-Free Mode", colors: colors)
            }
            .padding(16)
            .frame(width: 310)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(colors.windowBackground.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
            )

            HStack(spacing: 10) {
                Button {
                    store.isQuickOpenPresented = true
                } label: {
                    Label("Quick Open", systemImage: "magnifyingglass")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.windowBackground.swiftUIColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(colors.accent.swiftUIColor)
                        )
                }
                .buttonStyle(.plain)
                .disabled(store.libraries.isEmpty)
                .opacity(store.libraries.isEmpty ? 0.5 : 1)

                Button {
                    store.presentAddLibraryPanel()
                } label: {
                    Label("Add Library", systemImage: "folder.badge.plus")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(colors.windowBackground.swiftUIColor)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(colors.border.swiftUIColor, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
            }

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func shortcutRow(keys: String, label: String, colors: ThemePaletteColors) -> some View {
        HStack(spacing: 12) {
            Text(keys)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .frame(minWidth: 56, alignment: .center)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(colors.codeBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )

            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(colors.mutedText.swiftUIColor)

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label), shortcut \(keys)")
    }

    // MARK: - Right Inspector (Outline + Backlinks + Review)

    private func inspectorPanel(
        colors: ThemePaletteColors,
        reviewSummary summary: ReaderWorkspaceReviewSummary
    ) -> some View {
        let headings = (store.showSourceView ? [] : (store.loadedDocument?.outline ?? []))
        let backlinkCount = store.backlinksCount

        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                inspectorTabButton(
                    tab: .outline,
                    count: headings.count,
                    hasAttention: false,
                    accessibilityLabel: "\(ReaderInspectorTab.outline.displayName), \(headings.count)",
                    colors: colors
                )
                inspectorTabButton(
                    tab: .backlinks,
                    count: backlinkCount,
                    hasAttention: false,
                    accessibilityLabel: "\(ReaderInspectorTab.backlinks.displayName), \(backlinkCount)",
                    colors: colors
                )
                inspectorTabButton(
                    tab: .review,
                    count: summary.itemCount,
                    hasAttention: summary.hasAttentionNeeded,
                    accessibilityLabel: ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: summary),
                    colors: colors
                )
            }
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
                    selectedSourceDocumentID: nil,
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
                    onAction: { action in
                        store.documentReview.send(action)
                    }
                )
            }
        }
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private func inspectorTabButton(
        tab: ReaderInspectorTab,
        count: Int,
        hasAttention: Bool,
        accessibilityLabel: String,
        colors: ThemePaletteColors
    ) -> some View {
        let isSelected = (store.selectedInspectorTab == tab)

        return Button {
            store.selectedInspectorTab = tab
            if tab == .backlinks {
                store.refreshBacklinksForCurrentDocument()
            }
        } label: {
            HStack(spacing: 4) {
                Text(tab.displayName)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.9)

                Text("\(count)")
                    .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                    .foregroundStyle(
                        hasAttention
                            ? colors.windowBackground.warningText.swiftUIColor
                            : (isSelected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    )
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(
                        Capsule()
                            .fill(
                                hasAttention
                                    ? colors.windowBackground.warningText.swiftUIColor.opacity(0.16)
                                    : (
                                        isSelected
                                            ? colors.accent.swiftUIColor.opacity(0.16)
                                            : colors.windowBackground.swiftUIColor.opacity(0.7)
                                    )
                            )
                    )
                    .fixedSize()
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isSelected ? colors.selection.swiftUIColor : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        isSelected ? colors.accent.swiftUIColor.opacity(0.45) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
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
                Text(store.showSourceView ? "Outline hidden in source view" : "No headings")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .multilineTextAlignment(.center)
                Text(
                    store.showSourceView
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
        }
    }
}
