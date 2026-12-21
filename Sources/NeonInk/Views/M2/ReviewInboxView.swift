import AppKit
import NeonInkCore
import SwiftUI

enum ReviewInboxOfflineState: Equatable, Sendable {
    case scopedLibraryOffline(libraryID: UUID, libraryName: String, hasOtherConnectedLibraries: Bool)
    case allLibrariesOffline(singleLibraryID: UUID?, singleLibraryName: String?)
}

extension DocumentListSelection where Row == ReviewInboxRowItem {
    func nextInboxTarget(in visible: [Row], excluding openDocument: DocumentID?) -> Row? {
        guard visible.indices.contains(index) else { return nil }
        let target = visible[index]
        return target.canOpenDocument && target.documentID != openDocument ? target : nil
    }
}

/// Themed Inbox presentation component tracking per-revision reading and Inbox review independently.
///
/// Only submissions enter Inbox: successful changed MCP writes automatically submit, and explicit
/// `request_review` calls submit or enrich a precise revision. Filesystem-only edits do not enter Inbox.
///
/// Defaults to `ReviewInboxPresentationFilter.needsReview` (all pending submissions, including opened ones).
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
    private let onReconnectLibrary: ((UUID) -> Void)?
    private let canOpenExternalURL: (URL) -> Bool
    private let onOpenExternalURL: (URL) -> Bool
    private let onCopyToPasteboard: (String) -> Void
    private let referenceDate: Date?

    @Environment(AppStore.self) private var store: AppStore?
    @State private var localCursor = DocumentListSelection<ReviewInboxRowItem>()
    private var keyboardSelection: DocumentListSelection<ReviewInboxRowItem> { store?.inboxCursor ?? localCursor }
    @State private var isRefreshHovered: Bool = false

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
        onRefresh: (() -> Void)? = nil,
        onReconnectLibrary: ((UUID) -> Void)? = nil,
        canOpenExternalURL: ((URL) -> Bool)? = nil,
        onOpenExternalURL: ((URL) -> Bool)? = nil,
        onCopyToPasteboard: ((String) -> Void)? = nil,
        referenceDate: Date? = nil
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
        self.onReconnectLibrary = onReconnectLibrary
        self.canOpenExternalURL = canOpenExternalURL ?? { url in
            NSWorkspace.shared.urlForApplication(toOpen: url) != nil
        }
        self.onOpenExternalURL = onOpenExternalURL ?? { url in
            NSWorkspace.shared.open(url)
        }
        self.onCopyToPasteboard = onCopyToPasteboard ?? { value in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
        }
        self.referenceDate = referenceDate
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

    private var availableEntries: [ReviewInboxRowItem] {
        let offlineIDs = Set(libraries.lazy.filter(\.isOffline).map(\.id))
        guard !offlineIDs.isEmpty else { return entries }
        return entries.filter { !offlineIDs.contains($0.documentID.libraryID) }
    }

    private var offlineState: ReviewInboxOfflineState? {
        Self.offlineState(libraries: libraries, scope: effectiveScope)
    }

    private var offlineNoticeMessage: String? {
        Self.offlineNoticeMessage(libraries: libraries, scope: effectiveScope)
    }

    private var counts: ReviewInboxPresentationCounts {
        ReviewInboxPresentation.counts(for: availableEntries, scopeLibraryID: scopeLibraryID)
    }

    private var visibleEntries: [ReviewInboxRowItem] {
        ReviewInboxPresentation.filteredEntries(availableEntries, filter: filter, scopeLibraryID: scopeLibraryID)
    }

    private var scopedBulkReviewAction: ReviewInboxBulkReviewAction? {
        ReviewInboxPresentation.bulkReviewAction(
            entries: availableEntries,
            filter: filter,
            scopeLibraryID: scopeLibraryID,
            scopeLibraryName: scopedLibraryName
        )
    }

    nonisolated static func scopeOptionLabel(for library: SearchLibraryOption) -> String {
        library.isOffline ? "\(library.displayName) (Offline)" : library.displayName
    }

    nonisolated static func offlineState(
        libraries: [SearchLibraryOption],
        scope: FullTextSearchScope
    ) -> ReviewInboxOfflineState? {
        guard !libraries.isEmpty else { return nil }
        let resolved = FullTextSearchPresentation.resolvedScope(scope, availableLibraries: libraries)

        if case .library(let libraryID) = resolved,
           let scopedLibrary = libraries.first(where: { $0.id == libraryID }) {
            guard scopedLibrary.isOffline else { return nil }
            let hasOtherConnected = libraries.contains { $0.id != libraryID && !$0.isOffline }
            return .scopedLibraryOffline(
                libraryID: libraryID,
                libraryName: scopedLibrary.displayName,
                hasOtherConnectedLibraries: hasOtherConnected
            )
        }

        if libraries.allSatisfy(\.isOffline) {
            if libraries.count == 1, let onlyLibrary = libraries.first {
                return .allLibrariesOffline(
                    singleLibraryID: onlyLibrary.id,
                    singleLibraryName: onlyLibrary.displayName
                )
            }
            return .allLibrariesOffline(singleLibraryID: nil, singleLibraryName: nil)
        }

        return nil
    }

    nonisolated static func offlineNoticeMessage(
        libraries: [SearchLibraryOption],
        scope: FullTextSearchScope
    ) -> String? {
        guard !libraries.isEmpty else { return nil }
        guard offlineState(libraries: libraries, scope: scope) == nil else { return nil }
        let resolved = FullTextSearchPresentation.resolvedScope(scope, availableLibraries: libraries)
        guard resolved == .allLibraries else { return nil }

        let offlineLibraries = libraries.filter(\.isOffline)
        guard !offlineLibraries.isEmpty else { return nil }
        if offlineLibraries.count == 1, let offline = offlineLibraries.first {
            return "“\(offline.displayName)” is offline. Its submissions are hidden until it is reconnected."
        }
        return "\(offlineLibraries.count) libraries are offline. Their submissions are hidden until they are reconnected."
    }

    public var body: some View {
        let currentAvailable = availableEntries
        let currentVisible = visibleEntries
        let duplicates = ReviewInboxPresentation.duplicateFileNames(in: currentVisible)
        let currentCounts = counts
        let currentOfflineState = offlineState
        let currentOfflineNotice = offlineNoticeMessage
        let emptyKind = ReviewInboxPresentation.emptyState(
            hasConnectedLibraries: hasConnectedLibraries,
            baselineEstablished: baselineEstablished,
            allEntries: currentAvailable,
            visibleEntries: currentVisible,
            filter: filter,
            scopeLibraryID: scopeLibraryID
        )

        VStack(spacing: 0) {
            header(counts: currentCounts)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            HStack(spacing: 6) {
                filterBar
                if let scopeBinding, libraries.count > 1 {
                    libraryScopeBar(scopeBinding: scopeBinding)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(colors.sidebarBackground.swiftUIColor)
            Divider()

            if let errorMessage, !errorMessage.isEmpty {
                errorBanner(message: errorMessage)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let currentOfflineNotice {
                offlineNoticeBanner(message: currentOfflineNotice)
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            contentArea(
                visible: currentVisible,
                duplicates: duplicates,
                offlineState: currentOfflineState,
                hasOfflineLibrariesInAllScope: currentOfflineNotice != nil,
                emptyKind: emptyKind
            )

            let receipt = store?.inboxReviewReceipt
            let target = keyboardSelection.nextInboxTarget(in: currentVisible, excluding: selectedDocumentID)
            if receipt != nil || target != nil {
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
                footer(receipt: receipt, target: target)
            }
        }
        .background(colors.listBackground.swiftUIColor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(currentVisible.indices.contains(keyboardSelection.index)
            ? "Inbox, \(currentVisible[keyboardSelection.index].relativePath), \(keyboardSelection.index + 1) of \(currentVisible.count)"
            : "Inbox, no visible submissions")
        .modifier(DocumentListKeyHandler(
            pane: .reviewInbox,
            rows: currentOfflineState == nil && emptyKind == nil ? currentVisible : [],
            selection: keyboardSelection,
            sameIdentity: { $0.documentID == $1.documentID }
        ) { entry in
            guard entry.canOpenDocument else { return false }
            onOpenDocument(entry)
            return true
        })
        .onChange(of: filter) { _, _ in
            keyboardSelection.index = 0
        }
        .onChange(of: scopeLibraryID) { _, _ in
            keyboardSelection.index = 0
        }
        .onChange(of: currentVisible.count) { _, newCount in
            keyboardSelection.index = M2KeyboardNavigation.clampedIndex(keyboardSelection.index, count: newCount) ?? 0
        }
    }

    // MARK: - Header & Filter Bars

    private func header(counts: ReviewInboxPresentationCounts) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(colors.accent.swiftUIColor)
                        .accessibilityHidden(true)

                    Text("Needs review · \(counts.needsReview)")
                        .lineLimit(1)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .accessibilityAddTraits(.isHeader)
                }

                Spacer(minLength: 4)

                if isRefreshing {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Refreshing Inbox")
                }

                if let onMarkEntriesReviewed, let bulkAction = scopedBulkReviewAction {
                    Menu {
                        Button(bulkAction.buttonTitle) { onMarkEntriesReviewed(bulkAction.targets) }
                            .accessibilityLabel(bulkAction.accessibilityLabel)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(bulkAction.helpText)
                    .accessibilityLabel("Inbox actions")
                }

                if let onRefresh {
                    Button {
                        onRefresh()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(
                                isRefreshHovered
                                    ? colors.text.swiftUIColor
                                    : colors.mutedText.swiftUIColor
                            )
                            .frame(width: 24, height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(
                                        isRefreshHovered
                                            ? colors.selection.swiftUIColor.opacity(0.6)
                                            : colors.listBackground.swiftUIColor
                                    )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        isRefreshHovered = hovering
                    }
                    .help("Refresh Inbox")
                    .accessibilityLabel("Refresh Inbox")
                }
            }

            if counts.needsReview > 0 {
                Text("\(counts.unreadNeedsReview) unopened")
                    .font(.system(size: 11))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .accessibilityLabel(
                        "\(counts.unreadNeedsReview) unopened awaiting review, \(counts.readNeedsReview) read and still awaiting review"
                    )
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
    }

    private var filterBar: some View {
        Picker("Filter Inbox", selection: $filter) {
            Text("Needs Review").tag(ReviewInboxPresentationFilter.needsReview)
            Text("Unread").tag(ReviewInboxPresentationFilter.unread)
            Text("Read Pending").tag(ReviewInboxPresentationFilter.readPending)
            Text("Reviewed").tag(ReviewInboxPresentationFilter.reviewed)
            Text("All").tag(ReviewInboxPresentationFilter.all)
        }
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
        .help("Filter Inbox submissions by review and read state")
        .accessibilityLabel("Filter Inbox submissions")
    }

    private func libraryScopeBar(scopeBinding: Binding<FullTextSearchScope>) -> some View {
        Picker("Filter Inbox by library", selection: scopeBinding) {
            Text("All Libraries").tag(FullTextSearchScope.allLibraries)
            ForEach(libraries) { library in
                Text(verbatim: Self.scopeOptionLabel(for: library))
                    .tag(FullTextSearchScope.library(library.id))
            }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity, alignment: .trailing)
        .help("Limit Inbox to submissions in one library")
        .accessibilityLabel("Filter Inbox by library")
    }

    private func offlineNoticeBanner(message: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(verbatim: message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Offline library notice: \(message)")
    }

    private func errorBanner(message: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(verbatim: message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Inbox storage error: \(message)")
    }

    // MARK: - Content Area

    @ViewBuilder
    private func contentArea(
        visible: [ReviewInboxRowItem],
        duplicates: Set<String>,
        offlineState: ReviewInboxOfflineState?,
        hasOfflineLibrariesInAllScope: Bool,
        emptyKind: ReviewInboxEmptyStateKind?
    ) -> some View {
        if let offlineState {
            offlineStateView(for: offlineState)
        } else if let errorMessage, !errorMessage.isEmpty, visible.isEmpty {
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "Inbox unavailable",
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
            emptyStateView(
                for: emptyKind,
                hasOfflineLibrariesInAllScope: hasOfflineLibrariesInAllScope
            )
        } else if let fixedDate = referenceDate {
            rowsList(visible: visible, duplicates: duplicates, now: fixedDate)
        } else {
            TimelineView(.everyMinute) { context in
                rowsList(visible: visible, duplicates: duplicates, now: context.date)
            }
        }
    }

    @ViewBuilder
    private func offlineStateView(for state: ReviewInboxOfflineState) -> some View {
        switch state {
        case .scopedLibraryOffline(let libraryID, let libraryName, let hasOtherConnectedLibraries):
            let showAllLibrariesButton = hasOtherConnectedLibraries && scopeBinding != nil
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "“\(libraryName)” is offline",
                message: "This folder could not be reached. Pending submissions for this library stay saved and will reappear when it is reconnected.",
                colors: colors
            ) {
                if onReconnectLibrary != nil || showAllLibrariesButton {
                    HStack(spacing: 8) {
                        if let onReconnectLibrary {
                            Button {
                                onReconnectLibrary(libraryID)
                            } label: {
                                M2SecondaryButtonLabel(
                                    "Reconnect Folder…",
                                    systemImage: "arrow.triangle.2.circlepath",
                                    colors: colors,
                                    tint: .orange
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Reconnect \(libraryName)")
                        }

                        if showAllLibrariesButton, let scopeBinding {
                            Button {
                                scopeBinding.wrappedValue = .allLibraries
                            } label: {
                                M2SecondaryButtonLabel("All Libraries", colors: colors)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Show All Libraries")
                        }
                    }
                }
            }

        case .allLibrariesOffline(let singleLibraryID, let singleLibraryName):
            let title = singleLibraryName.map { "“\($0)” is offline" } ?? "All libraries are offline"
            let message = singleLibraryName != nil
                ? "This folder could not be reached. Pending submissions for this library stay saved and will reappear when it is reconnected."
                : "Reconnect a library folder from the sidebar to review pending submissions."
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: title,
                message: message,
                colors: colors
            ) {
                if let singleLibraryID, let singleLibraryName, let onReconnectLibrary {
                    Button {
                        onReconnectLibrary(singleLibraryID)
                    } label: {
                        M2SecondaryButtonLabel(
                            "Reconnect Folder…",
                            systemImage: "arrow.triangle.2.circlepath",
                            colors: colors,
                            tint: .orange
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Reconnect \(singleLibraryName)")
                }
            }
        }
    }

    private func rowsList(
        visible: [ReviewInboxRowItem],
        duplicates: Set<String>,
        now: Date
    ) -> some View {
        let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelection.index, count: visible.count) ?? 0
        let showLibraryDisambiguation = (scopeLibraryID == nil)

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                        let isDuplicate = entry.isDuplicateFileName || duplicates.contains(entry.fileName.lowercased())

                        ReviewInboxRowView(
                            entry: entry,
                            location: store?.displayLocation(entry.documentID) ?? entry.libraryName,
                            isKeyboardSelected: index == safeIndex,
                            isOpenInReader: selectedDocumentID == entry.documentID,
                            emphasizeDisambiguation: showLibraryDisambiguation || isDuplicate,
                            isDuplicateFileName: isDuplicate,
                            referenceDate: now,
                            colors: colors,
                            canOpenExternalURL: canOpenExternalURL,
                            onOpenExternalURL: onOpenExternalURL,
                            onCopyToPasteboard: onCopyToPasteboard,
                            onOpen: {
                                keyboardSelection.index = index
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
            .onChange(of: keyboardSelection.index, initial: true) { _, newIndex in
                if visible.indices.contains(newIndex) {
                    proxy.scrollTo(visible[newIndex].id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func emptyStateView(
        for kind: ReviewInboxEmptyStateKind,
        hasOfflineLibrariesInAllScope: Bool
    ) -> some View {
        switch kind {
        case .noLibraries:
            M2EmptyStateView(
                systemImage: "folder.badge.plus",
                tint: colors.accent.swiftUIColor,
                title: "No libraries connected",
                message: "Add a local folder and share it over MCP to receive Markdown documents and HTML reports in your Inbox.",
                colors: colors
            )

        case .awaitingBaseline:
            M2EmptyStateView(
                systemImage: "sparkles",
                tint: colors.accent.swiftUIColor,
                title: "Preparing library baseline",
                message: "Existing notes stay out of your Inbox. Documents written over MCP or submitted with a review request will appear here.",
                colors: colors
            )

        case .allCaughtUp(let reviewedCount):
            M2EmptyStateView(
                systemImage: "checkmark.circle",
                tint: colors.accent.swiftUIColor,
                title: "Nothing waiting for review",
                message: "All submissions in this scope have been marked reviewed in your Inbox. New MCP writes or review requests will appear here.",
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
                title: "No unread submissions",
                message: readPendingCount > 0
                    ? "Every current submission has been opened. \(readPendingCount == 1 ? "1 read submission still needs review." : "\(readPendingCount) read submissions still need review.")"
                    : "You have opened every submission in this scope.",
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
                title: "No read submissions awaiting review",
                message: unreadPendingCount > 0
                    ? "\(unreadPendingCount == 1 ? "1 unopened submission is" : "\(unreadPendingCount) unopened submissions are") waiting to be opened and reviewed."
                    : "Opened submissions that still need an explicit Mark Reviewed action will appear here.",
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
                title: "No reviewed submissions yet",
                message: "Opening a submission marks it read. Use Mark Reviewed when you finish reviewing it in your Inbox — separate from formal document approval.",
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
                title: hasOfflineLibrariesInAllScope ? "Connected libraries are clear" : "Inbox is clear",
                message: hasOfflineLibrariesInAllScope
                    ? "No submissions are waiting in your connected libraries. Offline libraries stay hidden until reconnected."
                    : "Documents written over MCP automatically appear here, along with explicit review requests. Filesystem-only edits stay out of your Inbox.",
                colors: colors
            )
        }
    }

    // MARK: - Footer

    private func footer(receipt: ReviewInboxRowItem?, target: ReviewInboxRowItem?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let receipt {
                let path = "\(receipt.libraryName) › \(receipt.relativePath)"
                HStack(spacing: 8) {
                    Text("Reviewed · \(receipt.isDuplicateFileName ? path : receipt.fileName)")
                        .lineLimit(1).truncationMode(.middle)
                        .help(path)
                    Spacer(minLength: 4)
                    InboxUndoButton(receipt: receipt, reopen: onReopenReview)
                }
            }
            if let target {
                Text("Return opens \(target.title)").font(.callout).lineLimit(2)
                    .help("\(target.libraryName) › \(target.relativePath)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(colors.text.swiftUIColor)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.sidebarBackground.swiftUIColor)
    }
}

struct InboxUndoButton: View {
    let receipt: ReviewInboxRowItem
    let reopen: (ReviewInboxRowItem) -> Void
    @Environment(AppStore.self) private var store: AppStore?
    @Environment(AppSceneCoordinator.self) private var coordinator: AppSceneCoordinator?

    var body: some View {
        Button("Undo") {
            // Hand focus back before removing the button, so macOS doesn't select the sidebar.
            if let store, store.isReviewInboxSelected, !store.isDistractionFree {
                coordinator?.requestedPaneFocus = .reviewInbox
            }
            reopen(receipt)
        }
        .fixedSize()
        .accessibilityLabel("Undo Mark Reviewed for \(receipt.libraryName) › \(receipt.relativePath)")
        .help("Reopen Review for \(receipt.fileName). Approval stays unchanged.")
    }
}
