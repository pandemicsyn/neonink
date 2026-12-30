import Foundation
import NeonInkCore
import NeonInkKit
import Observation

/// Only index changes need SQLite. Reapply private filters to the current
/// catalog on the main actor so a read or star never queues another search.
@MainActor
@Observable
final class CollectionResults {
    enum Phase { case loading, ready, failed }
    private(set) var phase = Phase.loading
    private(set) var matches = Set<DocumentID>()
    var retained: DocumentID?
    /// The open note, after checking its last task took it out of these matches.
    /// It isn't a match. The list keeps its row until someone moves on.
    var finished: DocumentID?
    /// Notes tag renames wrote for this list, with the revisions they replaced.
    /// The index can't answer for the new tag until it has read past them.
    @ObservationIgnored private(set) var rewritten: [DocumentID: Set<String>] = [:]
    @ObservationIgnored private var rewriteDeadline: Task<Void, Never>?
    /// Time for a finished scan to reach the index.
    @ObservationIgnored var rewriteGrace = Duration.seconds(10)
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private(set) var token = 0
    @ObservationIgnored var registrations: [SearchLibraryScope] = []
    /// A restored folder waits for discovery. A replacement also waits until
    /// its own index has committed, even when all the relative paths match.
    @ObservationIgnored var awaitingCatalog: Set<UUID> = []
    @ObservationIgnored private var day: Date?
    @ObservationIgnored private var zone: TimeZone?
    private(set) var calendarRevision = 0

    func calendarChanged(now: Date, calendar: Calendar) -> Bool {
        let start = calendar.startOfDay(for: now)
        let changed = day != nil && (day != start || zone != calendar.timeZone)
        day = start
        zone = calendar.timeZone
        if changed { calendarRevision &+= 1 }
        return changed
    }

    struct Scope: Equatable {
        let connected: [SearchLibraryScope]
        let catalog: UInt64
        let indexed: Bool
    }

    /// Eligibility is shared by the open list and the editor's count. A read,
    /// a star or a new search within this scope doesn't change the inventory.
    @ObservationIgnored private var eligibleCache: (Scope, Set<DocumentID>)?
    @ObservationIgnored private(set) var scopeEvaluations = 0

    func eligible(for scope: Scope, evaluate: () -> Set<DocumentID>) -> Set<DocumentID> {
        if let eligibleCache, eligibleCache.0 == scope { return eligibleCache.1 }
        scopeEvaluations += 1
        let ids = evaluate()
        eligibleCache = (scope, ids)
        return ids
    }

    /// Read every dependency before consulting the cache so SwiftUI also
    /// observes them on a hit. Sets and dictionaries share copy-on-write storage.
    struct Membership: Equatable {
        let search: SavedSearch
        let scope: Scope
        let favoriteSnapshot: UInt64
        let favorites: [DocumentID: DocumentFavorite]
        let matches: Set<DocumentID>
        let read: Set<DocumentID>
        let changed: Set<DocumentID>
        let retained: DocumentID?
    }

    @ObservationIgnored private var cache: (Membership, Set<DocumentID>)?
    @ObservationIgnored private(set) var evaluations = 0

    func members(for key: Membership, evaluate: () -> Set<DocumentID>) -> Set<DocumentID> {
        if let cache, cache.0 == key { return cache.1 }
        evaluations += 1
        let ids = evaluate()
        cache = (key, ids)
        return ids
    }

    func moveRetainedRow(from source: DocumentID, to target: DocumentID) {
        retained = target
        // Keep the row through the gap between catalog publication and index sync.
        if matches.remove(source) != nil { matches.insert(target) }
    }

    func cancel() {
        token &+= 1
        task?.cancel()
        task = nil
    }

    /// Undoing the rename or a failed sync can leave an old revision current, so
    /// the wait always ends soon after the rename's own scan.
    func awaitRewrite(_ notes: [DocumentID: RewrittenNote], scan: Task<Void, Never>?, expired: @escaping @MainActor () -> Void) {
        guard !notes.isEmpty else { return }
        // The index may still be behind an earlier rename too. Renaming back
        // makes an earlier revision current again, so don't wait for that one.
        for (id, note) in notes {
            let old = rewritten[id, default: []].union(note.replaced).subtracting([note.written])
            rewritten[id] = old.isEmpty ? nil : old
        }
        rewriteDeadline?.cancel()
        rewriteDeadline = Task { [weak self, rewriteGrace] in
            await scan?.value
            try? await Task.sleep(for: rewriteGrace)
            guard !Task.isCancelled, let self else { return }
            endRewrite()
            expired()
        }
    }

