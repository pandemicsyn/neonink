import Accessibility
import NeonInkCore
import NeonInkRendering
import SwiftUI

@MainActor
extension ReviewInboxRowItem {
    func libraryLabel(in store: AppStore?) -> String {
        store?.libraryLabel(for: documentID.libraryID) ?? libraryName
    }

    func qualifiedPath(in store: AppStore?) -> String {
        "\(libraryLabel(in: store)) › \(relativePath)"
    }
}

/// Polished native Inbox row for a submitted Markdown document or HTML file.
///
/// Keeps primary document opening, explicit Inbox review (`Mark Reviewed` / `Reopen Review`),
/// and optional conversation actions as non-nested sibling controls so macOS hover states,
/// click targets, context menus, and VoiceOver actions never conflict.
struct ReviewInboxRowView: View {
    @Environment(AppStore.self) private var store: AppStore?
    let entry: ReviewInboxRowItem
    var location: String = ""
    let isKeyboardSelected: Bool
    let isOpenInReader: Bool
    let referenceDate: Date
    let colors: ThemePaletteColors
    let canOpenExternalURL: (URL) -> Bool
    let onOpenExternalURL: (URL) -> Bool
    let onCopyToPasteboard: (String) -> Void
    let onOpen: () -> Void
    let onMarkReviewed: () -> Void
    let onReopenReview: () -> Void

    @State private var isHovered: Bool = false
    @State private var isConversationActionHovered: Bool = false
    @State private var copiedFeedbackLabel: String?
    @State private var copyFeedbackTask: Task<Void, Never>?

