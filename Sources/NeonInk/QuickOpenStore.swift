import Foundation
import NeonInkCore
import Observation

struct QuickOpenCatalog {
    let libraries: [LibraryRecord]
    let offlineLibraryIDs: Set<UUID>
    let libraryID: UUID?
    let inventoryRevision: UInt64
    let documentsByLibrary: [UUID: [DocumentItem]]
    let documentLocations: DocumentLocations
}

enum QuickOpenScope: Equatable {
    case automatic, local, all

    func symbol(isCloud: Bool) -> String {
        self == .all ? "books.vertical" : (isCloud ? "icloud" : "folder")
    }
}

struct QuickOpenMatches {
    let rows: [QuickOpenResult]
    let outsideCount: Int
    let isElsewhere: Bool
    let canExpand: Bool

    var sharedLibraryID: UUID? {
        guard let first = rows.first?.id.libraryID, rows.allSatisfy({ $0.id.libraryID == first }) else { return nil }
        return first
    }

    func selectedRow(preferred: DocumentID?) -> QuickOpenResult? {
        preferred.flatMap { id in rows.first { $0.id == id } } ?? rows.dropFirst(outsideCount).first
    }

    init(query: String, scope: QuickOpenScope, library: UUID?, libraries: [LibraryRecord], catalog: [UUID: [DocumentItem]], locations: DocumentLocations? = nil) {
        let local = scope == .all ? nil : library
        let first = QuickOpenEngine.search(query: query, libraries: libraries, documentsByLibrary: catalog, scopeLibraryID: local)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canLookOutside = local != nil && libraries.contains { $0.id != local } && !needle.isEmpty
        canExpand = first.isEmpty && canLookOutside && scope == .local
        guard canLookOutside, scope == .automatic,
              !first.contains(where: { QuickOpenEngine.exactName($0.id.fileName.lowercased(), needle: needle) })
        else {
            rows = first
            outsideCount = 0
            isElsewhere = false
            return
        }
        let candidates = libraries.filter {
            $0.id != local && (first.isEmpty || locations?.mayContain(needle, in: $0.id) != false)
        }
        let outside = QuickOpenEngine.search(query: query, libraries: candidates,
                                             documentsByLibrary: catalog, scopeLibraryID: nil, exactNamesOnly: !first.isEmpty)
        rows = outside + first
        outsideCount = first.isEmpty ? 0 : outside.count
        isElsewhere = first.isEmpty && !outside.isEmpty
    }
}

/// Quick Open displays names, paths and availability. File dates and sizes
/// don't affect a result, and edits shouldn't repeat a whole-catalog search.
@MainActor final class QuickOpenCache {
    private struct Library: Equatable {
        let id: UUID
        let name: String
    }

    private struct Key: Equatable {
        let query: String
        let scope: QuickOpenScope
        let library: UUID?
        let online: [Library]
        let revision: UInt64
    }

    private var cached: (key: Key, matches: QuickOpenMatches)?
    private(set) var computationCount = 0

    func matches(query: String, scope: QuickOpenScope, catalog: QuickOpenCatalog) -> QuickOpenMatches {
        let online = catalog.libraries.filter { !catalog.offlineLibraryIDs.contains($0.id) }
        let key = Key(query: query, scope: scope, library: catalog.libraryID,
                      online: online.map { Library(id: $0.id, name: $0.displayName) },
                      revision: catalog.inventoryRevision)
        if let cached, cached.key == key { return cached.matches }

        let matches = QuickOpenMatches(query: query, scope: scope, library: key.library, libraries: online,
                                       catalog: catalog.documentsByLibrary, locations: catalog.documentLocations)
        computationCount += 1
        cached = (key, matches)
        return matches
    }
}

/// AppKit can retain a field's submit action across SwiftUI updates. Read
/// the live cursor when Return arrives, even if the query hasn't changed.
@MainActor @Observable final class QuickOpenStore {
    var query = ""
    var scope: QuickOpenScope = .automatic
    private let cache: QuickOpenCache

    init(cache: QuickOpenCache = QuickOpenCache()) { self.cache = cache }

    var route = QuickOpenRoute.search
    var selection: QuickOpenAction?
    private var userSelected = false

    func reconcile(_ results: QuickOpenList, reset: Bool = false) {
        if !reset, userSelected, let selection, results.contains(selection) { return }
        selection = results.first
        userSelected = false
    }

    func select(_ action: QuickOpenAction?) {
        selection = action
        userSelected = action != nil
    }

