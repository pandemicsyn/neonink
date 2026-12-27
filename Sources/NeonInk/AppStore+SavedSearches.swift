import AppKit
import NeonInkCore

extension AppStore {
    /// `replacing` holds the notes a tag rename saved, with their earlier revisions.
    package func updateSavedSearchQueries(_ changes: [SavedSearchQueryChange], replacing: [DocumentID: RewrittenNote] = [:]) throws {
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
        try commitSavedSearches(next, renamingTags: replacing)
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

    /// Clicking an already focused row publishes no focus change, so claim the
    /// commands after selection, as `selectFolderRow` does.
    func selectCollectionRow(_ id: UUID) {
        selectSidebar(.collection(id))
        pendingFolderFocus?.cancel()
        pendingFolderFocus = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, selectedSidebar == .collection(id), middlePane == .documents, creation == nil,
                  focusedLibraryItem == nil, itemReaderWindow?.attachedSheet == nil,
                  !(itemReaderWindow?.firstResponder is NSText) else { return }
            setCollectionFocus(id, active: true)
        }
    }

    func setCollectionFocus(_ id: UUID, active: Bool) {
        if active {
            focusedLibraryItem = nil
            focusedCollection = id
        } else if focusedCollection == id {
            focusedCollection = nil
        }
    }

    /// A menu built before focus moved can still receive its key equivalent.
    func requestCollection(_ action: CollectionRequest.Action, for id: UUID) {
        guard focusedCollection == id, savedSearches.contains(where: { $0.id == id }),
              NSApp.keyWindow == nil || NSApp.keyWindow === itemReaderWindow,
              itemReaderWindow?.attachedSheet == nil, !(itemReaderWindow?.firstResponder is NSText) else { return }
        collectionRequest = CollectionRequest(id: id, action: action)
    }

    func removeCollection(_ id: UUID) throws {
        try commitSavedSearches(savedSearches.filter { $0.id != id })
    }
}
