import NeonInkCore
import NeonInkRendering
import SwiftUI

extension ReadingFilter.Status {
    var title: String {
        switch self {
        case .any: "Any"
        case .unread: "Unread"
        case .changedSinceLastRead: "Changed Since Last Read"
        case .read: "Read"
        }
    }
}

struct SaveCollectionButton: View {
    let query: String
    let scope: FullTextSearchScope
    @Binding var draft: SavedSearch?

    var search: SavedSearch { SavedSearch(name: "", query: query, scope: scope) }

    static func unfinishedHelp(_ token: String) -> String {
        "Finish “\(token)” first, or put it in quotes to find it as text."
    }

    var body: some View {
        let search = self.search
        let unfinished = DocumentSearchQuery.unfinishedFilter(in: query)
        Group {
            if search.hasFilters {
                Button("Save Collection…") { draft = search }
                    .disabled(unfinished != nil)
                    .help(unfinished.map(Self.unfinishedHelp) ?? "Save this search as a collection")
                    .accessibilityHint(unfinished.map(Self.unfinishedHelp) ?? "")
            } else {
                Menu("Reading Filters", systemImage: "line.3.horizontal.decrease.circle") {
                    Section("New Collection") {
                        ForEach(ReadingFilter.Status.allCases.filter { $0 != .any }, id: \.self) { status in
                            Button(status.title) { draft = SavedSearch(name: "", query: query, reading: .init(status: status)) }
                        }
                        Button("Favorites Only") { draft = SavedSearch(name: "", query: query, reading: .init(favoritesOnly: true)) }
                    }
                }
                .labelStyle(.iconOnly).menuStyle(.borderlessButton).menuIndicator(.hidden)
                .help("Reading Filters")
                .accessibilityLabel("Reading Filters")
                .accessibilityHint("Create a collection by reading status or favorites.")
            }
        }
        .fixedSize()
    }
}

struct CollectionRequest: Equatable {
    enum Action { case edit, rename, remove }
    let id: UUID
    let action: Action
}

/// Library menu commands for the focused collection. AppKit matches Command
/// Delete here before the key reaches the row.
struct CollectionCommands: View {
    let store: AppStore
    let id: UUID

    var body: some View {
        Button("Edit Collection…", systemImage: "slider.horizontal.3") { store.requestCollection(.edit, for: id) }
        Button("Rename…", systemImage: "pencil") { store.requestCollection(.rename, for: id) }
        Button("Remove Collection…", systemImage: "folder.badge.minus", role: .destructive) { store.requestCollection(.remove, for: id) }
            .keyboardShortcut(.delete, modifiers: .command)
    }
}

struct CollectionRow: View {
    let store: AppStore
    let search: SavedSearch
    @State private var editing = false
    @State private var renaming = false
    @State private var removing = false
    @FocusState private var focused: Bool

    static func label(_ name: String) -> String { "\(name), collection" }
    private var presenting: Bool { editing || renaming || removing }

    private func open() {
        focused = true
        store.selectCollectionRow(search.id)
    }

