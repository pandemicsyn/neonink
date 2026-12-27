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
    @ObservationIgnored private var day: Date?
    @ObservationIgnored private var zone: TimeZone?

    func calendarChanged(now: Date, calendar: Calendar) -> Bool {
        let start = calendar.startOfDay(for: now)
        let changed = day != nil && (day != start || zone != calendar.timeZone)
        day = start
        zone = calendar.timeZone
        return changed
    }

    /// Read every dependency before consulting the cache so SwiftUI also
    /// observes them on a hit. Sets and dictionaries share copy-on-write storage.
    struct Membership: Equatable {
        struct Library: Equatable {
            let id: UUID
            let root: LibraryRootIdentity?
            let path: String
            let exclusions: [String]
        }

        let search: SavedSearch
        let connected: [Library]
        let catalog: UInt64
        let snapshots: UInt64
        let blocked: Set<UUID>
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
                phase = .ready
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

    func waitingForHistory(_ search: SavedSearch) -> Bool {
        guard search.reading.status != .any, reviewInboxStore != nil else { return false }
        return search.connected(libraries, offline: offlineLibraryIDs).contains { !inbox.readingHistoryLoaded.contains($0.id) }
    }

    var collectionIDs: Set<DocumentID> {
        guard case .collection = documentScope, let search = activeCollection,
              search.reading.status == .any || (reviewInboxStore != nil && !waitingForHistory(search)) else { return [] }
        let starred = search.reading.favoritesOnly
        let key = CollectionResults.Membership(
            search: search, connected: search.connected(libraries, offline: offlineLibraryIDs).map {
                .init(id: $0.id, root: $0.rootIdentity, path: $0.rootPath, exclusions: $0.exclusions)
            },
            catalog: documentCatalogRevision, snapshots: starred ? snapshotRevision : 0,
            blocked: starred ? Set(blockedMismatchedRootByLibrary.keys) : [], favorites: starred ? favorites : [:],
            matches: collectionResults.matches, read: search.reading.status == .any ? [] : inbox.readDocuments,
            changed: search.reading.status == .changedSinceLastRead ? changedSinceReading : [],
            retained: collectionResults.retained
        )
        return collectionResults.members(for: key) {
            search.members(libraries: libraries, offline: offlineLibraryIDs, documents: documentsByLibrary,
                           matches: key.matches, read: key.read, changed: key.changed,
                           favorites: Set(key.favorites.keys.filter(isFavorite)), retained: key.retained)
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
              let item = documentsByLibrary[id.libraryID]?.first(where: { $0.id == id }) else { return nil }
        let members = search.members(libraries: libraries, offline: offlineLibraryIDs, documents: [id.libraryID: [item]], matches: [id],
                                     read: inbox.readDocuments, changed: changedSinceReading,
                                     favorites: isFavorite(id) ? [id] : [], retained: id)
        return members.contains(id) ? id : nil
    }

    /// The rows to draw. A finished note keeps its place without counting as a match.
    var collectionRows: [DocumentItem] {
        guard let finished = finishedCollectionNote else { return visibleDocuments }
        return WorkspaceDocumentList.documents(in: documentScope, filter: "", libraries: libraries,
                                               documentsByLibrary: documentsByLibrary, collection: collectionIDs.union([finished]))
    }

    func checkCollectionDay(now: Date = Date(), calendar: Calendar = .current) {
        if collectionResults.calendarChanged(now: now, calendar: calendar) {
            refreshCollection(time: SearchTime(now: now, calendar: calendar, timeZone: calendar.timeZone))
        }
    }

    func refreshCollection(reset: Bool = false, time: SearchTime? = nil) {
        let search = middlePane == .documents ? activeCollection : nil
        guard search != nil || collectionResults.task != nil || reset else { return }
        let connected = search?.connected(libraries, offline: offlineLibraryIDs) ?? []
        let open = reset ? nil : search.flatMap(openTaskNote)
        collectionResults.refresh(reset: reset, search: search, rebuilding: isRebuildingSearchIndex, finishing: { [weak self] matches in
            guard let open, let search, !matches.contains(open), let library = connected.first(where: { $0.id == open.libraryID }),
                  let coordinator = self?.searchCoordinator,
                  await (try? coordinator.finishedTasks(search.query, document: open, in: library, time: time ?? .live)) == true,
                  self?.currentDocumentID == open else { return nil }
            return open
        }) { [searchCoordinator] replaced in
            guard let search, !connected.isEmpty else { return [] }
            return try await searchCoordinator.collectionMatches(search.query, in: connected, replacing: replaced, time: time ?? .live)
        }
    }
}
