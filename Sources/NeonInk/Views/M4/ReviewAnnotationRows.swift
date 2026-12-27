import Foundation
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct ReviewRowState {
    let activeSelection: ReviewSelectionContext?
    let isSelected: Bool
    let isReattaching: Bool
    let isReattachInFlight: Bool
    let canConfirmReattach: Bool
    let isConfirmingDelete: Bool
    let isDeleteInFlight: Bool
    let canConfirmDelete: Bool
}

enum ReviewRowAction {
    case navigate, begin, cancel, submit, toggleResolved
    case beginReattach, cancelReattach, confirmReattach
    case requestDelete, cancelDelete, confirmDelete
    case dismissFailure(UUID)
}

struct ReviewPrivateNoteRow: View {
    let note: ReviewPrivateNoteItem
    let document: ReviewDocumentContext
    let row: ReviewRowState
    let state: ReviewInspectorState
    let session: ReviewInspectorDraftSession
    let editDraft: ReviewNoteEditDraft?
    let isEditInFlight: Bool
    private var canSubmitEdit: Bool { session.draftStore.canSubmitNoteEdit(note: note, state: state) }
    let failure: ReviewInspectorFailure?
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    @Binding var isEditFocused: Bool

    let send: (ReviewRowAction) -> Void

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
                onNavigate: { send(.navigate) }
            )

            // Missing / ambiguous inline alert + quick reattach button
            if note.anchorStatus.needsReattachment && !row.isReattaching {
                ReviewAnchorWarningBar(
                    status: note.anchorStatus,
                    canReattach: note.canReattach && document.availability.isAvailable,
                    tint: palette.warning,
                    colors: colors,
                    onReattach: { send(.beginReattach) }
                )
            }

            // Explicit reattachment confirmation bar
            if row.isReattaching {
                ReviewReattachStrip(
                    kindLabel: note.isHighlightOnly ? "highlight" : "private note",
                    activeSelection: row.activeSelection,
                    canConfirm: row.canConfirmReattach,
                    isInFlight: row.isReattachInFlight,
                    colors: colors,
                    palette: palette,
                    onCancel: { send(.cancelReattach) },
                    onConfirm: { send(.confirmReattach) }
                )
            }

            // Body or Inline Edit
            if editDraft != nil {
                ReviewDraftContent {
                    if let current = session.draftStore.bucket(for: document.documentID).noteEdits[note.id] {
                        inlineNoteEditor(draft: current)
                    }
                }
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
                    send(.dismissFailure(failure.id))
                }
            }

            if row.isConfirmingDelete {
                ReviewDeleteConfirmationStrip(
                    prompt: note.isHighlightOnly
                        ? "Delete this private highlight?"
                        : "Delete this private note?",
                    isInFlight: row.isDeleteInFlight,
                    canConfirm: row.canConfirmDelete,
                    colors: colors,
                    palette: palette,
                    onCancel: { send(.cancelDelete) },
                    onConfirm: { send(.confirmDelete) }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(row.isSelected ? colors.selection.swiftUIColor.opacity(0.45) : Color.clear)
    }

    private var overflowMenu: some View {
        Menu {
            if note.canEdit && document.availability.isAvailable {
                Button(note.isHighlightOnly ? "Add Note Text…" : "Edit Note…") {
                    send(.begin)
                }
            }

            if note.canReattach && document.availability.isAvailable {
                Button("Move to Selected Passage…") {
                    send(.beginReattach)
                }
            }

            if note.canDelete && document.availability.isAvailable {
                Divider()
                Button("Delete…", role: .destructive) {
                    send(.requestDelete)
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
            // Read live text so a burst of typing never sees an old render.
            get: { session.draftStore.bucket(for: document.documentID).noteEdits[note.id]?.body ?? draft.body },
            set: { text in session.updateText { $0.updateNoteEditBody(text, noteID: note.id, documentID: document.documentID) } }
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
                Button("Cancel", action: { send(.cancel) })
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
        let button = Button(action: { send(.submit) }) {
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
        .help("Save private note (⇧⌘⏎)")

        button.reviewSubmitShortcut(when: isEditFocused)
    }
}

// MARK: - Shared Comment Thread Row

struct ReviewSharedThreadRow: View {
    let thread: ReviewSharedThreadItem
    let document: ReviewDocumentContext
    let row: ReviewRowState
    let state: ReviewInspectorState
    let session: ReviewInspectorDraftSession
    let replyDraft: ReviewReplyDraft?
    let isReplyInFlight: Bool
    private var canSubmitReply: Bool { session.draftStore.canSubmitReply(thread: thread, state: state) }
    let isResolutionInFlight: Bool
    let canToggleResolution: Bool
    let failure: ReviewInspectorFailure?
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    @Binding var isReplyFocused: Bool

    let send: (ReviewRowAction) -> Void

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
                onNavigate: { send(.navigate) }
            )

            // Missing / ambiguous inline alert + quick reattach button
            if thread.anchorStatus.needsReattachment && !row.isReattaching {
                ReviewAnchorWarningBar(
                    status: thread.anchorStatus,
                    canReattach: thread.canReattach && document.availability.isAvailable,
                    tint: palette.warning,
                    colors: colors,
                    onReattach: { send(.beginReattach) }
                )
            }

            if row.isReattaching {
                ReviewReattachStrip(
                    kindLabel: "shared thread",
                    activeSelection: row.activeSelection,
                    canConfirm: row.canConfirmReattach,
                    isInFlight: row.isReattachInFlight,
                    colors: colors,
                    palette: palette,
                    onCancel: { send(.cancelReattach) },
                    onConfirm: { send(.confirmReattach) }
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
                        send(.begin)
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
                        send(.toggleResolved)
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
            if replyDraft?.isExpanded == true {
                ReviewDraftContent {
                    if let current = session.draftStore.bucket(for: document.documentID).replies[thread.id] {
                        inlineReplyComposer(draft: current)
                    }
                }
            }

            if let failure {
                ReviewInlineBanner(
                    systemImage: "exclamationmark.circle.fill",
                    message: failure.message,
                    tint: palette.destructive,
                    colors: colors,
                    compact: true
                ) {
                    send(.dismissFailure(failure.id))
                }
            }

            if row.isConfirmingDelete {
                let messageSummary = thread.messages.count == 1
                    ? "1 message"
                    : "\(thread.messages.count) messages"
                ReviewDeleteConfirmationStrip(
                    prompt: "Delete this shared thread (\(messageSummary))?",
                    isInFlight: row.isDeleteInFlight,
                    canConfirm: row.canConfirmDelete,
                    colors: colors,
                    palette: palette,
                    onCancel: { send(.cancelDelete) },
                    onConfirm: { send(.confirmDelete) }
                )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(row.isSelected ? colors.selection.swiftUIColor.opacity(0.45) : Color.clear)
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
            // Read live text so a burst of typing never sees an old render.
            get: { session.draftStore.bucket(for: document.documentID).replies[thread.id]?.body ?? draft.body },
            set: { text in session.updateText { $0.updateReplyBody(text, threadID: thread.id, documentID: document.documentID) } }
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
                Button("Cancel", action: { send(.cancel) })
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
        let button = Button(action: { send(.submit) }) {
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
        .help("Send reply to shared thread (⇧⌘⏎)")

        button.reviewSubmitShortcut(when: isReplyFocused)
    }

    private var overflowMenu: some View {
        Menu {
            if thread.canToggleResolution && document.availability.isAvailable {
                Button(thread.isResolved ? "Reopen Thread" : "Resolve Thread") {
                    send(.toggleResolved)
                }
                .disabled(!canToggleResolution)
            }

            if thread.canReattach && document.availability.isAvailable {
                Button("Move to Selected Passage…") {
                    send(.beginReattach)
                }
            }

            if thread.canDelete && document.availability.isAvailable {
                Divider()
                Button("Delete Thread…", role: .destructive) {
                    send(.requestDelete)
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
