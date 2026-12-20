import NeonInkCore
import SwiftUI

/// Polished native Inbox row for a submitted Markdown document or HTML report.
///
/// Keeps primary document opening, explicit Inbox review (`Mark Reviewed` / `Reopen Review`),
/// and optional conversation actions as non-nested sibling controls so macOS hover states,
/// click targets, context menus, and VoiceOver actions never conflict.
struct ReviewInboxRowView: View {
    let entry: ReviewInboxRowItem
    let isKeyboardSelected: Bool
    let isOpenInReader: Bool
    let emphasizeDisambiguation: Bool
    let isDuplicateFileName: Bool
    let referenceDate: Date
    let colors: ThemePaletteColors
    let canOpenExternalURL: (URL) -> Bool
    let onOpenExternalURL: (URL) -> Bool
    let onCopyToPasteboard: (String) -> Void
    let onOpen: () -> Void
    let onMarkReviewed: () -> Void
    let onReopenReview: () -> Void

    @State private var isHovered: Bool = false
    @State private var isReviewActionHovered: Bool = false
    @State private var isConversationActionHovered: Bool = false
    @State private var copiedFeedbackLabel: String?
    @State private var copyFeedbackTask: Task<Void, Never>?

    private let contentIndent: CGFloat = 20

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Primary clickable area opens the document to read (marks current revision read, never reviewed).
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 4) {
                    titleLine
                    fileAndLibraryLine

                    if hasContextBlock {
                        contextBlock
                            .padding(.top, 1)
                    }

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
            .accessibilityHint(
                entry.canOpenDocument
                    ? "Open document to read this submission without marking it reviewed"
                    : "This file was removed from disk"
            )
            .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])

            // Sibling action bar: never nested inside the open-document button.
            actionBar
                .padding(.leading, contentIndent)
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

    // MARK: - Content Lines

    private var titleLine: some View {
        HStack(alignment: .center, spacing: 6) {
            statusIndicator
                .frame(width: 14, alignment: .center)

            Text(verbatim: entry.titlePreview)
                .font(.system(size: 13, weight: titleFontWeight))
                .foregroundStyle(titleForegroundColor)
                .strikethrough(entry.changeKind == .deleted, color: colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(entry.title)

            Spacer(minLength: 6)

            if let timestamp = entry.activityTimestamp {
                Text(verbatim: ReviewInboxPresentation.compactTimestamp(timestamp, relativeTo: referenceDate))
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
                    .help(timestampHelpText(for: timestamp))
            }
        }
    }

    private var fileAndLibraryLine: some View {
        HStack(alignment: .center, spacing: 5) {
            Image(systemName: M2FormatIcons.systemImage(for: entry.format))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(
                    isOpenInReader || isKeyboardSelected
                        ? colors.accent.swiftUIColor
                        : (entry.format == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                )
                .frame(width: 12, alignment: .center)
                .accessibilityHidden(true)

            M2LibraryBadge(
                name: entry.libraryName,
                emphasized: emphasizeDisambiguation,
                colors: colors
            )
            .truncationMode(.tail)
            .layoutPriority(0)

            if !emphasizeDisambiguation {
                Text("·")
                    .font(.system(size: 10))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)
            }

            Text(verbatim: entry.relativePath)
                .font(.system(size: 11, weight: isDuplicateFileName ? .medium : .regular))
                .foregroundStyle(
                    emphasizeDisambiguation
                        ? colors.text.swiftUIColor.opacity(0.8)
                        : colors.mutedText.swiftUIColor
                )
                .lineLimit(1)
                .truncationMode(.head)
                .layoutPriority(1)

            if entry.format == .html {
                M2FormatBadge(format: .html, colors: colors, showMarkdownBadge: false)
                    .layoutPriority(1)
            }
        }
        .padding(.leading, contentIndent)
    }

    private var hasContextBlock: Bool {
        entry.agentName != nil || entry.submissionMessage != nil || structuralDetailText != nil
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

    private var contextBlock: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let agentName = entry.agentName {
                Text(verbatim: entry.agentNamePreview ?? agentName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("Self-reported agent: \(agentName)")
            }

            if let message = entry.submissionMessage {
                Text(verbatim: entry.submissionMessagePreview ?? message)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(colors.text.swiftUIColor.opacity(0.78))
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(message)
            } else if let detail = structuralDetailText {
                Text(verbatim: detail)
                    .font(.system(size: 11, weight: .regular))
                    .foregroundStyle(
                        entry.changeKind == .deleted
                            ? Color.orange
                            : colors.mutedText.swiftUIColor
                    )
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.leading, contentIndent)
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

    // MARK: - Action Bar (Narrow-Width Safe via ViewThatFits)

    @ViewBuilder
    private var actionBar: some View {
        if let action = entry.conversationAction {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 6) {
                    conversationActionButton(for: action)
                        .fixedSize()

                    Spacer(minLength: 4)

                    reviewActionButton
                        .fixedSize()
                }

                VStack(alignment: .leading, spacing: 5) {
                    conversationActionButton(for: action)
                        .fixedSize()

                    HStack(spacing: 6) {
                        quietReadReviewHint
                        Spacer(minLength: 4)
                        reviewActionButton
                            .fixedSize()
                    }
                }
            }
        } else {
            HStack(alignment: .center, spacing: 6) {
                quietReadReviewHint
                Spacer(minLength: 4)
                reviewActionButton
                    .fixedSize()
            }
        }
    }

    @ViewBuilder
    private var quietReadReviewHint: some View {
        if entry.isReadPendingReview {
            Text("Read")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .help("Opened and read at this revision; still awaiting Mark Reviewed")
                .accessibilityHidden(true)
        } else if entry.isReviewed {
            Text("Reviewed")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.8))
                .help("Marked reviewed in Inbox (separate from formal document approval)")
                .accessibilityHidden(true)
        }
    }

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

    @ViewBuilder
    private var reviewActionButton: some View {
        switch entry.reviewState {
        case .needsReview:
            Button(action: onMarkReviewed) {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 10.5, weight: .semibold))
                        .accessibilityHidden(true)

                    Text("Mark Reviewed")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(colors.accent.swiftUIColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            colors.accent.swiftUIColor.opacity(
                                isReviewActionHovered ? 0.19 : 0.11
                            )
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(
                            colors.accent.swiftUIColor.opacity(
                                isReviewActionHovered ? 0.55 : 0.34
                            ),
                            lineWidth: 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isReviewActionHovered = hovering
            }
            .help("Mark this submission reviewed in your Inbox (does not approve the document)")
            .accessibilityLabel("Mark \(entry.title) as reviewed in Inbox")
            .accessibilityHint("Clears this submission from Needs Review without approving the document or changing read status")

        case .reviewed:
            Button(action: onReopenReview) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 10.5, weight: .medium))
                        .accessibilityHidden(true)

                    Text("Reopen Review")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(
                    isReviewActionHovered
                        ? colors.text.swiftUIColor
                        : colors.mutedText.swiftUIColor
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            isReviewActionHovered
                                ? colors.windowBackground.swiftUIColor
                                : colors.windowBackground.swiftUIColor.opacity(0.65)
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(
                            colors.border.swiftUIColor.opacity(isReviewActionHovered ? 1.0 : 0.8),
                            lineWidth: 1
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                isReviewActionHovered = hovering
            }
            .help("Return this submission to Needs Review without erasing reading history")
            .accessibilityLabel("Reopen review for \(entry.title)")
            .accessibilityHint("Returns this submission to Needs Review while preserving whether it was read")
        }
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

                if let safeID = action.safeSessionID {
                    Button {
                        copyValue(safeID, feedback: "Copied ID")
                    } label: {
                        Label("Copy Session ID", systemImage: "doc.on.doc")
                    }
                }

            case .copyClaudeResumeCommand(let command):
                Button {
                    copyValue(command, feedback: "Copied")
                } label: {
                    Label("Copy Resume Command", systemImage: "doc.on.doc")
                }

                if let safeID = action.safeSessionID {
                    Button {
                        copyValue(safeID, feedback: "Copied ID")
                    } label: {
                        Label("Copy Session ID", systemImage: "doc.on.doc")
                    }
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
            if let fallback = action.unavailableFallbackCopyValue {
                copyValue(fallback, feedback: "Copied Link")
            } else if let safeID = action.safeSessionID {
                copyValue(safeID, feedback: "Copied ID")
            }

        case .copyClaudeResumeCommand(let command):
            copyValue(command, feedback: "Copied")

        case .copySessionID(let sessionID):
            copyValue(sessionID, feedback: "Copied")
        }
    }

    private func copyValue(_ value: String, feedback: String) {
        onCopyToPasteboard(value)
        copiedFeedbackLabel = feedback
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
            Image(systemName: entry.revisionState.hasUpdatedSinceLastRead ? "checkmark.circle.fill" : "checkmark.circle")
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
        if entry.changeKind == .deleted {
            return colors.mutedText.swiftUIColor
        }
        if entry.isReviewed {
            return colors.text.swiftUIColor.opacity(0.86)
        }
        return colors.text.swiftUIColor
    }

    private var rowBackground: Color {
        if isKeyboardSelected {
            return colors.selection.swiftUIColor
        }
        if isOpenInReader {
            return colors.selection.swiftUIColor.opacity(0.55)
        }
        if isHovered {
            return colors.selection.swiftUIColor.opacity(0.35)
        }
        return Color.clear
    }

    private var rowBorderColor: Color {
        if isKeyboardSelected {
            return colors.accent.swiftUIColor.opacity(0.5)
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
                ? "Submitted via MCP write on \(formatted)"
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
        parts.append("in \(entry.libraryName)")
        parts.append("path \(entry.relativePath)")
        if let message = entry.submissionMessage {
            parts.append(message)
        } else if let detail = structuralDetailText {
            parts.append(detail)
        }
        return parts.joined(separator: ", ")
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