    var body: some View {
        let selected = store.middlePane == .documents && store.documentScope == .collection(search.id)
        let colors = store.activeColors
        SidebarSelectableRow(isSelected: selected, colors: colors, action: open) {
            HStack(spacing: 7) {
                Image(systemName: "folder.badge.gearshape").frame(width: 16)
                    .foregroundStyle(selected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    .accessibilityHidden(true)
                Text(search.name).lineLimit(1).foregroundStyle(colors.text.swiftUIColor)
                Spacer(minLength: 0)
            }
            .font(.system(size: 13, weight: selected ? .semibold : .medium))
            .padding(.horizontal, 8).padding(.vertical, 6)
        }
        .focusable()
        .focused($focused)
        .contextMenu { actions }
        // Tab focuses this wrapper, so the inner button never sees these keys.
        .onKeyPress(keys: [.return, .space]) { key in
            // A sheet's keys reach the row that presents it too.
            guard !presenting else { return .ignored }
            switch (key.key, key.modifiers.subtracting(.capsLock)) {
            case (.return, .command): editing = true
            case (.return, .option): renaming = true
            case (_, []): if key.phase == .down { open() }
            default: return .ignored
            }
            return .handled
        }
        .onChange(of: focused && !presenting, initial: true) { _, active in
            store.setCollectionFocus(search.id, active: active)
        }
        // Keep item shortcuts away from the text fields in these sheets.
        .onChange(of: presenting) { _, shown in
            if shown {
                store.pendingFolderFocus?.cancel()
                store.focusedLibraryItem = nil
                store.focusedCollection = nil
            } else {
                focused = true
            }
        }
        .onChange(of: store.collectionRequest) { _, request in
            guard let request, request.id == search.id else { return }
            store.collectionRequest = nil
            guard !presenting else { return }
            switch request.action {
            case .edit: editing = true
            case .rename: renaming = true
            case .remove: removing = true
            }
        }
        .onDisappear {
            store.setCollectionFocus(search.id, active: false)
            if store.collectionRequest?.id == search.id { store.collectionRequest = nil }
        }
        .help("\(search.name) · Edit Collection (⌘Return)")
        .accessibilityLabel(Self.label(search.name))
        .accessibilityHint("Press Command Return to edit, Option Return to rename or Command Delete to remove.")
        .accessibilityActions { actions }
        .sheet(isPresented: $editing) { CollectionEditor(store: store, draft: search, original: search) }
        .sheet(isPresented: $renaming) { CollectionEditor(store: store, draft: search, original: search, renameOnly: true) }
        .alert("Remove “\(search.name)”?", isPresented: $removing) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Collection", role: .destructive) {
                do { try store.removeCollection(search.id) }
                catch { store.showBanner("We couldn’t remove the collection. Try again.", kind: .warning) }
            }
        } message: { Text("Your notes and favorites stay unchanged.") }
    }

    @ViewBuilder private var actions: some View {
        Button("Edit Collection…") { editing = true }
        Button("Rename…") { renaming = true }
        Button("Remove Collection…", role: .destructive) { removing = true }
    }
}

struct CollectionEditor: View {
    let store: AppStore
    @State var draft: SavedSearch
    @State var original: SavedSearch? = nil
    var renameOnly = false
    @Environment(\.dismiss) private var dismiss
    @State private var failure: String?
    @State private var showsFilters = false
    @State private var nameSelection: TextSelection?
    @FocusState private var naming: Bool

    static func title(renaming: Bool, new: Bool) -> String {
        renaming ? "Rename Collection" : new ? "New Collection" : "Edit Collection"
    }

    static func action(renaming: Bool, new: Bool) -> String {
        renaming ? "Rename" : new ? "Save Collection" : "Save Changes"
    }

    static func isDuplicate(_ draft: SavedSearch, among searches: [SavedSearch]) -> Bool {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return searches.contains { $0.id != draft.id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }

    /// An older collection may already search for `has:` as text. Only ask
    /// about a query someone changed here.
    static func unfinishedFilter(in draft: SavedSearch, original: SavedSearch?) -> String? {
        if let original, original.query.utf8.elementsEqual(draft.query.utf8) { return nil }
        return DocumentSearchQuery.unfinishedFilter(in: draft.query)
    }

    var body: some View {
        let new = original == nil
        let duplicate = Self.isDuplicate(draft, among: store.savedSearches)
        let unfinished = renameOnly ? nil : Self.unfinishedFilter(in: draft, original: original)
        let editing = !renameOnly && (!new || showsFilters)
        VStack(alignment: .leading, spacing: 14) {
            Text(Self.title(renaming: renameOnly, new: new)).font(.headline)
            Form {
                TextField("Name", text: $draft.name, selection: $nameSelection).focused($naming)
                if editing { filters }
            }
            if !renameOnly {
                if !editing { scope }
                VStack(alignment: .leading, spacing: 4) {
                    Text(draft.ruleSummary).fixedSize(horizontal: false, vertical: true)
                    if !editing, draft.needsIndex {
                        Text(draft.query.trimmingCharacters(in: .whitespacesAndNewlines))
                            .font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                            .help(draft.query).accessibilityLabel("Search, \(draft.query)")
                    }
                }
                Divider()
                if draft.reading.status == .unread {
                    Text("Unread includes notes you haven’t opened and notes that changed since you last read them.").foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    if draft.hasFilters, unfinished == nil { CollectionMatchCount(store: store, search: draft).fontWeight(.medium) }
                    Text("Collections stay on this Mac. Agents can’t see them.").foregroundStyle(.secondary)
                }.fixedSize(horizontal: false, vertical: true)
            }
            if let failure { Text(failure) }
            else if duplicate { Text("You already have a collection with this name.") }
            else if let unfinished { Text(SaveCollectionButton.unfinishedHelp(unfinished)) }
            else if !draft.hasFilters { Text("Enter a search or choose a library or reading filter.") }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(Self.action(renaming: renameOnly, new: new), action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || unfinished != nil || !draft.hasFilters)
            }
        }
        .padding(20).frame(width: 380)
        .onAppear { naming = true }
        .onChange(of: draft) { failure = nil }
    }