    private let contentIndent: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .top, spacing: 4) {
                openButton
                actionsMenu
            }

            // A bare session ID means little to people, so it stays in the row’s menu.
            if let action = entry.conversationAction, !action.onlyCopiesSessionID {
                conversationActionButton(for: action).padding(.leading, contentIndent)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(rowBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(rowBorderColor, lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .onHover { hovering in
            isHovered = hovering
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
        .contextMenu {
            contextMenuItems
        }
        .accessibilityAction(named: entry.needsReview ? "Mark Reviewed" : "Reopen Review") {
            if entry.needsReview {
                onMarkReviewed()
            } else {
                onReopenReview()
            }
        }
        .modifier(
            ConditionalAccessibilityAction(
                name: conversationAccessibilityActionName,
                action: {
                    if let action = entry.conversationAction {
                        performConversationAction(action)
                    }
                }
            )
        )
    }

    /// Opens the document to read (marks current revision read, never reviewed).
    private var openButton: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 4) {
                titleLine
                pathLine
                if let reason = entry.submissionMessage ?? structuralDetailText ?? (entry.needsReview ? entry.changeSummary : nil) {
                    Text(verbatim: reason).font(.callout)
                        .lineLimit(2).multilineTextAlignment(.leading).padding(.leading, contentIndent)
                }
                contextLine

                if entry.isModifiedSinceSubmission {
                    modifiedSinceSubmissionNotice
                        .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!entry.canOpenDocument)
        .accessibilityLabel(accessibilitySummary)
        .accessibilityValue(isOpenInReader ? "Open" : "")
        .accessibilityHint(
            entry.canOpenDocument
                ? "Open document to read this submission without marking it reviewed"
                : "This file was removed from disk"
        )
        .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])
    }

    /// The context menu’s actions, reachable without a secondary click.
    private var actionsMenu: some View {
        Menu {
            contextMenuItems
        } label: {
            Image(systemName: copiedFeedbackLabel == nil ? "ellipsis" : "checkmark")
                .font(.system(size: 12, weight: .medium))
                .frame(width: 20, height: 18)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(copiedFeedbackLabel ?? "Actions for \(entry.fileName)")
        .accessibilityLabel("Actions for \(entry.qualifiedPath(in: store))")
        .accessibilityValue(copiedFeedbackLabel ?? "")
    }

    // MARK: - Content Lines

    private var titleLine: some View {
        HStack(alignment: .center, spacing: 6) {
            statusIndicator
                .frame(width: 14, alignment: .center)

            Text(verbatim: entry.title)
                .font(.body.weight(titleFontWeight)).foregroundStyle(titleForegroundColor)
                .strikethrough(entry.changeKind == .deleted, color: colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.leading).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(entry.title)
        }
    }

    /// Requests can share a title, agent and time. The file tells them apart.
    private var pathLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if entry.format == .html { HTMLFileIcon() }
            Text("\(Text(verbatim: "\(location) › "))\(Text(verbatim: entry.fileName).fontWeight(.semibold))")
                .font(.callout).foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(2).truncationMode(.middle).multilineTextAlignment(.leading)
        }
        .help(entry.qualifiedPath(in: store))
        .padding(.leading, contentIndent)
    }

    private var contextLine: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                if let sender = entry.agentName {
                    Text(verbatim: sender).lineLimit(1).help("Sender-provided name · \(sender)")
                }
                if let timestamp = entry.activityTimestamp {
                    if entry.agentName != nil { Text(verbatim: "·") }
                    Text(verbatim: ReviewInboxPresentation.compactTimestamp(timestamp, relativeTo: referenceDate))
                        .fixedSize().help(timestampHelpText(for: timestamp))
                }
            }
            if entry.isReviewed || isOpenInReader {
                HStack(spacing: 4) {
                    if entry.isReviewed {
                        Text("Request reviewed")
                            .help("\(entry.statusIndicatorHelpText). Approving a version is a separate step.")
                    }
                    Spacer(minLength: 0)
                    if isOpenInReader { Text("Open").fontWeight(.semibold) }
                }
            }
        }
        .font(.caption)
        .foregroundStyle(isOpenInReader ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
        .padding(.leading, contentIndent)
    }

    private var structuralDetailText: String? {
        guard entry.submissionMessage == nil else { return nil }
        if case .renamed(let previousPath) = entry.changeKind, let previousPath, !previousPath.isEmpty {
            return "Renamed from \(previousPath)"
        }
        if entry.changeKind == .deleted {
            return "Removed from disk"
        }
        return nil
    }

    private var modifiedSinceSubmissionNotice: some View {
        HStack(spacing: 4) {
            Image(systemName: "pencil.line")
                .font(.system(size: 9.5, weight: .semibold))
                .accessibilityHidden(true)

            Text("Modified since submission")
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(Color.orange)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(
            Capsule()
                .fill(Color.orange.opacity(0.11))
        )
        .overlay(
            Capsule()
                .stroke(Color.orange.opacity(0.3), lineWidth: 1)
        )
        .fixedSize()
        .help("This file changed on disk after it was submitted. Newer edits may be local changes rather than agent work.")
        .padding(.leading, contentIndent)
    }

    // MARK: - Conversation Action

    private func conversationActionButton(for action: ReviewInboxConversationAction) -> some View {
        let presentation = resolvedConversationPresentation(for: action)
        let isShowingCopied = copiedFeedbackLabel != nil
        let labelTitle = copiedFeedbackLabel ?? presentation.title
        let iconName = isShowingCopied ? "checkmark" : presentation.systemImage

        return Button {
            performConversationAction(action)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: iconName)
                    .font(.system(size: 10, weight: .medium))
                    .accessibilityHidden(true)

                Text(labelTitle)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(
                isShowingCopied
                    ? colors.accent.swiftUIColor
                    : (isConversationActionHovered ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
            )
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(
                        isConversationActionHovered
                            ? colors.windowBackground.swiftUIColor
                            : colors.windowBackground.swiftUIColor.opacity(0.6)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        isShowingCopied
                            ? colors.accent.swiftUIColor.opacity(0.45)
                            : colors.border.swiftUIColor.opacity(isConversationActionHovered ? 1.0 : 0.75),
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isConversationActionHovered = hovering
        }
        .help(presentation.helpText)
        .accessibilityLabel("\(presentation.accessibilityLabel) for \(entry.title)")
        .accessibilityHint(presentation.accessibilityHint)
        .accessibilityValue(copiedFeedbackLabel ?? "")
    }

    // MARK: - Context Menu

    @ViewBuilder
    private var contextMenuItems: some View {
        if entry.canOpenDocument {
            Button {
                onOpen()
            } label: {
                Label("Open Document", systemImage: M2FormatIcons.systemImage(for: entry.format))
            }
        }

        if let agent = entry.agentName {
            Text("Sender-provided name · \(agent)")
        }
        Text(entry.qualifiedPath(in: store))
        if entry.needsReview {
            Button {
                onMarkReviewed()
            } label: {
                Label("Mark Reviewed", systemImage: "checkmark.circle")
            }
        } else {
            Button {
                onReopenReview()
            } label: {
                Label("Reopen Review", systemImage: "arrow.uturn.backward.circle")
            }
        }

        if let action = entry.conversationAction {
            Divider()

            switch action.kind {
            case .openInCodex(let url):
                if canOpenExternalURL(url) {
                    Button {
                        performConversationAction(action)
                    } label: {
                        Label("Open in Codex", systemImage: "arrow.up.forward.app")
                    }
                }

                Button {
                    copyValue(url.absoluteString, feedback: "Copied Link")
                } label: {
                    Label("Copy Codex Link", systemImage: "doc.on.doc")
                }

                Button {
                    copyValue(action.safeSessionID, feedback: "Copied ID")
                } label: {
                    Label("Copy Session ID", systemImage: "doc.on.doc")
                }

            case .copyClaudeResumeCommand(let command):
                Button {
                    copyValue(command, feedback: "Copied")
                } label: {
                    Label("Copy Resume Command", systemImage: "doc.on.doc")
                }

                Button {
                    copyValue(action.safeSessionID, feedback: "Copied ID")
                } label: {
                    Label("Copy Session ID", systemImage: "doc.on.doc")
                }

            case .copySessionID(let sessionID):
                Button {
                    copyValue(sessionID, feedback: "Copied")
                } label: {
                    Label("Copy Session ID", systemImage: "doc.on.doc")
                }
            }
        }
    }

    // MARK: - Conversation Action Handling

    private struct ResolvedConversationPresentation {
        let title: String
        let systemImage: String
        let helpText: String
        let accessibilityLabel: String
        let accessibilityHint: String
    }

    private func resolvedConversationPresentation(
        for action: ReviewInboxConversationAction
    ) -> ResolvedConversationPresentation {
        switch action.kind {
        case .openInCodex(let url):
            if canOpenExternalURL(url) {
                return ResolvedConversationPresentation(
                    title: action.primaryTitle,
                    systemImage: action.primarySystemImage,
                    helpText: action.primaryHelpText,
                    accessibilityLabel: action.primaryAccessibilityLabel,
                    accessibilityHint: action.primaryAccessibilityHint
                )
            }
            return ResolvedConversationPresentation(
                title: action.unavailableFallbackTitle ?? "Copy Codex Link",
                systemImage: "doc.on.doc",
                helpText: action.unavailableHelpText ?? action.primaryHelpText,
                accessibilityLabel: action.unavailableAccessibilityLabel ?? action.primaryAccessibilityLabel,
                accessibilityHint: action.unavailableAccessibilityHint ?? action.primaryAccessibilityHint
            )

        case .copyClaudeResumeCommand, .copySessionID:
            return ResolvedConversationPresentation(
                title: action.primaryTitle,
                systemImage: action.primarySystemImage,
                helpText: action.primaryHelpText,
                accessibilityLabel: action.primaryAccessibilityLabel,
                accessibilityHint: action.primaryAccessibilityHint
            )
        }
    }

    private var conversationAccessibilityActionName: String? {
        guard let action = entry.conversationAction else { return nil }
        return resolvedConversationPresentation(for: action).title
    }

    private func performConversationAction(_ action: ReviewInboxConversationAction) {
        switch action.kind {
        case .openInCodex(let url):
            if canOpenExternalURL(url), onOpenExternalURL(url) {
                return
            }
            copyValue(url.absoluteString, feedback: "Copied Link")

        case .copyClaudeResumeCommand(let command):
            copyValue(command, feedback: "Copied")

        case .copySessionID(let sessionID):
            copyValue(sessionID, feedback: "Copied")
        }
    }

    private func copyValue(_ value: String, feedback: String) {
        onCopyToPasteboard(value)
        copiedFeedbackLabel = feedback
        AccessibilityNotification.Announcement(feedback).post()
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            copiedFeedbackLabel = nil
        }
    }

    // MARK: - Indicators & Styling

    @ViewBuilder
    private var statusIndicator: some View {
        switch (entry.readState, entry.reviewState) {
        case (.unread, .needsReview):
            Circle()
                .fill(colors.accent.swiftUIColor)
                .frame(width: 7.5, height: 7.5)
                .help(entry.statusIndicatorHelpText)
                .accessibilityHidden(true)

        case (.read, .needsReview):
            Circle()
                .strokeBorder(colors.accent.swiftUIColor, lineWidth: 1.6)
                .frame(width: 7.5, height: 7.5)
                .help(entry.statusIndicatorHelpText)
                .accessibilityHidden(true)

        case (.read, .reviewed):
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.85))
                .help(entry.statusIndicatorHelpText)
                .accessibilityHidden(true)

        case (.unread, .reviewed):
            Image(systemName: entry.hasChangesSinceLastRead ? "checkmark.circle.fill" : "checkmark.circle")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.85))
                .help(entry.statusIndicatorHelpText)
                .accessibilityHidden(true)
        }
    }

    private var titleFontWeight: Font.Weight {
        if entry.isReviewed {
            return .regular
        }
        return entry.isUnread ? .semibold : .medium
    }

    private var titleForegroundColor: Color {
        entry.changeKind == .deleted && !isOpenInReader ? colors.mutedText.swiftUIColor : colors.text.swiftUIColor
    }

    private var rowBackground: Color {
        colors.rowBackground(selected: isOpenInReader, hovered: isHovered)
    }

    private var rowBorderColor: Color {
        if isKeyboardSelected {
            return colors.accent.swiftUIColor
        }
        if isOpenInReader {
            return colors.border.swiftUIColor
        }
        if isHovered {
            return colors.border.swiftUIColor.opacity(0.8)
        }
        return colors.border.swiftUIColor.opacity(0.35)
    }

    private func timestampHelpText(for date: Date) -> String {
        let formatted = ReviewInboxPresentation.fullTimestamp(date)
        if entry.submittedAt != nil {
            return entry.isAutomaticSubmission
                ? "Written by an agent through Neon Ink on \(formatted)"
                : "Submitted for review on \(formatted)"
        }
        return "Updated on \(formatted)"
    }

    private var accessibilitySummary: String {
        var parts: [String] = [
            entry.title,
            M2FormatIcons.accessibleDescription(for: entry.format),
            entry.accessibleStatusDescription
        ]
        if entry.isModifiedSinceSubmission {
            parts.append("modified since submission")
        }
        if let agentName = entry.agentName {
            parts.append("self-reported agent \(agentName)")
        }
        if let timestamp = entry.activityTimestamp {
            let formatted = ReviewInboxPresentation.compactTimestamp(timestamp, relativeTo: referenceDate)
            parts.append(entry.submittedAt != nil ? "submitted \(formatted)" : formatted)
        }
        parts.append("in \(entry.libraryLabel(in: store))")
        parts.append("path \(entry.relativePath)")
        if let message = entry.submissionMessage {
            parts.append(message)
        } else if let detail = structuralDetailText {
            parts.append(detail)
        }
        return parts.joined(separator: ", ")
    }
}

extension ReviewInboxConversationAction {
    var onlyCopiesSessionID: Bool {
        if case .copySessionID = kind { return true }
        return false
    }
}

private struct ConditionalAccessibilityAction: ViewModifier {
    let name: String?
    let action: () -> Void

    func body(content: Content) -> some View {
        if let name {
            content.accessibilityAction(named: name, action)
        } else {
            content
        }
    }
}