    @ObservationIgnored private var recentRevision: Int?
    @ObservationIgnored private var recent: [QuickOpenResult] = []
    @ObservationIgnored private var remaining: [QuickOpenResult] = []
    @ObservationIgnored private var headingSource: String?
    @ObservationIgnored private var headingDialect: MarkdownDialect?
    @ObservationIgnored private var editorOutline: [OutlineHeading] = []

    func matches(in catalog: QuickOpenCatalog) -> QuickOpenMatches {
        cache.matches(query: query, scope: scope, catalog: catalog)
    }

    @discardableResult func move(by delta: Int, in list: QuickOpenList) -> QuickOpenAction? {
        select(list.move(from: selection, by: delta))
        return selection
    }

    /// A removed match must never redirect Return to a different document or
    /// command. Recheck the exact selection when its action fires.
    func submit(in list: QuickOpenList, perform: (QuickOpenAction) -> Void) {
        guard let selection, list.contains(selection) else { return }
        perform(selection)
    }
}

struct QuickOpenSection {
    let title: String
    var files: ArraySlice<QuickOpenResult> = []
    var commands: [QuickOpenCommand] = []

    var count: Int { files.count + commands.count }

    func index(of action: QuickOpenAction) -> Int? {
        if case let .open(id) = action, let index = files.firstIndex(where: { $0.id == id }) {
            return index - files.startIndex
        }
        return commands.firstIndex(where: { $0.id == action }).map { files.count + $0 }
    }

    subscript(index: Int) -> QuickOpenAction {
        index < files.count ? .open(files[files.startIndex + index].id) : commands[index - files.count].id
    }
}

struct QuickOpenList {
    var sections: [QuickOpenSection] = []
    var preferred: QuickOpenAction?
    var message: String?
    var canExpand = false

    var first: QuickOpenAction? { preferred ?? sections.first(where: { $0.count > 0 })?[0] }

    mutating func addActions(_ commands: [QuickOpenCommand]) {
        var actions: [QuickOpenCommand] = []
        var settings: [QuickOpenCommand] = []
        for item in commands {
            if case .settings = item.id { settings.append(item) }
            else { actions.append(item) }
        }
        if settings.count == 1, settings[0].id == .settings(nil) {
            actions += settings
            settings = []
        }
        if !actions.isEmpty { sections.append(.init(title: "Actions", commands: actions)) }
        if !settings.isEmpty { sections.append(.init(title: "Settings", commands: settings)) }
    }

    func contains(_ action: QuickOpenAction) -> Bool {
        sections.contains { $0.index(of: action) != nil }
    }

    func move(from action: QuickOpenAction?, by delta: Int) -> QuickOpenAction? {
        guard let action else { return first }
        var offset = 0
        for section in sections {
            if let index = section.index(of: action) {
                var next = M2KeyboardNavigation.movedIndex(current: offset + index, delta: delta, count: sections.reduce(0) { $0 + $1.count })
                for group in sections {
                    if next < group.count { return group[next] }
                    next -= group.count
                }
            }
            offset += section.count
        }
        return first
    }
}

@MainActor extension QuickOpenStore {
    static func canShowHeadings(in store: AppStore) -> Bool {
        guard store.noteDrafts.active == nil, !store.isPresentingWhatsNew, !store.researchCoversReader,
              let document = store.loadedDocument else { return false }
        return document.canRenderRichMarkdown && document.id == store.currentDocumentID && (!store.showSourceView || store.sourceEditor.isEditing)
    }

