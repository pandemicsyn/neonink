import Foundation

/// Main-actor state controller for full-text search queries, backlinks queries, incremental sync
/// scheduling, and transactional search index rebuilds / launch corruption recovery.
///
/// Tracks `activeRebuildRequests` independently from `SearchIndexCoordinator.hasPendingWork()` so
/// UI busy state (`isRebuildingSearchIndex`) converges reliably even while normal incremental syncs
/// are in flight, when overlapping rebuilds coalesce, or when a rebuild fails.
@MainActor
public final class SearchSessionController {
    public let coordinator: SearchIndexCoordinator

    public private(set) var isRebuildingSearchIndex: Bool = false
    public private(set) var searchState: FullTextSearchState = .idle
    /// All matches, including those past `resultLimit`. Nil until they're counted.
    public private(set) var searchTotal: Int?
    static let resultLimit = 150
    public private(set) var backlinksState: BacklinksPanelState = .noDocumentSelected
    public private(set) var activeRebuildRequests: Int = 0

    public var onRebuildingStateChange: (@MainActor (Bool) -> Void)?
    public var onSearchStateChange: (@MainActor (FullTextSearchState) -> Void)?
    public var onSearchTotalChange: (@MainActor (Int?) -> Void)?
    public var onBacklinksStateChange: (@MainActor (BacklinksPanelState) -> Void)?
    public var onBanner: (@MainActor (_ message: String, _ isWarning: Bool) -> Void)?
    public var onCorruptionDetected: (@MainActor () -> Void)?

    private var searchExecutionTask: Task<Void, Never>?
    private var searchDebounceTask: Task<Void, Never>?
    private var searchQueryToken: UInt64 = 0
    private var backlinksQueryToken: UInt64 = 0
    private var backlinksTask: Task<Void, Never>?

    public init(coordinator: SearchIndexCoordinator) {
        self.coordinator = coordinator
    }

    public func cancelPendingQueries() {
        invalidateSearchQueries()
        backlinksQueryToken &+= 1
        backlinksTask?.cancel()
        backlinksTask = nil
    }

    public func invalidateSearchQueriesAndSetIdleIfNotRebuilding() {
        invalidateSearchQueries()
        setIdleIfNotRebuilding()
    }

    /// Retire the previous query as soon as typing resumes, even while the next query
    /// is waiting. Read the workspace only when the delay expires.
    @discardableResult
    public func scheduleSearch(
        query: String,
        perform: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            invalidateSearchQueriesAndSetIdleIfNotRebuilding()
            return nil
        }

