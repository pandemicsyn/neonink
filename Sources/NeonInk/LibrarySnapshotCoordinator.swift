import Foundation
import NeonInkCore
import Observation

/// One turn spans preparation, synchronous publication and all downstream writes.
/// A later scan's delta assumes the preceding turn has finished.
@MainActor @Observable
final class LibrarySnapshotCoordinator {
    private let queue = LibrarySnapshotQueue()
    var latest: [UUID: LibrarySnapshot] = [:]
    var pending: [UUID: LibrarySnapshot] = [:]
    private(set) var applying: [UUID: Int] = [:]

    struct Registration {
        let library: LibraryRecord
        let offline: Bool
        let blocked: Bool
        let reset: M4CleanReplacementResetStage?
    }

    struct Catalog {
        let items: [DocumentItem]?
        let tree: [FolderNode]?
        var baseline: LibraryBaseline?
    }

    func apply<Context>(
        _ snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        isInitialBaseline: Bool,
        includeReview: Bool,
        monitorUpdate: LibraryChangeUpdate? = nil,
        savedBaseline: () -> LibraryBaseline? = { nil },
        registration: @escaping @MainActor () -> Registration?,
        awaitPrerequisites: @MainActor () async -> Void,
        resolvedSnapshot: @MainActor (LibrarySnapshot) async -> Void = { _ in },
        authorize: @MainActor () async -> M4RootGuardOutcome,
        awaitReset: @MainActor () async -> Void,
        catalog: () -> Catalog,
        publish: (LibrarySnapshotPublication) -> Context,
        reconcile: @MainActor (LibrarySnapshotPublication, Context, @MainActor () -> LibraryRecord?) async -> Void,
        finish: () -> Void
    ) async {
        let id = snapshot.libraryID
        guard !Task.isCancelled, let registered = registration()?.library else { return }
        await queue.withTurn(for: id) {
            guard registration() != nil else { return }
            await awaitPrerequisites()
            guard !Task.isCancelled, let current = registration(), current.library.rootPath == registered.rootPath,
                  monitorUpdate?.matches(current.library) != false,
                  snapshot.scannedRootIdentity != nil || current.library.rootIdentity == registered.rootIdentity else { return }

            let root = LibraryFileSystem.canonicalDirectoryURL(for: URL(fileURLWithPath: snapshot.rootPath, isDirectory: true))
            guard root.path == LibraryFileSystem.canonicalDirectoryURL(for: current.library.rootURL).path,
                  case .allowed(let replaced) = await authorize(),
                  let bound = registration(), bound.library.rootPath == registered.rootPath,
                  let identity = bound.library.rootIdentity else { return }
            if bound.reset == .needsReviewResetAndBaseline { await awaitReset() }

            @MainActor func matchingRoot() -> Registration? {
                guard !Task.isCancelled, let live = registration(), live.library.rootPath == registered.rootPath,
                      live.library.rootIdentity == identity, live.library.exclusions == registered.exclusions,
                      snapshot.matchesExclusions(live.library.exclusions) else { return nil }
                return live
            }
            @MainActor func ready() -> Registration? {
                guard let live = matchingRoot(), !live.blocked, live.reset != .needsReviewResetAndBaseline else { return nil }
                // Only a pinned scan can establish the baseline for a replacement.
                guard snapshot.scannedRootIdentity != nil || (!replaced && live.reset == nil) else { return nil }
                return live
            }
            guard ready() != nil else { return }
            // Resolve the delta inside the per-library turn. An earlier publication
            // can have been rejected, delayed by a move, or already applied.
            var snapshot = snapshot
            var reconciliation = reconciliation
            var isInitialBaseline = isInitialBaseline
            if let monitorUpdate {
                let previous = latest[id]
                guard let event = await monitorUpdate.event(after: previous, baseline: previous == nil ? savedBaseline() : nil),
                      let resolved = event.snapshot,
                      monitorUpdate.isCurrentSession, ready() != nil else { return }
                snapshot = resolved
                reconciliation = event.reconciliation
                isInitialBaseline = reconciliation == nil
            }
            await resolvedSnapshot(snapshot)
            guard let authorized = ready() else { return }
            let previous = catalog()
            let canReplace = !isInitialBaseline && !replaced && !current.offline && !authorized.offline && authorized.reset == nil
            let projection = await LibrarySnapshotProjection.prepare(
                snapshot, reconciliation: reconciliation, includeReview: includeReview,
                previousItems: previous.tree == nil ? nil : previous.items, previousFolders: latest[id]?.folders,
                previousSnapshot: canReplace ? latest[id] : nil, previousBaseline: previous.baseline
            )
            guard ready() != nil else { return }
            // A directory can change during projection without a monitor callback.
            let url = bound.library.rootURL
            let disk = await Task.detached(priority: .userInitiated) { LibraryRootIdentity.capture(at: url) }.value
            guard let live = ready(), let disk, identity.matches(disk),
                  monitorUpdate?.matches(live.library) != false,
                  snapshot.scannedRootIdentity == nil || snapshot.scannedRootIdentity == disk.filesystemIdentity,
                  root.path == LibraryFileSystem.canonicalDirectoryURL(for: live.library.rootURL).path else { return }

            let replacement = replaced || live.reset != nil
            if let ids = projection.replacementIDs {
                // A block, removal or reconnect can clear the predecessor during preparation.
                guard !replacement, !live.offline, let prior = latest[id],
                      reconciliation?.verifiedReplacementIDs(from: prior, to: snapshot) == ids else { return }
            }
            let publication = LibrarySnapshotPublication(
                snapshot: snapshot, library: live.library, projection: projection, previousTree: previous.tree,
                previousFolders: latest[id]?.folders, wasOffline: current.offline, cleanReplacement: replacement,
                reconciliation: replacement ? nil : projection.reconciliation, isInitialBaseline: replacement || isInitialBaseline
            )
            applying[id, default: 0] += 1
            defer {
                applying[id, default: 1] -= 1
                if let request = pending[id],
                   snapshot.capturedAt >= request.capturedAt || snapshot.hasSameItemInventory(as: request) {
                    pending[id] = nil
                }
                finish()
            }
            latest[id] = snapshot
            let context = publish(publication)
            await reconcile(publication, context) {
                guard let latest = self.latest[id], latest.scannedRootIdentity == snapshot.scannedRootIdentity else { return nil }
                return ready()?.library
            }
        }
    }
}

