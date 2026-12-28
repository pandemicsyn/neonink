import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkMCP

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
        for (_, task) in mcpRescanTasks.values {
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
    func purgeMCPReviewRequests(forLibraryID libraryID: UUID) async -> Bool {
        mcpRescanTasks.removeValue(forKey: libraryID)?.task.cancel()
        mcpRescanScheduledLibraryIDs.remove(libraryID)
        mcpCatchUpRescanAttemptsByLibrary.removeValue(forKey: libraryID)
        let queue = mcpReviewQueue
        let activity = AgentEditStore(stateURL: mcpAccessStore.stateURL)
        return await Task.detached(priority: .utility) {
            let cleared = (try? activity.removeLibrary(libraryID)) != nil
            return (try? queue.removeLibrary(libraryID)) != nil && cleared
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
    /// - `registrations` are the libraries as they were when the drain began. Defaults to the eligible ones now.
    @discardableResult
    internal func consumePendingMCPReviewRequests(
        forLibraryID targetLibraryID: UUID?, registrations: [UUID: LibraryRecord]? = nil
    ) async -> Bool {
        guard let reviewInboxStore else { return false }
        let generation = monitoringGeneration

        let queue = mcpReviewQueue
        // Bind the queue read to registrations eligible before suspension. A replacement
        // can finish its entire reset while the detached read is returning old requests.
        let eligible = registrations ?? Dictionary(uniqueKeysWithValues: libraries.compactMap { library -> (UUID, LibraryRecord)? in
            guard !offlineLibraryIDs.contains(library.id), library.pendingReviewReset == nil else { return nil }
            return (library.id, library)
        })
        let batch = await Task.detached(priority: .utility) {
            try? queue.pendingBatch(forLibraryID: targetLibraryID)
        }.value
        guard !Task.isCancelled, monitoringGeneration == generation else { return false }
        guard let batch else {
            updateQueueWarning(failed: true)
            return false
        }
        var queueFailed = batch.incomplete
        let drive = ICloudDrive.current

        var didMutate = false
        var rescanRequestIDsByLibrary: [UUID: [String]] = [:]

        for request in batch.requests {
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
                ICloudDrive.$current.withValue(drive) { MCPReviewQueue.validateOnDisk(request, in: library) }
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
                let completed = await Task.detached(priority: .utility) {
                    (try? queue.complete(request, resolution: .stale)) != nil
                }.value
                if !completed { queueFailed = true }
                continue

            case .matchesCurrentDisk:
                do {
                    let outcome = try await reviewInboxStore.applyValidatedSubmission(request)
                    guard !Task.isCancelled,
                          monitoringGeneration == generation,
                          isLibraryRegistrationUnchanged(library) else {
                        continue
                    }
                    if let outcome {
                        if outcome.changed { didMutate = true }
                        clearMCPCatchUpRescanAttempt(forRequestID: request.id, libraryID: library.id)
                        let completed = await Task.detached(priority: .utility) {
                            (try? queue.complete(request, resolution: outcome.resolution, appliedMetadata: outcome.appliedMetadata)) != nil
                        }.value
                        if !completed { queueFailed = true }
                    } else {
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
                    let message = "Could not apply MCP review request: \(error.localizedDescription)"
                    reviewStoreErrorMessage = message
                    showBanner(message, kind: .warning)
                }
            }
        }

        guard !Task.isCancelled, monitoringGeneration == generation else {
            return didMutate
        }

        // A scoped drain cannot confirm recovery of another library's receipts.
        if queueFailed || targetLibraryID == nil { updateQueueWarning(failed: queueFailed) }

        for (libID, requestIDs) in rescanRequestIDsByLibrary {
            guard library(for: libID) != nil else { continue }
            scheduleMCPRescan(for: libID) { store in
                guard !Task.isCancelled, store.monitoringGeneration == generation else { return }
                let isMonitored = await store.changeMonitor.isMonitoring(libraryID: libID)
                guard !Task.isCancelled,
                      store.monitoringGeneration == generation,
                      isMonitored,
                      store.library(for: libID) != nil else {
                    return
                }
                // A drain during launch can precede monitoring. Preserve the retry in that case.
                for requestID in requestIDs {
                    store.mcpCatchUpRescanAttemptsByLibrary[libID, default: [:]][requestID, default: 0] += 1
                }
                _ = await store.changeMonitor.rescan(libraryID: libID, forceFullHash: true)
            }
        }

        return didMutate
    }

    private func updateQueueWarning(failed: Bool) {
        if failed {
            guard mcpQueueWarningID == nil else { return }
            mcpQueueWarningID = banners.showBanner(
                "Neon Ink couldn’t process some review requests. Check available disk space and reopen Neon Ink to try again.",
                kind: .warning
            )
        } else if let id = mcpQueueWarningID {
            if statusBanner?.id == id { banners.dismissBanner() }
            mcpQueueWarningID = nil
        }
    }

    internal func scheduleMCPRescan(for libraryID: UUID, operation: @escaping @MainActor (AppStore) async -> Void) {
        guard mcpRescanScheduledLibraryIDs.insert(libraryID).inserted else { return }
        // Snapshot publication can admit a replacement while the old scan is suspended.
        mcpRescanTasks[libraryID]?.task.cancel()
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await operation(self)
            guard self.mcpRescanTasks[libraryID]?.token == token else { return }
            self.mcpRescanScheduledLibraryIDs.remove(libraryID)
            self.mcpRescanTasks.removeValue(forKey: libraryID)
        }
        mcpRescanTasks[libraryID] = (token, task)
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

extension AppStore {
    /// Builds a live MCP tool handler wired to this app store's `MCPAccessStore` and shared
    /// `MCPReviewQueue` so in-process review submissions wake the inbox directly without retaining
    /// the `AppStore` instance.
    func makeMCPToolHandler() -> MCPLiveToolHandler {
        MCPLiveToolHandler(
            accessStore: mcpAccessStore,
            reviewQueue: mcpReviewQueue,
            commentStore: sharedCommentStore,
            agentSearch: researchService.agentSearch,
            onFeedbackChange: { [weak self] documentID in
                Task { @MainActor [weak self] in
                    guard let self, self.currentDocumentID == documentID else { return }
                    self.documentReview.handleAgentFeedbackChange(for: documentID)
                }
            }
        )
    }
}

extension WorkspaceResearch {
    /// The MCP handler cannot request a reader search or preview an arbitrary URL.
    var agentSearch: MCPLiveToolHandler.AgentSearch {
        { query, objective, libraryID in
            try await self.search(query: query, libraryID: libraryID, requester: .agent(objective: objective))
        }
    }
}
