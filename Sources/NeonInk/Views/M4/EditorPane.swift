import AppKit
import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI

/// Composable M4 native Markdown source editor pane backed by TextKit 2.
/// All file IO, persistence, draft storage, and conflict detection are owned by
/// the caller's controller and supplied via `state` and `actions`.
public struct EditorPane: View {
    @Binding public var text: String
    @Binding public var selection: EditorSelection
    public let state: EditorPaneState
    public let themeSnapshot: ResolvedThemeSnapshot
    public let actions: EditorPaneActions
    private let previewDocument: LivePreviewDocument?
    private let onOpenLink: ((String) -> Void)?
    private let controller: AppEditorController?
    private let standalone: Bool
    @State private var focusedStandalone = false

    @State private var pendingCommand: EditorCommandRequest?
    @State private var nextCommandID: Int = 1
    @State private var isRecoverDraftConfirmationPresented = false
    @State private var isDiscardDraftConfirmationPresented = false
    @State private var undoController = EditorUndoController()
    @State private var modelHint = EditorModelHint()

    public init(
        text: Binding<String>,
        selection: Binding<EditorSelection>,
        state: EditorPaneState,
        themeSnapshot: ResolvedThemeSnapshot,
        actions: EditorPaneActions,
        previewDocument: LivePreviewDocument? = nil,
        onOpenLink: ((String) -> Void)? = nil,
        controller: AppEditorController? = nil,
        standalone: Bool = false
    ) {
        self._text = text
        self._selection = selection
        self.state = state
        self.themeSnapshot = themeSnapshot
        self.actions = actions
        self.previewDocument = previewDocument
        self.onOpenLink = onOpenLink
        self.controller = controller
        self.standalone = standalone
    }

    private var initialFocus: ((MarkdownSourceTextView) -> Void)? {
        if standalone {
            guard !focusedStandalone else { return nil }
            return { view in
                guard !focusedStandalone, let window = view.window,
                      window.makeFirstResponder(view), window.firstResponder === view else { return }
                focusedStandalone = true
                view.scrollRangeToVisible(view.selectedRange())
            }
        }
        guard let controller, let id = controller.newNoteFocus, controller.session.documentID == id else { return nil }
        return { [weak controller] view in
            guard let controller, controller.newNoteFocus == id, controller.session.documentID == id,
                  let window = view.window, window.makeFirstResponder(view), window.firstResponder === view else { return }
            controller.newNoteFocus = nil
        }
    }

    private var colors: ThemePaletteColors {
        themeSnapshot.colors
    }

    private var receipts: AttachmentReceipts? { controller?.attachmentReceipts }
    private var receipt: AttachmentReceipt? { receipts?.receipt(for: controller?.session.documentID) }

    private var currentSourceUTF16Offset: Int {
        let clamped = selection.clamped(to: text)
        return UTF16TextUtilities.snapToInsertionBoundary(clamped.location, in: text as NSString)
    }

    private struct FoldUpdate: Equatable {
        let document: String
        let revision: Int?
        let live: Bool
    }

    private var foldUpdate: FoldUpdate {
        let folds = controller?.store?.folds
        return FoldUpdate(document: state.documentID, revision: folds?.model == nil ? nil : folds?.modelRevision,
                          live: previewDocument != nil)
    }

    private func syncFolding() {
        guard let view = undoController.textView, let controller, let store = controller.store,
              let id = controller.session.documentID, store.folds.documentID == id,
              view.livePreview != nil, previewDocument != nil else { return }
        if view.folding?.documentID != id {
            view.folding?.detach()
            let limit = LiveLimitNotice(store: store, documentID: id)
            let folding = LiveFolding(view: view, state: store.folds, documentID: id) { limit.show($0) }
            folding.onDetach = { limit.withdraw() }
            view.folding = folding
        }
        view.folding?.sync()
    }

    @ViewBuilder
    private var newNoteName: some View {
        if let store = controller?.store, let title = store.newNoteTitle,
           title.id == controller?.session.documentID, state.isEditable {
            NewNoteNameView(store: store, title: title)
                .id(title.id)
                .frame(maxWidth: themeSnapshot.typography.layoutWidth, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 22)
        }
    }

