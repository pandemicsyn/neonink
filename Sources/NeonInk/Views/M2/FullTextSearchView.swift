import SwiftUI
import NeonInkCore

/// Themed full-text search view for searching document titles, headings, and body prose
/// within one library or across all connected libraries.
///
/// Distinct from `QuickOpenSheet` (`⌘K`), which performs filename/path jumping.
public struct FullTextSearchView: View {
    @Binding private var query: String
    @Binding private var scope: FullTextSearchScope

    private let libraries: [SearchLibraryOption]
    private let state: FullTextSearchState
    private let selectedDocumentID: DocumentID?
    private let colors: ThemePaletteColors
    private let onOpenResult: (SearchResultRowItem) -> Void
    private let onRequestRebuildIndex: (() -> Void)?
    private let onDismiss: (() -> Void)?

    @State private var keyboardSelectedIndex: Int = 0
    @FocusState private var isQueryFocused: Bool

    public init(
        query: Binding<String>,
        scope: Binding<FullTextSearchScope>,
        libraries: [SearchLibraryOption],
        state: FullTextSearchState,
        selectedDocumentID: DocumentID? = nil,
        colors: ThemePaletteColors,
        onOpenResult: @escaping (SearchResultRowItem) -> Void,
        onRequestRebuildIndex: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self._query = query
        self._scope = scope
        self.libraries = libraries
        self.state = state
        self.selectedDocumentID = selectedDocumentID
        self.colors = colors
        self.onOpenResult = onOpenResult
        self.onRequestRebuildIndex = onRequestRebuildIndex
        self.onDismiss = onDismiss
    }

    private var effectiveScope: FullTextSearchScope {
        FullTextSearchPresentation.resolvedScope(scope, availableLibraries: libraries)
    }

    private var scopedLibrary: SearchLibraryOption? {
        guard let id = effectiveScope.libraryID else { return nil }
        return libraries.first { $0.id == id }
    }

    private var results: [SearchResultRowItem] {
        state.results
    }

    private var emptyStateKind: FullTextSearchEmptyStateKind? {
        FullTextSearchPresentation.emptyState(
            query: query,
            scope: effectiveScope,
            libraries: libraries,
            state: state
        )
    }

