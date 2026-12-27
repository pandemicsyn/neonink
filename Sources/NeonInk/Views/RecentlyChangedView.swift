import NeonInkCore
import NeonInkRendering
import SwiftUI

/// File changes and recorded agent sessions across connected libraries.
struct RecentlyChangedView: View {
    private let items: [RecentlyChangedRowItem]
    private let libraries: [SearchLibraryOption]
    @Binding private var scope: FullTextSearchScope
    private let selectedDocumentID: DocumentID?
    private let scanningLibraryIDs: Set<UUID>
    private let isLoading: Bool
    private let colors: ThemePaletteColors
    private let onOpenDocument: (RecentlyChangedRowItem) -> Void
    private let onAddLibrary: () -> Void
    private let onReconnectLibrary: (UUID) -> Void
    private let onRefresh: () -> Void

    @Environment(AppStore.self) private var store: AppStore?
    @State private var localCursor = DocumentListSelection<RecentlyChangedRowItem>()
    private var keyboardSelection: DocumentListSelection<RecentlyChangedRowItem> { store?.recentCursor ?? localCursor }

    init(
        items: [RecentlyChangedRowItem],
        libraries: [SearchLibraryOption],
        scope: Binding<FullTextSearchScope>,
        selectedDocumentID: DocumentID?,
        scanningLibraryIDs: Set<UUID>,
        isLoading: Bool = false,
        colors: ThemePaletteColors,
        onOpenDocument: @escaping (RecentlyChangedRowItem) -> Void,
        onAddLibrary: @escaping () -> Void,
        onReconnectLibrary: @escaping (UUID) -> Void,
        onRefresh: @escaping () -> Void
    ) {
        self.items = items
        self.libraries = libraries
        self._scope = scope
        self.selectedDocumentID = selectedDocumentID
        self.scanningLibraryIDs = scanningLibraryIDs
        self.isLoading = isLoading
        self.colors = colors
        self.onOpenDocument = onOpenDocument
        self.onAddLibrary = onAddLibrary
        self.onReconnectLibrary = onReconnectLibrary
        self.onRefresh = onRefresh
    }

    private var effectiveScope: FullTextSearchScope {
        FullTextSearchPresentation.resolvedScope(scope, availableLibraries: libraries)
    }

    private var isScanningInScope: Bool {
        switch effectiveScope {
        case .allLibraries:
            return libraries.contains { !$0.isOffline && scanningLibraryIDs.contains($0.id) }
        case .library(let libID):
            return scanningLibraryIDs.contains(libID)
        }
    }

    private var isBusyInScope: Bool {
        isScanningInScope || isLoading
    }

    private var emptyStateKind: RecentlyChangedEmptyStateKind? {
        RecentlyChangedPresentation.emptyState(
            libraries: libraries,
            scope: scope,
            visibleItems: items,
            scanningLibraryIDs: scanningLibraryIDs,
            isLoading: isLoading,
            showOnlyChangesSinceReading: store?.showOnlyChangesSinceReading == true
        )
    }