    public var body: some View {
        VStack(spacing: 0) {
            if state.conflict == nil {
                editorToolbar
                Divider()
            }

            if let draftRecovery = state.draftRecovery {
                if draftRecovery.canRecover || draftRecovery.canDiscard {
                    draftRecoveryBanner(draftRecovery)
                } else {
                    errorBanner(message: draftRecovery.summary)
                }
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let failureMessage = state.saveState.failureMessage {
                errorBanner(message: failureMessage)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let statusMessage = state.statusBannerMessage {
                statusBanner(message: statusMessage)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let conflict = state.conflict {
                EditorConflictView(
                    draftText: $text,
                    selection: $selection,
                    documentID: state.documentID,
                    fileName: state.relativePath.map { ($0 as NSString).lastPathComponent } ?? state.documentTitle,
                    undoResetRevision: state.undoResetRevision,
                    isEditable: state.isEditable,
                    isSaving: state.saveState.isSaving,
                    conflict: conflict,
                    themeSnapshot: themeSnapshot,
                    undoController: undoController,
                    onReturnToReaderShortcut: triggerReturnToReader,
                    onSaveAfterReview: actions.onSaveAfterConflictReview,
                    onUseDiskVersion: actions.onUseDiskVersion
                )
                .environment(\.completionSource, nil)
                .environment(\.suggestionSource, nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                newNoteName
                EditorTextViewBridge(
                    text: $text,
                    selection: $selection,
                    documentID: state.documentID,
                    undoResetRevision: state.undoResetRevision,
                    isEditable: state.isEditable,
                    themeSnapshot: themeSnapshot,
                    previewDocument: previewDocument,
                    onOpenLink: onOpenLink,
                    centerColumnWidth: true,
                    accessibilityLabel: previewDocument == nil
                        ? "Markdown source editor for \(state.documentTitle)"
                        : "Live Preview editor for \(state.documentTitle)",
                    pendingCommand: pendingCommand,
                    initialFocus: initialFocus,
                    undoController: undoController,
                    onCommandHandled: acknowledgeFormattingCommand,
                    onSaveShortcut: triggerStandardSave,
                    onReturnToReaderShortcut: triggerReturnToReader
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear {
                    guard let view = undoController.textView else { return }
                    controller?.readingPosition.attach(view)
                    modelHint.attach(view)
                    if let controller {
                        controller.dictation.attach(view, editor: controller, theme: themeSnapshot)
                        view.attachments = .editor(controller, undo: undoController)
                    } else if standalone {
                        view.attachments = .standalone(view)
                    }
                }
                .task(id: foldUpdate) { syncFolding() }
                .task {
                    // A recovery prompt can keep the newly attached source view read-only.
                    guard standalone else { return }
                    await Task.yield()
                    guard !Task.isCancelled, let view = undoController.textView else { return }
                    view.scrollRangeToVisible(view.selectedRange())
                }
                .onDisappear {
                    modelHint.detach()
                    undoController.textView?.folding?.detach()
                    undoController.textView?.folding = nil
                    undoController.textView?.attachments = nil
                    controller?.dictation.detach(undoController.textView)
                    controller?.readingPosition.detach(undoController.textView)
                }

                if let controller, let store = controller.store, let receipt, receipts?.isExpanded == true {
                    Rectangle()
                        .fill(colors.border.swiftUIColor)
                        .frame(height: 1)
                    AttachmentReceiptCard(receipt: receipt, receipts: controller.attachmentReceipts, colors: colors) {
                        Task { await store.showInFinder(receipt) }
                    }
                }

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)

                statusBar
            }
        }
        .background(colors.readerBackground.swiftUIColor)
        .overlay(alignment: .bottom) {
            if let controller, state.conflict == nil {
                DictationOverlay(voice: controller.dictation, accent: colors.accent.swiftUIColor)
            }
        }
        // Switching to conflict review only removes the inner text view. Leaving
        // the pane entirely must also discard any request retained for retry.
        .onDisappear { controller?.dictation.cancel() }
        .onChange(of: themeSnapshot) { _, theme in
            if state.conflict == nil, let controller, let view = undoController.textView {
                controller.dictation.attach(view, editor: controller, theme: theme)
            }
        }
        .onChange(of: state.isEditable) { _, editable in
            if !editable { controller?.dictation.interrupt() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) { event in
            guard let scroll = event.object as? NSScrollView, scroll === undoController.textView?.enclosingScrollView else { return }
            controller?.readingPosition.flush()
            modelHint.refresh()
        }
        .onChange(of: controller?.findRequest) { _, request in
            guard let request, let view = undoController.textView, state.conflict == nil else { return }
            let sender = NSMenuItem()
            sender.tag = Int(request.action.rawValue)
            view.performFindPanelAction(sender)
        }
        .onChange(of: state.documentID) { _, newDocumentID in
            controller?.dictation.cancel()
            pendingCommand = nil
            modelHint.reset()
            undoController.resetIfNeeded(
                documentID: newDocumentID,
                undoResetRevision: state.undoResetRevision,
                text: text,
                selection: selection
            )
        }
        .onChange(of: state.undoResetRevision) { _, newRevision in
            controller?.dictation.interrupt()
            pendingCommand = nil
            undoController.resetIfNeeded(
                documentID: state.documentID,
                undoResetRevision: newRevision,
                text: text,
                selection: selection
            )
        }
        .onChange(of: state.conflict != nil) { _, _ in
            pendingCommand = nil
        }
        .confirmationDialog(
            "Restore unsaved changes?",
            isPresented: $isRecoverDraftConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Restore Changes") {
                actions.onRecoverDraft?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This replaces the text in the editor. Your file stays unchanged until you make another edit or choose Save.")
        }
        .confirmationDialog(
            "Discard unsaved changes?",
            isPresented: $isDiscardDraftConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Discard Changes", role: .destructive) {
                actions.onDiscardDraft?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your unsaved changes will be permanently deleted. Your file on disk will stay unchanged.")
        }
    }

    // MARK: - Top Editor Toolbar

    /// Measuring all three formatting groups with ViewThatFits on every
    /// cursor/status update dominated workspace layout. Size the toolbar once
    /// from the available column and construct only the controls it displays.
    private var editorToolbar: some View {
        GeometryReader { proxy in
            toolbarRow(width: proxy.size.width, showsResearch: offersResearch, undoController: undoController)
                .frame(maxHeight: .infinity)
        }
        .frame(height: 38)
        .background(colors.windowBackground.swiftUIColor)
        .environment(\.colorScheme, themeSnapshot.isDarkSurface ? .dark : .light)
    }

    private var offersResearch: Bool {
        guard let store = controller?.store else { return false }
        return store.passageResearch == nil && store.canResearchSelection
    }

    /// Everything in this row has a fixed size, so each breakpoint leaves room for Research
    /// whether or not text is selected. Selecting text must not rearrange the row or push out Save.
    func toolbarRow(width: CGFloat, showsResearch: Bool, undoController: EditorUndoController) -> some View {
        let controlsWidth = width - (standalone ? 80 : 0)
        let compact = controlsWidth < 220
        let tagTarget = controller.flatMap { controller -> DocumentID? in
            guard !standalone, let id = controller.session.documentID, controller.store?.canTag(id) == true else { return nil }
            return id
        }
        let showsTag = tagTarget != nil && controlsWidth >= 490
        let reserved = showsTag ? (controlsWidth >= 600 ? 90.0 : 40.0) : 0.0
        let remaining = controlsWidth - reserved
        let formattingWidth = state.savesAutomatically || remaining >= 480 ? remaining : min(remaining, 444)
        // The progress label takes Research’s place during a manual save.
        let showsResearch = showsResearch && (state.savesAutomatically || !state.saveState.isSaving)
        return HStack(spacing: compact ? 4 : 8) {
            if standalone {
                Button("Read", systemImage: "book") { triggerReturnToReader() }
                    .labelStyle(.titleAndIcon)
                    .fixedSize()
                    .disabled(!state.canReturnToReader)
                    .help("Return to Reader (⌥⌘E)")
                Divider().frame(height: 15)
            }
            MarkdownFormattingControls(width: formattingWidth, isEditable: state.isEditable,
                                       colors: colors, undoController: undoController,
                                       addTag: showsTag ? nil : tagTarget.map { id in { controller?.store?.presentTagPicker(for: id) } },
                                       dispatchFormattingCommand: dispatchFormattingCommand)
            if showsTag, let tagTarget, let store = controller?.store {
                EditorAddTagButton(id: tagTarget, store: store, colors: colors, hasRoomForTitle: controlsWidth >= 600)
                    .disabled(!state.isEditable)
                    .id(tagTarget)
            }
            Spacer(minLength: 0)
            if showsResearch {
                ResearchSelectionButton(colors: colors) { controller?.store?.researchSelection() }
                    .labelStyle(ResearchSelectionButton.style(width: controlsWidth, savesAutomatically: state.savesAutomatically))
            }
            if state.savesAutomatically {
                let status = state.autosaveStatus
                Text(status.label)
                    .font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1).fixedSize()
                    .help(status.help)
                    .accessibilityLabel(status.spoken)
            } else {
                if controlsWidth >= 425 { saveStatePill }
                primaryActionButtons.labelStyle(.titleAndIcon)
            }
        }
        .controlSize(.small)
        .labelStyle(.iconOnly)
        .padding(.horizontal, compact ? 4 : 12)
    }

    private var primaryActionButtons: some View {
        Button {
            triggerStandardSave()
        } label: {
            if state.saveState.isSaving {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Saving…")
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                }
            } else {
                Label("Save", systemImage: "square.and.arrow.down")
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
            }
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .tint(colors.accent.swiftUIColor)
        .fixedSize()
        .disabled(!state.isStandardSaveEnabled)
        .keyboardShortcut("s", modifiers: .command)
        .help("Write your changes to the Markdown file (⌘S)")
        .accessibilityIdentifier("editor.toolbar.saveButton")
        .accessibilityLabel("Save")
        .accessibilityHint("Save the Markdown document to disk")
    }

    private var saveStatePill: some View {
        let tint: Color = {
            switch state.saveState {
            case .clean, .saved:
                return colors.mutedText.swiftUIColor
            case .dirty:
                return colors.accent.swiftUIColor
            case .saving:
                return colors.accent.swiftUIColor
            case .failed:
                return .red
            case .conflict:
                return .orange
            }
        }()

        let showsDot = switch state.saveState {
        case .dirty, .failed, .conflict: true
        case .clean, .saving, .saved: false
        }

        return HStack(spacing: 4) {
            if showsDot {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }
            Text(state.saveState.statusLabel)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(themeSnapshot.isDarkSurface ? 0.16 : 0.11))
        )
        .fixedSize()
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Document status: \(state.saveState.statusLabel)")
    }
}

/// Appears in the space beside the save status, so selecting text never moves the page
/// or the formatting controls.
struct ResearchSelectionButton: View {
    let colors: ThemePaletteColors
    let action: () -> Void

    struct Style: LabelStyle {
        let showsTitle: Bool
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 4) {
                configuration.icon
                if showsTitle { configuration.title.lineLimit(1) }
            }
        }
    }

    /// Keep the save status visible. The Save button and its label need more room than “Saved”.
    static func style(width: CGFloat, savesAutomatically: Bool) -> Style {
        Style(showsTitle: width >= (savesAutomatically ? 350 : 600))
    }

    var body: some View {
        Button(action: action) {
            Label("Research", systemImage: PassageResearch.symbol)
                .font(.system(size: 11.5, weight: .medium))
                .frame(height: 24)
                .padding(.horizontal, 7)
        }
        .buttonStyle(EditorChromeButtonStyle.tinted(tint: colors.accent.swiftUIColor))
        .fixedSize()
        .help("Research Selection (⌃⌘R)")
        .accessibilityLabel("Research Selection")
        .accessibilityHint("Opens a search you can edit. Nothing is sent until you choose Search with Exa.")
        .accessibilityIdentifier("editor.toolbar.researchButton")
    }
}

private struct EditorAddTagButton: View {
    let id: DocumentID
    let store: AppStore
    let colors: ThemePaletteColors
    let hasRoomForTitle: Bool
    @State private var tagRequest: NoteTagRequest?
    @AppStorage(NoteTagRequest.learnedKey) private var learnedTags = false

