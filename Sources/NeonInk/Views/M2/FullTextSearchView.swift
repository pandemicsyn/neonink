import NeonInkCore
import NeonInkRendering
import SwiftUI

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

    @Environment(AppStore.self) private var store: AppStore?
    @State private var localIndex = 0
    @State private var preview: SearchResultRowItem?
    private var keyboardSelectedIndex: Int {
        get { store?.searchCursor ?? localIndex }
        nonmutating set { if let store { store.searchCursor = newValue } else { localIndex = newValue } }
    }

    @FocusState private var isQueryFocused: Bool
    @State private var querySelection: TextSelection?
    @State private var selectedTag: String?
    private var tagCursor: Int {
        choices.firstIndex { $0.name == selectedTag } ?? 0
    }

    @State private var inventory: [TagSuggestion] = []
    @State private var loadedKey: TagInventoryKey?

    private var tagInput: TagInput? {
        if case .selection(let range) = querySelection?.indices {
            return TagInput(query, caret: range.lowerBound)
        }
        return TagInput(query)
    }

    private var inventoryKey: TagInventoryKey? {
        guard tagInput != nil, let store, !store.isRebuildingSearchIndex else { return nil }
        if case .error = state { return nil }
        let libraryID = effectiveScope.libraryID
        let connected = store.libraries.filter {
            !store.offlineLibraryIDs.contains($0.id) && (libraryID == nil || $0.id == libraryID)
        }
        guard !connected.isEmpty else { return nil }
        return TagInventoryKey(libraries: connected, revision: store.tagInventoryRevision)
    }

    private var choices: [TagSuggestion] {
        guard let key = inventoryKey, loadedKey?.sameScope(as: key) == true else { return [] }
        return tagInput?.options(inventory) ?? []
    }

    private var completing: Bool {
        guard let input = tagInput, !input.isHash, inventoryKey != nil else { return false }
        return input.unfinished || !choices.isEmpty
    }

    private func chooseTag(_ name: String?) {
        guard let input = tagInput else { return }
        let (updated, position) = input.replacing(in: query, with: name)
        query = updated
        querySelection = TextSelection(insertionPoint: position)
        isQueryFocused = true
    }

    private func moveTag(_ delta: Int) -> KeyPress.Result {
        let options = choices
        guard !options.isEmpty else { return .handled }
        let index = M2KeyboardNavigation.movedIndex(current: tagCursor, delta: delta, count: options.count)
        let option = options[index]
        selectedTag = option.name
        let count = option.count == 1 ? "1 note" : "\(option.count) notes"
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                             userInfo: [.announcement: "\(option.name), \(count)", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        return .handled
    }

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

    private var indexingProgress: SearchIndexProgress? {
        if case .error = state { return nil }
        return store?.indexingProgress(for: effectiveScope.libraryID)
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

            if let progress = indexingProgress, let store {
                IndexingProgressView(progress: progress, libraryName: store.libraryLabel(for: progress.libraryID), colors: colors)
                    .frame(maxHeight: currentResults.isEmpty && !completing ? .infinity : nil)
            }
            if indexingProgress == nil || !currentResults.isEmpty || completing {
                if let input = tagInput, completing || (input.isHash && !choices.isEmpty) {
                    TagSuggestions(input: input, options: choices, selected: input.isHash ? -1 : tagCursor, colors: colors, choose: chooseTag)
                        .foregroundStyle(colors.text.swiftUIColor)
                }
                if !completing { contentArea(results: currentResults) }
            }

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            footer
        }
        .background(colors.listBackground.swiftUIColor)
        .task(id: inventoryKey) {
            guard let key = inventoryKey, let store else { loadedKey = nil; return }
            let items = try? await store.searchCoordinator.tagSuggestions(in: key.libraries)
            guard !Task.isCancelled else { return }
            inventory = items ?? []
            loadedKey = key
        }
        .onChange(of: tagInput) { selectedTag = nil }
        .onChange(of: scope) { selectedTag = nil }
        .onChange(of: store?.tagFocusRequest) {
            querySelection = nil
            isQueryFocused = true
        }
        .onAppear {
            DispatchQueue.main.async {
                isQueryFocused = true
            }
        }
        .sheet(item: $preview) { result in
            VStack(alignment: .leading, spacing: 16) {
                Text(result.fileName).font(.title2.weight(.semibold))
                Text("\(result.libraryName) › \(result.relativePath)").foregroundStyle(.secondary)
                if let heading = result.matchedHeading { Text(heading).font(.headline) }
                Text(result.tagReason.map { AttributedString($0) } ?? SearchPassage.excerpt(result, compact: false)).textSelection(.enabled)
                HStack {
                    Button("Cancel") { preview = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Jump to Match") {
                        preview = nil
                        onOpenResult(result)
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 510)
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
            if isQueryFocused && completing { return moveTag(-1) }
            guard isQueryFocused, !currentResults.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: -1,
                count: currentResults.count
            )
            return .handled
        }
        .onKeyPress(.downArrow) {
            if isQueryFocused && completing { return moveTag(1) }
            guard isQueryFocused, !currentResults.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: 1,
                count: currentResults.count
            )
            return .handled
        }
        .onKeyPress(.escape) {
            if !query.isEmpty {
                querySelection = nil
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

                Text("Search text")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 4)

                if case .searching = state, indexingProgress == nil {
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

                TextField("Search text…", text: $query, selection: $querySelection)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .font(.system(size: 13))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .paneFocus(.search, $isQueryFocused)
                    .onSubmit {
                        if completing {
                            if choices.indices.contains(tagCursor) { chooseTag(choices[tagCursor].name) }
                            return
                        }
                        if let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: results.count) {
                            onOpenResult(results[idx])
                        }
                    }
                    .accessibilityLabel("Search text")
                    .accessibilityHint(completing ? "Use the arrow keys and Return to insert a tag. Control Return searches as text." : "Search titles, headings and paragraphs. Press Return to open the selected result.")

                if !query.isEmpty {
                    Button {
                        querySelection = nil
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
            Picker("Search in", selection: $scope) {
                Text("All Libraries").tag(FullTextSearchScope.allLibraries)
                ForEach(libraries) { library in
                    Text(library.isOffline ? "\(library.displayName) (Offline)" : library.displayName)
                        .tag(FullTextSearchScope.library(library.id))
                }
            }
            .labelsHidden()

            Spacer(minLength: 4)

            if !completing, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, case .results = state,
               resultCount > 0 || indexingProgress == nil {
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
    private func contentArea(results: [SearchResultRowItem]) -> some View {
        if case .noText = store?.restingReader {
            // The scope bar already shows the match count.
            Spacer()
        } else if let emptyKind = emptyStateKind {
            emptyStateView(for: emptyKind)
        } else {
            let safeIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: results.count) ?? 0
            let isAllScope = (effectiveScope == .allLibraries)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, item in
                            let library = isAllScope ? store?.libraryLabel(for: item.documentID.libraryID) ?? item.libraryName : nil
                            let location = store?.documentLocations.location(item.documentID, library: library) ?? item.documentID.directoryPath
                            FullTextSearchResultRow(
                                item: item,
                                isKeyboardSelected: index == safeIndex,
                                isOpenInReader: selectedDocumentID == item.documentID,
                                location: location,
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
                message: "Choose a folder to search its Markdown and HTML files.",
                colors: colors
            ) {
                if let store { Button("Choose Folder…") { store.presentAddLibraryPanel() }.buttonStyle(.borderedProminent) }
            }

        case .idle:
            M2EmptyStateView(
                systemImage: "text.magnifyingglass",
                tint: colors.accent.swiftUIColor,
                title: "Search inside your documents",
                message: "Find phrases in titles, headings and paragraphs in \(scopedLibrary?.displayName ?? "all connected libraries").",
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
                        .accessibilityLabel("Preparing search")
                        .accessibilityValue("\(Int((progress * 100).rounded())) percent")
                } else {
                    ProgressView()
                        .controlSize(.regular)
                        .accessibilityLabel("Preparing search")
                }

                Text("Getting search ready…")
                    .accessibilityHidden(true)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)

                Text(message ?? "Your files stay unchanged.")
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
            let scopeName = scopedLibrary.map { "“\($0.displayName)”" } ?? "your libraries"
            M2EmptyStateView(
                systemImage: "doc.text.magnifyingglass",
                title: "No matches for “\(query.trimmingCharacters(in: .whitespacesAndNewlines))” in \(scopeName)",
                message: canBroadenToAllLibraries
                    ? "Try another word or search all libraries."
                    : "Try fewer words or check which files are excluded.",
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
                        querySelection = nil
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
                            "Rebuild Search",
                            systemImage: "arrow.clockwise",
                            colors: colors,
                            tint: .orange
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Neon Ink will scan your libraries again. Your files won’t change.")
                    .accessibilityLabel("Rebuild Search")
                    .accessibilityHint("Neon Ink will scan your libraries again. Your files won’t change.")
                }
            }
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 12) {
            if completing {
                Text("↑ ↓ Select   ↩ Insert   ⌃↩ As text").font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer(minLength: 0)
            } else if let index = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: results.count) {
                Button("Preview") { preview = results[index] }.keyboardShortcut(.space, modifiers: [.command, .shift])
                Spacer(minLength: 0)
                Button("Jump to Match") { onOpenResult(results[index]) }
                    .help("Jump to Match (Return)")
            } else {
                Text(query.isEmpty ? "Esc to return to \(store?.searchOrigin.displayName ?? "Documents")" : "Esc to clear")
                    .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
            }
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
    let location: String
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
        if let reason = item.tagReason { parts.append(reason) }
        if !item.snippet.isEmpty {
            parts.append(item.snippet)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    if item.format == .html { HTMLFileIcon() }
                    Text(item.tagReason == nil ? item.fileName : item.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    if isOpenInReader {
                        Label("Open", systemImage: "doc").font(.caption.weight(.semibold)).fixedSize()
                    }
                }
                if item.tagReason != nil {
                    Text([item.fileName, location].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(isKeyboardSelected ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
                } else if !location.isEmpty {
                    Text(location).font(.caption).lineLimit(1)
                        .foregroundStyle(isKeyboardSelected ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
                }
                if let reason = item.tagReason {
                    Text(reason).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(colors.accent.swiftUIColor).help(reason)
                } else {
                    Text(SearchPassage.excerpt(item, compact: true))
                        .font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            .foregroundStyle(colors.text.swiftUIColor)
            .padding(10)
            .background(colors.rowBackground(selected: isKeyboardSelected, hovered: isHovered), in: RoundedRectangle(cornerRadius: 8))
            .overlay { if isKeyboardSelected { RoundedRectangle(cornerRadius: 8).stroke(colors.accent.swiftUIColor, lineWidth: 1.5) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { isHovered = $0 }
        .accessibilityLabel(accessibilitySummary)
        .accessibilityValue(isOpenInReader ? "Open" : "")
        .accessibilityHint("Jump to this match")
        .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])
    }
}

extension WorkspaceMiddlePane {
    var displayName: String {
        switch self {
        case .documents: "Documents"
        case .search: "Search"
        case .recentlyChanged: "Recently Changed"
        case .reviewInbox: "Inbox"
        }
    }
}

enum SearchPassage {
    static func match(_ result: SearchResultRowItem, in text: NSString, from start: Int) -> NSRange? {
        let segments = result.snippetSegments()
        guard let token = segments.first(where: \.isHighlighted)?.text, !token.isEmpty else { return nil }
        let low = max(0, min(text.length, start))
        var scope = NSRange(location: low, length: text.length - low)
        let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let phrase = result.snippet.trimmingCharacters(in: CharacterSet(charactersIn: "…").union(.whitespacesAndNewlines))
        let exact = text.range(of: phrase, options: options, range: scope)
        if exact.location != NSNotFound { scope = exact }
        let match = text.range(of: token, options: options, range: scope)
        return match.location == NSNotFound ? nil : match
    }

    static func excerpt(_ result: SearchResultRowItem, compact: Bool) -> AttributedString {
        let segments = result.snippetSegments()
        var text = AttributedString()
        var reachedMatch = false
        for segment in segments {
            var fragment = segment.text
            if compact, !reachedMatch, !segment.isHighlighted, fragment.count > 25 {
                fragment = "…" + fragment.suffix(25)
            }
            var part = AttributedString(fragment)
            if segment.isHighlighted {
                reachedMatch = true
                part.inlinePresentationIntent = .stronglyEmphasized
            }
            text.append(part)
        }
        return text
    }
}