    func endRewrite() {
        rewriteDeadline?.cancel()
        rewriteDeadline = nil
        rewritten = [:]
    }

    /// `fetch` gets the revisions the index must have passed and returns nil
    /// while it still holds one of them.
    func refresh(reset: Bool, search: SavedSearch?, rebuilding: Bool,
                 finishing: (@MainActor (Set<DocumentID>) async -> DocumentID?)? = nil,
                 fetch: @escaping @MainActor ([DocumentID: Set<String>]) async throws -> Set<DocumentID>?) {
        cancel()
        if reset || rebuilding {
            matches = []
            phase = .loading
        }
        // Without a finished list there are no rows to keep.
        if phase != .ready { endRewrite() }
        if reset { retained = nil; cache = nil }
        if reset || rebuilding || search == nil { finished = nil }
        guard let search else { return }
        guard search.needsIndex else { phase = .ready; return }
        if !awaitingCatalog.isEmpty { phase = .loading }
        guard !rebuilding else { return }
        let request = token
        let awaiting = rewritten
        task = Task { [weak self] in
            if !reset { try? await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled else { return }
            do {
                let ids = try await fetch(awaiting)
                // No answer yet. Keep these rows until the next index sync asks again.
                guard let ids, !Task.isCancelled else { return }
                let done = await finishing?(ids)
                guard let self, request == token, !Task.isCancelled else { return }
                endRewrite()
                // Publish both together so the list never flashes an empty state between them.
                matches = ids
                finished = done
                phase = awaitingCatalog.isEmpty ? .ready : .loading
            } catch {
                guard let self, request == token, !Task.isCancelled else { return }
                endRewrite()
                phase = .failed
                matches = []
                finished = nil
            }
        }
    }
}

extension AppStore {
    var activeCollection: SavedSearch? {
        guard case .collection(let id) = selectedSidebar else { return nil }
        return savedSearches.first { $0.id == id }
    }

    func collectionLibraries(for search: SavedSearch, includingPending: Bool = false) -> [LibraryRecord] {
        let connected = search.connected(libraries, offline: offlineLibraryIDs.union(blockedMismatchedRootByLibrary.keys))
        guard !includingPending, search.needsIndex else { return connected }
        return connected.filter { $0.pendingCollectionIndex == nil }
    }

    func confirmCollectionIndex(for library: LibraryRecord, generation: UInt64) async {
        guard let token = library.pendingCollectionIndex,
              let index = await searchCoordinator.currentIndex(), await index.hasIndexedReplacement(library),
              !Task.isCancelled, monitoringGeneration == generation,
              let position = libraries.firstIndex(where: { $0.id == library.id }),
              libraries[position].pendingCollectionIndex == token,
              SearchLibraryScope(libraries[position]) == SearchLibraryScope(library) else { return }
        libraries[position].pendingCollectionIndex = nil
        scheduleSave()
        if collectionResults.awaitingCatalog.contains(library.id) { refreshCollection() }
    }

    /// Retire an in-flight query on a scope change, without reacting to
    /// ordinary registration writes such as saving a reading position.
    func collectionRegistrationChanged() {
        guard let search = activeCollection, search.needsIndex else { return }
        let before = collectionResults.registrations
        let after = search.connected(libraries, offline: []).map(SearchLibraryScope.init)
        guard before != after else { return }
        let replaced = after.contains { library in
            before.contains { $0.id == library.id && !$0.sameRoot(as: library) }
        }
        refreshCollection(reset: replaced)
    }

    func collectionScope(for search: SavedSearch) -> CollectionResults.Scope {
        .init(connected: collectionLibraries(for: search).map(SearchLibraryScope.init), catalog: documentInventoryRevision,
              indexed: search.needsIndex)
    }

    private func eligibleDocuments(in scope: CollectionResults.Scope) -> Set<DocumentID> {
        collectionResults.eligible(for: scope) {
            SearchLibraryScope.eligible(in: scope.connected, documents: documentsByLibrary,
                                        snapshots: latestSnapshotsByLibrary, indexed: scope.indexed)
        }
    }

    func waitingForHistory(_ search: SavedSearch) -> Bool {
        guard search.reading.status != .any, reviewInboxStore != nil else { return false }
        return collectionLibraries(for: search).contains { !inbox.readingHistoryLoaded.contains($0.id) }
    }

    var collectionIDs: Set<DocumentID> {
        guard case .collection = documentScope, let search = activeCollection,
              search.reading.status == .any || (reviewInboxStore != nil && !waitingForHistory(search)) else { return [] }
        return members(of: search, matches: collectionResults.matches, retained: collectionResults.retained)
    }