    var body: some View {
        let showTitle = hasRoomForTitle && !learnedTags
        Button {
            tagRequest = NoteTagRequest(id, in: store)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "tag")
                if showTitle { Text("Add tag") }
            }
            .font(.system(size: 11.5, weight: .medium))
            .frame(width: showTitle ? 78 : 26, height: 24)
        }
        .buttonStyle(EditorChromeButtonStyle.neutral(colors: colors, fillOpacity: 0.6))
        .help("Add a tag to this note, or type # as you write.")
        .accessibilityLabel("Add tag to \(id.fileName)")
        .accessibilityIdentifier("editor.toolbar.addTag")
        .popover(item: $tagRequest, arrowEdge: .bottom) { request in
            NoteTagPicker(store: store, request: request) {
                tagRequest = nil
                if let editor = store.sourceEditor.readingPosition.view, store.sourceEditor.session.documentID == id {
                    editor.window?.makeFirstResponder(editor)
                }
            }
        }
    }
}

struct MarkdownFormattingControls: View {
    let width: CGFloat
    let isEditable: Bool
    let colors: ThemePaletteColors
    let undoController: EditorUndoController
    var addTag: (() -> Void)?
    let dispatchFormattingCommand: (EditorMarkdownCommand) -> Void

    var body: some View {
        if width >= 305 {
            Button("Undo", systemImage: "arrow.uturn.backward") { undoController.undoManager.undo() }
                .disabled(!isEditable || !undoController.undoManager.canUndo)
                .help("Undo (⌘Z)")
            Button("Redo", systemImage: "arrow.uturn.forward") { undoController.undoManager.redo() }
                .disabled(!isEditable || !undoController.undoManager.canRedo)
                .help("Redo (⇧⌘Z)")
            Divider().frame(height: 15)
        }
        if width >= 510 { formattingControlGroup }
        else if width >= 445 { condensedFormattingControlGroup }
        else { allFormattingMenu }
    }

