import Accessibility
import NeonInkCore
import NeonInkRendering
import SwiftUI

/// Themed full-text search view for searching document titles, headings, and body prose
/// within one library or across all connected libraries.
///
/// Distinct from `QuickOpenSheet` (`⌘K`), which performs filename/path jumping.
public struct FullTextSearchView: View {
    /// Keep literal searches such as "has:" readable without a second set of quotes.
    static func noMatchesTitle(for query: String) -> String {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.contains("\"") ? "No matches for \(text)" : "No matches for “\(text)”"
    }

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
    @State private var localCursor: SearchCursor?
    @State private var visibleAnchor: String?
    @State private var preview: SearchResultRowItem?
    @State private var collectionDraft: SavedSearch?
    @State private var dateDraft: DateFilterDraft?
    @State private var queryReturn: QueryReturn?

    /// Where typing resumes when a sheet closes without leaving Search.
    private struct QueryReturn {
        var query: String
        /// A UTF-8 offset, because an index belongs to one string.
        var caret: Int
        let document: DocumentID?
        let focusRequest: Int?
    }

    /// SwiftUI sends a sheet's keys to the view that presents it too. Leave
    /// them alone so the sheet's fields and Cancel button can act.
    private var showsSheet: Bool { preview != nil || collectionDraft != nil || dateDraft != nil }

    private func libraryLabel(for row: SearchResultRowItem) -> String {
        libraries.first { $0.id == row.documentID.libraryID }?.displayName ?? row.libraryName
    }

    private var keyboardSelectedIndex: Int {
        get {
            let cursor = store?.searchCursor ?? localCursor
            return results.firstIndex { $0.id == cursor?.match && $0.documentID == cursor?.document } ?? 0
        }
        nonmutating set {
            guard results.indices.contains(newValue) else { return }
            let row = results[newValue]
            if let store { store.searchCursor = SearchCursor(row) } else { localCursor = SearchCursor(row) }
            AccessibilityNotification.Announcement("\(row.title), \(row.relativePath), \(libraryLabel(for: row))").post()
        }
    }

    @FocusState private var isQueryFocused: Bool
    @State private var querySelection: TextSelection?
    @State private var addedSpaces = AddedSpaces()

    @State private var selectedTag: String?
    private var tagCursor: Int {
        choices.firstIndex { $0.name == selectedTag } ?? 0
    }

    @State private var inventory: [TagSuggestion] = []
    @State private var loadedKey: TagInventoryKey?

    private var queryStorage: NSTextStorage? {
        let window = store?.itemReaderWindow ?? NSApp.keyWindow
        guard addedSpaces.hasMarkers, isQueryFocused, let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor else { return nil }
        return editor.textStorage
    }

    /// The caret while the field has focus.
    private var liveCaret: String.Index? {
        // During typing SwiftUI can publish the new selection against the
        // previous text, then clear the binding. Read the field editor’s
        // actual caret only when it represents this exact query.
        let window = store?.itemReaderWindow ?? NSApp.keyWindow
        if isQueryFocused, let editor = window?.firstResponder as? NSTextView, editor.isFieldEditor,
           editor.string.utf8.elementsEqual(query.utf8), let range = Range(editor.selectedRange(), in: query) {
            return range.lowerBound
        }
        return nil
    }

    private var tagInput: TagInput? {
        if let caret = liveCaret { return TagInput(query, caret: caret) }
        if case .selection(let range) = querySelection?.indices {
            return TagInput(query, caret: range.lowerBound)
        }
        return TagInput(query)
    }

    static func suggestionScope(state: FullTextSearchState, rebuilding: Bool, libraryID: UUID?,
                                libraries: [LibraryRecord], offline: Set<UUID>) -> [LibraryRecord] {
        if rebuilding { return [] }
        if case .error = state { return [] }
        if case .indexing = state { return [] }
        return libraries.filter { !offline.contains($0.id) && (libraryID == nil || $0.id == libraryID) }
    }

