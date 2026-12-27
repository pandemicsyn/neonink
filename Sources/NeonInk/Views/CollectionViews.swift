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
    let store: AppStore
    let query: String
    let scope: FullTextSearchScope
    @State private var draft: SavedSearch?

    var search: SavedSearch { SavedSearch(name: "", query: query, scope: scope) }

    var body: some View {
        let search = self.search
        Group {
            if search.hasFilters {
                Button("Save", systemImage: "folder.badge.plus") { draft = search }
                    .labelStyle(.titleOnly)
                    .help("Save Search as Collection")
                    .accessibilityLabel("Save Search as Collection")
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
        .sheet(item: $draft) { CollectionEditor(store: store, draft: $0) }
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

    var body: some View {
        let selected = store.middlePane == .documents && store.documentScope == .collection(search.id)
        let colors = store.activeColors
        SidebarSelectableRow(isSelected: selected, colors: colors, action: {
            focused = true
            store.selectCollectionRow(search.id)
        }) {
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
        .onKeyPress(keys: [.return]) { key in
            switch key.modifiers.subtracting(.capsLock) {
            case .command: editing = true
            case .option: renaming = true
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
    @FocusState private var naming: Bool

    var body: some View {
        let name = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let duplicate = store.savedSearches.contains { $0.id != draft.id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
        VStack(alignment: .leading, spacing: 14) {
            Text(renameOnly ? "Rename Collection" : original == nil ? "Save Search as Collection" : "Edit Collection").font(.headline)
            Form {
                TextField("Name", text: $draft.name).focused($naming)
                if !renameOnly {
                    TextField("Search", text: $draft.query, prompt: Text("Words, tags or filters"))
                        .autocorrectionDisabled()
                        .textInputSuggestions {
                            if let input = TagInput(draft.query) {
                                ForEach(input.filterChoices, id: \.name) { choice in
                                    Text("\(choice.name) · \(choice.detail)")
                                        .textInputCompletion(input.replacing(in: draft.query, with: choice.name).0)
                                }
                            }
                        }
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
            }
            if !renameOnly, draft.reading.status == .unread {
                Text("Unread includes notes you haven’t opened and notes that changed since you last read them.").foregroundStyle(.secondary)
            }
            if !renameOnly {
                Text("Collections stay on this Mac. Agents can’t see them.").foregroundStyle(.secondary)
            }
            if let failure { Text(failure) }
            else if duplicate { Text("You already have a collection with this name.") }
            else if !draft.hasFilters { Text("Enter a search or choose a library or reading filter.") }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(renameOnly ? "Rename" : "Save") {
                    do {
                        try store.saveCollection(draft, replacing: original)
                        dismiss()
                        if original == nil {
                            store.listFilterQuery = ""
                            store.selectSidebar(.collection(draft.id))
                        }
                    } catch let error as SavedSearchError { failure = error.localizedDescription }
                    catch { failure = "We couldn’t save the collection. Check the space on your Mac and try again." }
                }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || duplicate || !draft.hasFilters)
            }
        }
        .padding(20).frame(width: 360)
        .onAppear { naming = true }
        .onChange(of: draft) { failure = nil }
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
