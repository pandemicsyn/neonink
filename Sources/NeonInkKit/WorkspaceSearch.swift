import Foundation
import NeonInkCore

public extension SearchSessionController {
    /// Read membership after opening SQLite. An unavailable catalog cannot authorize pruning everything.
    /// Returns whether the caller still has to rebuild a damaged index. A scan may have started that already.
    func openWorkspaceIndex(
        isCurrent: () -> Bool,
        membership: () -> (live: [LibraryRecord], persisted: [LibraryRecord]?)
    ) async throws -> Bool {
        _ = try await coordinator.openIndex()
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        let (live, persisted) = membership()
        let keep = Set(live.map(\.id)).union((persisted ?? []).map(\.id))
        if persisted != nil || !keep.isEmpty {
            try await coordinator.pruneLibraries(keeping: keep)
        }
        let needsRebuild = await coordinator.awaitsRecoveryRebuild
        guard !Task.isCancelled, isCurrent() else { throw CancellationError() }
        return needsRebuild
    }

    @discardableResult
    func searchWorkspace(
        query: String, scope: FullTextSearchScope, libraries: [LibraryRecord],
        offlineLibraryIDs: Set<UUID>, documentsByLibrary: [UUID: [DocumentItem]]
    ) -> Task<Void, Never>? {
        var dates: [DocumentID: Date] = [:]
        for library in libraries where !offlineLibraryIDs.contains(library.id) {
            for item in documentsByLibrary[library.id] ?? [] where item.libraryID == library.id {
                if let date = item.modifiedAt { dates[item.id] = date }
            }
        }
        return executeSearch(
            query: query, scope: scope, libraries: libraries,
            offlineLibraryIDs: offlineLibraryIDs, modifiedDatesByDocumentID: dates
        )
    }

    func indexSnapshot(
        for library: LibraryRecord, snapshot: LibrarySnapshot? = nil,
        reconciliation: LibraryReconciliation?, initialBaseline: Bool,
        onQueuedSyncCompleted: SearchIndexCoordinator.QueuedSyncCompletion? = nil,
        pendingFullSync: inout Set<UUID>, isLibraryPresent: @escaping @MainActor () -> Bool,
        onSynced: @escaping @MainActor () -> Void
    ) -> Task<Void, Never> {
        // Baselines leave an explicit resync pending for the next incremental snapshot.
        let full = initialBaseline || reconciliation == nil || pendingFullSync.remove(library.id) != nil
        return enqueueSync(
            for: library, reconciliation: reconciliation, forceFullSync: full, snapshot: snapshot,
            onQueuedSyncCompleted: onQueuedSyncCompleted,
            isLibraryPresent: isLibraryPresent, onSynced: onSynced,
            onCorruption: { [weak self] in self?.onCorruptionDetected?() }
        )
    }
}