    func list(in store: AppStore) -> QuickOpenList {
        guard route == .search else { return QuickOpenList() }
        let input = QuickOpenQuery(query)
        if input.mode == .ask {
            return QuickOpenList(sections: [.init(title: "Questions", commands: [input.question])])
        }
        let document = store.loadedDocument
        let hasOutline = Self.canShowHeadings(in: store)
        if input.mode == .headings {
            guard hasOutline, let document else { return QuickOpenList(message: "Open a Markdown note to jump to a heading.") }
            let outline: [OutlineHeading]
            if store.sourceEditor.isEditing {
                let source = store.sourceEditor.text
                if headingSource != source || headingDialect != document.dialect {
                    headingSource = source
                    headingDialect = document.dialect
                    editorOutline = SourceHeadingExtractor.readerHeadings(in: source, dialect: document.dialect).map {
                        OutlineHeading(index: $0.index, level: $0.level, title: $0.title, slug: OutlineHeading.makeSlug(from: $0.title), headingPath: $0.headingPath)
                    }
                }
                outline = editorOutline
            } else { outline = document.outline }
            let hits = input.headings(in: document.id, outline: outline)
            if hits.isEmpty { return QuickOpenList(message: outline.isEmpty ? "This note has no headings." : "No matching headings") }
            return QuickOpenList(sections: [.init(title: document.id.fileName, commands: hits)])
        }

        let catalog = store.quickOpenCatalog
        let online = catalog.libraries.contains { !catalog.offlineLibraryIDs.contains($0.id) }
        var commands = input.commands(appearance: store.themes.appearance, current: store.activeThemeSnapshot.theme,
                                      canCreate: store.canBeginCreation && store.creation == nil && !store.organizingItem,
                                      canSearch: online, hasDocument: hasOutline, writingDetail: { store.quickOpenWritingDetail(for: input.text) })
        var list = QuickOpenList()
        let selected = hasOutline && (store.sourceEditor.isEditing
            ? store.sourceEditor.selection.nsRange.length > 0
            : store.passageSelection.hasActionableSelection)
        let tools = input.writingActions(selection: selected)
        if input.mode == .files, input.text.isEmpty, selected {
            commands = tools + Array(commands.prefix(1))
        } else {
            for tool in tools where !commands.contains(where: { $0.id == tool.id }) { commands.append(tool) }
        }
        if input.mode == .commands {
            if commands.isEmpty { list.message = "No matching actions" }
            list.addActions(commands)
            return list
        }
        let results = matches(in: catalog)
        let rows = results.rows
        if catalog.libraries.isEmpty {
            if !input.text.isEmpty { list.preferred = commands.first?.id }
            list.sections.append(.init(title: "Libraries", commands: [.init(id: .chooseFolder, title: "Choose a Folder…", symbol: "folder.badge.plus")]))
        } else if rows.isEmpty {
            let offline = !online || (scope != .all && catalog.libraryID.map(catalog.offlineLibraryIDs.contains) == true)
            list.message = offline ? "Library offline" : input.text.isEmpty ? "No documents here yet" : "No matching names or paths"
            list.canExpand = results.canExpand
        } else if input.text.isEmpty {
            if recentRevision != cache.computationCount {
                var seen = Set<DocumentID>()
                let history = store.backHistory.reversed().map(\.documentID)
                    + store.forwardHistory.reversed().map(\.documentID)
                    + [store.currentDocumentID].compactMap { $0 }
                let wanted = history.filter { seen.insert($0).inserted }
                var available: [DocumentID: QuickOpenResult] = [:]
                if !seen.isEmpty {
                    for row in rows where seen.contains(row.id) { available[row.id] = row }
                }
                recent = Array(wanted.lazy.compactMap { available[$0] }.prefix(3))
                let ids = Set(recent.map(\.id))
                remaining = ids.isEmpty ? rows : rows.filter { !ids.contains($0.id) }
                recentRevision = cache.computationCount
            }
            let top = recent.isEmpty ? remaining.prefix(3) : recent[...]
            list.sections.append(.init(title: recent.isEmpty ? "Files" : "Recent Notes", files: top))
        } else {
            if results.outsideCount > 0 {
                list.sections.append(.init(title: "Exact filename elsewhere", files: rows.prefix(results.outsideCount)))
            }
            let title = results.outsideCount > 0 ? QuickOpenSheet.localMatchesHeader(for: catalog.libraryID.map(store.libraryLabel) ?? "All Libraries") : results.isElsewhere ? "Elsewhere" : "Files"
            list.sections.append(.init(title: title, files: rows.dropFirst(results.outsideCount)))
            list.preferred = results.selectedRow(preferred: nil).map { .open($0.id) }
        }
        let actions = catalog.libraries.isEmpty ? commands.filter { $0.id != .chooseFolder } : commands
        if !actions.isEmpty {
            if online, !list.canExpand, !input.text.isEmpty { list.message = nil }
            list.addActions(actions)
        }
        if input.text.isEmpty {
            let rest = remaining.dropFirst(recent.isEmpty ? 3 : 0)
            if !rows.isEmpty, !rest.isEmpty { list.sections.append(.init(title: "More Files", files: rest)) }
        } else if online {
            list.sections.append(.init(title: "Search", commands: [.init(id: .searchText(input.text), title: "Search text for “\(input.text)”", symbol: "magnifyingglass")]))
        }
        return list
    }
}
