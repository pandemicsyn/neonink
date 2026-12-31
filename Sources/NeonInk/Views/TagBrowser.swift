import Accessibility
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct TagTree: Sendable {
    var documents: [String: [DocumentID]] = [:]
    var children: [String: [String]] = [:]
    var names: [String] = []

    nonisolated init(_ documents: [String: [DocumentID]] = [:]) {
        self.documents = documents
        names = documents.keys.sorted()
        for name in names {
            children[Self.parent(name), default: []].append(name)
        }
    }

    static func parent(_ name: String) -> String {
        guard let slash = name.lastIndex(of: "/") else { return "" }
        return String(name[..<slash])
    }

    func visible(expanded: Set<String>, filter: String) -> [String] {
        if !filter.isEmpty { return names.filter { $0.contains(filter) } }
        var rows: [String] = []
        func append(_ parent: String) {
            for name in children[parent] ?? [] {
                rows.append(name)
                if expanded.contains(name) { append(name) }
            }
        }
        append("")
        return rows
    }
}

@MainActor @Observable final class TagBrowserModel {
    var scope: UUID?
    var filter = "" {
        didSet {
            if needle.isEmpty, let selected {
                var parent = TagTree.parent(selected)
                while !parent.isEmpty {
                    expanded.insert(parent)
                    parent = TagTree.parent(parent)
                }
            }
            updateRows()
        }
    }

    var expanded = Set<String>()
    var tree = TagTree()
    var rows: [String] = []
    var selected: String?
    var document: DocumentID?
    var loaded: TagInventoryKey?
    var failed = false
    private(set) var tagsInOpenNote = Set<String>()

    var needle: String {
        let input = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return MarkdownMetadata.key(input.hasPrefix("#") ? String(input.dropFirst()) : input)
    }

    var matches: [DocumentID] { selected.flatMap { tree.documents[$0] } ?? [] }

    /// The index also counts #travel/iceland under #travel. Only the tags
    /// written in the open note (including unsaved edits) are duplicates.
    func readOpenNoteTags(_ text: String?) async {
        tagsInOpenNote = []
        guard let text else { return }
        let names = await Task.detached {
            Set(MarkdownMetadata.extract(from: text).tags.map(MarkdownMetadata.key))
        }.value
        if !Task.isCancelled { tagsInOpenNote = names }
    }

    func indexingProgress(in store: AppStore) -> SearchIndexProgress? {
        guard let progress = store.indexingProgress(for: scope), store.library(for: progress.libraryID)?.isSample == false else { return nil }
        return progress
    }

    func key(_ store: AppStore) -> TagInventoryKey? {
        guard !store.isRebuildingSearchIndex else { return nil }
        return TagInventoryKey(libraries: store.personalLibraries.filter {
            !store.offlineLibraryIDs.contains($0.id) && (scope == nil || scope == $0.id)
        }, revision: store.tagRevision(in: scope))
    }

    func load(_ key: TagInventoryKey?, store: AppStore) async {
        failed = false
        guard let key else { loaded = nil; return }
        do {
            let documents = try await store.searchCoordinator.tagDocuments(in: key.libraries)
            try Task.checkCancellation()
            let next = await Task.detached { TagTree(documents) }.value
            guard !Task.isCancelled, key == self.key(store) else { return }
            tree = next
            loaded = key
            updateRows()
        } catch {
            guard !Task.isCancelled, key == self.key(store) else { return }
            loaded = nil
            failed = true
        }
    }

    func updateRows() {
        rows = tree.visible(expanded: expanded, filter: needle)
        let previous = selected
        if !rows.contains(selected ?? "") { selected = rows.first }
        if previous != selected || document.map({ !matches.contains($0) }) == true { document = nil }
    }

    func select(_ name: String) {
        if selected != name { document = nil }
        selected = name
    }

    func toggle(_ name: String) {
        guard needle.isEmpty, tree.children[name] != nil else { return }
        if !expanded.insert(name).inserted {
            expanded.remove(name)
            if selected?.hasPrefix(name + "/") == true { select(name) }
        }
        updateRows()
    }

