import SwiftUI
import NeonInkCore

/// Themed review inbox presentation component tracking per-revision reading and inbox review independently.
///
/// Defaults to `ReviewInboxPresentationFilter.needsReview` (all pending revisions, including opened ones).
/// Opening a document marks the current revision read without marking it reviewed.
/// Marking reviewed clears an entry from Needs Review without implying formal human approval
/// and without changing reading history. Reopening review preserves reading history.
public struct ReviewInboxView: View {
    private let entries: [ReviewInboxRowItem]
    @Binding private var filter: ReviewInboxPresentationFilter
    private let libraries: [SearchLibraryOption]
    private let scopeBinding: Binding<FullTextSearchScope>?
    private let selectedDocumentID: DocumentID?
    private let hasConnectedLibraries: Bool
    private let baselineEstablished: Bool
    private let isRefreshing: Bool
    private let errorMessage: String?
    private let colors: ThemePaletteColors
    private let onOpenDocument: (ReviewInboxRowItem) -> Void
    private let onMarkReviewed: (ReviewInboxRowItem) -> Void
    private let onReopenReview: (ReviewInboxRowItem) -> Void
    private let onMarkEntriesReviewed: (([ReviewInboxRowItem]) -> Void)?
    private let onRefresh: (() -> Void)?

    @State private var keyboardSelectedIndex: Int = 0

    public init(
        entries: [ReviewInboxRowItem],
        filter: Binding<ReviewInboxPresentationFilter>,
        libraries: [SearchLibraryOption] = [],
        scope: Binding<FullTextSearchScope>? = nil,
        selectedDocumentID: DocumentID? = nil,
        hasConnectedLibraries: Bool = true,
        baselineEstablished: Bool = true,
        isRefreshing: Bool = false,
        errorMessage: String? = nil,
        colors: ThemePaletteColors,
        onOpenDocument: @escaping (ReviewInboxRowItem) -> Void,
        onMarkReviewed: @escaping (ReviewInboxRowItem) -> Void,
        onReopenReview: @escaping (ReviewInboxRowItem) -> Void,
        onMarkEntriesReviewed: (([ReviewInboxRowItem]) -> Void)? = nil,
        onRefresh: (() -> Void)? = nil
    ) {
        self.entries = entries
        self._filter = filter
        self.libraries = libraries
        self.scopeBinding = scope
        self.selectedDocumentID = selectedDocumentID
        self.hasConnectedLibraries = hasConnectedLibraries
        self.baselineEstablished = baselineEstablished
        self.isRefreshing = isRefreshing
        self.errorMessage = errorMessage
        self.colors = colors
        self.onOpenDocument = onOpenDocument
        self.onMarkReviewed = onMarkReviewed
        self.onReopenReview = onReopenReview
        self.onMarkEntriesReviewed = onMarkEntriesReviewed
        self.onRefresh = onRefresh
    }

    private var effectiveScope: FullTextSearchScope {
        guard let scopeBinding else { return .allLibraries }
        return FullTextSearchPresentation.resolvedScope(scopeBinding.wrappedValue, availableLibraries: libraries)
    }

    private var scopeLibraryID: UUID? {
        effectiveScope.libraryID
    }

    private var scopedLibraryName: String? {
        guard let scopeLibraryID else { return nil }
        return libraries.first { $0.id == scopeLibraryID }?.displayName
    }

    private var counts: ReviewInboxPresentationCounts {
        ReviewInboxPresentation.counts(for: entries, scopeLibraryID: scopeLibraryID)
    }

    private var visibleEntries: [ReviewInboxRowItem] {
        ReviewInboxPresentation.filteredEntries(entries, filter: filter, scopeLibraryID: scopeLibraryID)
    }

    private var scopedBulkReviewAction: ReviewInboxBulkReviewAction? {
        ReviewInboxPresentation.bulkReviewAction(
            entries: entries,
            filter: filter,
            scopeLibraryID: scopeLibraryID,
            scopeLibraryName: scopedLibraryName
        )
    }

