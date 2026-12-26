import Foundation
import NeonInkCore
import Observation

@MainActor @Observable final class RecentlyChangedStore {
    struct Catalog {
        var libraries: [LibraryRecord] = []
        var documentsByLibrary: [UUID: [DocumentItem]] = [:]
        var offlineLibraryIDs: Set<UUID> = []
    }

    // Read after coalescing so a delayed build never retains an obsolete catalog.
    @ObservationIgnored var currentCatalog: () -> Catalog = { Catalog() }
    @ObservationIgnored var libraryOptions: () -> [SearchLibraryOption] = { [] }
    @ObservationIgnored var isVisible: () -> Bool = { false }

    // MARK: - Recently Changed UI State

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
    @ObservationIgnored var refreshTask: Task<Void, Never>?
    @ObservationIgnored var syncBuildThreshold: Int = 2_000
    @ObservationIgnored var burstCoalesceDuration: Duration = .milliseconds(50)
    @ObservationIgnored var asyncBuilder: (@Sendable ([RecentlyChangedLibraryInput]) async -> RecentlyChangedSnapshot?)?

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
        duplicateFileNames = []
    }

    func cancelRefresh() {
        refreshToken &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        isLoading = false
    }

    func removeLibrary(_ id: UUID) {
        clearCache()
        if scope == .library(id) { scope = .allLibraries }
        invalidate(purgeStaleCache: false)
    }

    func invalidate(purgeStaleCache: Bool) {
        dataVersion &+= 1
        needsRebuild = true

        if purgeStaleCache {
            clearCache()
        }

        guard isVisible() else {
            cancelRefresh()
            return
        }

        refresh(coalesceIfBusy: true)
    }

    func ensureFresh() {
        guard isVisible() else { return }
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
        if totalCount == 0 || totalCount <= syncBuildThreshold {
            cancelRefresh()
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

        refreshTask = Task { [weak self] in
            if coalesceDelay > .zero {
                try? await Task.sleep(for: coalesceDelay)
            }
            guard !Task.isCancelled else { return }

            let prepared: (targetVersion: UInt64, inputs: [RecentlyChangedLibraryInput])? = {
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
                if currentTotal == 0 || currentTotal <= self.syncBuildThreshold {
                    let snapshot = RecentlyChangedPresentation.buildSnapshot(from: inputs)
                    self.refreshTask = nil
                    self.isLoading = false
                    self.commit(snapshot)
                    return nil
                }
                return (targetVersion, inputs)
            }()

            guard let prepared else { return }
            let targetVersion = prepared.targetVersion
            let inputs = prepared.inputs

            let builtSnapshot: RecentlyChangedSnapshot?
            if let customBuilder {
                builtSnapshot = await customBuilder(inputs)
            } else {
                builtSnapshot = await Task.detached(priority: .userInitiated) {
                    guard !Task.isCancelled else { return nil }
                    let snapshot = RecentlyChangedPresentation.buildSnapshot(from: inputs)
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
                self.commit(builtSnapshot)
            }
        }
    }

    private func commit(_ snapshot: RecentlyChangedSnapshot) {
        self.snapshot = snapshot
        items = snapshot.allItems
        needsRebuild = false
        rebuildCount += 1
        applyScopeFilter()
    }

    private func applyScopeFilter() {
        let availableLibraries = libraryOptions()
        visibleItems = snapshot.items(
            for: scope,
            availableLibraries: availableLibraries
        )
        duplicateFileNames = snapshot.duplicateFileNames(
            for: scope,
            availableLibraries: availableLibraries
        )
    }
}