    func navigate(_ key: KeyEquivalent) {
        guard let selected, let index = rows.firstIndex(of: selected) else { return }
        switch key {
        case .upArrow: select(rows[max(index - 1, 0)])
        case .downArrow: select(rows[min(index + 1, rows.count - 1)])
        case .rightArrow where needle.isEmpty:
            if expanded.contains(selected), let first = tree.children[selected]?.first { select(first) }
            else { toggle(selected) }
        case .leftArrow where needle.isEmpty:
            if expanded.contains(selected), tree.children[selected] != nil { toggle(selected) }
            else if !TagTree.parent(selected).isEmpty { select(TagTree.parent(selected)) }
        default: break
        }
    }

    func open(_ id: DocumentID, store: AppStore) {
        guard let loaded, loaded == key(store), matches.contains(id),
              store.documentsByLibrary[id.libraryID]?.contains(where: { $0.id == id }) == true else { return }
        store.showsTagBrowser = false
        if store.loadedDocument?.id == id, store.currentDocumentID == id, !store.hasPendingReaderOpen {
            // Reveal the underlying session without resetting an editor or scroll position.
            store.leaveItemContext()
            store.noteDrafts.park()
            store.closeWhatsNew()
        } else {
            store.openDocument(id)
        }
    }
}

struct TagBrowser: View {
    let store: AppStore
    @State var model = TagBrowserModel()
    enum Focus { case filter, tags, documents }
    @FocusState private var focus: Focus?
    private struct Request: Equatable {
        let key: TagInventoryKey?
        let retry: Int
    }

    @State private var renaming: RenameRequest?
    @State private var adding: NoteTagRequest?
    @State private var addedTag = false
    private struct RenameRequest: Identifiable { let id: String }
    private struct DocumentsIdentity: Hashable {
        let tag: String
        let libraries: [UUID]
    }

    @State private var retry = 0
    @State private var lastFocus: Focus = .tags

    private var colors: ThemePaletteColors { store.activeColors }

    private func focusMatches() {
        guard let first = model.matches.first else { return }
        if model.document == nil { model.document = first }
        focus = .documents
    }

    /// Option isn't a menu shortcut on the Mac, so the focused control sees
    /// the key before the Rename button does. Leave every other Return alone.
    private func renameKey(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.intersection(Self.modifiers) == .option, let name = model.selected else { return .ignored }
        renaming = RenameRequest(id: name)
        return .handled
    }

    private static let modifiers: EventModifiers = [.command, .control, .option, .shift]

    private func restoreFocus() {
        focus = lastFocus == .documents && model.document == nil ? .tags : lastFocus
    }

    private var openNoteText: String? {
        guard let id = store.currentDocumentID, store.canTag(id) else { return nil }
        return store.sourceEditor.isEditing ? store.sourceEditor.text : store.loadedDocument?.sourceText
    }

