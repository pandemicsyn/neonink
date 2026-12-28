import Foundation
import NeonInkCore
import Observation

@MainActor @Observable final class RecentlyChangedStore {
    struct Catalog: Sendable {
        var snapshots: [UUID: LibrarySnapshot] = [:]

        func agentRows(_ records: [AgentEdit]) -> [RecentlyChangedRowItem] {
            let names = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) })
            return RecentlyChangedPresentation.agentRows(records, names: names, snapshots: snapshots, offline: offlineLibraryIDs)
        }

        var libraries: [LibraryRecord] = []
        var documentsByLibrary: [UUID: [DocumentItem]] = [:]
        var offlineLibraryIDs: Set<UUID> = []
    }

    // Read after coalescing so a delayed build never retains an obsolete catalog.
    @ObservationIgnored var currentCatalog: () -> Catalog = { Catalog() }
    @ObservationIgnored var libraryOptions: () -> [SearchLibraryOption] = { [] }
    @ObservationIgnored var isVisible: () -> Bool = { false }

    // MARK: - Changes UI State

    var scope: FullTextSearchScope = .allLibraries {
        didSet {
            if scope != oldValue {
                applyScopeFilter()
            }
        }
    }

    private(set) var items: [RecentlyChangedRowItem] = []
    private(set) var visibleItems: [RecentlyChangedRowItem] = []
    private(set) var duplicateFileNames: Set<String> = []
    private(set) var isLoading: Bool = false
    private(set) var rebuildCount: Int = 0
    @ObservationIgnored private var snapshot: RecentlyChangedSnapshot = .empty
    @ObservationIgnored private var dataVersion: UInt64 = 0
    @ObservationIgnored private var refreshToken: UInt64 = 0
    @ObservationIgnored private var needsRebuild: Bool = false
    /// Empty while a full rebuild is pending. Otherwise these are all edits
    /// after the last committed date order, including edits while hidden.
    @ObservationIgnored private var pendingReplacements = Set<DocumentID>()
    @ObservationIgnored var refreshTask: Task<Void, Never>?
    @ObservationIgnored var syncBuildThreshold: Int = 2_000
    @ObservationIgnored var burstCoalesceDuration: Duration = .milliseconds(50)
    @ObservationIgnored var asyncBuilder: (@Sendable ([RecentlyChangedLibraryInput]) async -> RecentlyChangedSnapshot?)?

    @ObservationIgnored var activity: AgentEditStore?
    @ObservationIgnored var readHistory: @Sendable (AgentEditStore) async -> [AgentEdit] = { activity in
        await Task.detached { (try? activity.records()) ?? [] }.value
    }

    @ObservationIgnored private var records: [AgentEdit] = []
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    var expanded: Set<ChangeSession> = [] {
        didSet { expandedItems = expand(visibleItems) }
    }

    private var expandedItems: [RecentlyChangedRowItem] = []

    /// The server records every agent and command-line save in this process and posts
    /// a change. Also reload on publication and pane entry in case one was missed.
    func reloadHistory() {
        guard isVisible(), let activity else { return }
        let delay = historyTask == nil ? Duration.zero : burstCoalesceDuration
        historyTask?.cancel()
        historyTask = Task { [weak self, readHistory] in
            if delay > .zero { try? await Task.sleep(for: delay) }
            guard !Task.isCancelled else { return }
            let edits = await readHistory(activity)
            guard !Task.isCancelled, let self, self.isVisible() else { return }
            self.historyTask = nil
            guard edits != self.records else { return }
            self.records = edits
            self.dataVersion &+= 1
            self.needsRebuild = true
            self.pendingReplacements.removeAll()
            self.refresh(coalesceIfBusy: true)
        }
    }

    /// Expands the session that holds a file’s current version so its row is on screen.
    func reveal(_ id: DocumentID) {
        for row in visibleItems {
            if let session = row.session, row.files.contains(where: { $0.available && $0.documentID == id }) {
                expanded.insert(session)
            }
        }
    }

    func feed(changed: Set<DocumentID>?) -> [RecentlyChangedRowItem] {
        guard let changed else { return expandedItems }
        // Filtering can change a session’s newest visible date. Merge just
        // those summaries back into the already sorted stream of files.
        var files: [RecentlyChangedRowItem] = []
        var sessions: [RecentlyChangedRowItem] = []
        for row in visibleItems {
            if row.files.isEmpty {
                if row.available && changed.contains(row.documentID) { files.append(row) }
            } else {
                let matches = row.files.filter { $0.available && changed.contains($0.documentID) }
                guard var header = matches.first else { continue }
                header.files = matches
                sessions.append(header)
            }
        }
        guard !sessions.isEmpty else { return files }
        sessions.sort { RecentlyChangedPresentation.areInNewestFirstOrder($1, $0) }
        var merged: [RecentlyChangedRowItem] = []
        for file in files {
            while let session = sessions.last, RecentlyChangedPresentation.areInNewestFirstOrder(session, file) {
                merged.append(sessions.removeLast())
            }
            merged.append(file)
        }
        merged.append(contentsOf: sessions.reversed())
        return expand(merged)
    }

    private func expand(_ rows: [RecentlyChangedRowItem]) -> [RecentlyChangedRowItem] {
        guard !expanded.isEmpty else { return rows }
        var result: [RecentlyChangedRowItem] = []
        result.reserveCapacity(rows.count)
        for row in rows {
            result.append(row)
            if let session = row.session, expanded.contains(session) {
                for var file in row.files {
                    file.sessionDate = row.modifiedAt
                    result.append(file)
                }
            }
        }
        return result
    }

    private func documentCount(in catalog: Catalog) -> Int {
        var total = 0
        for library in catalog.libraries where !catalog.offlineLibraryIDs.contains(library.id) {
            total += catalog.documentsByLibrary[library.id]?.count ?? 0
        }
        return total
    }

    private func clearCache() {
        snapshot = .empty
        items = []
        visibleItems = []
        expandedItems = []
        duplicateFileNames = []
    }

    func cancelRefresh() {
        historyTask?.cancel()
        historyTask = nil
        cancelBuild()
    }

    private func cancelBuild() {
        refreshToken &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        isLoading = false
    }

    /// A replacement folder keeps its library ID, so filtering by library can't drop the old edits.
    /// Call this once they're gone from disk. It also drops a read that began before then.
    func forgetEdits(in libraryID: UUID) {
        historyTask?.cancel()
        records.removeAll { $0.libraryID == libraryID }
        invalidate(purgeStaleCache: false)
    }

    func removeLibrary(_ id: UUID) {
        clearCache()
        if scope == .library(id) { scope = .allLibraries }
        invalidate(purgeStaleCache: false)
    }

    func invalidate(purgeStaleCache: Bool) {
        pendingReplacements.removeAll()
        refreshAfterChanges(purgeStaleCache: purgeStaleCache)
    }

    func replace(_ changes: LibrarySnapshotProjection.Replacements, in scan: LibrarySnapshot) {
        if !needsRebuild || !pendingReplacements.isEmpty {
            for (id, old) in changes.previousItems {
                guard let item = scan.documents[id]?.item else { continue }
                if old.modifiedAt != item.modifiedAt || old.title != item.title { pendingReplacements.insert(id) }
            }
            // An identical rewrite can supersede a recorded agent edit even
            // when both the file size and modification date stayed the same.
            for record in records where record.libraryID == scan.libraryID {
                let id = DocumentID(libraryID: scan.libraryID, relativePath: record.path)
                if changes.ids.contains(id) { pendingReplacements.insert(id) }
            }
            if pendingReplacements.isEmpty {
                reloadHistory()
                return
            }
        }
        refreshAfterChanges(purgeStaleCache: false)
    }

    private func refreshAfterChanges(purgeStaleCache: Bool) {
        dataVersion &+= 1
        needsRebuild = true

        if purgeStaleCache {
            // Rows for offline libraries are filtered out. Keep the others labeled while history reloads.
            clearCache()
        }

        guard isVisible() else {
            cancelRefresh()
            return
        }

        reloadHistory()
        refresh(coalesceIfBusy: true)
    }

    func ensureFresh() {
        guard isVisible() else { return }
        reloadHistory()
        if needsRebuild {
            refresh(coalesceIfBusy: false)
        } else {
            applyScopeFilter()
        }
    }

    private func refresh(coalesceIfBusy: Bool) {
        guard isVisible() else { return }

        let catalog = currentCatalog()
        let totalCount = documentCount(in: catalog)
        let replacements = pendingReplacements
        if records.isEmpty && (totalCount == 0 || totalCount <= syncBuildThreshold) {
            cancelBuild()
            if !replacements.isEmpty, let patched = snapshot.replacing(replacements, in: catalog, records: records) {
                commit(patched, incremental: true)
                return
            }
            let snapshot = RecentlyChangedPresentation.buildSnapshot(
                libraries: catalog.libraries,
                documentsByLibrary: catalog.documentsByLibrary,
                offlineLibraryIDs: catalog.offlineLibraryIDs
            )
            commit(snapshot)
            return
        }

        let wasBusy = (refreshTask != nil)
        refreshToken &+= 1
        let token = refreshToken
        refreshTask?.cancel()
        isLoading = true

        let coalesceDelay: Duration = (coalesceIfBusy && wasBusy) ? burstCoalesceDuration : .zero
        let customBuilder = asyncBuilder
        let records = records
        let previous = replacements.isEmpty ? nil : snapshot

        refreshTask = Task { [weak self] in
            if coalesceDelay > .zero {
                try? await Task.sleep(for: coalesceDelay)
            }
            guard !Task.isCancelled else { return }

            let prepared: (targetVersion: UInt64, inputs: [RecentlyChangedLibraryInput], catalog: Catalog)? = {
                guard let self,
                      self.isVisible(),
                      self.refreshToken == token else {
                    return nil
                }
                let targetVersion = self.dataVersion
                let catalog = self.currentCatalog()
                let inputs = RecentlyChangedPresentation.connectedLibraryInputs(
                    libraries: catalog.libraries,
                    documentsByLibrary: catalog.documentsByLibrary,
                    offlineLibraryIDs: catalog.offlineLibraryIDs
                )
                let currentTotal = inputs.reduce(0) { $0 + $1.items.count }
                if previous == nil, records.isEmpty && (currentTotal == 0 || currentTotal <= self.syncBuildThreshold) {
                    let snapshot = RecentlyChangedPresentation.buildSnapshot(from: inputs)
                    self.refreshTask = nil
                    self.isLoading = false
                    self.commit(snapshot)
                    return nil
                }
                return (targetVersion, inputs, catalog)
            }()

            guard let prepared else { return }
            let targetVersion = prepared.targetVersion
            let inputs = prepared.inputs

            var incremental = false
            let builtSnapshot: RecentlyChangedSnapshot?
            if let previous, let patched = await Task.detached(priority: .userInitiated, operation: {
                previous.replacing(replacements, in: prepared.catalog, records: records)
            }).value {
                incremental = true
                builtSnapshot = patched
            } else if let customBuilder {
                builtSnapshot = await customBuilder(inputs)
            } else {
                builtSnapshot = await Task.detached(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    let snapshot = RecentlyChangedPresentation.buildSnapshot(from: inputs, agentRows: prepared.catalog.agentRows(records))
                    guard !Task.isCancelled else { return nil }
                    return snapshot
                }.value
            }

            guard !Task.isCancelled,
                  let self,
                  self.isVisible(),
                  self.refreshToken == token,
                  self.dataVersion == targetVersion else {
                return
            }

            self.refreshTask = nil
            self.isLoading = false
            if let builtSnapshot {
                self.commit(builtSnapshot, incremental: incremental)
            }
        }
    }

    private func commit(_ snapshot: RecentlyChangedSnapshot, incremental: Bool = false) {
        self.snapshot = snapshot
        items = snapshot.allItems
        needsRebuild = false
        pendingReplacements.removeAll()
        if !incremental { rebuildCount += 1 }
        applyScopeFilter()
    }

    private func applyScopeFilter() {
        let availableLibraries = libraryOptions()
        visibleItems = snapshot.items(
            for: scope,
            availableLibraries: availableLibraries
        )
        expandedItems = expand(visibleItems)
        duplicateFileNames = snapshot.duplicateFileNames(
            for: scope,
            availableLibraries: availableLibraries
        )
    }
}