    private var suggestionLibraries: [LibraryRecord] {
        guard let store else { return [] }
        return Self.suggestionScope(state: state, rebuilding: store.isRebuildingSearchIndex, libraryID: effectiveScope.libraryID,
                                    libraries: store.libraries, offline: store.offlineLibraryIDs)
    }

    private var inventoryKey: TagInventoryKey? {
        // The field can publish its next caret before its next edit. Keep the
        // scoped inventory alive even when that caret falls beyond a token.
        guard TagInput(query, anyToken: true) != nil, let store else { return nil }
        let connected = suggestionLibraries
        guard !connected.isEmpty else { return nil }
        return TagInventoryKey(libraries: connected, revision: store.tagRevision(in: effectiveScope.libraryID))
    }

    private var choices: [SearchChoice] {
        if let input = tagInput, input.filter != nil { return suggestionLibraries.isEmpty ? [] : input.filterChoices }
        guard let key = inventoryKey, loadedKey?.sameScope(as: key) == true else { return [] }
        return tagInput?.options(inventory).map {
            SearchChoice(name: $0.name, title: $0.name, detail: $0.count == 1 ? "1 note" : "\($0.count) notes")
        } ?? []
    }

    private var completing: Bool {
        guard let input = tagInput, !input.isHash else { return false }
        if input.filter != nil { return !choices.isEmpty }
        guard inventoryKey != nil else { return false }
        return input.unfinished || !choices.isEmpty
    }

    static func queryAccessibilityHint(completing: Bool, input: TagInput?, hasChoices: Bool) -> String {
        guard completing, let input else {
            return "Search titles, headings and paragraphs. Press Return to open the selected result."
        }
        let literal = "Control Return searches for \(input.token) as text."
        if input.filter != nil { return "Use the arrow keys and Return to insert a filter. \(literal)" }
        if !hasChoices {
            let suggestion = input.isNegative ? "Try -tag:archived to exclude a tag." : "Try tag:travel to find a tag."
            return "\(suggestion) \(literal)"
        }
        return "Use the arrow keys and Return to insert a tag. \(literal)"
    }

    private var queryHint: String {
        Self.queryAccessibilityHint(completing: completing, input: tagInput, hasChoices: !choices.isEmpty)
    }

    private func choose(_ choice: SearchChoice?) {
        guard let input = tagInput else { return }
        if choice?.opensDates == true {
            rememberQuery(at: input.range.upperBound)
            dateDraft = DateFilterDraft(query: query, input: input)
        } else {
            chooseTag(choice?.name, for: input)
        }
    }

    private func insertDates(_ value: String, for draft: DateFilterDraft) {
        dateDraft = nil
        guard query.utf8.elementsEqual(draft.query.utf8) else { return }
        let (updated, caret) = insert(value, for: draft.input)
        queryReturn?.query = updated
        queryReturn?.caret = updated.utf8.distance(from: updated.startIndex, to: caret)
    }

    /// The binding can still read its old text until the next update, so use
    /// the returned query with the caret.
    private func insert(_ name: String?, for input: TagInput) -> (query: String, caret: String.Index) {
        let (updated, caret, added) = input.replacing(in: query, with: name)
        if added { addedSpaces.add(before: caret, in: updated) }
        query = updated
        return (updated, caret)
    }

    private func rememberQuery(at caret: String.Index) {
        queryReturn = QueryReturn(query: query, caret: query.utf8.distance(from: query.startIndex, to: caret),
                                  document: store?.currentDocumentID, focusRequest: store?.queryFocusRequest)
    }

    /// Give the field back its caret once the sheet has gone. Saving a
    /// collection, opening a note or typing elsewhere has already moved on.
    private func resumeQuery() {
        guard let saved = queryReturn else { return }
        queryReturn = nil
        if let store {
            guard store.middlePane == .search, store.currentDocumentID == saved.document, !store.hasPendingReaderOpen else { return }
        }
        let responder = (store?.itemReaderWindow ?? NSApp.keyWindow)?.firstResponder
        if responder is NSText, !isQueryFocused { return }
        focusQuery(at: saved.caret, in: saved.query, request: saved.focusRequest)
    }