    private var formattingControlGroup: some View {
        HStack(spacing: 3) {
            boldAndItalicButtons
            formatButton(
                systemImage: "chevron.left.forwardslash.chevron.right",
                command: .inlineCode,
                label: "Inline Code",
                hint: "Wrap or unwrap selection as Markdown inline code"
            )
            formatButton(
                systemImage: "link",
                command: .link,
                label: "Insert Link",
                hint: "Format selection as a Markdown link"
            )

            Menu {
                headingMenuItems
            } label: {
                menuPill {
                    HStack(spacing: 3) {
                        Text("H")
                            .font(.system(size: 11.5, weight: .bold, design: .serif))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .semibold))
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!isEditable)
            .help("Heading Level (⌥⌘1–⌥⌘6, ⌥⌘0 to clear)")
            .accessibilityIdentifier("editor.toolbar.headingMenu")
            .accessibilityLabel("Heading Level")
            .accessibilityHint("Choose a Markdown heading level from 1 to 6 or return to plain paragraph")
        }
    }

    private var condensedFormattingControlGroup: some View {
        HStack(spacing: 3) {
            boldAndItalicButtons

            Menu {
                codeLinkAndHeadingMenuItems
            } label: {
                formatMenuPillLabel(includeIcon: false)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!isEditable)
            .help("Inline code, link, and heading formatting")
            .accessibilityIdentifier("editor.toolbar.formatMenu")
            .accessibilityLabel("More Markdown Formatting")
            .accessibilityHint("Insert inline code, insert a link, or choose a Markdown heading level")
        }
    }

