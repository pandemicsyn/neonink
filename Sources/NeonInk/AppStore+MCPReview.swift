import Foundation
import NeonInkCore
import NeonInkMCP

@MainActor
public extension AppStore {
    /// Starts observing the shared durable MCP review request queue so the open app wakes up
    /// directly in-process when a review request is submitted — even if no file inside any
    /// library changed — and drains any pre-existing durable requests from prior runs.
    func startMCPReviewQueueMonitoring() {
        guard mcpReviewQueueMonitorTask == nil else { return }
        let generation = monitoringGeneration
        let wakeStream = mcpReviewQueue.wakeStream()

        mcpReviewQueueMonitorTask = Task { [weak self] in
            if let store = self {
                guard !Task.isCancelled, store.monitoringGeneration == generation else { return }
                await store.drainMCPReviewQueue()
            } else {
                return
            }
            for await _ in wakeStream {
                guard !Task.isCancelled, let store = self, store.monitoringGeneration == generation else { break }
                await store.drainMCPReviewQueue()
            }
        }
    }

    /// Stops observing the shared MCP review request queue and cancels in-flight catch-up rescans.
    func stopMCPReviewQueueMonitoring() {
        mcpReviewQueueMonitorTask?.cancel()
        mcpReviewQueueMonitorTask = nil
        for task in mcpRescanTasks.values {
            task.cancel()
        }
        mcpRescanTasks.removeAll()
        mcpRescanScheduledLibraryIDs.removeAll()
        mcpCatchUpRescanAttemptsByLibrary.removeAll()
    }

    /// Drains pending durable MCP review requests across all registered online libraries and
    /// refreshes inbox UI state if any review state changed.
    func drainMCPReviewQueue() async {
        let generation = monitoringGeneration
        let didMutate = await consumePendingMCPReviewRequests(forLibraryID: nil)
        guard !Task.isCancelled, monitoringGeneration == generation else { return }
        if didMutate {
            await refreshReviewInboxFromStore()
        }
    }