    public var body: some View {
        let currentResults = results
        let duplicates = FullTextSearchPresentation.duplicateFileNames(in: currentResults)

        VStack(spacing: 0) {
            header

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if !libraries.isEmpty {
                scopeBar(resultCount: currentResults.count)

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            contentArea(results: currentResults, duplicates: duplicates)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer
        }
        .background(colors.listBackground.swiftUIColor)
        .onAppear {
            keyboardSelectedIndex = 0
            DispatchQueue.main.async {
                isQueryFocused = true
            }
        }
        .onChange(of: query) { _, _ in
            keyboardSelectedIndex = 0
        }
        .onChange(of: scope) { _, _ in
            keyboardSelectedIndex = 0
        }
        .onChange(of: results.count) { _, newCount in
            keyboardSelectedIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: newCount) ?? 0
        }
        .onKeyPress(.upArrow) {
            guard !currentResults.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: -1,
                count: currentResults.count
            )
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !currentResults.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: 1,
                count: currentResults.count
            )
            return .handled
        }
        .onKeyPress(.return) {
            guard let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: currentResults.count) else {
                return .ignored
            }
            onOpenResult(currentResults[idx])
            return .handled
        }
        .onKeyPress(.escape) {
            if !query.isEmpty {
                query = ""
                return .handled
            }
            if let onDismiss {
                onDismiss()
                return .handled
            }
            return .ignored
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text("Search Content")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 4)

                if case .searching = state {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Searching libraries")
                }

                if let onDismiss {
                    Button {
                        onDismiss()
                    } label: {
                        Text("Esc")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(colors.windowBackground.swiftUIColor)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .stroke(colors.border.swiftUIColor, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close Search")
                }
            }

            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                TextField("Search titles, headings, and document text…", text: $query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .font(.system(size: 13))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .focused($isQueryFocused)
                    .onSubmit {
                        if let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: results.count) {
                            onOpenResult(results[idx])
                        }
                    }
                    .accessibilityLabel("Full-text search query")
                    .accessibilityHint("Search titles, headings, and body prose across documents. Press Return to open the selected result.")

                if !query.isEmpty {
                    Button {
                        query = ""
                        isQueryFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear search query")
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(colors.windowBackground.swiftUIColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .stroke(
                        isQueryFocused ? colors.accent.swiftUIColor.opacity(0.6) : colors.border.swiftUIColor,
                        lineWidth: 1
                    )
            )
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(colors.windowBackground.swiftUIColor)
    }

    // MARK: - Scope Bar

    private func scopeBar(resultCount: Int) -> some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    M2ScopePillButton(
                        title: "All Libraries",
                        isSelected: effectiveScope == .allLibraries,
                        colors: colors,
                        accessibilityPrefix: "Search scope"
                    ) {
                        scope = .allLibraries
                    }

                    ForEach(libraries) { library in
                        let isSelected = (effectiveScope == .library(library.id))
                        let pillTitle = library.isOffline ? "\(library.displayName) (Offline)" : library.displayName

                        M2ScopePillButton(
                            title: pillTitle,
                            isSelected: isSelected,
                            colors: colors,
                            accessibilityPrefix: "Search scope"
                        ) {
                            scope = .library(library.id)
                        }
                    }
                }
            }

            Spacer(minLength: 4)

            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, case .results = state {
                Text(resultCount == 1 ? "1 result" : "\(resultCount) results")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize()
                    .accessibilityLabel(resultCount == 1 ? "1 search result" : "\(resultCount) search results")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    // MARK: - Content Area

    @ViewBuilder
    private func contentArea(results: [SearchResultRowItem], duplicates: Set<String>) -> some View {
        if let emptyKind = emptyStateKind {
            emptyStateView(for: emptyKind)
        } else {
            let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: results.count) ?? 0
            let isAllScope = (effectiveScope == .allLibraries)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                            let isDuplicate = item.isDuplicateFileName || duplicates.contains(item.fileName.lowercased())

                            FullTextSearchResultRow(
                                item: item,
                                isKeyboardSelected: index == safeIndex,
                                isOpenInReader: selectedDocumentID == item.documentID,
                                emphasizeDisambiguation: isAllScope || isDuplicate,
                                isDuplicateFileName: isDuplicate,
                                colors: colors
                            ) {
                                keyboardSelectedIndex = index
                                onOpenResult(item)
                            }
                            .id(item.id)
                        }
                    }
                    .padding(10)
                }
                .onChange(of: keyboardSelectedIndex) { _, newIndex in
                    if results.indices.contains(newIndex) {
                        proxy.scrollTo(results[newIndex].id, anchor: .center)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func emptyStateView(for kind: FullTextSearchEmptyStateKind) -> some View {
        switch kind {
        case .noLibraries:
            M2EmptyStateView(
                systemImage: "folder.badge.plus",
                tint: colors.accent.swiftUIColor,
                title: "No libraries connected",
                message: "Add a local folder to index and search Markdown notes and HTML reports.",
                colors: colors
            )

        case .idle:
            M2EmptyStateView(
                systemImage: "text.magnifyingglass",
                tint: colors.accent.swiftUIColor,
                title: "Search inside your documents",
                message: "Find phrases across titles, headings, and body text in \(scopedLibrary?.displayName ?? "all connected libraries"). Use Quick Open (⌘K) to jump by filename.",
                colors: colors
            )

        case .indexing(let progress, let message):
            VStack(spacing: 12) {
                Spacer()

                if let progress, progress >= 0, progress <= 1 {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .tint(colors.accent.swiftUIColor)
                        .frame(maxWidth: 200)
                        .accessibilityLabel("Indexing progress")
                        .accessibilityValue("\(Int((progress * 100).rounded())) percent")
                } else {
                    ProgressView()
                        .controlSize(.regular)
                }

                Text("Building local search index…")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text(message ?? "Your library folders stay untouched while Neon Ink updates its local index.")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 280)

                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)

        case .searching:
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                    .controlSize(.regular)
                Text("Searching…")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(20)

        case .noMatches(let canBroadenToAllLibraries):
            let scopeName = scopedLibrary?.displayName ?? "your libraries"
            M2EmptyStateView(
                systemImage: "doc.text.magnifyingglass",
                title: "No matches for “\(query.trimmingCharacters(in: .whitespacesAndNewlines))”",
                message: canBroadenToAllLibraries
                    ? "Nothing matched in “\(scopeName)”. Try searching across all libraries or adjusting your terms."
                    : "No indexed documents matched in \(scopeName). Try fewer terms or check library exclusions.",
                colors: colors
            ) {
                HStack(spacing: 8) {
                    if canBroadenToAllLibraries {
                        Button {
                            scope = .allLibraries
                        } label: {
                            M2PrimaryButtonLabel("Search All Libraries", systemImage: "books.vertical", colors: colors)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Search All Libraries")
                        .accessibilityHint("Expand this search to every connected library")
                    }

                    Button {
                        query = ""
                        isQueryFocused = true
                    } label: {
                        M2SecondaryButtonLabel("Clear Search", colors: colors)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Search")
                }
            }

        case .error(let detail):
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "Search unavailable",
                message: detail,
                colors: colors
            ) {
                if let onRequestRebuildIndex {
                    Button {
                        onRequestRebuildIndex()
                    } label: {
                        M2SecondaryButtonLabel(
                            "Rebuild Index",
                            systemImage: "arrow.clockwise",
                            colors: colors,
                            tint: .orange
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Rebuild Search Index")
                    .accessibilityHint("Recreates the local search index without modifying library files")
                }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            M2KeyHint(key: "↑↓", label: "Navigate", colors: colors)
            M2KeyHint(key: "⏎", label: "Open", colors: colors)
            M2KeyHint(key: "Esc", label: query.isEmpty ? "Close" : "Clear", colors: colors)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.sidebarBackground.swiftUIColor)
    }
}

// MARK: - Search Result Row

private struct FullTextSearchResultRow: View {
    let item: SearchResultRowItem
    let isKeyboardSelected: Bool
    let isOpenInReader: Bool
    let emphasizeDisambiguation: Bool
    let isDuplicateFileName: Bool
    let colors: ThemePaletteColors
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    private var accessibilitySummary: String {
        var parts: [String] = [
            item.title,
            M2FormatIcons.accessibleDescription(for: item.format),
            "in \(item.libraryName)",
            "path \(item.relativePath)"
        ]
        if let heading = item.matchedHeading, !heading.isEmpty {
            parts.append("section \(heading)")
        }
        if item.matchCount > 1 {
            parts.append("\(item.matchCount) matches")
        }
        if !item.snippet.isEmpty {
            parts.append(item.snippet)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                // Title + match count + format badge
                HStack(alignment: .center, spacing: 6) {
                    Image(systemName: M2FormatIcons.systemImage(for: item.format))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            isKeyboardSelected || isOpenInReader
                                ? colors.accent.swiftUIColor
                                : (item.format == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                        )
                        .frame(width: 15)
                        .accessibilityHidden(true)

                    Text(item.title)
                        .font(.system(size: 13, weight: isKeyboardSelected ? .semibold : .medium))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    if item.matchCount > 1 {
                        Text("\(item.matchCount) matches")
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                            .fixedSize()
                    }

                    M2FormatBadge(format: item.format, colors: colors)
                }

                // Matched section heading (when present)
                if let heading = item.matchedHeading, !heading.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "number")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(colors.accent.swiftUIColor)
                            .accessibilityHidden(true)

                        Text(heading)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(colors.text.swiftUIColor.opacity(0.88))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.leading, 21)
                }

                // Highlighted snippet
                if !item.snippet.isEmpty {
                    highlightedSnippetText
                        .font(.system(size: 11.5))
                        .lineSpacing(2)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 21)
                }

                // Library + path disambiguation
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
        .accessibilityHint("Press Return or click to open document at this match")
        .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])
    }

    private var highlightedSnippetText: Text {
        var combined = AttributedString()
        for segment in item.snippetSegments() {
            var part = AttributedString(segment.text)
            if segment.isHighlighted {
                part.foregroundColor = colors.accent.swiftUIColor
                part.backgroundColor = colors.accent.swiftUIColor.opacity(0.14)
                part.inlinePresentationIntent = .stronglyEmphasized
            } else {
                part.foregroundColor = colors.mutedText.swiftUIColor
            }
            combined.append(part)
        }
        return Text(combined)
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
