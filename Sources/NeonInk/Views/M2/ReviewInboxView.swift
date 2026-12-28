import AppKit
import NeonInkCore
import NeonInkRendering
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
/// Only submissions enter Inbox: libraries can opt into automatic requests for agent edits, and explicit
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
    private let onRefreshLibraries: (([UUID]) -> Void)?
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
        onRefreshLibraries: (([UUID]) -> Void)? = nil,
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
        self.onRefreshLibraries = onRefreshLibraries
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

    /// Offline libraries in the current scope, whether or not others are still connected.
    private var offlineLibraries: OfflineLibraries? {
        OfflineLibraries(libraries.compactMap { library in
            guard library.isOffline, scopeLibraryID == nil || scopeLibraryID == library.id else { return nil }
            return store?.offlineLibrary(library.id) ?? .init(id: library.id, name: library.displayName)
        })
    }

    private func offlineActions(_ offline: OfflineLibraries, controlSize: ControlSize = .regular) -> OfflineLibraryActions? {
        guard let onRefreshLibraries, let onReconnectLibrary else { return nil }
        return OfflineLibraryActions(
            libraries: offline, isRefreshing: isRefreshing || offline.items.contains { store?.scanningLibraryIDs.contains($0.id) == true },
            controlSize: controlSize, refresh: onRefreshLibraries, reconnect: onReconnectLibrary
        )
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

    enum StorageError: Equatable {
        case banner(String)
        case unavailable(String)

        init?(_ message: String?, hasRows: Bool, offlineState: ReviewInboxOfflineState?) {
            guard let message, !message.isEmpty else { return nil }
            self = hasRows || offlineState != nil ? .banner(message) : .unavailable(message)
        }
    }

    public var body: some View {
        let currentAvailable = availableEntries
        let currentVisible = visibleEntries
        let currentCounts = counts
        let currentOfflineState = offlineState
        let storageError = StorageError(errorMessage, hasRows: !currentVisible.isEmpty, offlineState: currentOfflineState)
        let offline = offlineLibraries
        // Offline libraries fill the pane when nothing else is connected.
        let notice = currentOfflineState == nil ? offline : nil
        let emptyKind = ReviewInboxPresentation.emptyState(
            hasConnectedLibraries: hasConnectedLibraries,
            baselineEstablished: baselineEstablished,
            allEntries: currentAvailable,
            visibleEntries: currentVisible,
            filter: filter,
            scopeLibraryID: scopeLibraryID
        )

        VStack(spacing: 0) {
            header(counts: currentCounts, pending: Self.pendingSummary(currentCounts, zeroIsKnown: zeroIsKnown))

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            Group {
                if let scopeBinding, libraries.count > 1 {
                    // Stack the menus before either label gets too short to read.
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) {
                            filterBar(counts: currentCounts)
                            libraryScopeBar(scopeBinding: scopeBinding).frame(minWidth: 125, idealWidth: 125, maxWidth: .infinity)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            filterBar(counts: currentCounts)
                            libraryScopeBar(scopeBinding: scopeBinding, alignment: .leading)
                        }
                    }
                } else {
                    filterBar(counts: currentCounts)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(colors.sidebarBackground.swiftUIColor)
            Divider()

            if case .banner(let errorMessage) = storageError {
                warningBanner(message: errorMessage, accessibilityPrefix: "Inbox storage error")
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let notice {
                OfflineInboxNotice(libraries: notice, colors: colors, actions: offlineActions(notice, controlSize: .small))
                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            contentArea(
                visible: currentVisible,
                offlineState: currentOfflineState,
                storageError: storageError,
                offline: offline,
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
        // The split view also measures this column when very narrow, where a
        // warning wraps into a tall strip. Without a minimum of zero, that
        // height pushes every column out of the window.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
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

    /// A zero is only true once every request in scope has loaded. A larger count always matches the list.
    nonisolated static func zeroIsKnown(
        libraries: [SearchLibraryOption], scope: FullTextSearchScope,
        hasConnectedLibraries: Bool, baselineEstablished: Bool, errorMessage: String?
    ) -> Bool {
        guard hasConnectedLibraries, baselineEstablished, errorMessage?.isEmpty != false else { return false }
        let scopeID = FullTextSearchPresentation.resolvedScope(scope, availableLibraries: libraries).libraryID
        return !libraries.contains { $0.isOffline && (scopeID == nil || $0.id == scopeID) }
    }

    private var zeroIsKnown: Bool {
        Self.zeroIsKnown(libraries: libraries, scope: effectiveScope, hasConnectedLibraries: hasConnectedLibraries,
                         baselineEstablished: baselineEstablished, errorMessage: errorMessage)
    }

    /// Work still waiting, whichever filter is selected.
    nonisolated static func pendingSummary(_ counts: ReviewInboxPresentationCounts, zeroIsKnown: Bool) -> String? {
        if counts.needsReview > 0 { return "\(counts.needsReview) pending" }
        return zeroIsKnown ? "No pending requests" : nil
    }

    nonisolated static func filterLabel(
        _ filter: ReviewInboxPresentationFilter, counts: ReviewInboxPresentationCounts, zeroIsKnown: Bool
    ) -> String {
        let count = counts.count(for: filter)
        return count > 0 || zeroIsKnown ? "\(filter.title) · \(count)" : filter.title
    }

    private func header(counts: ReviewInboxPresentationCounts, pending: String?) -> some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "tray.full")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Inbox")
                    .lineLimit(1)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .accessibilityAddTraits(.isHeader)
            }
            .fixedSize()

            Spacer(minLength: 4)

            if let pending {
                Text(pending)
                    .font(.system(size: 11))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .help(counts.needsReview > 0 ? "\(counts.unreadNeedsReview) not opened yet" : "")
                    .accessibilityLabel(counts.needsReview > 0
                        ? "\(pending), \(counts.unreadNeedsReview) unopened, \(counts.readNeedsReview) read"
                        : pending)
            }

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
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
    }

    private func filterBar(counts: ReviewInboxPresentationCounts) -> some View {
        let zeroIsKnown = zeroIsKnown
        return Picker("Filter Inbox", selection: $filter) {
            ForEach(ReviewInboxPresentationFilter.allCases) { option in
                Text(Self.filterLabel(option, counts: counts, zeroIsKnown: zeroIsKnown)).tag(option)
            }
        }
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
        .help("Filter Inbox submissions by review and read state")
        .accessibilityLabel("Filter Inbox submissions")
    }

    private func libraryScopeBar(scopeBinding: Binding<FullTextSearchScope>, alignment: Alignment = .trailing) -> some View {
        Picker("Filter Inbox by library", selection: scopeBinding) {
            Text("All Libraries").tag(FullTextSearchScope.allLibraries)
            ForEach(libraries) { library in
                Text(verbatim: Self.scopeOptionLabel(for: library))
                    .tag(FullTextSearchScope.library(library.id))
            }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity, alignment: alignment)
        .help("Limit Inbox to submissions in one library")
        .accessibilityLabel("Filter Inbox by library")
    }

    private func warningBanner(message: String, accessibilityPrefix: String) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.orange)
                .accessibilityHidden(true)

            Text(verbatim: message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(4)
                .help(message)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(accessibilityPrefix): \(message)")
    }

    // MARK: - Content Area

    @ViewBuilder
    private func contentArea(
        visible: [ReviewInboxRowItem],
        offlineState: ReviewInboxOfflineState?,
        storageError: StorageError?,
        offline: OfflineLibraries?,
        emptyKind: ReviewInboxEmptyStateKind?
    ) -> some View {
        if let offlineState, let offline {
            offlineStateView(for: offlineState, libraries: offline)
        } else if case .unavailable(let errorMessage) = storageError {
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
        } else if visible.isEmpty, case .caughtUp = store?.restingReader {
            Spacer()
        } else if let emptyKind {
            emptyStateView(
                for: emptyKind,
                place: offline == nil ? nil : OfflineLibraries.connectedScope(libraries)
            )
        } else if let fixedDate = referenceDate {
            rowsList(visible: visible, now: fixedDate)
        } else {
            TimelineView(.everyMinute) { context in
                rowsList(visible: visible, now: context.date)
            }
        }
    }

    private func offlineStateView(for state: ReviewInboxOfflineState, libraries offline: OfflineLibraries) -> some View {
        let canShowOthers = if case .scopedLibraryOffline(_, _, true) = state { scopeBinding != nil } else { false }
        return M2EmptyStateView(
            systemImage: "folder.badge.questionmark",
            title: offline.single == nil ? "All libraries are offline" : offline.title,
            message: (offline.single == nil ? "Their" : "Its") + " requests are saved and come back when you reconnect. " + offline.guidance,
            colors: colors
        ) {
            VStack(spacing: 8) {
                offlineActions(offline)
                if canShowOthers, let scopeBinding {
                    Button("Show All Libraries") { scopeBinding.wrappedValue = .allLibraries }
                        .buttonStyle(.link)
                }
            }
        }
    }

    private func rowsList(
        visible: [ReviewInboxRowItem],
        now: Date
    ) -> some View {
        let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelection.index, count: visible.count) ?? 0

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, entry in
                        ReviewInboxRowView(
                            entry: entry,
                            location: store?.displayLocation(entry.documentID) ?? entry.libraryName,
                            isKeyboardSelected: index == safeIndex,
                            isOpenInReader: selectedDocumentID == entry.documentID,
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

    private func needsReviewFilterButton(count: Int) -> some View {
        Button {
            filter = .needsReview
        } label: {
            M2PrimaryButtonLabel(
                "Needs Review (\(count))",
                systemImage: "tray.full",
                colors: colors
            )
        }
        .buttonStyle(.plain)
    }

    private func viewReviewedFilterButton(count: Int) -> some View {
        Button {
            filter = .reviewed
        } label: {
            M2SecondaryButtonLabel(
                "View Reviewed (\(count))",
                systemImage: "checkmark.circle",
                colors: colors
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func emptyStateView(
        for kind: ReviewInboxEmptyStateKind,
        place: String?
    ) -> some View {
        // Say which libraries this covers while others are offline.
        let suffix = place.map { " in \($0)" } ?? ""
        switch kind {
        case .noLibraries:
            M2EmptyStateView(
                systemImage: "folder.badge.plus",
                tint: colors.accent.swiftUIColor,
                title: "No libraries connected",
                message: "Add a folder, then choose what agents can access in Settings.",
                colors: colors
            )

        case .awaitingBaseline:
            M2EmptyStateView(
                systemImage: "sparkles",
                tint: colors.accent.swiftUIColor,
                title: "Checking existing files…",
                message: "Existing notes stay out of your Inbox. New submissions from agents will appear here.",
                colors: colors
            )

        case .allCaughtUp(let reviewedCount):
            M2EmptyStateView(
                systemImage: "checkmark.circle",
                tint: colors.accent.swiftUIColor,
                title: "All caught up" + suffix,
                message: scopedLibraryName.map { "Nothing is waiting for review in “\($0)”." } ?? "Nothing is waiting for review here.",
                colors: colors
            ) {
                if reviewedCount > 0 {
                    viewReviewedFilterButton(count: reviewedCount)
                }
            }

        case .noUnreadItems(let readPendingCount, let reviewedCount):
            M2EmptyStateView(
                systemImage: "envelope.open",
                tint: colors.accent.swiftUIColor,
                title: "No unread submissions" + suffix,
                message: readPendingCount > 0
                    ? "You still have \(readPendingCount) to review."
                    : "You’ve opened everything here.",
                colors: colors
            ) {
                if readPendingCount > 0 {
                    needsReviewFilterButton(count: readPendingCount)
                } else if reviewedCount > 0 {
                    viewReviewedFilterButton(count: reviewedCount)
                }
            }

        case .noReadPendingItems(let unreadPendingCount, let reviewedCount):
            M2EmptyStateView(
                systemImage: "doc.text.magnifyingglass",
                title: "No opened items need review" + suffix,
                message: unreadPendingCount > 0
                    ? "You have \(unreadPendingCount) unread."
                    : "Items you open stay here until you mark them reviewed.",
                colors: colors
            ) {
                if unreadPendingCount > 0 {
                    needsReviewFilterButton(count: unreadPendingCount)
                } else if reviewedCount > 0 {
                    viewReviewedFilterButton(count: reviewedCount)
                }
            }

        case .noReviewedItems(let needsReviewCount):
            M2EmptyStateView(
                systemImage: "checkmark.circle",
                title: "No reviewed submissions yet" + suffix,
                message: "Opening an item marks it as read. Choose Mark Reviewed when you’re done. Approval is a separate step.",
                colors: colors
            ) {
                if needsReviewCount > 0 {
                    needsReviewFilterButton(count: needsReviewCount)
                }
            }

        case .emptyInbox:
            M2EmptyStateView(
                systemImage: "tray",
                title: place == nil ? "Your Inbox is empty" : "All caught up" + suffix,
                message: place != nil
                    ? "Nothing is waiting for review here."
                    : "Review requests from your agents appear here. Your own edits stay out of the Inbox.",
                colors: colors
            )
        }
    }

    // MARK: - Footer

    private func footer(receipt: ReviewInboxRowItem?, target: ReviewInboxRowItem?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let receipt {
                let path = receipt.qualifiedPath(in: store)
                HStack(spacing: 8) {
                    Text("Reviewed · \(receipt.isDuplicateFileName ? path : receipt.fileName)")
                        .lineLimit(1).truncationMode(.middle)
                        .help(path)
                    Spacer(minLength: 4)
                    InboxUndoButton(receipt: receipt, reopen: onReopenReview)
                }
            }
            if let target {
                Text("Return opens \(target.isDuplicateFileName ? target.qualifiedPath(in: store) : target.fileName)")
                    .font(.callout).lineLimit(2).truncationMode(.middle)
                    .help(target.qualifiedPath(in: store))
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
        .accessibilityLabel("Undo Mark Reviewed for \(receipt.qualifiedPath(in: store))")
        .help("Reopen Review for \(receipt.fileName). Approval stays unchanged.")
    }
}
