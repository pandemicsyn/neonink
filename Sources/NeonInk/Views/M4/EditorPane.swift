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
        HStack(spacing: 10) {
            // Document identity & save status
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(state.documentTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(1)

                        saveStatePill
                    }

                    if let relativePath = state.relativePath, !relativePath.isEmpty {
                        Text(relativePath)
                            .font(.system(size: 10.5))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            }
            .frame(minWidth: 120, alignment: .leading)

            Spacer(minLength: 8)

            // Markdown formatting controls
            formattingControlGroup

            Divider()
                .frame(height: 16)

            // Primary navigation & save actions
            HStack(spacing: 6) {
                Button {
                    triggerStandardSave()
                } label: {
                    if state.saveState.isSaving {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Saving…")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                    } else {
                        Label("Save", systemImage: "square.and.arrow.down")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .tint(colors.accent.swiftUIColor)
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
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!state.canReturnToReader)
                .keyboardShortcut(.return, modifiers: .command)
                .help("Return to the rendered paragraph at your cursor (⌘⏎)")
                .accessibilityIdentifier("editor.toolbar.returnToReaderButton")
                .accessibilityLabel("Return to Reader")
                .accessibilityHint("Switch back to the rendered document at the current paragraph")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(colors.windowBackground.swiftUIColor)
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
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(isDarkSurface ? 0.16 : 0.11))
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Document status: \(state.saveState.statusLabel)")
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
                ForEach(1...6, id: \.self) { level in
                    Button("Heading \(level)   ⌥⌘\(level)") {
                        dispatchFormattingCommand(.heading(level: level))
                    }
                }
                Divider()
                Button("Plain Paragraph   ⌥⌘0") {
                    dispatchFormattingCommand(.clearHeading)
                }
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
            .fixedSize()
            .disabled(!state.isEditable)
            .help("Heading Level (⌥⌘1–⌥⌘6, ⌥⌘0 to clear)")
            .accessibilityIdentifier("editor.toolbar.headingMenu")
            .accessibilityLabel("Heading Level")
            .accessibilityHint("Choose a Markdown heading level from 1 to 6 or return to plain paragraph")
        }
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
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("Recoverable draft available")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                HStack(spacing: 6) {
                    Text(recovery.summary)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .fixedSize(horizontal: false, vertical: true)

                    if let savedAt = recovery.draftSavedAt {
                        Text("·")
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                        Text(savedAt, style: .relative)
                            .font(.system(size: 11))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if recovery.canDiscard && actions.onDiscardDraft != nil {
                    Button(role: .destructive) {
                        isDiscardDraftConfirmationPresented = true
                    } label: {
                        Text("Discard Draft…")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
                    .accessibilityIdentifier("editor.recovery.discardButton")
                    .accessibilityHint("Asks for confirmation before permanently discarding the saved draft")
                }

                if recovery.canRecover && actions.onRecoverDraft != nil {
                    Button {
                        isRecoverDraftConfirmationPresented = true
                    } label: {
                        Text("Recover Draft…")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(colors.accent.swiftUIColor)
                    .accessibilityIdentifier("editor.recovery.recoverButton")
                    .accessibilityHint("Asks for confirmation before loading the saved draft into the editor")
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(colors.accent.swiftUIColor.opacity(isDarkSurface ? 0.14 : 0.09))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("editor.recovery.banner")
    }

    private func errorBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.red)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Color.red.opacity(isDarkSurface ? 0.16 : 0.10))
    }

    private func statusBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 8)

            if let onDismiss = actions.onDismissStatusMessage {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss editor message")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(colors.accent.swiftUIColor.opacity(isDarkSurface ? 0.12 : 0.08))
    }

    // MARK: - Bottom Status Bar

    private var statusBar: some View {
        let metrics = lineIndexCache.cursorMetrics(for: text, selection: selection)

        return HStack(spacing: 12) {
            Text("Ln \(metrics.line), Col \(metrics.column)")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(colors.mutedText.swiftUIColor)

            if metrics.selectedCharacterCount > 0 {
                Text("(\(metrics.selectedCharacterCount) selected)")
                    .font(.system(size: 11))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }

            if let lineEnding = state.lineEndingDisplayLabel, !lineEnding.isEmpty {
                Text("·")
                    .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.6))
                Text(lineEnding)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }

            Spacer(minLength: 8)

            HStack(spacing: 10) {
                statusKeyHint(key: "⌘S", label: "Save")
                statusKeyHint(key: "⌘⏎", label: "Reader")
            }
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

    private func statusKeyHint(key: String, label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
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
        }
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
