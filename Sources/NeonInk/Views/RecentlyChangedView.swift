import NeonInkCore
import SwiftUI

/// Themed middle pane browsing Markdown and HTML documents across connected libraries
/// ordered by catalog file modification date (newest first), with no review controls.
struct RecentlyChangedView: View {
    private let items: [RecentlyChangedRowItem]
    private let duplicateFileNames: Set<String>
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

    @State private var keyboardSelectedIndex: Int = 0
    @FocusState private var isListFocused: Bool

    init(
        items: [RecentlyChangedRowItem],
        duplicateFileNames: Set<String>,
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
        self.duplicateFileNames = duplicateFileNames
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
            isLoading: isLoading
        )
    }

    var body: some View {
        let currentItems = items
        let currentEmptyKind = emptyStateKind

        VStack(spacing: 0) {
            header(documentCount: currentItems.count, showCount: currentEmptyKind == nil)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if libraries.count > 1 {
                libraryScopeBar

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            contentArea(items: currentItems, emptyKind: currentEmptyKind)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer
        }
        .background(colors.listBackground.swiftUIColor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(currentItems.indices.contains(keyboardSelectedIndex)
            ? "Recently Changed, \(currentItems[keyboardSelectedIndex].relativePath), \(keyboardSelectedIndex + 1) of \(currentItems.count)"
            : "Recently Changed, no visible documents")
        .focusable()
        .paneFocus(.recentlyChanged, $isListFocused)
        .onAppear {
            syncKeyboardSelection(with: currentItems)
        }
        .onChange(of: scope) { _, _ in
            keyboardSelectedIndex = 0
        }
        .onChange(of: selectedDocumentID) { _, _ in
            syncKeyboardSelection(with: currentItems)
        }
        .onChange(of: currentItems.count) { _, newCount in
            keyboardSelectedIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: newCount) ?? 0
        }
        .onKeyPress(.upArrow) {
            guard isListFocused, !currentItems.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: -1,
                count: currentItems.count
            )
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard isListFocused, !currentItems.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: 1,
                count: currentItems.count
            )
            return .handled
        }
        .onKeyPress(.return) {
            guard isListFocused, let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: currentItems.count) else {
                return .ignored
            }
            onOpenDocument(currentItems[idx])
            return .handled
        }
    }

    private func syncKeyboardSelection(with currentItems: [RecentlyChangedRowItem]) {
        if let selectedDocumentID,
           let matchIndex = currentItems.firstIndex(where: { $0.documentID == selectedDocumentID }) {
            keyboardSelectedIndex = matchIndex
        } else {
            keyboardSelectedIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: currentItems.count) ?? 0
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

                Text("Recently Changed")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
            }

            Spacer(minLength: 4)

            if isBusyInScope {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel(isScanningInScope ? "Scanning libraries" : "Updating recently changed")
            } else if showCount {
                Text(documentCount == 1 ? "1 document" : "\(documentCount) documents")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize()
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
                .accessibilityLabel("Refresh Recently Changed")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
    }

    private var libraryScopeBar: some View {
        Picker("Recently Changed library", selection: $scope) {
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
        .accessibilityLabel("Recently Changed library scope")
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

    private func rowsList(
        items: [RecentlyChangedRowItem],
        now: Date
    ) -> some View {
        let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: items.count) ?? 0
        let keyboardSelectedID: DocumentID? = items.indices.contains(safeIndex) ? items[safeIndex].id : nil
        let isAllLibrariesScope = (effectiveScope == .allLibraries)

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(items) { item in
                        let isDuplicate = duplicateFileNames.contains(item.fileName.lowercased())

                        RecentlyChangedRow(
                            item: item,
                            referenceDate: now,
                            isKeyboardSelected: item.id == keyboardSelectedID,
                            isOpenInReader: selectedDocumentID == item.documentID,
                            emphasizeDisambiguation: isAllLibrariesScope || isDuplicate,
                            isDuplicateFileName: isDuplicate,
                            colors: colors
                        ) {
                            if let clickedIndex = items.firstIndex(where: { $0.id == item.id }) {
                                keyboardSelectedIndex = clickedIndex
                            }
                            onOpenDocument(item)
                        }
                        .id(item.id)
                    }
                }
                .padding(10)
            }
            .onChange(of: keyboardSelectedIndex) { _, newIndex in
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
                message: "Add a local folder to browse recently modified Markdown notes and HTML reports.",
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
                Text("Updating recently changed…")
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
                message: "This folder could not be reached. Reconnect it if it was moved or unmounted.",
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
                message: "Reconnect a library folder from the sidebar to browse recently modified documents.",
                colors: colors
            )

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
    let referenceDate: Date
    let isKeyboardSelected: Bool
    let isOpenInReader: Bool
    let emphasizeDisambiguation: Bool
    let isDuplicateFileName: Bool
    let colors: ThemePaletteColors
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    private var shortTimestamp: String? {
        RecentlyChangedPresentation.formattedTimestamp(for: item.modifiedAt, relativeTo: referenceDate)
    }

    private var fullTimestamp: String? {
        RecentlyChangedPresentation.fullTimestampDescription(for: item.modifiedAt)
    }

    private var accessibilitySummary: String {
        var parts: [String] = [
            item.title,
            M2FormatIcons.accessibleDescription(for: item.format)
        ]
        if let fullTimestamp {
            parts.append("modified \(fullTimestamp)")
        }
        parts.append("in \(item.libraryName)")
        parts.append("path \(item.relativePath)")
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: M2FormatIcons.systemImage(for: item.format))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            isOpenInReader || isKeyboardSelected
                                ? colors.accent.swiftUIColor
                                : (item.format == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                        )
                        .frame(width: 15)
                        .accessibilityHidden(true)

                    Text(item.title)
                        .font(.system(size: 13, weight: isOpenInReader || isKeyboardSelected ? .semibold : .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    M2FormatBadge(format: item.format, colors: colors, showMarkdownBadge: false)

                    if let shortTimestamp {
                        Text(shortTimestamp)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .lineLimit(1)
                            .fixedSize()
                            .help(fullTimestamp.map { "Modified \($0)" } ?? "")
                            .accessibilityHidden(true)
                    }
                }

                HStack(alignment: .center, spacing: 6) {
                    M2LibraryBadge(
                        name: item.libraryName,
                        emphasized: emphasizeDisambiguation,
                        colors: colors
                    )

                    if !emphasizeDisambiguation {
                        Text("·")
                            .font(.system(size: 10))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .accessibilityHidden(true)
                    }

                    Text(item.relativePath)
                        .font(.system(size: 11, weight: isDuplicateFileName ? .semibold : .regular))
                        .foregroundStyle(
                            emphasizeDisambiguation
                                ? colors.text.swiftUIColor.opacity(0.82)
                                : colors.mutedText.swiftUIColor
                        )
                        .lineLimit(1)
                        .truncationMode(.head)
                }
                .padding(.leading, 21)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(rowBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(rowBorderColor, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(accessibilitySummary)
        .accessibilityHint("Open document in the reader")
        .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])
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
        return Color.clear
    }
}
