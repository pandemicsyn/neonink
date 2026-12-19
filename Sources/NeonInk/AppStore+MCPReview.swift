import Foundation
import NeonInkCore

@MainActor
public extension AppStore {
    /// Starts observing the durable MCP review request queue so an open app wakes up promptly
    /// when another process submits a review request — even if no file inside any library changed.
    func startMCPReviewQueueMonitoring() {
        guard mcpReviewQueueMonitor == nil else { return }
        let monitor = MCPReviewQueueMonitor(queue: mcpReviewQueue)
        mcpReviewQueueMonitor = monitor
        let wakeStream = monitor.start()

        mcpReviewQueueMonitorTask = Task { [weak self] in
            if let store = self {
                await store.drainMCPReviewQueue()
            } else {
                return
            }
            for await _ in wakeStream {
                guard !Task.isCancelled, let store = self else { break }
                await store.drainMCPReviewQueue()
            }
        }
    }

    /// Stops observing the durable MCP review request queue and releases OS watch handles.
    func stopMCPReviewQueueMonitoring() {
        mcpReviewQueueMonitorTask?.cancel()
        mcpReviewQueueMonitorTask = nil
        mcpReviewQueueMonitor?.stop()
        mcpReviewQueueMonitor = nil
        mcpRescanScheduledLibraryIDs.removeAll()
    }

    /// Drains pending durable MCP review requests across all registered online libraries and
    /// refreshes inbox UI state if any review state changed.
    func drainMCPReviewQueue() async {
        let didMutate = await consumePendingMCPReviewRequests(forLibraryID: nil)
        if didMutate {
            await refreshReviewInboxFromStore()
        }
    }

    /// Purges durable MCP review queue entries for a removed library without touching user files.
    /// Intended for integration with library removal cleanup hooks.
    func purgeMCPReviewRequests(forLibraryID libraryID: UUID) async {
        mcpRescanScheduledLibraryIDs.remove(libraryID)
        let queue = mcpReviewQueue
        await Task.detached(priority: .utility) {
            try? queue.removeLibrary(libraryID)
        }.value
    }

    /// Consumes durable MCP review requests for `targetLibraryID` (or all registered libraries when `nil`).
    ///
    /// - Skips unregistered, offline, or not-yet-baselined libraries so cold-start baselines establish
    ///   cleanly before queued requests are validated and applied.
    /// - Validates every request against the actual regular file bytes on disk off `@MainActor`.
    /// - Discards genuinely stale requests without mutating newer revisions.
    /// - When disk matches `request.revision` but `ReviewInboxStore` has not yet scanned that revision,
    ///   keeps the request pending and triggers a library rescan so it applies once reconciled.
    /// - Preserves read/review separation, leaves already-reviewed versions reviewed, and never auto-approves.
    @discardableResult
    internal func consumePendingMCPReviewRequests(forLibraryID targetLibraryID: UUID?) async -> Bool {
        guard let reviewInboxStore else { return false }

        let queue = mcpReviewQueue
        let pending: [MCPReviewRequest] = await Task.detached(priority: .utility) {
            (try? queue.pendingRequests(forLibraryID: targetLibraryID)) ?? []
        }.value

        guard !pending.isEmpty else { return false }

        var didMutate = false
        var librariesNeedingRescan: Set<UUID> = []

        for request in pending {
            guard let library = library(for: request.libraryID),
                  isLibraryRegistrationUnchanged(library) else {
                continue
            }

            let libraryState = await reviewInboxStore.libraryState(for: library.id)
            guard isLibraryRegistrationUnchanged(library),
                  libraryState?.isBaselined == true else {
                // Leave pending until the library's initial baseline scan completes, or abort
                // if the library was removed, went offline, or changed registration across await.
                continue
            }

            let diskValidation: MCPReviewDiskValidation = await Task.detached(priority: .utility) {
                MCPReviewQueue.validateOnDisk(request, in: library)
            }.value

            guard isLibraryRegistrationUnchanged(library) else {
                continue
            }

            switch diskValidation {
            case .libraryUnavailable:
                // Leave pending until the library folder is reachable again.
                continue

            case .stale:
                await Task.detached(priority: .utility) {
                    try? queue.complete(request, resolution: .stale)
                }.value
                continue

            case .matchesCurrentDisk:
                do {
                    let outcome = try await reviewInboxStore.applyReviewRequest(
                        documentID: request.documentID,
                        expectedRevision: request.revision,
                        at: request.requestedAt
                    )
                    guard isLibraryRegistrationUnchanged(library) else {
                        continue
                    }
                    switch outcome {
                    case .requested:
                        didMutate = true
                        await Task.detached(priority: .utility) {
                            try? queue.complete(request, resolution: .applied)
                        }.value

                    case .alreadyRequested:
                        await Task.detached(priority: .utility) {
                            try? queue.complete(request, resolution: .applied)
                        }.value

                    case .alreadyReviewed:
                        await Task.detached(priority: .utility) {
                            try? queue.complete(request, resolution: .alreadyReviewed)
                        }.value

                    case .rejected:
                        // Disk already contains `request.revision`, so `ReviewInboxStore` is simply
                        // waiting on a filesystem scan (e.g., direct write followed immediately by
                        // `request_review`). Keep pending and schedule a rescan to catch up.
                        librariesNeedingRescan.insert(library.id)
                    }
                } catch {
                    guard isLibraryRegistrationUnchanged(library) else {
                        continue
                    }
                    reviewStoreErrorMessage = "Could not apply MCP review request: \(error.localizedDescription)"
                    showBanner(reviewStoreErrorMessage!, kind: .warning)
                }
            }
        }

        for libID in librariesNeedingRescan {
            guard library(for: libID) != nil,
                  !mcpRescanScheduledLibraryIDs.contains(libID) else {
                continue
            }
            mcpRescanScheduledLibraryIDs.insert(libID)
            Task { [weak self] in
                guard let self else { return }
                defer { self.mcpRescanScheduledLibraryIDs.remove(libID) }
                let isMonitored = await self.changeMonitor.isMonitoring(libraryID: libID)
                guard isMonitored, self.library(for: libID) != nil else {
                    return
                }
                _ = await self.changeMonitor.rescan(libraryID: libID, forceFullHash: true)
            }
        }

        return didMutate
    }

    private func isLibraryRegistrationUnchanged(_ expected: LibraryRecord) -> Bool {
        guard let current = library(for: expected.id),
              !offlineLibraryIDs.contains(expected.id),
              current.rootPath == expected.rootPath,
              current.exclusions == expected.exclusions else {
            return false
        }
        return true
    }
}
