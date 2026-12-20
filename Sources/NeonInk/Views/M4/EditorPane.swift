import Foundation
import NeonInkCore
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

    @State private var pendingCommand: EditorCommandRequest?
    @State private var nextCommandID: Int = 1
    @State private var isRecoverDraftConfirmationPresented = false
    @State private var isDiscardDraftConfirmationPresented = false
    @State private var lineIndexCache = EditorLineIndexCache()
    @State private var undoController = EditorUndoController()

    public init(
        text: Binding<String>,
        selection: Binding<EditorSelection>,
        state: EditorPaneState,
        themeSnapshot: ResolvedThemeSnapshot,
        actions: EditorPaneActions
    ) {
        self._text = text
        self._selection = selection
        self.state = state
        self.themeSnapshot = themeSnapshot
        self.actions = actions
    }

    private var colors: ThemePaletteColors {
        themeSnapshot.colors
    }

    private var currentSourceUTF16Offset: Int {
        let clamped = selection.clamped(to: text)
        return UTF16TextUtilities.snapToInsertionBoundary(clamped.location, in: text as NSString)
    }

    public var body: some View {
        VStack(spacing: 0) {
            editorToolbar

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if let draftRecovery = state.draftRecovery {
                draftRecoveryBanner(draftRecovery)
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

            if let statusMessage = state.statusMessage, !statusMessage.isEmpty {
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
                    undoResetRevision: state.undoResetRevision,
                    isEditable: state.isEditable,
                    isSaving: state.saveState.isSaving,
                    conflict: conflict,
                    themeSnapshot: themeSnapshot,
                    pendingCommand: pendingCommand,
                    undoController: undoController,
                    onCommandHandled: acknowledgeFormattingCommand,
                    onReturnToReaderShortcut: triggerReturnToReader,
                    onSaveAfterReview: actions.onSaveAfterConflictReview,
                    onUseDiskVersion: actions.onUseDiskVersion
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EditorTextViewBridge(
                    text: $text,
                    selection: $selection,
                    documentID: state.documentID,
                    undoResetRevision: state.undoResetRevision,
                    isEditable: state.isEditable,
                    themeSnapshot: themeSnapshot,
                    centerColumnWidth: true,
                    accessibilityLabel: "Markdown source editor for \(state.documentTitle)",
                    pendingCommand: pendingCommand,
                    undoController: undoController,
                    onCommandHandled: acknowledgeFormattingCommand,
                    onSaveShortcut: triggerStandardSave,
                    onReturnToReaderShortcut: triggerReturnToReader
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)

                statusBar
            }
        }
        .background(colors.readerBackground.swiftUIColor)
        .onChange(of: state.documentID) { _, newDocumentID in
            pendingCommand = nil
            undoController.resetIfNeeded(
                documentID: newDocumentID,
                undoResetRevision: state.undoResetRevision,
                text: text,
                selection: selection
            )
        }
        .onChange(of: state.undoResetRevision) { _, newRevision in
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
            "Recover saved draft?",
            isPresented: $isRecoverDraftConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Recover Draft") {
                actions.onRecoverDraft?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your current editor text will be replaced with the saved draft. Nothing will be written to disk until you save.")
        }
        .confirmationDialog(
            "Discard saved draft?",
            isPresented: $isDiscardDraftConfirmationPresented,
            titleVisibility: .visible
        ) {
            Button("Discard Draft", role: .destructive) {
                actions.onDiscardDraft?()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The saved draft will be permanently removed. Your file on disk will stay unchanged.")
        }
    }

    // MARK: - Top Editor Toolbar

    private var editorToolbar: some View {
        EditorToolbarLayout(
            horizontalPadding: EditorPaneLayout.toolbarHorizontalPadding
        ) {
            documentIdentityBlock

            adaptiveFormattingControls

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .accessibilityHidden(true)

            primaryActionButtons
        }
        .padding(.horizontal, EditorPaneLayout.toolbarHorizontalPadding)
        .padding(.vertical, 8)
        .background(colors.windowBackground.swiftUIColor)
    }

    private var documentIdentityBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            AdaptiveTitleAndPillLayout(
                horizontalSpacing: 6,
                verticalSpacing: 3,
                minInlineTitleWidth: EditorPaneLayout.minimumInlineTitleWidth
            ) {
                Text(state.documentTitle)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                saveStatePill
                    .fixedSize()
            }

            if let relativePath = state.relativePath, !relativePath.isEmpty {
                Text(relativePath)
                    .font(.system(size: 10.5))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var primaryActionButtons: some View {
        AdaptiveActionRowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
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
            .help(
                state.conflict != nil
                    ? "Review the disk conflict below before saving"
                    : "Save changes (⌘S)"
            )
            .accessibilityIdentifier("editor.toolbar.saveButton")
            .accessibilityLabel("Save")
            .accessibilityHint(
                state.conflict != nil
                    ? "Disabled while a disk conflict requires review"
                    : "Save the Markdown document to disk"
            )

            Button {
                triggerReturnToReader()
            } label: {
                Label("Reader", systemImage: "book")
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
            .disabled(!state.canReturnToReader)
            .keyboardShortcut(.return, modifiers: .command)
            .help("Return to the rendered paragraph at your cursor (⌘⏎)")
            .accessibilityIdentifier("editor.toolbar.returnToReaderButton")
            .accessibilityLabel("Return to Reader")
            .accessibilityHint("Switch back to the rendered document at the current paragraph")
        }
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

        let dotFill: Color? = {
            switch state.saveState {
            case .dirty: return colors.accent.swiftUIColor
            case .failed: return .red
            case .conflict: return .orange
            case .clean, .saving, .saved: return nil
            }
        }()

        return HStack(spacing: 4) {
            if let dotFill {
                Circle()
                    .fill(dotFill)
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

    private var adaptiveFormattingControls: some View {
        ViewThatFits(in: .horizontal) {
            formattingControlGroup
                .fixedSize()

            condensedFormattingControlGroup
                .fixedSize()

            allFormattingMenu
                .fixedSize()
        }
    }

    private var formattingControlGroup: some View {
        HStack(spacing: 3) {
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
                HStack(spacing: 3) {
                    Text("H")
                        .font(.system(size: 11.5, weight: .bold, design: .serif))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(
                    state.isEditable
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
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!state.isEditable)
            .help("Heading Level (⌥⌘1–⌥⌘6, ⌥⌘0 to clear)")
            .accessibilityIdentifier("editor.toolbar.headingMenu")
            .accessibilityLabel("Heading Level")
            .accessibilityHint("Choose a Markdown heading level from 1 to 6 or return to plain paragraph")
        }
    }

    private var condensedFormattingControlGroup: some View {
        HStack(spacing: 3) {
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

            Menu {
                Button("Inline Code   ⌘E") {
                    dispatchFormattingCommand(.inlineCode)
                }
                Button("Insert Link   ⇧⌘K") {
                    dispatchFormattingCommand(.link)
                }
                Divider()
                headingMenuItems
            } label: {
                formatMenuPillLabel(includeIcon: false)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(!state.isEditable)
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
            Button("Inline Code   ⌘E") {
                dispatchFormattingCommand(.inlineCode)
            }
            Button("Insert Link   ⇧⌘K") {
                dispatchFormattingCommand(.link)
            }
            Divider()
            headingMenuItems
        } label: {
            formatMenuPillLabel(includeIcon: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!state.isEditable)
        .help("Markdown formatting controls")
        .accessibilityIdentifier("editor.toolbar.formatMenu")
        .accessibilityLabel("Markdown Formatting")
        .accessibilityHint("Apply bold, italic, inline code, link, or heading formatting")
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
        .foregroundStyle(
            state.isEditable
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
        .disabled(!state.isEditable)
        .help("\(label) (\(command.shortcutDisplayLabel))")
        .accessibilityLabel(label)
        .accessibilityHint("\(hint). Shortcut \(command.shortcutDisplayLabel)")
    }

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
                            Text("Discard Draft…")
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(.red)
                        .fixedSize()
                        .accessibilityIdentifier("editor.recovery.discardButton")
                        .accessibilityHint("Asks for confirmation before permanently discarding the saved draft")
                    }

                    if showsRecover {
                        Button {
                            isRecoverDraftConfirmationPresented = true
                        } label: {
                            Text("Recover Draft…")
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(colors.accent.swiftUIColor)
                        .fixedSize()
                        .accessibilityIdentifier("editor.recovery.recoverButton")
                        .accessibilityHint("Asks for confirmation before loading the saved draft into the editor")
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
                    Text("Recoverable draft available")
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
                    Text("Recoverable draft available")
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
            Text("Recoverable draft available")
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
        let metrics = lineIndexCache.cursorMetrics(for: text, selection: selection)

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                statusBarMetrics(metrics: metrics, compactSelection: false, itemSpacing: 12)
                    .fixedSize()

                Spacer(minLength: 8)

                statusBarKeyHints(spacing: 10)
                    .fixedSize()
            }

            HStack(spacing: 6) {
                statusBarMetrics(metrics: metrics, compactSelection: true, itemSpacing: 6)
                    .fixedSize()

                Spacer(minLength: 6)

                statusBarKeyHints(spacing: 6)
                    .fixedSize()
            }

            VStack(alignment: .leading, spacing: 4) {
                statusBarMetrics(metrics: metrics, compactSelection: true, itemSpacing: 6)

                AdaptiveActionRowLayout(horizontalSpacing: 8, verticalSpacing: 4) {
                    statusKeyHint(key: "⌘S", label: "Save")
                        .fixedSize()
                    statusKeyHint(key: "⌘⏎", label: "Reader")
                        .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(colors.windowBackground.swiftUIColor)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "Line \(metrics.line), Column \(metrics.column)"
                + (metrics.selectedCharacterCount > 0 ? ", \(metrics.selectedCharacterCount) characters selected" : "")
        )
    }

    private func statusBarMetrics(
        metrics: EditorCursorMetrics,
        compactSelection: Bool,
        itemSpacing: CGFloat
    ) -> some View {
        HStack(spacing: itemSpacing) {
            Text("Ln \(metrics.line), Col \(metrics.column)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)

            if metrics.selectedCharacterCount > 0 {
                Text(
                    compactSelection
                        ? "(\(metrics.selectedCharacterCount) sel)"
                        : "(\(metrics.selectedCharacterCount) selected)"
                )
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
            }

            if let lineEnding = state.lineEndingDisplayLabel, !lineEnding.isEmpty {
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

    private func statusBarKeyHints(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            statusKeyHint(key: "⌘S", label: "Save")
            statusKeyHint(key: "⌘⏎", label: "Reader")
        }
    }

    private func statusKeyHint(key: String, label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .editorChromeSurface(
                    fill: colors.readerBackground.swiftUIColor,
                    border: colors.border.swiftUIColor,
                    cornerRadius: 3
                )
            Text(label)
                .font(.system(size: 10.5))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .fixedSize()
        }
        .fixedSize()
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
