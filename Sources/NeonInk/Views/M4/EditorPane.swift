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

    private var isDarkSurface: Bool {
        themeSnapshot.theme.appearance == .dark || colors.readerBackground.relativeLuminance < 0.35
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
                .fill(tint.opacity(isDarkSurface ? 0.16 : 0.11))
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
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(colors.readerBackground.swiftUIColor.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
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
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(colors.readerBackground.swiftUIColor.opacity(0.6))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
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
                .foregroundStyle(
                    state.isEditable
                        ? colors.text.swiftUIColor
                        : colors.mutedText.swiftUIColor.opacity(0.45)
                )
                .frame(width: 26, height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(colors.readerBackground.swiftUIColor.opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
        .background(colors.accent.swiftUIColor.opacity(isDarkSurface ? 0.14 : 0.09))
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
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, EditorPaneLayout.bannerHorizontalPadding)
        .padding(.vertical, 8)
        .background(Color.red.opacity(isDarkSurface ? 0.16 : 0.10))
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
                .fixedSize(horizontal: false, vertical: true)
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
        .background(colors.accent.swiftUIColor.opacity(isDarkSurface ? 0.12 : 0.08))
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
                .background(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(colors.readerBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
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

// MARK: - Responsive Layout Policy & Custom SwiftUI Layouts

enum EditorPaneToolbarLayout: Equatable, Sendable {
    case wide
    case compactTwoRow
    case ultraCompactStacked
}

enum EditorPaneBannerLayout: Equatable, Sendable {
    case inline
    case stacked
}

/// Pure responsive layout calculations for `EditorPane` header, banner, and title chrome.
enum EditorPaneLayout {
    static let toolbarHorizontalPadding: CGFloat = 12
    static let wideToolbarThreshold: CGFloat = 660
    static let ultraCompactToolbarThreshold: CGFloat = 290
    static let minimumWideIdentityWidth: CGFloat = 220

    static let bannerHorizontalPadding: CGFloat = 14
    static let inlineRecoveryBannerThreshold: CGFloat = 620
    static let minimumInlineRecoveryCopyWidth: CGFloat = 240

    static let minimumInlineTitleWidth: CGFloat = 72

    static func toolbarLayout(for containerWidth: CGFloat) -> EditorPaneToolbarLayout {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return .wide
        }
        if containerWidth >= wideToolbarThreshold {
            return .wide
        }
        if containerWidth >= ultraCompactToolbarThreshold {
            return .compactTwoRow
        }
        return .ultraCompactStacked
    }

    static func recoveryBannerLayout(for containerWidth: CGFloat) -> EditorPaneBannerLayout {
        guard containerWidth.isFinite, containerWidth > 0 else {
            return .inline
        }
        return containerWidth >= inlineRecoveryBannerThreshold ? .inline : .stacked
    }

    static func shouldKeepTitleAndPillInline(
        availableWidth: CGFloat,
        pillWidth: CGFloat,
        spacing: CGFloat = 6,
        minTitleWidth: CGFloat = minimumInlineTitleWidth
    ) -> Bool {
        guard availableWidth.isFinite, availableWidth > 0 else {
            return true
        }
        return availableWidth >= pillWidth + spacing + minTitleWidth
    }
}

/// Arranges `[identity, formatting, divider, actions]` in a single row on wide widths,
/// two balanced rows at compact widths (360–659pt), or three stacked rows below 290pt
/// without duplicating controls or triggering `@State` geometry feedback loops.
private struct EditorToolbarLayout: Layout {
    let horizontalPadding: CGFloat
    let wideSpacing: CGFloat = 10
    let compactHorizontalSpacing: CGFloat = 10
    let rowSpacing: CGFloat = 7
    let stackedRowSpacing: CGFloat = 6
    let dividerWidth: CGFloat = 1
    let dividerHeight: CGFloat = 16

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard subviews.count == 4 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }

        let identity = subviews[0]
        let formatting = subviews[1]
        let actions = subviews[3]

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            let identitySize = identity.sizeThatFits(.unspecified)
            let formattingSize = formatting.sizeThatFits(.unspecified)
            let actionsSize = actions.sizeThatFits(.unspecified)
            let totalWidth = identitySize.width
                + wideSpacing
                + formattingSize.width
                + wideSpacing
                + dividerWidth
                + wideSpacing
                + actionsSize.width
            return CGSize(
                width: totalWidth,
                height: max(identitySize.height, formattingSize.height, actionsSize.height)
            )
        }

        let width = max(0, proposedWidth)
        switch resolvedMode(for: width, subviews: subviews) {
        case .wide(let formattingSize, let actionsSize, let identityWidth):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: identityWidth, height: nil))
            return CGSize(
                width: width,
                height: max(identitySize.height, formattingSize.height, actionsSize.height)
            )

        case .compactTwoRow(let formattingSize, let actionsSize, _):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let row2Height = max(formattingSize.height, actionsSize.height)
            return CGSize(
                width: width,
                height: identitySize.height + rowSpacing + row2Height
            )

        case .ultraCompactStacked:
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let formattingSize = formatting.sizeThatFits(ProposedViewSize(width: width, height: nil))
            return CGSize(
                width: width,
                height: identitySize.height + stackedRowSpacing + actionsSize.height + stackedRowSpacing + formattingSize.height
            )
        }
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count == 4 else {
            for subview in subviews {
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
            }
            return
        }

        let identity = subviews[0]
        let formatting = subviews[1]
        let divider = subviews[2]
        let actions = subviews[3]
        let width = max(0, bounds.width)

        switch resolvedMode(for: width, subviews: subviews) {
        case .wide(let formattingSize, let actionsSize, let identityWidth):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: identityWidth, height: nil))
            let midY = bounds.midY

            identity.place(
                at: CGPoint(x: bounds.minX, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: identityWidth, height: identitySize.height)
            )

            actions.place(
                at: CGPoint(x: bounds.maxX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(actionsSize)
            )

            let dividerTrailingX = bounds.maxX - actionsSize.width - wideSpacing
            divider.place(
                at: CGPoint(x: dividerTrailingX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(width: dividerWidth, height: dividerHeight)
            )

            let formattingTrailingX = dividerTrailingX - dividerWidth - wideSpacing
            formatting.place(
                at: CGPoint(x: formattingTrailingX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(formattingSize)
            )

        case .compactTwoRow(let formattingSize, let actionsSize, let formattingAvailableWidth):
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let row2Height = max(formattingSize.height, actionsSize.height)
            let row2MidY = bounds.minY + identitySize.height + rowSpacing + row2Height / 2

            identity.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: identitySize.height)
            )

            divider.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: 0, height: 0)
            )

            formatting.place(
                at: CGPoint(x: bounds.minX, y: row2MidY),
                anchor: .leading,
                proposal: ProposedViewSize(width: formattingAvailableWidth, height: formattingSize.height)
            )

            actions.place(
                at: CGPoint(x: bounds.maxX, y: row2MidY),
                anchor: .trailing,
                proposal: ProposedViewSize(actionsSize)
            )

        case .ultraCompactStacked:
            let identitySize = identity.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let formattingSize = formatting.sizeThatFits(ProposedViewSize(width: width, height: nil))

            var cursorY = bounds.minY
            identity.place(
                at: CGPoint(x: bounds.minX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: identitySize.height)
            )

            cursorY += identitySize.height + stackedRowSpacing
            actions.place(
                at: CGPoint(x: bounds.minX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: actionsSize.height)
            )

            cursorY += actionsSize.height + stackedRowSpacing
            formatting.place(
                at: CGPoint(x: bounds.minX, y: cursorY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: formattingSize.height)
            )

            divider.place(
                at: bounds.origin,
                anchor: .topLeading,
                proposal: ProposedViewSize(width: 0, height: 0)
            )
        }
    }

    private enum ResolvedMode {
        case wide(formattingSize: CGSize, actionsSize: CGSize, identityWidth: CGFloat)
        case compactTwoRow(formattingSize: CGSize, actionsSize: CGSize, formattingAvailableWidth: CGFloat)
        case ultraCompactStacked
    }

    private func resolvedMode(for width: CGFloat, subviews: Subviews) -> ResolvedMode {
        let formatting = subviews[1]
        let actions = subviews[3]
        let containerWidth = width + horizontalPadding * 2
        let baseMode = EditorPaneLayout.toolbarLayout(for: containerWidth)

        if baseMode == .wide {
            let formattingSize = formatting.sizeThatFits(.unspecified)
            let actionsSize = actions.sizeThatFits(.unspecified)
            let rightClusterWidth = formattingSize.width
                + wideSpacing
                + dividerWidth
                + wideSpacing
                + actionsSize.width
            let identityWidth = width - rightClusterWidth - wideSpacing
            if identityWidth >= EditorPaneLayout.minimumWideIdentityWidth {
                return .wide(
                    formattingSize: formattingSize,
                    actionsSize: actionsSize,
                    identityWidth: identityWidth
                )
            }
        }

        if baseMode != .ultraCompactStacked {
            let actionsSize = actions.sizeThatFits(.unspecified)
            let formattingAvailableWidth = max(0, width - actionsSize.width - compactHorizontalSpacing)
            let formattingSize = formatting.sizeThatFits(
                ProposedViewSize(width: formattingAvailableWidth, height: nil)
            )
            if formattingSize.width + compactHorizontalSpacing + actionsSize.width <= width + 0.5 {
                return .compactTwoRow(
                    formattingSize: formattingSize,
                    actionsSize: actionsSize,
                    formattingAvailableWidth: formattingAvailableWidth
                )
            }
        }

        return .ultraCompactStacked
    }
}

