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

    /// Only the explicit expansion button may lift a restriction. A disappearing
    /// item must never redirect Return to a different document mid-keystroke.
    func activationTarget(displayed: DocumentID?) -> DocumentID? {
        guard let displayed, rows.contains(where: { $0.id == displayed }) else { return nil }
        return displayed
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
    private let cache = QuickOpenCache()

    func matches(in catalog: QuickOpenCatalog) -> QuickOpenMatches {
        cache.matches(query: query, scope: scope, catalog: catalog)
    }

    var id: DocumentID?

    func move(by delta: Int, in matches: QuickOpenMatches) -> DocumentID? {
        guard let selected = matches.selectedRow(preferred: id),
              let index = matches.rows.firstIndex(where: { $0.id == selected.id }) else { return nil }
        let next = M2KeyboardNavigation.movedIndex(current: index, delta: delta, count: matches.rows.count)
        id = matches.rows[next].id
        return id
    }

    func submit(in matches: QuickOpenMatches, open: (DocumentID) -> Void) {
        guard let target = matches.activationTarget(displayed: id) else { return }
        open(target)
    }
}