    /// Purges durable MCP review queue entries for a removed library without touching user files.
    /// Intended for integration with library removal cleanup hooks.
    func purgeMCPReviewRequests(forLibraryID libraryID: UUID) async {
        mcpRescanTasks.removeValue(forKey: libraryID)?.cancel()
        mcpRescanScheduledLibraryIDs.remove(libraryID)
        mcpCatchUpRescanAttemptsByLibrary.removeValue(forKey: libraryID)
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
        let generation = monitoringGeneration

        let queue = mcpReviewQueue
        // Bind the queue read to registrations eligible before suspension. A replacement
        // can finish its entire reset while the detached read is returning old requests.
        let eligible = Dictionary(uniqueKeysWithValues: libraries.compactMap { library -> (UUID, LibraryRecord)? in
            guard !offlineLibraryIDs.contains(library.id), library.pendingReviewReset == nil else { return nil }
            return (library.id, library)
        })
        let pending: [MCPReviewRequest] = await Task.detached(priority: .utility) {
            (try? queue.pendingRequests(forLibraryID: targetLibraryID)) ?? []
        }.value

        guard !Task.isCancelled, monitoringGeneration == generation, !pending.isEmpty else { return false }

        var didMutate = false
        var rescanRequestIDsByLibrary: [UUID: [String]] = [:]

        for request in pending {
            guard !Task.isCancelled, monitoringGeneration == generation else { break }
            guard let library = eligible[request.libraryID],
                  isLibraryRegistrationUnchanged(library) else {
                continue
            }

            let libraryState = await reviewInboxStore.libraryState(for: library.id)
            guard !Task.isCancelled,
                  monitoringGeneration == generation,
                  isLibraryRegistrationUnchanged(library),
                  libraryState?.isBaselined == true else {
                // Leave pending until the library's initial baseline scan completes, or abort
                // if the library was removed, went offline, shut down, or changed registration across await.
                continue
            }

            let diskValidation: MCPReviewDiskValidation = await Task.detached(priority: .utility) {
                MCPReviewQueue.validateOnDisk(request, in: library)
            }.value

            guard !Task.isCancelled,
                  monitoringGeneration == generation,
                  isLibraryRegistrationUnchanged(library) else {
                continue
            }

            switch diskValidation {
            case .libraryUnavailable:
                // Leave pending until the library folder is reachable again.
                continue

            case .stale:
                clearMCPCatchUpRescanAttempt(forRequestID: request.id, libraryID: library.id)
                await Task.detached(priority: .utility) {
                    try? queue.complete(request, resolution: .stale)
                }.value
                continue

            case .matchesCurrentDisk:
                do {
                    let outcome = try await reviewInboxStore.applyReviewRequest(
                        documentID: request.documentID,
                        expectedRevision: request.revision,
                        at: request.requestedAt,
                        metadata: request.metadata,
                        isAutomatic: request.isAutomatic
                    )
                    guard !Task.isCancelled,
                          monitoringGeneration == generation,
                          isLibraryRegistrationUnchanged(library) else {
                        continue
                    }
                    switch outcome {
                    case .requested:
                        didMutate = true
                        clearMCPCatchUpRescanAttempt(forRequestID: request.id, libraryID: library.id)
                        await Task.detached(priority: .utility) {
                            try? queue.complete(request, resolution: .applied)
                        }.value

                    case .alreadyRequested:
                        clearMCPCatchUpRescanAttempt(forRequestID: request.id, libraryID: library.id)
                        await Task.detached(priority: .utility) {
                            try? queue.complete(request, resolution: .applied)
                        }.value

                    case .alreadyReviewed:
                        clearMCPCatchUpRescanAttempt(forRequestID: request.id, libraryID: library.id)
                        await Task.detached(priority: .utility) {
                            try? queue.complete(request, resolution: .alreadyReviewed)
                        }.value

                    case .rejected:
                        // Disk already contains `request.revision`, so `ReviewInboxStore` may simply
                        // be waiting on a filesystem scan (e.g., direct write followed immediately by
                        // `request_review`). Bound catch-up rescans per request ID so a matching file
                        // that scanning cannot discover never loops full-library rescans.
                        let attempts = mcpCatchUpRescanAttemptsByLibrary[library.id]?[request.id] ?? 0
                        if attempts < Self.maxMCPCatchUpRescanAttemptsPerRequest {
                            rescanRequestIDsByLibrary[library.id, default: []].append(request.id)
                        }
                    }
                } catch {
                    guard !Task.isCancelled,
                          monitoringGeneration == generation,
                          isLibraryRegistrationUnchanged(library) else {
                        continue
                    }
                    reviewStoreErrorMessage = "Could not apply MCP review request: \(error.localizedDescription)"
                    showBanner(reviewStoreErrorMessage!, kind: .warning)
                }
            }
        }

        guard !Task.isCancelled, monitoringGeneration == generation else {
            return didMutate
        }

        for (libID, requestIDs) in rescanRequestIDsByLibrary {
            guard library(for: libID) != nil,
                  !mcpRescanScheduledLibraryIDs.contains(libID) else {
                continue
            }
            mcpRescanScheduledLibraryIDs.insert(libID)
            let rescanTask = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.mcpRescanScheduledLibraryIDs.remove(libID)
                    self.mcpRescanTasks.removeValue(forKey: libID)
                }
                guard !Task.isCancelled, self.monitoringGeneration == generation else { return }
                let isMonitored = await self.changeMonitor.isMonitoring(libraryID: libID)
                guard !Task.isCancelled,
                      self.monitoringGeneration == generation,
                      isMonitored,
                      self.library(for: libID) != nil else {
                    return
                }
                // A drain during launch can precede monitoring. Preserve the retry in that case.
                for requestID in requestIDs {
                    self.mcpCatchUpRescanAttemptsByLibrary[libID, default: [:]][requestID, default: 0] += 1
                }
                _ = await self.changeMonitor.rescan(libraryID: libID, forceFullHash: true)
            }
            mcpRescanTasks[libID] = rescanTask
        }

        return didMutate
    }

    private func clearMCPCatchUpRescanAttempt(forRequestID requestID: String, libraryID: UUID) {
        mcpCatchUpRescanAttemptsByLibrary[libraryID]?.removeValue(forKey: requestID)
        if mcpCatchUpRescanAttemptsByLibrary[libraryID]?.isEmpty == true {
            mcpCatchUpRescanAttemptsByLibrary.removeValue(forKey: libraryID)
        }
    }

    private func isLibraryRegistrationUnchanged(_ expected: LibraryRecord) -> Bool {
        guard let current = library(for: expected.id),
              !offlineLibraryIDs.contains(expected.id),
              current.pendingReviewReset == nil,
              current.rootPath == expected.rootPath,
              current.rootIdentity == expected.rootIdentity,
              current.exclusions == expected.exclusions else {
            return false
        }
        return true
    }
}

@MainActor
extension AppStore {
    /// Builds a live MCP tool handler wired to this app store's `MCPAccessStore` and shared
    /// `MCPReviewQueue` so in-process review submissions wake the inbox directly without retaining
    /// the `AppStore` instance.
    func makeMCPToolHandler() -> MCPLiveToolHandler {
        MCPLiveToolHandler(
            accessStore: mcpAccessStore,
            reviewQueue: mcpReviewQueue,
            commentStore: sharedCommentStore,
            onFeedbackChange: { [weak self] documentID in
                Task { @MainActor [weak self] in
                    guard let self, self.currentDocumentID == documentID else { return }
                    self.documentReview.handleAgentFeedbackChange(for: documentID)
                }
            }
        )
    }
}
