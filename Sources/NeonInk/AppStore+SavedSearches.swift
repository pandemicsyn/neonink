import Foundation
import NeonInkCore

extension AppStore {
    package func updateSavedSearchQueries(_ changes: [SavedSearchQueryChange]) throws {
        guard !changes.isEmpty else { return }
        var next = savedSearches
        var seen = Set<UUID>()
        var conflicts = Set<UUID>()
        for change in changes {
            guard seen.insert(change.id).inserted,
                  let index = next.firstIndex(where: { $0.id == change.id }),
                  next[index].query.utf8.elementsEqual(change.expectedQuery.utf8) else {
                conflicts.insert(change.id)
                continue
            }
            next[index].query = change.newQuery
        }
        guard conflicts.isEmpty else { throw SavedSearchError.conflicts(conflicts) }
        guard next.allSatisfy(\.hasFilters) else { throw SavedSearchError.invalid }
        try commitSavedSearches(next)
    }

    func saveCollection(_ draft: SavedSearch, replacing original: SavedSearch? = nil) throws {
        var search = draft
        search.name = search.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard search.valid(among: savedSearches) else { throw SavedSearchError.invalid }
        var next = savedSearches
        if let original {
            guard original.id == search.id, let index = next.firstIndex(of: original) else { throw SavedSearchError.conflicts([search.id]) }
            next[index] = search
        } else {
            guard !next.contains(where: { $0.id == search.id }) else { throw SavedSearchError.conflicts([search.id]) }
            next.append(search)
        }
        try commitSavedSearches(next)
    }

    func removeCollection(_ id: UUID) throws {
        try commitSavedSearches(savedSearches.filter { $0.id != id })
    }
}