/// Keeps the document title and status pill side-by-side with tail truncation on the title
/// while guaranteeing the status pill never wraps internally, stacking only at extreme widths.
private struct AdaptiveTitleAndPillLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat
    let minInlineTitleWidth: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard subviews.count == 2 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }

        let title = subviews[0]
        let pill = subviews[1]
        let pillSize = pill.sizeThatFits(.unspecified)

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            let titleSize = title.sizeThatFits(.unspecified)
            return CGSize(
                width: titleSize.width + horizontalSpacing + pillSize.width,
                height: max(titleSize.height, pillSize.height)
            )
        }

        let width = max(0, proposedWidth)
        if EditorPaneLayout.shouldKeepTitleAndPillInline(
            availableWidth: width,
            pillWidth: pillSize.width,
            spacing: horizontalSpacing,
            minTitleWidth: minInlineTitleWidth
        ) {
            let maxTitleWidth = max(0, width - pillSize.width - horizontalSpacing)
            let titleSize = title.sizeThatFits(ProposedViewSize(width: maxTitleWidth, height: nil))
            let clampedTitleWidth = min(titleSize.width, maxTitleWidth)
            return CGSize(
                width: min(width, clampedTitleWidth + horizontalSpacing + pillSize.width),
                height: max(titleSize.height, pillSize.height)
            )
        }

        let titleSize = title.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(
            width: width,
            height: titleSize.height + verticalSpacing + pillSize.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard subviews.count == 2 else {
            for subview in subviews {
                subview.place(at: bounds.origin, anchor: .topLeading, proposal: proposal)
            }
            return
        }

        let title = subviews[0]
        let pill = subviews[1]
        let pillSize = pill.sizeThatFits(.unspecified)
        let width = max(0, bounds.width)

        if EditorPaneLayout.shouldKeepTitleAndPillInline(
            availableWidth: width,
            pillWidth: pillSize.width,
            spacing: horizontalSpacing,
            minTitleWidth: minInlineTitleWidth
        ) {
            let maxTitleWidth = max(0, width - pillSize.width - horizontalSpacing)
            let titleSize = title.sizeThatFits(ProposedViewSize(width: maxTitleWidth, height: nil))
            let clampedTitleWidth = min(titleSize.width, maxTitleWidth)
            let midY = bounds.midY

            title.place(
                at: CGPoint(x: bounds.minX, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: clampedTitleWidth, height: titleSize.height)
            )
            pill.place(
                at: CGPoint(x: bounds.minX + clampedTitleWidth + horizontalSpacing, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(pillSize)
            )
        } else {
            let titleSize = title.sizeThatFits(ProposedViewSize(width: width, height: nil))
            title.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: titleSize.height)
            )
            pill.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + titleSize.height + verticalSpacing),
                anchor: .topLeading,
                proposal: ProposedViewSize(pillSize)
            )
        }
    }
}