        invalidateSearchQueries()
        let token = searchQueryToken
        let task = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled, let self, self.searchQueryToken == token else { return }
            self.searchDebounceTask = nil
            perform()
        }
        searchDebounceTask = task
        setSearchingIfNotRebuilding()
        return task
    }

    private func invalidateSearchQueries() {
        searchQueryToken &+= 1
        searchExecutionTask?.cancel()
        searchExecutionTask = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
    }

    public func setIdleIfNotRebuilding() {
        if !isRebuildingSearchIndex {
            setSearchState(.idle)
        }
    }

    public func setSearchingIfNotRebuilding() {
        if !isRebuildingSearchIndex {
            setSearchState(.searching)
        }
    }

    /// Opens the search index on launch, prunes removed libraries, and starts a recovery rebuild if
    /// SQLite corruption was detected and cleared on open.
    @discardableResult
    public func restoreIndexOnLaunch(
        libraries: [LibraryRecord],
        hasActiveDocument: @escaping @MainActor () -> Bool,
        hasSearchQuery: @escaping @MainActor () -> Bool,
        onSettledRefresh: @escaping @MainActor () -> Void
    ) async -> Task<Void, Never>? {
        do {
            let knownIDs = Set(libraries.map(\.id))
            try await coordinator.pruneLibraries(keeping: knownIDs)
            // Pruning opens the index. Another caller may already have consumed the launch notice.
            if await coordinator.awaitsRecoveryRebuild {
                return rebuildSearchIndex(
                    libraries: libraries,
                    hasActiveDocument: hasActiveDocument,
                    hasSearchQuery: hasSearchQuery,
                    onSettledRefresh: onSettledRefresh
                )
            }
            return nil
        } catch {
            setSearchState(.error("Neon Ink couldn’t start search. \(error.localizedDescription)"))
            return nil
        }
    }

    @discardableResult
    public func executeSearch(
        query: String,
        scope: FullTextSearchScope,
        libraries: [LibraryRecord],
        offlineLibraryIDs: Set<UUID>,
        modifiedDatesByDocumentID: [DocumentID: Date],
        modifiedAt: (@MainActor (DocumentID) -> Date?)? = nil
    ) -> Task<Void, Never>? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        invalidateSearchQueries()
        let token = searchQueryToken

        guard !trimmed.isEmpty else {
            if !isRebuildingSearchIndex {
                setSearchState(.idle)
            }
            return nil
        }
        if isRebuildingSearchIndex {
            setSearchState(.indexing(progress: nil, message: nil))
            return nil
        }

        let connectedLibs = libraries.filter { !offlineLibraryIDs.contains($0.id) }
        let libraryOptions = libraries.map {
            SearchLibraryOption(library: $0, isOffline: offlineLibraryIDs.contains($0.id))
        }
        let resolvedScope = FullTextSearchPresentation.resolvedScope(
            scope,
            availableLibraries: libraryOptions
        )
        let allowedIDs: Set<UUID> = {
            switch resolvedScope {
            case .allLibraries:
                return Set(connectedLibs.map(\.id))
            case .library(let id):
                return connectedLibs.contains(where: { $0.id == id }) ? [id] : []
            }
        }()

        guard !allowedIDs.isEmpty else {
            setSearchState(.results([]))
            return nil
        }

        let libraryNamesByID = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) })

        let time = SearchTime.live

        let task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if self.searchQueryToken == token { self.searchExecutionTask = nil } }
            do {
                let rawMatches = try await self.coordinator.searchWithSnippets(
                    trimmed,
                    in: connectedLibs,
                    allowedLibraryIDs: allowedIDs,
                    limit: Self.resultLimit, time: time
                )
                guard !Task.isCancelled, self.searchQueryToken == token, !self.isRebuildingSearchIndex else { return }
                // When a live catalog is available, look up dates only for the
                // bounded result page. An edit can re-run an active query.
                var dates = modifiedDatesByDocumentID
                if let modifiedAt {
                    for match in rawMatches {
                        let id = match.result.documentID
                        dates[id] = modifiedAt(id)
                    }
                }
                let rows = SearchPresentationAdapter.makeSearchResultRowItems(
                    from: rawMatches,
                    libraryNamesByID: libraryNamesByID,
                    modifiedDatesByDocumentID: dates
                )
                self.setSearchState(.results(rows))
                // A failed count leaves the rows alone. The list says how many it shows.
                guard rows.count == Self.resultLimit,
                      let total = try? await self.coordinator.matchCount(trimmed, in: connectedLibs, allowedLibraryIDs: allowedIDs, time: time),
                      !Task.isCancelled, self.searchQueryToken == token, !self.isRebuildingSearchIndex else { return }
                self.setSearchTotal(max(total, rows.count))
            } catch let dbError as SearchDatabaseError where dbError.isCorruption {
                guard !Task.isCancelled, self.searchQueryToken == token, !self.isRebuildingSearchIndex else { return }
                if let onCorruptionDetected = self.onCorruptionDetected {
                    onCorruptionDetected()
                } else {
                    self.setSearchState(.error("Rebuild search to try again. \(dbError.message)"))
                }
            } catch {
                guard !Task.isCancelled, self.searchQueryToken == token, !self.isRebuildingSearchIndex else { return }
                self.setSearchState(.error("Search failed: \(error.localizedDescription)"))
            }
        }
        searchExecutionTask = task
        setSearchState(.searching)
        return task
    }

    @discardableResult
    public func refreshBacklinks(
        for currentDocumentID: DocumentID?,
        libraries: [LibraryRecord],
        offlineLibraryIDs: Set<UUID>,
        currentDocumentProvider: @escaping @MainActor () -> DocumentID?
    ) -> Task<Void, Never>? {
        backlinksTask?.cancel()
        backlinksTask = nil
        backlinksQueryToken &+= 1
        let token = backlinksQueryToken

        guard let docID = currentDocumentID else {
            setBacklinksState(.noDocumentSelected)
            return nil
        }
        guard let library = libraries.first(where: { $0.id == docID.libraryID }) else {
            setBacklinksState(.unavailable("Library is no longer connected."))
            return nil
        }
        guard !offlineLibraryIDs.contains(docID.libraryID) else {
            setBacklinksState(.unavailable("“\(library.displayName)” is currently offline."))
            return nil
        }
        if isRebuildingSearchIndex {
            setBacklinksState(.loading)
            return nil
        }

        let connectedLibs = libraries.filter { !offlineLibraryIDs.contains($0.id) }
        let libraryNamesByID = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) })
        let libraryExclusions = library.exclusions
        setBacklinksState(.loading)

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let rawResults = try await self.coordinator.backlinks(
                    libraryID: docID.libraryID,
                    relativePath: docID.relativePath,
                    in: connectedLibs,
                    allowedLibraryIDs: [docID.libraryID]
                )
                guard !Task.isCancelled,
                      self.backlinksQueryToken == token,
                      !self.isRebuildingSearchIndex,
                      currentDocumentProvider() == docID else {
                    return
                }
                let filtered = rawResults.filter { result in
                    !LibraryFileSystem.isPathExcluded(
                        relativePath: result.relativePath,
                        exclusions: libraryExclusions
                    )
                }
                let rows = SearchPresentationAdapter.makeBacklinkRowItems(
                    from: filtered,
                    libraryNamesByID: libraryNamesByID,
                    targetLibraryID: docID.libraryID
                )
                self.setBacklinksState(.loaded(rows))
            } catch let dbError as SearchDatabaseError where dbError.isCorruption {
                guard !Task.isCancelled,
                      self.backlinksQueryToken == token,
                      !self.isRebuildingSearchIndex,
                      currentDocumentProvider() == docID else {
                    return
                }
                if let onCorruptionDetected = self.onCorruptionDetected {
                    onCorruptionDetected()
                } else {
                    self.setBacklinksState(.unavailable("Choose File → Rebuild Search, then try again. \(dbError.message)"))
                }
            } catch {
                guard !Task.isCancelled,
                      self.backlinksQueryToken == token,
                      !self.isRebuildingSearchIndex,
                      currentDocumentProvider() == docID else {
                    return
                }
                self.setBacklinksState(.unavailable("Could not query backlinks: \(error.localizedDescription)"))
            }
        }
        backlinksTask = task
        return task
    }

    @discardableResult
    public func enqueueSync(
        for library: LibraryRecord,
        reconciliation: LibraryReconciliation?,
        forceFullSync: Bool,
        snapshot: LibrarySnapshot? = nil,
        onQueuedSyncCompleted: SearchIndexCoordinator.QueuedSyncCompletion? = nil,
        isLibraryPresent: @escaping @MainActor () -> Bool,
        onSynced: @escaping @MainActor () -> Void,
        onCorruption: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            guard let self, isLibraryPresent() else { return }
            do {
                try await self.coordinator.enqueueSync(
                    for: library,
                    reconciliation: reconciliation,
                    forceFullSync: forceFullSync,
                    snapshot: snapshot,
                    onQueuedSyncCompleted: onQueuedSyncCompleted
                )
                guard isLibraryPresent() else { return }
                onSynced()
            } catch let dbError as SearchDatabaseError where dbError.isCorruption {
                guard isLibraryPresent() else { return }
                onCorruption()
            } catch {
                // Non-fatal transient error; surfaced if user searches or triggers rebuild.
            }
        }
    }

    @discardableResult
    public func rebuildSearchIndex(
        libraries: [LibraryRecord],
        hasActiveDocument: @escaping @MainActor () -> Bool,
        hasSearchQuery: @escaping @MainActor () -> Bool,
        onSettledRefresh: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        activeRebuildRequests += 1
        cancelPendingQueries()

        setRebuilding(true)
        setSearchState(.indexing(progress: nil, message: nil))
        if hasActiveDocument() {
            setBacklinksState(.loading)
        }

        return Task { [weak self] in
            guard let self else { return }
            let outcome: Result<SearchRebuildSummary, Error>
            do {
                let summary = try await self.coordinator.rebuild(libraries: libraries)
                outcome = .success(summary)
            } catch {
                outcome = .failure(error)
            }

            self.activeRebuildRequests = max(0, self.activeRebuildRequests - 1)
            guard self.activeRebuildRequests == 0 else {
                return
            }

            self.setRebuilding(false)

            switch outcome {
            case .success(let summary):
                if !hasSearchQuery() {
                    self.setSearchState(.idle)
                }
                onSettledRefresh()
                let count = summary.totalIndexedDocuments
                self.onBanner?(count == 1 ? "Search is ready for 1 document." : "Search is ready for \(count) documents.", false)

            case .failure(let error):
                let message = "Neon Ink couldn’t rebuild search. \(error.localizedDescription)"
                self.setSearchState(.error(message))
                if hasActiveDocument() {
                    self.setBacklinksState(.unavailable(message))
                } else {
                    self.setBacklinksState(.noDocumentSelected)
                }
                self.onBanner?(message, true)
            }
        }
    }

    // MARK: - Private Helpers

    private func setRebuilding(_ value: Bool) {
        isRebuildingSearchIndex = value
        onRebuildingStateChange?(value)
    }

    private func setSearchTotal(_ value: Int?) {
        guard searchTotal != value else { return }
        searchTotal = value
        onSearchTotalChange?(value)
    }

    private func setSearchState(_ state: FullTextSearchState) {
        if case .results(let rows) = state, rows.count < Self.resultLimit { setSearchTotal(rows.count) } else { setSearchTotal(nil) }
        searchState = state
        onSearchStateChange?(state)
    }

    private func setBacklinksState(_ state: BacklinksPanelState) {
        backlinksState = state
        onBacklinksStateChange?(state)
    }
}