    var body: some View {
        let currentItems = items
        let currentEmptyKind = emptyStateKind
        let readerExplains: Bool = switch store?.restingReader {
        case .noChanges, .noRecent: true
        default: false
        }

        VStack(spacing: 0) {
            header(documentCount: store?.showOnlyChangesSinceReading == true
                ? currentItems.count(where: { $0.sessionDate == nil })
                : store?.recentChanges.visibleItems.count ?? currentItems.count, showCount: currentEmptyKind == nil || readerExplains)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if libraries.count > 1 {
                libraryScopeBar

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let store, !libraries.isEmpty {
                Toggle("Changed since I read it", isOn: Bindable(store).showOnlyChangesSinceReading)
                    .toggleStyle(.checkbox)
                    .help("Show only files that changed after you read them.")
                    .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
            if readerExplains {
                Spacer()
            } else {
                contentArea(items: currentItems, emptyKind: currentEmptyKind)
            }

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer
        }
        .background(colors.listBackground.swiftUIColor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(currentItems.indices.contains(keyboardSelection.index)
            ? "Changes, \(currentItems[keyboardSelection.index].summary), \(keyboardSelection.index + 1) of \(currentItems.count)"
            : "Changes, no visible documents")
        .modifier(DocumentListKeyHandler(
            pane: .recentlyChanged,
            rows: currentEmptyKind == nil ? currentItems : [],
            selection: keyboardSelection,
            sameIdentity: { $0.id == $1.id }
        ) { item in
            onOpenDocument(item)
            return true
        })
        .onReceive(NotificationCenter.default.publisher(for: AgentEditStore.didChange)) { notification in
            if let store, notification.object as? URL == store.recentChanges.activity?.fileURL {
                store.recentChanges.reloadHistory()
            }
        }
        .onAppear {
            if !keyboardSelection.hasInitialSelection && !currentItems.isEmpty {
                syncKeyboardSelection(with: currentItems)
                keyboardSelection.hasInitialSelection = true
            }
        }
        .onChange(of: scope) { _, _ in
            keyboardSelection.index = 0
        }
        .onChange(of: selectedDocumentID) { _, _ in
            syncKeyboardSelection(with: currentItems)
        }
        .onChange(of: currentItems.count) { _, newCount in
            if !keyboardSelection.hasInitialSelection && newCount > 0 {
                syncKeyboardSelection(with: currentItems)
                keyboardSelection.hasInitialSelection = true
            } else {
                keyboardSelection.index = M2KeyboardNavigation.clampedIndex(keyboardSelection.index, count: newCount) ?? 0
            }
        }
    }

    private func syncKeyboardSelection(with currentItems: [RecentlyChangedRowItem]) {
        if let selectedDocumentID,
           let matchIndex = currentItems.firstIndex(where: { $0.files.isEmpty && $0.available && $0.documentID == selectedDocumentID }) {
            keyboardSelection.index = matchIndex
        } else {
            keyboardSelection.index = M2KeyboardNavigation.clampedIndex(keyboardSelection.index, count: currentItems.count) ?? 0
        }
    }

    // MARK: - Header & Scope Bar

    private func header(documentCount: Int, showCount: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "clock")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Changes").help("Agents supply their own names and session details. Neon Ink doesn’t verify them.")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }
            .layoutPriority(1)

            Spacer(minLength: 4)

            if isBusyInScope {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel(isScanningInScope ? "Scanning libraries" : "Checking for changes")
            } else if showCount {
                let countLabel = documentCount == 1 ? "1 entry" : "\(documentCount) entries"
                ViewThatFits(in: .horizontal) {
                    Text(countLabel).fixedSize()
                    Text(documentCount, format: .number).monospacedDigit()
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .accessibilityLabel(countLabel)
            }

            if !libraries.isEmpty {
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
                .help("Refresh Libraries (⌘R)")
                .accessibilityLabel("Refresh Changes")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
    }

    private var libraryScopeBar: some View {
        Picker("Show changes in", selection: $scope) {
            Text("All Libraries").tag(FullTextSearchScope.allLibraries)
            ForEach(libraries) { library in
                Text(library.isOffline ? "\(library.displayName) (Offline)" : library.displayName)
                    .tag(FullTextSearchScope.library(library.id))
            }
        }
        .labelsHidden()
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    // MARK: - Content Area

    @ViewBuilder
    private func contentArea(
        items: [RecentlyChangedRowItem],
        emptyKind: RecentlyChangedEmptyStateKind?
    ) -> some View {
        if let emptyKind {
            emptyStateView(for: emptyKind)
        } else {
            TimelineView(.everyMinute) { context in
                rowsList(items: items, now: context.date)
            }
        }
    }

    static func sameDay(_ first: Date?, _ second: Date?) -> Bool {
        guard let first, let second else { return first == second }
        return Calendar.current.isDate(first, inSameDayAs: second)
    }

    static func dayLabel(_ date: Date?, relativeTo now: Date) -> String {
        guard let date else { return "Unknown date" }
        if sameDay(date, now) { return "Today" }
        if sameDay(date, Calendar.current.date(byAdding: .day, value: -1, to: now)) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func rowsList(
        items: [RecentlyChangedRowItem],
        now: Date
    ) -> some View {
        let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelection.index, count: items.count) ?? 0
        let keyboardSelectedID = items.indices.contains(safeIndex) ? items[safeIndex].id : nil
        let isAllLibrariesScope = (effectiveScope == .allLibraries)

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                        if index == 0 || !Self.sameDay(items[index - 1].sectionDate, item.sectionDate) {
                            Text(Self.dayLabel(item.modifiedAt, relativeTo: now))
                                .font(.callout.weight(.semibold)).foregroundStyle(colors.mutedText.swiftUIColor)
                                .padding(.top, 6).padding(.leading, 8).accessibilityAddTraits(.isHeader)
                        }
                        let library = libraries.first { $0.id == item.documentID.libraryID }?.displayName ?? item.libraryName
                        RecentlyChangedRow(
                            item: item,
                            libraryLabel: library,
                            isKeyboardSelected: item.id == keyboardSelectedID,
                            isOpenInReader: item.available && item.files.isEmpty && selectedDocumentID == item.documentID,
                            location: store?.documentLocations.subtitle(item.documentID, library: isAllLibrariesScope ? library : nil) ?? item.relativePath,
                            colors: colors
                        ) {
                            keyboardSelection.index = index
                            onOpenDocument(item)
                        }
                        .id(item.id)
                    }
                }
                .padding(10)
            }
            .onChange(of: keyboardSelection.index, initial: true) { _, newIndex in
                if items.indices.contains(newIndex) {
                    proxy.scrollTo(items[newIndex].id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func emptyStateView(for kind: RecentlyChangedEmptyStateKind) -> some View {
        switch kind {
        case .noLibraries:
            M2EmptyStateView(
                systemImage: "folder.badge.plus",
                tint: colors.accent.swiftUIColor,
                title: "No libraries connected",
                message: "Add a folder to see changes to Markdown and HTML files.",
                colors: colors
            ) {
                Button {
                    onAddLibrary()
                } label: {
                    M2PrimaryButtonLabel("Add Library", systemImage: "plus", colors: colors)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Add Library")
            }

        case .scanning:
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                Text("Scanning libraries…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)

        case .loading:
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                Text("Checking for changes…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)

        case .scopedLibraryOffline(let libraryID, let libraryName, let hasOtherConnectedLibraries):
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "“\(libraryName)” is offline",
                message: "Neon Ink can’t reach this folder. Connect the drive or choose the folder again.",
                colors: colors
            ) {
                HStack(spacing: 8) {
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

                    if hasOtherConnectedLibraries {
                        Button {
                            scope = .allLibraries
                        } label: {
                            M2SecondaryButtonLabel("All Libraries", colors: colors)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Show All Libraries")
                    }
                }
            }

        case .allLibrariesOffline:
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "All libraries are offline",
                message: "Reconnect a library folder from the sidebar to see file changes.",
                colors: colors
            )

        case .noNewChanges:
            ContentUnavailableView("No new changes", systemImage: "checkmark.circle",
                                   description: Text("When a file changes after you’ve read it, you’ll see it here."))

        case .noDocuments(let scopedLibraryName, let canBroadenToAllLibraries):
            M2EmptyStateView(
                systemImage: "clock",
                title: "No documents found",
                message: scopedLibraryName.map {
                    "“\($0)” does not contain any visible Markdown or HTML documents."
                } ?? "Connected libraries do not contain any visible Markdown or HTML documents.",
                colors: colors
            ) {
                if canBroadenToAllLibraries {
                    Button {
                        scope = .allLibraries
                    } label: {
                        M2SecondaryButtonLabel("Show All Libraries", colors: colors)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show All Libraries")
                }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            M2KeyHint(key: "↑↓", label: "Navigate", colors: colors)
            M2KeyHint(key: "⏎", label: "Open", colors: colors)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.sidebarBackground.swiftUIColor)
    }
}

// MARK: - Row

private struct RecentlyChangedRow: View {
    let item: RecentlyChangedRowItem
    let libraryLabel: String
    let isKeyboardSelected: Bool
    let isOpenInReader: Bool
    let location: String
    let colors: ThemePaletteColors
    let onSelect: () -> Void

    @Environment(AppStore.self) private var store: AppStore?
    @State private var isHovered: Bool = false
    @State private var retainedRevision: String?

    private var fullTimestamp: String? {
        RecentlyChangedPresentation.fullTimestampDescription(for: item.modifiedAt)
    }

    private var status: String? {
        if item.available { return nil }
        return item.superseded ? "Changed since this edit" : "Unavailable"
    }

    private var accessibilitySummary: String {
        var parts: [String] = [
            item.title,
            M2FormatIcons.accessibleDescription(for: item.format)
        ]
        if let fullTimestamp {
            parts.append("modified \(fullTimestamp)")
        }
        if let name = item.agentName { parts.append(name) }
        if item.editCount > 1 { parts.append("\(item.editCount) edits") }
        if let status { parts.append(status) }
        parts.append("in \(libraryLabel)")
        parts.append("path \(item.relativePath)")
        return parts.joined(separator: ", ")
    }

    var body: some View {
        if let session = item.session, !item.files.isEmpty {
            let expanded = store?.recentChanges.expanded.contains(session) == true
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").accessibilityHidden(true)
                    Text(item.agentName ?? "Agent").font(.headline).lineLimit(1)
                    Text(item.files.count == 1 ? "1 file" : "\(item.files.count) files").fixedSize()
                    Spacer(minLength: 0)
                    if let date = item.modifiedAt {
                        Text(date, format: .dateTime.hour().minute()).monospacedDigit().fixedSize()
                    }
                }.font(.callout).foregroundStyle(colors.text.swiftUIColor).padding(8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hide files in this session" : "Show files in this session")
            .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])
            .overlay { if isKeyboardSelected { RoundedRectangle(cornerRadius: 8).stroke(colors.accent.swiftUIColor) } }
        } else {
            VStack(alignment: .leading, spacing: 0) {
                fileButton.disabled(!item.available && !item.superseded)
                if let store, store.canCompareChange(item) {
                    let revision = store.inbox.comparableRevisions[item.documentID]
                    let inReader = store.currentDocumentID == item.documentID && store.canCompareCurrentDocumentChanges
                    Group {
                        if inReader || (revision != nil && retainedRevision == revision) {
                            Button("Compare with Last Read Version") { store.compareChange(item) }
                                .buttonStyle(.link).font(.callout).padding(.horizontal, 8).padding(.bottom, 6)
                        } else {
                            Color.clear.frame(height: 0)
                        }
                    }
                    .task(id: inReader ? nil : revision) {
                        // Retention metadata may outlive the source file. Check only visible candidates.
                        guard !inReader, let revision, let review = store.reviewInboxStore else { return }
                        let source = await review.retainedLastReadSource(for: item.documentID)
                        guard !Task.isCancelled else { return }
                        retainedRevision = source != nil && source?.revision != revision ? revision : nil
                    }
                }
            }.padding(.leading, item.session == nil ? 0 : 12)
        }
    }

    private var fileButton: some View {
        Button(action: onSelect) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if item.format == .html { HTMLFileIcon() }
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.fileName).font(.headline).lineLimit(1).truncationMode(.middle)
                    if let name = item.agentName, item.session == nil { Text(name).font(.callout).lineLimit(1) }
                    if item.editCount > 1 { Text("\(item.editCount) edits").font(.callout) }
                    if let status { Text(status).font(.callout) }
                    Text(location).font(.callout).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(isOpenInReader ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 4) {
                    if let date = item.modifiedAt {
                        Text(date, format: .dateTime.hour().minute()).monospacedDigit().font(.callout)
                            .help(fullTimestamp ?? "")
                    }
                    if let date = item.modifiedAt, let sessionDate = item.sessionDate, !RecentlyChangedView.sameDay(date, sessionDate) {
                        Text(date, format: .dateTime.month().day()).font(.caption)
                    }
                    if isOpenInReader { Text("Open").font(.caption.weight(.medium)) }
                }.fixedSize().frame(minWidth: 62, alignment: .trailing)
            }
            .foregroundStyle(colors.text.swiftUIColor)
            .padding(8)
            .background(colors.rowBackground(selected: isOpenInReader, hovered: isHovered), in: RoundedRectangle(cornerRadius: 8))
            .overlay { if isKeyboardSelected { RoundedRectangle(cornerRadius: 8).stroke(colors.accent.swiftUIColor) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { isHovered = $0 }
        .accessibilityLabel(accessibilitySummary).accessibilityValue(isOpenInReader ? "Open" : "")
        .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])
        .help([item.relativePath, fullTimestamp].compactMap { $0 }.joined(separator: " · "))
    }
}