    /// Saving the search as it stands is the usual case, so its rules start as a summary.
    private var scope: some View {
        HStack {
            Label(store.scopeLabel(for: draft), systemImage: "folder").lineLimit(1).truncationMode(.middle)
                .accessibilityLabel("Library, \(store.scopeLabel(for: draft))")
            Spacer(minLength: 8)
            Button("Edit Filters") { showsFilters = true }.fixedSize()
        }
    }

    @ViewBuilder private var filters: some View {
        TextField("Search", text: $draft.query, prompt: Text("Words, tags or filters"))
            .autocorrectionDisabled()
        Picker("Library", selection: $draft.scope) {
            Text("All Libraries").tag(FullTextSearchScope.allLibraries)
            if let id = draft.scope.libraryID, store.library(for: id) == nil {
                Text("Library Unavailable").tag(FullTextSearchScope.library(id))
            }
            ForEach(store.searchLibraryOptions) { library in
                Text(library.isOffline ? "\(library.displayName) (Offline)" : library.displayName)
                    .lineLimit(1).tag(FullTextSearchScope.library(library.id))
            }
        }
        Picker("Reading", selection: $draft.reading.status) {
            ForEach(ReadingFilter.Status.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        Toggle("Favorites only", isOn: $draft.reading.favoritesOnly)
    }

    private func save() {
        // Return on a taken name selects it, so typing replaces it.
        guard !Self.isDuplicate(draft, among: store.savedSearches) else {
            naming = true
            nameSelection = TextSelection(range: draft.name.startIndex..<draft.name.endIndex)
            return
        }
        do {
            try store.saveCollection(draft, replacing: original)
            dismiss()
            if original == nil {
                store.listFilterQuery = ""
                store.selectSidebar(.collection(draft.id))
            }
        } catch let error as SavedSearchError { failure = error.localizedDescription }
        catch { failure = "We couldn’t save the collection. Check the space on your Mac and try again." }
    }
}

struct CollectionEmptyState: View {
    let store: AppStore
    let search: SavedSearch
    @State private var editing = false

    var body: some View {
        let connected = search.connected(store.libraries, offline: store.offlineLibraryIDs)
        VStack(spacing: 10) {
            if let id = search.scope.libraryID, store.library(for: id) == nil {
                Text("Library removed").font(.headline)
                Text("Edit this collection to choose another library.")
            } else if connected.isEmpty {
                Text(search.scope.libraryID == nil ? "Libraries offline" : "Library offline").font(.headline)
                if let id = search.scope.libraryID {
                    Button("Reconnect Folder…") { store.presentReconnectPanel(for: id) }
                        .accessibilityLabel("Reconnect \(store.libraryLabel(for: id))")
                } else {
                    Menu("Reconnect Folder…") {
                        ForEach(store.searchLibraryOptions) { library in
                            Button(library.displayName) { store.presentReconnectPanel(for: library.id) }
                        }
                    }.fixedSize()
                }
            } else if search.reading.status != .any && store.reviewInboxStore == nil {
                Text("Reading history is unavailable").font(.headline)
                Text("Reopen Neon Ink or change the reading filter to Any.")
            } else if search.needsIndex && store.isRebuildingSearchIndex {
                ProgressView("Rebuilding search…")
            } else if search.needsIndex && store.collectionResults.phase == .failed {
                Text("We couldn’t search your notes").font(.headline)
                Button("Rebuild Search") { store.rebuildSearchIndex() }
            } else if store.waitingForHistory(search) || store.collectionResults.phase == .loading ||
                connected.contains(where: { store.scanningLibraryIDs.contains($0.id) }) ||
                (search.needsIndex && store.indexingProgress(for: search.scope.libraryID) != nil) {
                ProgressView("Finding notes…")
            } else if !store.listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("No names or paths match").font(.headline)
                Button("Clear Filter") { store.listFilterQuery = "" }
            } else {
                Text("No notes match yet").font(.headline)
                Text("New matches appear here automatically.")
            }
            Button("Edit Collection…") { editing = true }
        }
        .foregroundStyle(store.activeColors.text.swiftUIColor)
        .multilineTextAlignment(.center)
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $editing) { CollectionEditor(store: store, draft: search, original: search) }
    }
}