    private func focusQuery(at caret: Int, in expected: String, request: Int?) {
        isQueryFocused = true
        // Focusing a field selects all of it, so the next key would replace the search.
        DispatchQueue.main.async {
            // A search sent here meanwhile stays selected, ready to replace.
            guard store?.queryFocusRequest == request, query.utf8.elementsEqual(expected.utf8), isQueryFocused else { return }
            querySelection = TextSelection(insertionPoint: query.utf8.index(query.startIndex, offsetBy: caret))
        }
    }

    private func chooseTag(_ name: String?, for input: TagInput) {
        let focused = liveCaret != nil
        let (updated, caret) = insert(name, for: input)
        querySelection = TextSelection(insertionPoint: caret)
        if !focused {
            focusQuery(at: updated.utf8.distance(from: updated.startIndex, to: caret), in: updated, request: store?.queryFocusRequest)
        }
    }

    private func moveTag(_ delta: Int) -> KeyPress.Result {
        let options = choices
        guard !options.isEmpty else { return .handled }
        let index = M2KeyboardNavigation.movedIndex(current: tagCursor, delta: delta, count: options.count)
        let option = options[index]
        selectedTag = option.name
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                             userInfo: [.announcement: "\(option.title), \(option.detail)", .priority: NSAccessibilityPriorityLevel.medium.rawValue])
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
                scopeBar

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
                    TagSuggestions(input: input, options: choices, selected: input.isHash ? -1 : tagCursor, colors: colors, choose: choose)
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
        .onReceive(NotificationCenter.default.publisher(for: NSTextStorage.didProcessEditingNotification, object: (queryStorage as AnyObject?) ?? NSNull())) { event in
            guard let storage = event.object as? NSTextStorage, storage === queryStorage,
                  storage.editedMask.contains(.editedCharacters), !storage.string.utf8.elementsEqual(query.utf8) else { return }
            addedSpaces.update(to: storage.string, editedRange: storage.editedRange)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            if DocumentSearchQuery(parsing: query).dependsOnCurrentDay { store?.executeSearchNow() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            if DocumentSearchQuery(parsing: query).hasDateFilter { store?.executeSearchNow() }
        }
        .task(id: inventoryKey) {
            guard let key = inventoryKey, let store else { loadedKey = nil; return }
            let items = try? await store.searchCoordinator.tagSuggestions(in: key.libraries)
            guard !Task.isCancelled else { return }
            inventory = items ?? []
            loadedKey = key
        }
        .onChange(of: tagInput) { selectedTag = nil }
        .onChange(of: scope) { selectedTag = nil }
        .onChange(of: store?.queryFocusRequest) { addedSpaces = AddedSpaces(); focusQuery() }
        .onAppear { DispatchQueue.main.async { focusQuery() } }
        .sheet(item: $preview) { result in
            VStack(alignment: .leading, spacing: 16) {
                Text(result.fileName).font(.title2.weight(.semibold))
                Text("\(libraryLabel(for: result)) › \(result.relativePath)").foregroundStyle(.secondary)
                if let heading = result.matchedHeading { Text(heading).font(.headline) }
                Text(result.evidence.isEmpty ? SearchPassage.excerpt(result, compact: false)
                    : AttributedString(result.evidence.map(\.text).joined(separator: "\n"))).textSelection(.enabled)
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
        // Presented here, not from the scope bar, which goes away with the last library.
        .sheet(item: $collectionDraft, onDismiss: resumeQuery) { draft in
            if let store { CollectionEditor(store: store, draft: draft) }
        }
        .sheet(item: $dateDraft, onDismiss: resumeQuery) { draft in
            DateFilterSheet(prefix: (draft.input.isNegative ? "-" : "") + "modified:") { insertDates($0, for: draft) }
        }
        .onChange(of: query) { localCursor = nil; visibleAnchor = nil; addedSpaces.update(to: query) }
        .onChange(of: scope) { localCursor = nil; visibleAnchor = nil }
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            if showsSheet { return .ignored }
            let delta = key.key == .upArrow ? -1 : 1
            if isQueryFocused && completing { return moveTag(delta) }
            guard isQueryFocused, !currentResults.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: delta,
                count: currentResults.count
            )
            return .handled
        }
        .onKeyPress(.escape) {
            if showsSheet { return .ignored }
            if !query.isEmpty {
                clearQuery()
                return .handled
            }
            if let onDismiss {
                onDismiss()
                return .handled
            }
            return .ignored
        }
    }