    public var body: some View {
        let currentVisible = visibleEntries
        let duplicates = ReviewInboxPresentation.duplicateFileNames(in: currentVisible)
        let currentCounts = counts
        let emptyKind = ReviewInboxPresentation.emptyState(
            hasConnectedLibraries: hasConnectedLibraries,
            baselineEstablished: baselineEstablished,
            allEntries: entries,
            visibleEntries: currentVisible,
            filter: filter,
            scopeLibraryID: scopeLibraryID
        )

        VStack(spacing: 0) {
            header(counts: currentCounts)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            filterBar(counts: currentCounts)

            if let scopeBinding, libraries.count > 1 {
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)

                libraryScopeBar(scopeBinding: scopeBinding)
            }

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if let errorMessage, !errorMessage.isEmpty {
                errorBanner(message: errorMessage)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            contentArea(
                visible: currentVisible,
                duplicates: duplicates,
                emptyKind: emptyKind
            )

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer
        }
        .background(colors.listBackground.swiftUIColor)
        .onChange(of: filter) { _, _ in
            keyboardSelectedIndex = 0
        }
        .onChange(of: scopeLibraryID) { _, _ in
            keyboardSelectedIndex = 0
        }
        .onChange(of: currentVisible.count) { _, newCount in
            keyboardSelectedIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: newCount) ?? 0
        }
        .onKeyPress(.upArrow) {
            guard !currentVisible.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: -1,
                count: currentVisible.count
            )
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !currentVisible.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: 1,
                count: currentVisible.count
            )
            return .handled
        }
        .onKeyPress(.return) {
            guard let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: currentVisible.count) else {
                return .ignored
            }
            let entry = currentVisible[idx]
            guard entry.canOpenDocument else { return .ignored }
            onOpenDocument(entry)
            return .handled
        }
    }

    // MARK: - Header & Filter Bars

    private func header(counts: ReviewInboxPresentationCounts) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .accessibilityHidden(true)

                    Text("Review Inbox")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .accessibilityAddTraits(.isHeader)

                    if counts.needsReview > 0 {
                        Text("\(counts.needsReview) to review")
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(colors.accent.swiftUIColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(colors.accent.swiftUIColor.opacity(0.14))
                            )
                            .overlay(
                                Capsule()
                                    .stroke(colors.accent.swiftUIColor.opacity(0.35), lineWidth: 1)
                            )
                            .fixedSize()
                            .accessibilityLabel("\(counts.needsReview) revisions need review")
                    }
                }

                Spacer(minLength: 4)

                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Checking for document changes")
                }

                if let onMarkEntriesReviewed, let bulkAction = scopedBulkReviewAction {
                    Button {
                        onMarkEntriesReviewed(bulkAction.targets)
                    } label: {
                        M2SecondaryButtonLabel(
                            bulkAction.buttonTitle,
                            systemImage: "checkmark.circle",
                            colors: colors
                        )
                    }
                    .buttonStyle(.plain)
                    .help(bulkAction.helpText)
                    .accessibilityLabel(bulkAction.accessibilityLabel)
                }

                if let onRefresh {
                    Button {
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(colors.listBackground.swiftUIColor)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Check for Changes")
                    .accessibilityLabel("Refresh Review Inbox")
                }
            }

            if counts.needsReview > 0 {
                Text("\(counts.unreadNeedsReview) unread · \(counts.readNeedsReview) read pending")
                    .font(.system(size: 11))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityLabel(
                        "\(counts.unreadNeedsReview) unopened pending review, \(counts.readNeedsReview) read and still pending review"
                    )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
    }

    private func filterBar(counts: ReviewInboxPresentationCounts) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                M2ScopePillButton(
                    title: ReviewInboxPresentationFilter.needsReview.displayName,
                    count: counts.needsReview,
                    isSelected: filter == .needsReview,
                    colors: colors,
                    accessibilityPrefix: "Inbox filter"
                ) {
                    filter = .needsReview
                }

                M2ScopePillButton(
                    title: ReviewInboxPresentationFilter.unread.displayName,
                    count: counts.unread,
                    isSelected: filter == .unread,
                    colors: colors,
                    accessibilityPrefix: "Inbox filter"
                ) {
                    filter = .unread
                }

                M2ScopePillButton(
                    title: ReviewInboxPresentationFilter.readPending.displayName,
                    count: counts.readNeedsReview,
                    isSelected: filter == .readPending,
                    colors: colors,
                    accessibilityPrefix: "Inbox filter"
                ) {
                    filter = .readPending
                }

                M2ScopePillButton(
                    title: ReviewInboxPresentationFilter.reviewed.displayName,
                    count: counts.reviewed,
                    isSelected: filter == .reviewed,
                    colors: colors,
                    accessibilityPrefix: "Inbox filter"
                ) {
                    filter = .reviewed
                }

                M2ScopePillButton(
                    title: ReviewInboxPresentationFilter.all.displayName,
                    count: counts.total,
                    isSelected: filter == .all,
                    colors: colors,
                    accessibilityPrefix: "Inbox filter"
                ) {
                    filter = .all
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
        }
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private func libraryScopeBar(scopeBinding: Binding<FullTextSearchScope>) -> some View {
        let allPending = ReviewInboxPresentation.counts(for: entries).needsReview
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                M2ScopePillButton(
                    title: "All Libraries",
                    count: allPending > 0 ? allPending : nil,
                    isSelected: effectiveScope == .allLibraries,
                    colors: colors,
                    accessibilityPrefix: "Inbox library"
                ) {
                    scopeBinding.wrappedValue = .allLibraries
                }

                ForEach(libraries) { library in
                    let libCounts = ReviewInboxPresentation.counts(for: entries, scopeLibraryID: library.id)
                    M2ScopePillButton(
                        title: library.displayName,
                        count: libCounts.needsReview > 0 ? libCounts.needsReview : nil,
                        isSelected: effectiveScope == .library(library.id),
                        colors: colors,
                        accessibilityPrefix: "Inbox library"
                    ) {
                        scopeBinding.wrappedValue = .library(library.id)
                    }
                    .accessibilityLabel(
                        "Inbox library: \(library.displayName), \(libCounts.needsReview) pending review, \(libCounts.unreadNeedsReview) unread, \(libCounts.readNeedsReview) read pending"
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(colors.sidebarBackground.swiftUIColor.opacity(0.85))
    }

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Review inbox storage error: \(message)")
    }

    // MARK: - Content Area

    @ViewBuilder
    private func contentArea(
        visible: [ReviewInboxRowItem],
        duplicates: Set<String>,
        emptyKind: ReviewInboxEmptyStateKind?
    ) -> some View {
        if let errorMessage, !errorMessage.isEmpty, visible.isEmpty {
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "Review Inbox unavailable",
                message: errorMessage,
                colors: colors
            ) {
                if let onRefresh {
                    Button {
                        onRefresh()
                    } label: {
                        M2SecondaryButtonLabel("Retry", systemImage: "arrow.clockwise", colors: colors, tint: .orange)
                    }
                    .buttonStyle(.plain)
                }
            }
        } else if let emptyKind {
            emptyStateView(for: emptyKind)
        } else {
            let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: visible.count) ?? 0
            let showLibraryDisambiguation = (scopeLibraryID == nil)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                            let isDuplicate = entry.isDuplicateFileName || duplicates.contains(entry.fileName.lowercased())

                            ReviewInboxRow(
                                entry: entry,
                                isKeyboardSelected: index == safeIndex,
                                isOpenInReader: selectedDocumentID == entry.documentID,
                                emphasizeDisambiguation: showLibraryDisambiguation || isDuplicate,
                                isDuplicateFileName: isDuplicate,
                                colors: colors,
                                onOpen: {
                                    keyboardSelectedIndex = index
                                    onOpenDocument(entry)
                                },
                                onMarkReviewed: {
                                    onMarkReviewed(entry)
                                },
                                onReopenReview: {
                                    onReopenReview(entry)
                                }
                            )
                            .id(entry.id)
                        }
                    }
                    .padding(10)
                }
                .onChange(of: keyboardSelectedIndex) { _, newIndex in
                    if visible.indices.contains(newIndex) {
                        proxy.scrollTo(visible[newIndex].id, anchor: .center)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func emptyStateView(for kind: ReviewInboxEmptyStateKind) -> some View {
        switch kind {
        case .noLibraries:
            M2EmptyStateView(
                systemImage: "folder.badge.plus",
                tint: colors.accent.swiftUIColor,
                title: "No libraries connected",
                message: "Add a local folder to follow new and revised Markdown notes and HTML reports.",
                colors: colors
            )

        case .awaitingBaseline:
            M2EmptyStateView(
                systemImage: "sparkles",
                tint: colors.accent.swiftUIColor,
                title: "Establishing library baseline",
                message: "Existing notes stay out of your inbox on first scan. New and changed Markdown or HTML files will appear here.",
                colors: colors
            )

        case .allCaughtUp(let reviewedCount):
            M2EmptyStateView(
                systemImage: "checkmark.circle",
                tint: colors.accent.swiftUIColor,
                title: "Nothing waiting for review",
                message: "All revisions in this scope have been marked reviewed in your inbox. New or updated Markdown and HTML files will reappear here automatically.",
                colors: colors
            ) {
                if reviewedCount > 0 {
                    Button {
                        filter = .reviewed
                    } label: {
                        M2SecondaryButtonLabel(
                            reviewedCount == 1 ? "View 1 Reviewed" : "View \(reviewedCount) Reviewed",
                            systemImage: "checkmark.circle",
                            colors: colors
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

        case .noUnreadItems(let readPendingCount, let reviewedCount):
            M2EmptyStateView(
                systemImage: "envelope.open",
                tint: colors.accent.swiftUIColor,
                title: "No unread revisions",
                message: readPendingCount > 0
                    ? "Every current revision has been opened. \(readPendingCount == 1 ? "1 read revision still needs review." : "\(readPendingCount) read revisions still need review.")"
                    : "You have opened every revision in this scope.",
                colors: colors
            ) {
                HStack(spacing: 8) {
                    if readPendingCount > 0 {
                        Button {
                            filter = .needsReview
                        } label: {
                            M2PrimaryButtonLabel(
                                readPendingCount == 1 ? "Show 1 Needs Review" : "Show \(readPendingCount) Needs Review",
                                systemImage: "tray.full",
                                colors: colors
                            )
                        }
                        .buttonStyle(.plain)
                    } else if reviewedCount > 0 {
                        Button {
                            filter = .reviewed
                        } label: {
                            M2SecondaryButtonLabel(
                                reviewedCount == 1 ? "View 1 Reviewed" : "View \(reviewedCount) Reviewed",
                                systemImage: "checkmark.circle",
                                colors: colors
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

        case .noReadPendingItems(let unreadPendingCount, let reviewedCount):
            M2EmptyStateView(
                systemImage: "doc.text.magnifyingglass",
                title: "No read revisions awaiting review",
                message: unreadPendingCount > 0
                    ? "\(unreadPendingCount == 1 ? "1 unopened revision is" : "\(unreadPendingCount) unopened revisions are") waiting to be opened and reviewed."
                    : "Opened revisions that still need an explicit review action will appear here.",
                colors: colors
            ) {
                if unreadPendingCount > 0 {
                    Button {
                        filter = .needsReview
                    } label: {
                        M2PrimaryButtonLabel(
                            unreadPendingCount == 1 ? "Show 1 Needs Review" : "Show \(unreadPendingCount) Needs Review",
                            systemImage: "tray.full",
                            colors: colors
                        )
                    }
                    .buttonStyle(.plain)
                } else if reviewedCount > 0 {
                    Button {
                        filter = .reviewed
                    } label: {
                        M2SecondaryButtonLabel(
                            reviewedCount == 1 ? "View 1 Reviewed" : "View \(reviewedCount) Reviewed",
                            systemImage: "checkmark.circle",
                            colors: colors
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

        case .noReviewedItems(let needsReviewCount):
            M2EmptyStateView(
                systemImage: "checkmark.circle",
                title: "No reviewed revisions yet",
                message: "Opening a file marks it read. Use Mark Reviewed when you finish reviewing a revision in your inbox — separate from formal document approval.",
                colors: colors
            ) {
                if needsReviewCount > 0 {
                    Button {
                        filter = .needsReview
                    } label: {
                        M2PrimaryButtonLabel(
                            needsReviewCount == 1 ? "Show 1 Needs Review" : "Show \(needsReviewCount) Needs Review",
                            systemImage: "tray.full",
                            colors: colors
                        )
                    }
                    .buttonStyle(.plain)
                }
            }

        case .emptyInbox:
            M2EmptyStateView(
                systemImage: "tray",
                title: "Inbox is clear",
                message: "Your initial library scan is treated as a baseline so existing notes do not flood your inbox. New and changed files will appear here.",
                colors: colors
            )
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            M2KeyHint(key: "↑↓", label: "Navigate", colors: colors)
            M2KeyHint(key: "⏎", label: "Open", colors: colors)
            Spacer(minLength: 4)
            Text("Opening marks read · Mark Reviewed clears inbox (not approval)")
                .font(.system(size: 10.5))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.sidebarBackground.swiftUIColor)
    }
}

// MARK: - Inbox Row

private struct ReviewInboxRow: View {
    let entry: ReviewInboxRowItem
    let isKeyboardSelected: Bool
    let isOpenInReader: Bool
    let emphasizeDisambiguation: Bool
    let isDuplicateFileName: Bool
    let colors: ThemePaletteColors
    let onOpen: () -> Void
    let onMarkReviewed: () -> Void
    let onReopenReview: () -> Void

    @State private var isHovered: Bool = false

    private var accessibilitySummary: String {
        var parts: [String] = [
            entry.title,
            M2FormatIcons.accessibleDescription(for: entry.format),
            entry.changeKind.badgeLabel,
            entry.readState.displayName,
            entry.reviewState == .reviewed ? "Reviewed in inbox" : "Needs review"
        ]
        if entry.revisionState.hasUpdatedSinceLastReview {
            parts.append("updated since last review")
        } else if entry.revisionState.hasUpdatedSinceLastRead {
            parts.append("updated since last read")
        }
        parts.append("in \(entry.libraryName)")
        parts.append("path \(entry.relativePath)")
        if let summary = entry.changeSummary, !summary.isEmpty {
            parts.append(summary)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Primary clickable area opens the document to read (marks current revision read, never reviewed)
            Button(action: onOpen) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .center, spacing: 6) {
                        statusIndicator

                        Image(systemName: M2FormatIcons.systemImage(for: entry.format))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(
                                isOpenInReader || isKeyboardSelected
                                    ? colors.accent.swiftUIColor
                                    : (entry.format == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                            )
                            .frame(width: 15)
                            .accessibilityHidden(true)

                        Text(entry.title)
                            .font(.system(size: 13, weight: entry.isUnread ? .semibold : .medium))
                            .foregroundStyle(
                                entry.changeKind == .deleted
                                    ? colors.mutedText.swiftUIColor
                                    : colors.text.swiftUIColor
                            )
                            .strikethrough(entry.changeKind == .deleted, color: colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        changeKindBadge

                        M2FormatBadge(format: entry.format, colors: colors)
                    }

                    // Change summary or rename origin
                    if let detailLine = detailSummaryText {
                        Text(detailLine)
                            .font(.system(size: 11.5))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 29)
                    }

                    // Library + relative path + revision metadata
                    HStack(alignment: .center, spacing: 6) {
                        M2LibraryBadge(
                            name: entry.libraryName,
                            emphasized: emphasizeDisambiguation,
                            colors: colors
                        )

                        if !emphasizeDisambiguation {
                            Text("·")
                                .font(.system(size: 10))
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .accessibilityHidden(true)
                        }

                        Text(entry.relativePath)
                            .font(.system(size: 11, weight: isDuplicateFileName ? .semibold : .regular))
                            .foregroundStyle(
                                emphasizeDisambiguation
                                    ? colors.text.swiftUIColor.opacity(0.82)
                                    : colors.mutedText.swiftUIColor
                            )
                            .lineLimit(1)
                            .truncationMode(.head)

                        if let rev = entry.revisionLabel, !rev.isEmpty {
                            Text(rev)
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(colors.mutedText.swiftUIColor)
                                .lineLimit(1)
                        }
                    }
                    .padding(.leading, 29)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!entry.canOpenDocument)
            .accessibilityLabel(accessibilitySummary)
            .accessibilityHint(
                entry.canOpenDocument
                    ? "Open document to read this revision without marking it reviewed"
                    : "This file was removed from disk"
            )
            .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])

            // Independent read + review state badges and explicit action
            HStack(spacing: 6) {
                readStateBadge
                reviewStateBadge

                if let timestamp = displayTimestamp {
                    Text(timestamp, style: .relative)
                        .font(.system(size: 10.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                explicitActionButton
            }
            .padding(.leading, 29)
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
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityAction(named: entry.needsReview ? "Mark Reviewed" : "Reopen Review") {
            if entry.needsReview {
                onMarkReviewed()
            } else {
                onReopenReview()
            }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private var statusIndicator: some View {
        switch (entry.readState, entry.reviewState) {
        case (.unread, .needsReview):
            // Filled accent dot: unopened and waiting for review
            Circle()
                .fill(colors.accent.swiftUIColor)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

        case (.read, .needsReview):
            // Hollow accent ring: read, still waiting for explicit review
            Circle()
                .strokeBorder(colors.accent.swiftUIColor, lineWidth: 1.75)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

        case (.read, .reviewed):
            // Filled muted check: read and explicitly reviewed in inbox
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.85))
                .frame(width: 10, height: 10)
                .accessibilityHidden(true)

        case (.unread, .reviewed):
            // Outlined muted check: explicitly reviewed in inbox without opening this revision
            Image(systemName: "checkmark.circle")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.85))
                .frame(width: 10, height: 10)
                .accessibilityHidden(true)
        }
    }

    private var changeKindBadge: some View {
        let tint: Color = {
            switch entry.changeKind {
            case .added: return colors.accent.swiftUIColor
            case .modified: return colors.link.swiftUIColor
            case .renamed: return colors.mutedText.swiftUIColor
            case .deleted: return .orange
            }
        }()

        return Text(entry.changeKind.badgeLabel)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(tint.opacity(0.13))
            )
            .overlay(
                Capsule()
                    .stroke(tint.opacity(0.32), lineWidth: 1)
            )
            .fixedSize()
            .accessibilityHidden(true)
    }

    private var readStateBadge: some View {
        let isUnread = entry.isUnread
        return Text(isUnread ? "Unread" : "Read")
            .font(.system(size: 10, weight: isUnread ? .semibold : .medium))
            .foregroundStyle(isUnread ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(
                        isUnread
                            ? colors.accent.swiftUIColor.opacity(0.13)
                            : colors.windowBackground.swiftUIColor
                    )
            )
            .overlay(
                Capsule()
                    .stroke(
                        isUnread
                            ? colors.accent.swiftUIColor.opacity(0.35)
                            : colors.border.swiftUIColor,
                        lineWidth: 1
                    )
            )
            .fixedSize()
            .accessibilityHidden(true)
    }

    private var reviewStateBadge: some View {
        let needsReview = entry.needsReview
        let label: String = {
            if needsReview {
                if entry.revisionState.hasUpdatedSinceLastReview {
                    return "Needs review · New rev"
                }
                return "Needs review"
            }
            return "Reviewed"
        }()

        return Text(label)
            .font(.system(size: 10, weight: needsReview ? .medium : .regular))
            .foregroundStyle(needsReview ? colors.text.swiftUIColor.opacity(0.86) : colors.mutedText.swiftUIColor)
            .lineLimit(1)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var explicitActionButton: some View {
        switch entry.reviewState {
        case .needsReview:
            Button(action: onMarkReviewed) {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark.circle")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text("Mark Reviewed")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(colors.accent.swiftUIColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(colors.accent.swiftUIColor.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(colors.accent.swiftUIColor.opacity(0.38), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Mark this revision as reviewed in your inbox (does not approve the document)")
            .accessibilityLabel("Mark \(entry.title) as reviewed in inbox")
            .accessibilityHint("Clears this revision from Needs Review without approving the document or changing read status")

        case .reviewed:
            Button(action: onReopenReview) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .font(.system(size: 10.5, weight: .medium))
                    Text("Reopen Review")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(colors.mutedText.swiftUIColor)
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
            .help("Return this revision to Needs Review without erasing reading history")
            .accessibilityLabel("Reopen review for \(entry.title)")
            .accessibilityHint("Returns this revision to Needs Review while preserving whether it was read")
        }
    }

    private var detailSummaryText: String? {
        if let summary = entry.changeSummary, !summary.isEmpty {
            return summary
        }
        if case .renamed(let previousPath) = entry.changeKind, let previousPath, !previousPath.isEmpty {
            return "Renamed from \(previousPath)"
        }
        return nil
    }

    private var displayTimestamp: Date? {
        switch entry.reviewState {
        case .needsReview: return entry.detectedAt
        case .reviewed: return entry.reviewedAt ?? entry.detectedAt
        }
    }

    private var rowBackground: Color {
        if isKeyboardSelected {
            return colors.selection.swiftUIColor
        }
        if isOpenInReader {
            return colors.selection.swiftUIColor.opacity(0.55)
        }
        if isHovered {
            return colors.selection.swiftUIColor.opacity(0.4)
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
}