struct LibrarySnapshotPublication {
    let snapshot: LibrarySnapshot
    let library: LibraryRecord
    let projection: LibrarySnapshotProjection
    let previousTree: [FolderNode]?
    let previousFolders: Set<String>?
    let wasOffline: Bool
    let cleanReplacement: Bool
    let reconciliation: LibraryReconciliation?
    let isInitialBaseline: Bool

    @MainActor
    func synchronize(
        currentRoot: @MainActor () -> LibraryRecord?,
        review: @MainActor () async -> ReviewReconcileSummary?,
        annotations: @MainActor (ReviewReconcileSummary?) async -> Bool,
        notifyChange: () -> Void,
        consumeRequests: @MainActor () async -> Void,
        acknowledgeSaves: @MainActor () async -> Void,
        replayRead: @MainActor () async -> Void,
        index: (LibraryRecord) -> Void,
        refreshInbox: @MainActor () async -> Void,
        activeDocument: () -> DocumentID?,
        refreshReview: @MainActor (DocumentID) async -> Void,
        updateReader: @MainActor (DocumentID, Bool) async -> Void
    ) async {
        guard currentRoot() != nil else { return }
        let summary = await review()
        guard currentRoot() != nil else { return }
        let mutated = await annotations(summary)
        guard currentRoot() != nil else { return }
        if wasOffline || isInitialBaseline || reconciliation?.hasChanges != false || mutated {
            notifyChange()
        }
        await consumeRequests()
        guard currentRoot() != nil else { return }
        if summary != nil {
            await acknowledgeSaves()
            guard currentRoot() != nil else { return }
        }
        await replayRead()
        guard let current = currentRoot() else { return }
        index(current)
        await refreshInbox()
        guard currentRoot() != nil, let active = activeDocument(), active.libraryID == snapshot.libraryID else { return }
        await refreshReview(active)
        guard currentRoot() != nil, activeDocument() == active else { return }
        await updateReader(active, mutated)
    }
}