    var body: some View {
        let key = model.key(store)
        let text = openNoteText
        VStack(spacing: 0) {
            HStack {
                Label("Browse Tags", systemImage: "tag").font(.headline)
                Spacer()
                Picker("Library", selection: $model.scope) {
                    Text("All Libraries").tag(UUID?.none)
                    ForEach(store.personalLibraries) { library in
                        Text(store.libraryLabel(for: library.id)).tag(Optional(library.id))
                            .disabled(store.offlineLibraryIDs.contains(library.id))
                    }
                    if let scope = model.scope, store.library(for: scope)?.isSample != false {
                        Text("Unavailable Library").tag(Optional(scope))
                    }
                }.labelsHidden().frame(width: 220)
            }.padding()
            Divider()
            if model.failed {
                ContentUnavailableView {
                    Label("Couldn’t Load Tags", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button("Try Again") { retry += 1 }
                    Button("Rebuild Search") { store.rebuildSearchIndex() }
                }
            } else if let key, key.libraries.isEmpty {
                ContentUnavailableView("No Connected Libraries", systemImage: "folder", description: Text("Choose a connected library or add a folder in the sidebar."))
            } else if let key, model.loaded?.sameScope(as: key) == true {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        TextField("Filter tags", text: $model.filter)
                            .textFieldStyle(.roundedBorder)
                            .focused($focus, equals: .filter)
                            .onSubmit { focusMatches() }
                            .onKeyPress(.downArrow) { focus = .tags; return .handled }
                            .onKeyPress(keys: [.return], action: renameKey)
                            .padding(12)
                        tagList
                    }.frame(width: 266).background(colors.sidebarBackground.swiftUIColor)
                    Divider()
                    documents
                }
                .onAppear(perform: restoreFocus)
            } else {
                ReaderAurora(accent: colors.accent.swiftUIColor, label: store.isRebuildingSearchIndex ? "Rebuilding search…" : "Finding tags…")
            }
            Divider()
            HStack {
                Group {
                    if let progress = model.indexingProgress(in: store) {
                        Text(IndexingProgressView.title(for: store.libraryLabel(for: progress.libraryID)))
                    } else if let note = Self.countFooterNote(
                        failed: model.failed,
                        loaded: key.map { !$0.libraries.isEmpty && model.loaded?.sameScope(as: $0) == true } ?? false,
                        selected: model.selected, tree: model.tree
                    ) {
                        Text(note)
                    }
                }.foregroundStyle(colors.mutedText.swiftUIColor).font(.callout).lineLimit(2)
                Spacer()
                if let key, model.loaded == key, let selected = model.selected, MarkdownMetadata.validTag(selected) != nil {
                    tagAction(selected)
                }
                Button("Cancel") { store.showsTagBrowser = false }.keyboardShortcut(.cancelAction)
                Button("Open") {
                    if let id = model.document { model.open(id, store: store) }
                }.keyboardShortcut(focus == .documents ? .defaultAction : nil).disabled(model.document == nil || key == nil || model.loaded != key)
            }.padding(14)
        }
        .frame(width: 740, height: 480)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor)
        .task(id: Request(key: key, retry: retry)) {
            await model.load(key, store: store)
        }
        .task(id: text) { await model.readOpenNoteTags(text) }
        .sheet(item: $renaming, onDismiss: restoreFocus) { request in
            TagRenameSheet(store: store, tag: request.id, scope: model.scope)
        }
        .sheet(item: $adding, onDismiss: {
            if addedTag { store.showsTagBrowser = false } else { restoreFocus() }
        }) { request in
            NoteTagPicker(store: store, request: request) {
                addedTag = true
                adding = nil
            }
        }
        .onChange(of: focus) { if let focus { lastFocus = focus } }
    }

    @ViewBuilder private func tagAction(_ tag: String? = nil) -> some View {
        if let id = store.currentDocumentID, model.scope == nil || model.scope == id.libraryID, store.canTag(id) {
            let present = tag.map(model.tagsInOpenNote.contains) == true
            let caption = tag == nil ? "Tag \(id.fileName)…" : present ? "Already in \(id.fileName)" : "Add to \(id.fileName)…"
            Button(caption, systemImage: "tag") {
                adding = NoteTagRequest(id, in: store, tag: tag, query: model.filter)
            }
            .lineLimit(1).truncationMode(.middle)
            .disabled(present)
            .help(caption + "\n" + store.displayLocation(id))
            .accessibilityIdentifier("tags.addToNote")
        }
    }

    private var tagList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(model.rows, id: \.self) { name in
                        row(name).id(name)
                    }
                }.padding(.horizontal, 8)
            }
            .focusable()
            .focused($focus, equals: .tags)
            .focusEffectDisabled()
            .accessibilityLabel("Tags")
            .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { press in
                model.navigate(press.key)
                if let name = model.selected {
                    proxy.scrollTo(name)
                    let count = Self.noteCountLabel(model.matches.count)
                    let state = model.needle.isEmpty && model.tree.children[name] != nil
                        ? (model.expanded.contains(name) ? ", expanded" : ", collapsed") : ""
                    AccessibilityNotification.Announcement("\(name), \(count)\(state)").post()
                }
                return .handled
            }
            .onKeyPress(keys: [.return]) { press in
                guard press.modifiers.isDisjoint(with: Self.modifiers) else { return renameKey(press) }
                focusMatches()
                return .handled
            }
            .onChange(of: model.filter) { if let name = model.selected { proxy.scrollTo(name) } }
        }
    }

    private func row(_ name: String) -> some View {
        let flat = !model.needle.isEmpty
        let parts = name.split(separator: "/")
        let expanded = model.expanded.contains(name)
        let selected = model.selected == name
        return HStack(spacing: 4) {
            if !flat, model.tree.children[name] != nil {
                Button {
                    model.toggle(name)
                    focus = .tags
                } label: {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).frame(width: 18, height: 24).contentShape(Rectangle())
                }.accessibilityLabel("\(expanded ? "Collapse" : "Expand") \(name)")
            } else { Color.clear.frame(width: 18, height: 24) }
            Button {
                model.select(name)
                focus = .tags
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "number").font(.caption)
                    Text(flat ? name : String(parts.last ?? "")).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text((model.tree.documents[name]?.count ?? 0).formatted()).monospacedDigit().font(.callout)
                }.frame(height: 30).contentShape(Rectangle())
            }.accessibilityLabel(name)
                .accessibilityAction(named: "Rename Tag") { renaming = RenameRequest(id: name) }
                .accessibilityValue(Self.noteCountLabel(model.tree.documents[name]?.count ?? 0))
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
        .buttonStyle(.plain)
        .padding(.leading, flat ? 0 : CGFloat(min(parts.count - 1, 6) * 13))
        .padding(.trailing, 10)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(selected ? colors.selection.swiftUIColor : .clear, in: RoundedRectangle(cornerRadius: 6))
        .overlay {
            if selected, focus == .tags {
                RoundedRectangle(cornerRadius: 6).strokeBorder(colors.accent.swiftUIColor)
            }
        }
        .contextMenu {
            Button("Rename Tag…") { renaming = RenameRequest(id: name) }
        }
        .help("#\(name)")
    }

    @ViewBuilder private var documents: some View {
        if let tag = model.selected {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text("#" + tag).font(.title3.bold()).truncationMode(.middle).help("#" + tag)
                    Text(Self.noteCountLabel(model.matches.count))
                        .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor).fixedSize()
                    Spacer(minLength: 0)
                    Button("Rename…", systemImage: "pencil") { renaming = RenameRequest(id: tag) }
                        .keyboardShortcut(.return, modifiers: .option)
                        .fixedSize()
                        .help("Rename #\(tag) (⌥Return)")
                        .accessibilityLabel("Rename #\(tag)")
                }.lineLimit(1).padding(.horizontal).padding(.vertical, 12)
                Divider()
                List(model.matches, selection: $model.document) { id in
                    let location = store.libraryLabel(for: id.libraryID) + " › " + id.relativePath
                    HStack(spacing: 10) {
                        Image(systemName: "doc.text").foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(id.fileName).fontWeight(.medium)
                            // Keep the library in view because the same name can appear in several.
                            let paths = store.documentLocations.breadcrumbs(id, library: store.libraryLabel(for: id.libraryID))
                            ViewThatFits(in: .horizontal) {
                                ForEach(paths.prefix(2), id: \.self) { Text($0) }
                            }.foregroundStyle(colors.mutedText.swiftUIColor).font(.callout)
                        }.lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 5).contentShape(Rectangle()).help(location)
                    .tag(id)
                    .onTapGesture { model.open(id, store: store) }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(location)
                    .accessibilityAction { model.open(id, store: store) }
                }
                // Turning one tag's rows into another's makes AppKit warn about a
                // reentrant table update. Start a new list, scrolled to the top.
                .id(DocumentsIdentity(tag: tag, libraries: model.loaded?.libraries.map(\.id) ?? []))
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .background(colors.listBackground.swiftUIColor)
                .focused($focus, equals: .documents)
                .onKeyPress(keys: [.return], action: renameKey)
            }
        } else if model.indexingProgress(in: store) != nil, model.tree.names.isEmpty {
            ReaderAurora(accent: colors.accent.swiftUIColor, label: "Finding tags…")
        } else if model.tree.names.isEmpty {
            ContentUnavailableView {
                Label("No Tags Yet", systemImage: "tag")
            } description: {
                Text(Self.emptyLibraryDescription)
            } actions: {
                tagAction()
                if !model.filter.isEmpty {
                    Button("Clear Filter") { model.filter = "" }
                }
            }
        } else {
            ContentUnavailableView {
                Label("No Matching Tags", systemImage: "magnifyingglass")
            } description: {
                Text("No tags match “\(model.filter)”.")
            } actions: {
                tagAction()
                Button("Clear Filter") { model.filter = "" }
            }
        }
    }

    static func noteCountLabel(_ count: Int) -> String { count == 1 ? "1 note" : "\(count) notes" }
    static let emptyLibraryDescription = "Type #travel in a note. Your tag will appear here."

    /// Explain a parent's count. Name its child only when that's the whole story.
    static func countFooterNote(failed: Bool, loaded: Bool, selected: String?, tree: TagTree) -> String? {
        guard !failed, loaded, let selected, let children = tree.children[selected], let child = children.first else { return nil }
        let nested = children.count == 1 && tree.children[child] == nil ? "#" + child : "nested tags"
        return "Includes \(nested). Each note counts once."
    }
}