    private func focusQuery() {
        isQueryFocused = true
        if let store, store.selectTransferredQuery {
            store.selectTransferredQuery = false
            // Apply select-all after the field has installed the replacement.
            // A longer range is otherwise discarded against the old string.
            let request = store.queryFocusRequest
            let replacement = query
            DispatchQueue.main.async {
                guard store.queryFocusRequest == request, query.utf8.elementsEqual(replacement.utf8), isQueryFocused else { return }
                // AppKit may retain an equivalent Unicode spelling with a different UTF-16 length.
                let editor = (store.itemReaderWindow ?? NSApp.keyWindow)?.firstResponder as? NSTextView
                var text = replacement
                if let editor, editor.isFieldEditor, editor.string == replacement { text = editor.string }
                querySelection = TextSelection(range: text.startIndex..<text.endIndex)
            }
        } else {
            querySelection = nil
        }
    }

    private func clearQuery() {
        querySelection = nil
        query = ""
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
                        Text("Close")
                            .font(.system(size: 11, weight: .medium, design: .default))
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
                    // Submitting ends the edit and AppKit selects the whole field.
                    // Keep completion in the current edit, after the IME has committed.
                    .onKeyPress(keys: [.return, KeyEquivalent("\u{3}")], phases: [.down, .repeat]) { press in
                        guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else { return .ignored }
                        let window = store?.itemReaderWindow ?? NSApp.keyWindow
                        guard (window?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
                        // Held Return can outlast completion and reach fresh results.
                        if press.phase == .repeat { return .handled }
                        guard completing else { return .ignored }
                        if choices.indices.contains(tagCursor) { choose(choices[tagCursor]) }
                        return .handled
                    }
                    .onSubmit {
                        guard !completing else { return }
                        if let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: results.count) {
                            onOpenResult(results[idx])
                        }
                    }
                    .accessibilityLabel("Search text")
                    .accessibilityHint(queryHint)

                if !query.isEmpty {
                    Button {
                        clearQuery()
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

    private var scopeBar: some View {
        HStack(spacing: 8) {
            Picker("Search in", selection: $scope) {
                Text("All Libraries").tag(FullTextSearchScope.allLibraries)
                ForEach(libraries) { library in
                    Text(library.isOffline ? "\(library.displayName) (Offline)" : library.displayName)
                        .tag(FullTextSearchScope.library(library.id))
                }
            }
            .labelsHidden()
            .lineLimit(1)
            .frame(minWidth: 0, maxWidth: .infinity)
            .help(scopedLibrary?.displayName ?? "All Libraries")

            if store != nil, !completing {
                SaveCollectionButton(query: addedSpaces.removed(from: query), scope: effectiveScope, draft: Binding {
                    collectionDraft
                } set: {
                    // SwiftUI moves the selection to the start once the field loses focus.
                    if $0 != nil { rememberQuery(at: liveCaret ?? query.endIndex) }
                    collectionDraft = $0
                })
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    // MARK: - Content Area

    @ViewBuilder
    private func contentArea(results: [SearchResultRowItem]) -> some View {
        if let store, let offline = store.offlineSearchLibraries {
            M2EmptyStateView(
                systemImage: "folder.badge.questionmark",
                title: offline.single == nil ? "All libraries are offline" : offline.title,
                message: offline.guidance,
                colors: colors
            ) {
                VStack(spacing: 8) {
                    OfflineLibraryActions(store: store, libraries: offline)
                    if libraries.contains(where: { !$0.isOffline }) {
                        Button("Search All Libraries") { scope = .allLibraries }
                            .buttonStyle(.link)
                    }
                }
            }
        } else if case .noText = store?.restingReader {
            // The footer already shows the match count.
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
                            let library = libraryLabel(for: item)
                            let location = store?.documentLocations.location(item.documentID, library: isAllScope ? library : nil) ?? item.documentID.directoryPath
                            FullTextSearchResultRow(
                                item: item,
                                libraryLabel: library,
                                isKeyboardSelected: index == safeIndex,
                                isQueryFocused: isQueryFocused,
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
                    .scrollTargetLayout()
                    .padding(10)

                    if let total = store?.searchTotal, total > results.count {
                        Text("These are the first \(results.count.formatted()). Add a word or filter to narrow them down.")
                            .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 20).padding(.bottom, 12)
                    }
                }
                .onScrollTargetVisibilityChange(idType: String.self) { ids in
                    if let first = ids.first { visibleAnchor = first }
                }
                .onAppear {
                    if let visibleAnchor, results.contains(where: { $0.id == visibleAnchor }) {
                        proxy.scrollTo(visibleAnchor, anchor: .top)
                    } else if results.indices.contains(safeIndex) {
                        proxy.scrollTo(results[safeIndex].id)
                    }
                }
                .onChange(of: keyboardSelectedIndex) { _, newIndex in
                    if results.indices.contains(newIndex) {
                        proxy.scrollTo(results[newIndex].id)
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
                message: "Try has:task for unfinished tasks or has:attachment for links to local files. Type modified: to choose a date.",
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
                title: "\(Self.noMatchesTitle(for: query)) in \(scopeName)",
                message: canBroadenToAllLibraries
                    ? "Remove a filter, try another word or search all libraries."
                    : "Try fewer words or filters, or check which files are excluded.",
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
                        clearQuery()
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

    /// Say “150+” until the full count arrives, so a capped page never looks complete.
    static func resultCount(shown: Int, total: Int?) -> String {
        let count = total ?? shown
        return "\(count.formatted())\(total == nil ? "+" : "") \(count == 1 ? "result" : "results")"
    }

    private var resultCountLabel: String? {
        guard !completing, store?.offlineSearchLibraries == nil, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, case .results = state,
              !results.isEmpty || indexingProgress == nil else { return nil }
        return Self.resultCount(shown: results.count, total: store == nil ? results.count : store?.searchTotal)
    }

    /// The count has its own line so it stays put as the buttons change.
    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let resultCountLabel {
                Text(resultCountLabel).font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(colors.mutedText.swiftUIColor).lineLimit(1)
            }
            footerActions
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private var footerActions: some View {
        HStack(spacing: 12) {
            if completing {
                Text(choices.isEmpty ? "⌃↩ As text" : "↑ ↓ Select   ↩ Choose   ⌃↩ As text").font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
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
    }
}

extension WorkspaceMiddlePane {
    var displayName: String {
        switch self {
        case .documents: "Documents"
        case .search: "Search"
        case .recentlyChanged: "Changes"
        case .reviewInbox: "Inbox"
        }
    }
}

enum SearchPassage {
    static func match(_ result: SearchResultRowItem, in text: NSString, from start: Int) -> NSRange? {
        let segments = result.snippetSegments()
        guard let token = segments.first(where: \.isHighlighted)?.text, !token.isEmpty else { return nil }
        // A visual line break occupies the same UTF-16 width as the indexed space.
        let text = text.replacingOccurrences(of: "\u{2028}", with: " ") as NSString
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
        let trimPrefix = compact && segments.contains(where: \.isHighlighted)
        for segment in segments {
            var fragment = segment.text
            if trimPrefix, !reachedMatch, !segment.isHighlighted {
                let tail = fragment.suffix(25)
                if tail.startIndex > fragment.startIndex {
                    let boundary = fragment[fragment.index(before: tail.startIndex)].isWhitespace
                    let words = boundary ? tail : tail.drop(while: { !$0.isWhitespace })
                    fragment = "…" + (words.isEmpty ? tail : words.drop(while: \.isWhitespace))
                }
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