/// Arranges a small cluster of action controls horizontally when they fit cleanly,
/// falling back to a leading-aligned vertical stack on very narrow widths so labels never truncate.
private struct AdaptiveActionRowLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let inlineWidth = inlineTotalWidth(for: idealSizes)
        let inlineHeight = idealSizes.map(\.height).max() ?? 0

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            return CGSize(width: inlineWidth, height: inlineHeight)
        }

        let width = max(0, proposedWidth)
        if inlineWidth <= width + 0.5 {
            return CGSize(width: inlineWidth, height: inlineHeight)
        }

        let stackedHeight = idealSizes.reduce(CGFloat(0)) { $0 + $1.height }
            + verticalSpacing * CGFloat(max(0, idealSizes.count - 1))
        let maxItemWidth = idealSizes.map(\.width).max() ?? 0
        return CGSize(width: min(width, maxItemWidth), height: stackedHeight)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard !subviews.isEmpty else { return }
        let idealSizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let inlineWidth = inlineTotalWidth(for: idealSizes)
        let width = max(0, bounds.width)

        if inlineWidth <= width + 0.5 {
            var cursorX = bounds.minX
            let midY = bounds.midY
            for (index, subview) in subviews.enumerated() {
                let size = idealSizes[index]
                subview.place(
                    at: CGPoint(x: cursorX, y: midY),
                    anchor: .leading,
                    proposal: ProposedViewSize(size)
                )
                cursorX += size.width + horizontalSpacing
            }
        } else {
            var cursorY = bounds.minY
            for (index, subview) in subviews.enumerated() {
                let size = idealSizes[index]
                let clampedWidth = min(size.width, width)
                subview.place(
                    at: CGPoint(x: bounds.minX, y: cursorY),
                    anchor: .topLeading,
                    proposal: ProposedViewSize(width: clampedWidth, height: size.height)
                )
                cursorY += size.height + verticalSpacing
            }
        }
    }

    private func inlineTotalWidth(for sizes: [CGSize]) -> CGFloat {
        let sum = sizes.reduce(CGFloat(0)) { $0 + $1.width }
        return sum + horizontalSpacing * CGFloat(max(0, sizes.count - 1))
    }
}