    func members(of search: SavedSearch, matches: Set<DocumentID>, retained: DocumentID? = nil) -> Set<DocumentID> {
        guard !search.needsIndex || !matches.isEmpty else { return [] }
        let key = CollectionResults.Membership(
            search: search, scope: collectionScope(for: search),
            favoriteSnapshot: search.reading.favoritesOnly ? favoriteSnapshotRevision : 0, favorites: search.reading.favoritesOnly ? favorites : [:],
            matches: matches, read: search.reading.status == .unread || search.reading.status == .read ? inbox.readDocuments : [],
            changed: search.reading.status == .changedSinceLastRead ? changedSinceReading : [], retained: retained
        )
        return collectionResults.members(for: key) {
            let eligible = eligibleDocuments(in: key.scope)
            let starred = key.favorites.keys.filter { (!key.scope.indexed || matches.contains($0)) && isFavorite($0, among: eligible) }
            return search.members(eligible: eligible, matches: matches, read: key.read, changed: key.changed,
                                  favorites: Set(starred), retained: retained)
        }
    }

    func retainCollectionRow(_ id: DocumentID?) {
        collectionResults.retained = nil
        collectionResults.finished = nil
        guard let id, middlePane == .documents, let search = activeCollection,
              search.reading.status == .unread || search.reading.status == .changedSinceLastRead,
              collectionIDs.contains(id) else { return }
        collectionResults.retained = id
    }

    /// The open note, if this list shows it because of an unfinished task.
    private func openTaskNote(in search: SavedSearch) -> DocumentID? {
        guard let id = currentDocumentID, DocumentSearchQuery(parsing: search.query).predicates.contains(.task(true)),
              collectionResults.finished == id || collectionIDs.contains(id) else { return nil }
        return id
    }

    /// The finished note, while the collection's other rules still hold for it.
    var finishedCollectionNote: DocumentID? {
        guard let id = collectionResults.finished, id == currentDocumentID, case .collection = documentScope, let search = activeCollection,
              !collectionResults.matches.contains(id), listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              eligibleDocuments(in: collectionScope(for: search)).contains(id) else { return nil }
        let members = search.members(eligible: [id], matches: [id], read: inbox.readDocuments, changed: changedSinceReading,
                                     favorites: isFavorite(id) ? [id] : [], retained: id)
        return members.contains(id) ? id : nil
    }

    /// The rows to draw. A finished note keeps its place without counting as a match.
    var collectionRows: [DocumentItem] {
        guard let finished = finishedCollectionNote else { return visibleDocuments }
        return WorkspaceDocumentList.documents(in: documentScope, filter: "", libraries: browsingLibraries,
                                               documentsByLibrary: documentsByLibrary, collection: collectionIDs.union([finished]))
    }

    func checkCollectionDay(now: Date = Date(), calendar: Calendar = .current) {
        if collectionResults.calendarChanged(now: now, calendar: calendar) {
            refreshCollection(time: SearchTime(now: now, calendar: calendar, timeZone: calendar.timeZone))
        }
    }

    func refreshCollection(reset: Bool = false, time: SearchTime? = nil) {
        let selected = activeCollection
        let search = middlePane == .documents ? selected : nil
        guard search != nil || collectionResults.task != nil || reset else { return }
        // A hidden collection keeps its rows. Retire them on a root change
        // before they can reappear while the next query is debouncing.
        collectionResults.registrations = selected?.connected(libraries, offline: []).map(SearchLibraryScope.init) ?? []
        let librariesInScope = search.map { collectionLibraries(for: $0, includingPending: true) } ?? []
        let connected = librariesInScope.filter { library in
            guard library.pendingCollectionIndex == nil, let snapshot = latestSnapshotsByLibrary[library.id] else { return false }
            return SearchLibraryScope(library).accepts(snapshot)
        }
        collectionResults.awaitingCatalog = search?.needsIndex == true
            ? Set(librariesInScope.map(\.id)).subtracting(connected.map(\.id)) : []
        let clock = time ?? .live
        let open = reset ? nil : search.flatMap(openTaskNote)
        collectionResults.refresh(reset: reset, search: search, rebuilding: isRebuildingSearchIndex, finishing: { [weak self] matches in
            guard let open, let search, !matches.contains(open), let library = connected.first(where: { $0.id == open.libraryID }),
                  let coordinator = self?.searchCoordinator,
                  await (try? coordinator.finishedTasks(search.query, document: open, in: library, time: clock)) == true,
                  self?.currentDocumentID == open else { return nil }
            return open
        }) { [searchCoordinator] replaced in
            guard let search, !connected.isEmpty else { return [] }
            return try await searchCoordinator.collectionMatches(search.query, in: connected, replacing: replaced, time: clock)
        }
    }
}
