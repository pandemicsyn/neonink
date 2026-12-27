import Foundation
import NeonInkCore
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
    @ObservationIgnored private(set) var task: Task<Void, Never>?
    @ObservationIgnored private(set) var token = 0
    @ObservationIgnored private var day: Date?
    @ObservationIgnored private var zone: TimeZone?

    func calendarChanged(now: Date, calendar: Calendar) -> Bool {
        let start = calendar.startOfDay(for: now)
        guard day != start || zone != calendar.timeZone else { return false }
        day = start
        zone = calendar.timeZone
        return true
    }

    func cancel() {
        token &+= 1
        task?.cancel()
        task = nil
    }

    func refresh(reset: Bool, search: SavedSearch?, rebuilding: Bool,
                 fetch: @escaping @MainActor () async throws -> Set<DocumentID>) {
        cancel()
        if reset || rebuilding {
            matches = []
            phase = .loading
        }
        if reset { retained = nil }
        guard let search else { return }
        guard search.needsIndex else { phase = .ready; return }
        guard !rebuilding else { return }
        let request = token
        task = Task { [weak self] in
            if !reset { try? await Task.sleep(for: .milliseconds(180)) }
            guard !Task.isCancelled else { return }
            do {
                let ids = try await fetch()
                guard let self, request == token, !Task.isCancelled else { return }
                matches = ids
                phase = .ready
            } catch {
                guard let self, request == token, !Task.isCancelled else { return }
                phase = .failed
                matches = []
            }
        }
    }
}

extension AppStore {
    var activeCollection: SavedSearch? {
        guard case .collection(let id) = selectedSidebar else { return nil }
        return savedSearches.first { $0.id == id }
    }

    var collectionIDs: Set<DocumentID> {
        guard let search = activeCollection, search.reading.status == .any || reviewInboxStore != nil else { return [] }
        return search.members(libraries: libraries, offline: offlineLibraryIDs, documents: documentsByLibrary,
                              matches: collectionResults.matches, read: inbox.readDocuments, changed: changedSinceReading,
                              favorites: search.reading.favoritesOnly ? Set(favorites.keys.filter(isFavorite)) : [],
                              retained: collectionResults.retained)
    }

    func retainCollectionRow(_ id: DocumentID?) {
        collectionResults.retained = nil
        guard let id, middlePane == .documents, let search = activeCollection,
              search.reading.status == .unread || search.reading.status == .changedSinceLastRead,
              collectionIDs.contains(id) else { return }
        collectionResults.retained = id
    }

    func checkCollectionDay(now: Date = Date(), calendar: Calendar = .current) {
        if collectionResults.calendarChanged(now: now, calendar: calendar) { refreshCollection() }
    }

    func refreshCollection(reset: Bool = false) {
        let search = middlePane == .documents ? activeCollection : nil
        guard search != nil || collectionResults.task != nil || reset else { return }
        let connected = search?.connected(libraries, offline: offlineLibraryIDs) ?? []
        collectionResults.refresh(reset: reset, search: search, rebuilding: isRebuildingSearchIndex) { [searchCoordinator] in
            guard let search, !connected.isEmpty else { return [] }
            return try await searchCoordinator.collectionMatches(search.query, in: connected)
        }
    }
}