    private var allFormattingMenu: some View {
        Menu {
            Button("Bold   ⌘B") {
                dispatchFormattingCommand(.bold)
            }
            Button("Italic   ⌘I") {
                dispatchFormattingCommand(.italic)
            }
            codeLinkAndHeadingMenuItems
        } label: {
            formatMenuPillLabel(includeIcon: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!isEditable)
        .help("Markdown formatting controls")
        .accessibilityIdentifier("editor.toolbar.formatMenu")
        .accessibilityLabel("Markdown Formatting")
        .accessibilityHint("Apply bold, italic, inline code, link, or heading formatting")
    }

    @ViewBuilder
    private var boldAndItalicButtons: some View {
        formatButton(
            systemImage: "bold",
            command: .bold,
            label: "Bold",
            hint: "Wrap or unwrap selection as Markdown bold"
        )
        formatButton(
            systemImage: "italic",
            command: .italic,
            label: "Italic",
            hint: "Wrap or unwrap selection as Markdown italic"
        )
    }

    @ViewBuilder
    private var codeLinkAndHeadingMenuItems: some View {
        Button("Inline Code   ⌘E") {
            dispatchFormattingCommand(.inlineCode)
        }
        Button("Insert Link   ⇧⌘K") {
            dispatchFormattingCommand(.link)
        }
        if let addTag { Button("Add Tag…", systemImage: "tag", action: addTag) }
        Divider()
        headingMenuItems
    }

    @ViewBuilder
    private var headingMenuItems: some View {
        ForEach(1...6, id: \.self) { level in
            Button("Heading \(level)   ⌥⌘\(level)") {
                dispatchFormattingCommand(.heading(level: level))
            }
        }
        Divider()
        Button("Plain Paragraph   ⌥⌘0") {
            dispatchFormattingCommand(.clearHeading)
        }
    }

    private func formatMenuPillLabel(includeIcon: Bool) -> some View {
        menuPill {
            HStack(spacing: 4) {
                if includeIcon {
                    Image(systemName: "textformat")
                        .font(.system(size: 11, weight: .medium))
                }
                Text("Format")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
        }
    }

    private func menuPill(@ViewBuilder content: () -> some View) -> some View {
        content()
            .foregroundStyle(
                isEditable
                    ? colors.text.swiftUIColor
                    : colors.mutedText.swiftUIColor.opacity(0.45)
            )
            .frame(height: 24)
            .padding(.horizontal, 7)
            .editorChromeSurface(
                fill: colors.readerBackground.swiftUIColor.opacity(0.6),
                border: colors.border.swiftUIColor
            )
    }

    private func formatButton(
        systemImage: String,
        command: EditorMarkdownCommand,
        label: String,
        hint: String
    ) -> some View {
        Button {
            dispatchFormattingCommand(command)
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .frame(width: 26, height: 24)
        }
        .buttonStyle(EditorChromeButtonStyle.neutral(colors: colors, fillOpacity: 0.6))
        .disabled(!isEditable)
        .help("\(label) (\(command.shortcutDisplayLabel))")
        .accessibilityLabel(label)
        .accessibilityHint("\(hint). Shortcut \(command.shortcutDisplayLabel)")
    }
}

extension EditorPane {
    // MARK: - Contextual Banners

    private func draftRecoveryBanner(_ recovery: EditorDraftRecoveryState) -> some View {
        let showsDiscard = recovery.canDiscard && actions.onDiscardDraft != nil
        let showsRecover = recovery.canRecover && actions.onRecoverDraft != nil

        return AdaptiveRecoveryBannerLayout(
            horizontalPadding: EditorPaneLayout.bannerHorizontalPadding
        ) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    draftRecoveryHeader(recovery)

                    Text(recovery.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if showsDiscard || showsRecover {
                AdaptiveActionRowLayout(horizontalSpacing: 8, verticalSpacing: 6) {
                    if showsDiscard {
                        Button(role: .destructive) {
                            isDiscardDraftConfirmationPresented = true
                        } label: {
                            Text("Discard Changes…")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.red)
                        .fixedSize()
                        .accessibilityIdentifier("editor.recovery.discardButton")
                        .accessibilityHint("Asks for confirmation before permanently discarding your unsaved changes")
                    }

                    if showsRecover {
                        Button {
                            isRecoverDraftConfirmationPresented = true
                        } label: {
                            Text("Restore Changes…")
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(colors.accent.swiftUIColor)
                        .fixedSize()
                        .accessibilityIdentifier("editor.recovery.recoverButton")
                        .accessibilityHint("Asks for confirmation before loading your unsaved changes into the editor")
                    }
                }
            }
        }
        .padding(.horizontal, EditorPaneLayout.bannerHorizontalPadding)
        .padding(.vertical, 9)
        .background(colors.accent.swiftUIColor.opacity(themeSnapshot.isDarkSurface ? 0.14 : 0.09))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.recovery.banner")
    }

    @ViewBuilder
    private func draftRecoveryHeader(_ recovery: EditorDraftRecoveryState) -> some View {
        if let savedAt = recovery.draftSavedAt {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text("Unsaved changes")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .fixedSize()

                    Text("·")
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)

                    Text(savedAt, style: .relative)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                        .fixedSize()
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Unsaved changes")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .fixedSize(horizontal: false, vertical: true)

                    Text(savedAt, style: .relative)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                }
            }
        } else {
            Text("Unsaved changes")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The split view measures its minimum size at zero width. A vertically fixed
    /// message would reserve one line per character and push the toolbar offscreen.
    private func errorBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.red)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, EditorPaneLayout.bannerHorizontalPadding)
        .padding(.vertical, 8)
        .background(Color.red.opacity(themeSnapshot.isDarkSurface ? 0.16 : 0.10))
    }

    private func statusBanner(message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(colors.text.swiftUIColor)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let onDismiss = actions.onDismissStatusMessage {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .accessibilityLabel("Dismiss editor message")
            }
        }
        .padding(.horizontal, EditorPaneLayout.bannerHorizontalPadding)
        .padding(.vertical, 7)
        .background(colors.accent.swiftUIColor.opacity(themeSnapshot.isDarkSurface ? 0.12 : 0.08))
    }

    // MARK: - Bottom Status Bar

    private var statusBar: some View {
        let metrics = undoController.lineIndexCache.cursorMetrics(for: text, selection: selection)

        return EditorStatusRow {
            statusBarMetrics(metrics: metrics)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(state.spokenPosition(metrics))
        } accessories: {
            EditorStatusAccessories(hint: modelHint, receipt: receipt, receipts: receipts, colors: colors)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(colors.windowBackground.swiftUIColor)
    }

    private func statusBarMetrics(metrics: EditorCursorMetrics) -> some View {
        HStack(spacing: 10) {
            Text("Ln \(metrics.line), Col \(metrics.column)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)

            if metrics.selectedCharacterCount > 0 {
                Text("(\(metrics.selectedCharacterCount) selected)")
                    .font(.system(size: 11))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
            }

            if let lineEnding = state.visibleLineEnding {
                Text("·")
                    .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.6))
                    .accessibilityHidden(true)
                Text(lineEnding)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
            }
        }
    }

    // MARK: - Action Dispatch

    private func dispatchFormattingCommand(_ command: EditorMarkdownCommand) {
        guard state.isEditable else { return }
        let request = EditorCommandRequest(id: nextCommandID, command: command)
        nextCommandID += 1
        pendingCommand = request
    }

    private func acknowledgeFormattingCommand(_ commandID: Int) {
        if pendingCommand?.id == commandID {
            pendingCommand = nil
        }
    }

    private func triggerStandardSave() {
        // Never allow ordinary Cmd+S to overwrite an active conflict.
        guard state.isStandardSaveEnabled else { return }
        actions.onSave()
    }

    private func triggerReturnToReader() {
        guard state.canReturnToReader else { return }
        actions.onReturnToReader(currentSourceUTF16Offset)
    }
}