/// Arranges the draft recovery banner's copy and action buttons side-by-side on wide surfaces
/// and in a clean two-row stack on compact widths so summary, timestamp, and actions stay readable.
private struct AdaptiveRecoveryBannerLayout: Layout {
    let horizontalPadding: CGFloat
    let inlineSpacing: CGFloat = 12
    let stackedSpacing: CGFloat = 8

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        guard let copy = subviews.first else { return .zero }
        guard subviews.count >= 2 else {
            return copy.sizeThatFits(proposal)
        }

        let actions = subviews[1]

        guard let proposedWidth = proposal.width, proposedWidth.isFinite else {
            let copySize = copy.sizeThatFits(.unspecified)
            let actionsSize = actions.sizeThatFits(.unspecified)
            return CGSize(
                width: copySize.width + inlineSpacing + actionsSize.width,
                height: max(copySize.height, actionsSize.height)
            )
        }

        let width = max(0, proposedWidth)
        let actionsInlineSize = actions.sizeThatFits(.unspecified)
        if shouldUseInline(for: width, actionsInlineWidth: actionsInlineSize.width) {
            let copyWidth = max(0, width - actionsInlineSize.width - inlineSpacing)
            let copySize = copy.sizeThatFits(ProposedViewSize(width: copyWidth, height: nil))
            return CGSize(
                width: width,
                height: max(copySize.height, actionsInlineSize.height)
            )
        }

        let copySize = copy.sizeThatFits(ProposedViewSize(width: width, height: nil))
        let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(
            width: width,
            height: copySize.height + stackedSpacing + actionsSize.height
        )
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let copy = subviews.first else { return }
        let width = max(0, bounds.width)

        guard subviews.count >= 2 else {
            let copySize = copy.sizeThatFits(ProposedViewSize(width: width, height: nil))
            copy.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: copySize.height)
            )
            return
        }

        let actions = subviews[1]
        let actionsInlineSize = actions.sizeThatFits(.unspecified)

        if shouldUseInline(for: width, actionsInlineWidth: actionsInlineSize.width) {
            let copyWidth = max(0, width - actionsInlineSize.width - inlineSpacing)
            let copySize = copy.sizeThatFits(ProposedViewSize(width: copyWidth, height: nil))
            let midY = bounds.midY

            copy.place(
                at: CGPoint(x: bounds.minX, y: midY),
                anchor: .leading,
                proposal: ProposedViewSize(width: copyWidth, height: copySize.height)
            )
            actions.place(
                at: CGPoint(x: bounds.maxX, y: midY),
                anchor: .trailing,
                proposal: ProposedViewSize(actionsInlineSize)
            )
        } else {
            let copySize = copy.sizeThatFits(ProposedViewSize(width: width, height: nil))
            let actionsSize = actions.sizeThatFits(ProposedViewSize(width: width, height: nil))

            copy.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: copySize.height)
            )
            actions.place(
                at: CGPoint(x: bounds.minX, y: bounds.minY + copySize.height + stackedSpacing),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: actionsSize.height)
            )
        }
    }

    private func shouldUseInline(for width: CGFloat, actionsInlineWidth: CGFloat) -> Bool {
        let containerWidth = width + horizontalPadding * 2
        guard EditorPaneLayout.recoveryBannerLayout(for: containerWidth) == .inline else {
            return false
        }
        let remainingForCopy = width - actionsInlineWidth - inlineSpacing
        return remainingForCopy >= EditorPaneLayout.minimumInlineRecoveryCopyWidth
    }
}
