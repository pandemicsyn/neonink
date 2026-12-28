import Foundation
import NeonInkCore

enum M4RootGuardContext: Equatable, Sendable {
    case reconnect
    case automaticSnapshot
    case mcpGrant
    case documentLoad
}

enum M4BlockedRootFingerprint: Equatable, Sendable {
    case mismatched(LibraryRootIdentity)
    case unverifiable
}

struct M4BlockedRootState: Equatable, Sendable {
    let fingerprint: M4BlockedRootFingerprint
    let message: String
}

enum M4CleanReplacementResetStage: Equatable, Sendable {
    case needsReviewResetAndBaseline
    case needsBaselineOnly
}

enum M4RootGuardDecision: Equatable, Sendable {
    case allowed(candidateIdentity: LibraryRootIdentity, didReplaceRoot: Bool)
    case missing(message: String)
    case alreadyBlocked
    case blocked(fingerprint: M4BlockedRootFingerprint, message: String)
}

enum M4RootGuardOutcome: Equatable, Sendable {
    case allowed(didReplaceRoot: Bool)
    case missing
    case blocked
}

enum M4LibraryDataPresence: Equatable, Sendable {
    case none
    case present
    case unverifiable
}

private enum M4BlockedRootReason {
    case mismatchedRoot
    case unverifiableRoot
    case unverifiableStore
}

extension AppStore {
    /// Resolve legacy bookmarks off-main. Without one, apply the same private-data checks as
    /// reconnect before adopting the directory currently at the saved path.
    func captureMissingLibraryRootIdentitiesInMemoryAsync(generation: UInt64) async {
        for library in libraries where library.rootIdentity == nil {
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            let identity: LibraryRootIdentity
            if library.bookmarkData != nil, let known = await Task.detached(priority: .utility, operation: {
                LibraryRootIdentity.registeredIdentity(for: library)
            }).value {
                identity = known
            } else {
                guard case .allowed(let candidate, false) = await evaluateM4RootGuardAsync(
                    for: library, candidateURL: library.rootURL, context: .automaticSnapshot
                ) else { continue }
                identity = candidate
            }
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            if let index = libraries.firstIndex(where: { $0.id == library.id }),
               libraries[index].rootIdentity == nil,
               libraries[index].bookmarkData == library.bookmarkData,
               libraries[index].rootPath == library.rootPath {
                libraries[index].rootIdentity = identity
            }
        }
    }

    // MARK: - Unified Root Guard Evaluation & Application

    /// Evaluates whether `candidateURL` may safely be used as the root for `library` across
    /// explicit reconnect, automatic snapshot/relaunch, non-`.off` MCP sharing grants, and
    /// document loading.
    ///
    /// - Happy path: when `candidateURL` matches the library's bound `LibraryRootIdentity`,
    ///   returns `.allowed(..., didReplaceRoot: false)` immediately without reading M4 stores.
    /// - Missing/unmounted root: distinguishes a genuinely absent folder (`ENOENT`/`ENOTDIR`)
    ///   from a present-but-unverifiable replacement and returns `.missing` without touching M4
    ///   stores so callers route through regular offline handling.
    /// - Mismatched or unverifiable root: checks all M4 durable stores and active editor/review
    ///   work. When verified free of M4 state, distinguishes positively known replaced roots
    ///   (`.mismatched` -> `didReplaceRoot: true`) from unbound legacy roots (`.unverifiable` ->
    ///   `didReplaceRoot: false`). Any M4 state or unverifiable store fails closed.
    func evaluateM4RootGuard(
        for library: LibraryRecord,
        candidateURL: URL,
        context: M4RootGuardContext
    ) -> M4RootGuardDecision {
        let (match, candidateIdentity) = LibraryRootIdentity.evaluateReconnect(
            for: library,
            candidateURL: candidateURL
        )

        if let earlyDecision = earlyRootGuardDecision(
            for: library,
            match: match,
            context: context
        ) {
            return earlyDecision
        }

        let presence = inspectM4LibraryDataPresence(for: library.id)
        if presence == .none, LibraryRootIdentity.capture(at: candidateURL) != candidateIdentity {
            return .blocked(fingerprint: .unverifiable, message: Self.blockedRootMessage(
                for: library, context: context, reason: .unverifiableRoot
            ))
        }
        return Self.resolveRootGuardDecision(
            library: library,
            match: match,
            candidateIdentity: candidateIdentity,
            presence: presence,
            context: context
        )
    }

    /// Asynchronous variant of `evaluateM4RootGuard` that runs both the filesystem root-identity
    /// check and disk-backed M4 store presence probes off `@MainActor`.
    func evaluateM4RootGuardAsync(
        for library: LibraryRecord,
        candidateURL: URL,
        context: M4RootGuardContext
    ) async -> M4RootGuardDecision {
        let (match, candidateIdentity) = await Task.detached(priority: .userInitiated) {
            LibraryRootIdentity.evaluateReconnect(for: library, candidateURL: candidateURL)
        }.value

        if let earlyDecision = earlyRootGuardDecision(
            for: library,
            match: match,
            context: context
        ) {
            return earlyDecision
        }

        let probe = storePresenceProbe(for: library.id)
        let initialPresence = inMemoryM4LibraryDataPresence(for: library.id)
        let (presence, latest) = await Task.detached(priority: .userInitiated) {
            let result = initialPresence ?? probe()
            return (result, LibraryRootIdentity.evaluateReconnect(for: library, candidateURL: candidateURL))
        }.value
        // Never bind a candidate that changed while the stores were being read.
        guard latest.match == match, latest.candidateIdentity == candidateIdentity else {
            return .blocked(fingerprint: .unverifiable, message: Self.blockedRootMessage(
                for: library, context: context, reason: .unverifiableRoot
            ))
        }

        return Self.resolveRootGuardDecision(
            library: library,
            match: match,
            candidateIdentity: candidateIdentity,
            presence: inMemoryM4LibraryDataPresence(for: library.id) ?? presence,
            context: context
        )
    }

    /// Evaluates the root guard off `@MainActor` and applies the matching allowed,
    /// clean-replacement, missing-root offline, or mismatched-root fail-closed state transition
    /// consistently across async snapshots, document preflight and load completion.
    @discardableResult
    func applyRootGuardAsync(
        for libraryID: UUID,
        context: M4RootGuardContext,
        restartMonitorOnCleanReplacement: Bool = true,
        showMissingBanner: Bool = true,
        scannedRootIdentity: FilesystemIdentity? = nil
    ) async -> M4RootGuardOutcome {
        let generation = monitoringGeneration

        guard let targetLibrary = library(for: libraryID) else {
            return .blocked
        }

        let decision = await evaluateM4RootGuardAsync(
            for: targetLibrary,
            candidateURL: targetLibrary.rootURL,
            context: context
        )

        guard !Task.isCancelled,
              monitoringGeneration == generation,
              let liveIndex = libraries.firstIndex(where: { $0.id == libraryID }) else {
            return .blocked
        }

        guard libraries[liveIndex].rootPath == targetLibrary.rootPath else { return .blocked }
        if libraries[liveIndex].rootIdentity != targetLibrary.rootIdentity {
            // Another callback may have bound the very directory we scanned. Authorize
            // again against that registration instead of losing its first snapshot.
            guard let scannedRootIdentity,
                  case .allowed(let candidate, _) = decision,
                  candidate.filesystemIdentity == scannedRootIdentity,
                  libraries[liveIndex].rootIdentity == candidate else { return .blocked }
            return await applyRootGuardAsync(
                for: libraryID,
                context: context,
                restartMonitorOnCleanReplacement: restartMonitorOnCleanReplacement,
                showMissingBanner: showMissingBanner,
                scannedRootIdentity: scannedRootIdentity
            )
        }

        switch decision {
        case .allowed(let candidateIdentity, let didReplaceRoot):
            // Compare with the live candidate before resetting any state. A persisted
            // registration can retain a different device number across remounts.
            if let scannedRootIdentity, scannedRootIdentity != candidateIdentity.filesystemIdentity {
                return .blocked
            }
            if didReplaceRoot {
                // Save the new folder first. Until then a delayed agent write still matches the old
                // registration and could be recorded again after its history was cleared.
                let previous = libraries[liveIndex]
                libraries[liveIndex].rootIdentity = candidateIdentity
                libraries[liveIndex].pendingReviewReset = .queueAndInbox
                do {
                    try persistCurrentState()
                } catch {
                    libraries[liveIndex].rootIdentity = previous.rootIdentity
                    libraries[liveIndex].pendingReviewReset = previous.pendingReviewReset
                    librariesNeedingFreshScan.insert(libraryID)
                    await markLibraryOfflineForMissingRoot(
                        libraryID: libraryID,
                        message: "Couldn’t open the new folder for “\(previous.displayName)” because Neon Ink couldn’t save your library settings: \(error.localizedDescription) Choose Refresh to try again."
                    )
                    return .blocked
                }
                clearStaleStateAfterCleanRootReplacement(for: libraryID, restartMonitor: restartMonitorOnCleanReplacement)
                saveImmediately()
                await cleanReplacementResetTasks[libraryID]?.value
                guard !Task.isCancelled, generation == monitoringGeneration,
                      library(for: libraryID)?.rootIdentity == candidateIdentity,
                      cleanReplacementResetState[libraryID] != .needsReviewResetAndBaseline,
                      blockedMismatchedRootByLibrary[libraryID] == nil else { return .blocked }
                return .allowed(didReplaceRoot: true)
            } else {
                if libraries[liveIndex].rootIdentity == nil {
                    libraries[liveIndex].rootIdentity = candidateIdentity
                }
                clearBlockedMismatchedRootState(for: libraryID)
                return .allowed(didReplaceRoot: false)
            }

        case .missing(let message):
            await markLibraryOfflineForMissingRoot(
                libraryID: libraryID,
                message: showMissingBanner ? message : nil
            )
            return .missing

        case .alreadyBlocked:
            await stopMonitoringBlockedLibraryIfNeeded(libraryID: libraryID, generation: generation)
            return .blocked

        case .blocked(let fingerprint, let message):
            await blockLibraryForMismatchedRoot(
                libraryID: libraryID,
                fingerprint: fingerprint,
                message: message
            )
            return .blocked
        }
    }

    // MARK: - Missing-Root Offline, Blocked-Root, and Clean-Replacement State Transitions

    /// Routes a missing or unmounted root (`ENOENT`/`ENOTDIR`) through regular offline handling
    /// without clearing cached sidebar listings, baselines, reading positions, or M4 data.
    func markLibraryOfflineForMissingRootSynchronously(libraryID: UUID, message: String?) {
        guard library(for: libraryID) != nil else { return }
        scanningLibraryIDs.remove(libraryID)
        offlineLibraryIDs.insert(libraryID)
        resetLoadedDocumentPipelinePreservingSelection(for: libraryID)
        libraryStateDidChange(libraryID)
        invalidateRecentlyChangedItems(purgeStaleCache: true)
        inbox.invalidate(libraryID: libraryID)
        if libraries.allSatisfy({ offlineLibraryIDs.contains($0.id) }) {
            reviewBaselineEstablished = false
        }
        if isSearchSelected && !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            executeSearchNow()
        }
        if currentDocumentID?.libraryID == libraryID {
            refreshBacklinksForCurrentDocument()
        }
        refreshMCPAccessState()
        if let message {
            showBanner(message, kind: .warning)
        }
    }

    /// Asynchronous missing-root offline transition that also records disconnection in
    /// `ReviewInboxStore`, matching the regular `.unavailable` monitor path.
    func markLibraryOfflineForMissingRoot(libraryID: UUID, message: String?) async {
        guard let targetLibrary = library(for: libraryID) else { return }
        let generation = monitoringGeneration
        markLibraryOfflineForMissingRootSynchronously(libraryID: libraryID, message: message)

        if let reviewInboxStore {
            let reason = message ?? "“\(targetLibrary.displayName)” is offline because its folder is unavailable."
            do {
                try await reviewInboxStore.markLibraryDisconnected(
                    libraryID: libraryID,
                    reason: reason
                )
            } catch {
                CrashReporting.record(error, operation: "review_store.mark_disconnected")
                reviewStoreErrorMessage = "Neon Ink couldn’t remember that “\(targetLibrary.displayName)” is offline. \(error.localizedDescription)"
            }
        }

        guard monitoringGeneration == generation, library(for: libraryID) != nil else {
            return
        }
        await refreshReviewInboxFromStore()
        refreshMCPAccessState()
    }

    /// Synchronously fails closed when a library's saved root path points to a mismatched or
    /// unverifiable directory while M4 state exists. Preserves the original registration, baseline,
    /// and all durable M4 data while clearing live reader/document caches and stopping monitoring
    /// so no stale document can be viewed, edited, or shared under the replacement root.
    func blockLibraryForMismatchedRootSynchronously(
        libraryID: UUID,
        fingerprint: M4BlockedRootFingerprint,
        message: String,
        stopMonitoring: Bool = true
    ) {
        guard library(for: libraryID) != nil else { return }
        blockedMismatchedRootByLibrary[libraryID] = M4BlockedRootState(
            fingerprint: fingerprint,
            message: message
        )
        scanningLibraryIDs.remove(libraryID)
        offlineLibraryIDs.insert(libraryID)
        documentsByLibrary[libraryID] = nil
        folderTreesByLibrary[libraryID] = nil
        latestSnapshotsByLibrary[libraryID] = nil
        if currentDocumentID?.libraryID == libraryID || loadedDocument?.id.libraryID == libraryID {
            clearActiveDocument()
        }
        libraryStateDidChange(libraryID)
        invalidateRecentlyChangedItems(purgeStaleCache: true)
        inbox.invalidate(libraryID: libraryID)
        if libraries.allSatisfy({ offlineLibraryIDs.contains($0.id) }) {
            reviewBaselineEstablished = false
        }
        if isSearchSelected && !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            executeSearchNow()
        }
        refreshMCPAccessState()
        showBanner(message, kind: .warning)
        if stopMonitoring {
            scheduleStopMonitoringBlockedLibrary(for: libraryID)
        }
    }

    /// Asynchronous fail-closed path for automatic snapshots/relaunch when a library's saved root
    /// path points to a mismatched or unverifiable directory while M4 state exists. Suppresses
    /// repeat disconnects, search refreshes, and banners for an already-blocked replacement and
    /// stops monitoring until an explicit reconnect (or restored original root).
    func blockLibraryForMismatchedRoot(
        libraryID: UUID,
        fingerprint: M4BlockedRootFingerprint,
        message: String
    ) async {
        guard library(for: libraryID) != nil else { return }
        let generation = monitoringGeneration

        if offlineLibraryIDs.contains(libraryID),
           blockedMismatchedRootByLibrary[libraryID]?.fingerprint == fingerprint {
            await stopMonitoringBlockedLibraryIfNeeded(libraryID: libraryID, generation: generation)
            return
        }

        blockLibraryForMismatchedRootSynchronously(
            libraryID: libraryID,
            fingerprint: fingerprint,
            message: message,
            stopMonitoring: false
        )
        await stopMonitoringBlockedLibraryIfNeeded(libraryID: libraryID, generation: generation)

        guard monitoringGeneration == generation,
              let targetLibrary = library(for: libraryID),
              blockedMismatchedRootByLibrary[libraryID]?.fingerprint == fingerprint else {
            return
        }

        if let reviewInboxStore {
            do {
                try await reviewInboxStore.markLibraryDisconnected(
                    libraryID: libraryID,
                    reason: message
                )
            } catch {
                CrashReporting.record(error, operation: "review_store.mark_disconnected")
                reviewStoreErrorMessage = "Neon Ink couldn’t remember that “\(targetLibrary.displayName)” is offline. \(error.localizedDescription)"
            }
        }

        guard monitoringGeneration == generation, library(for: libraryID) != nil else {
            return
        }
        await refreshReviewInboxFromStore()
        refreshMCPAccessState()
    }

    func clearBlockedMismatchedRootState(for libraryID: UUID) {
        blockedMismatchedRootByLibrary.removeValue(forKey: libraryID)
        blockedStopMonitoringTasks.removeValue(forKey: libraryID)?.cancel()
    }

    func stopMonitoringBlockedLibraryIfNeeded(libraryID: UUID, generation: UInt64) async {
        guard monitoringGeneration == generation,
              blockedMismatchedRootByLibrary[libraryID] != nil else {
            return
        }
        await changeMonitor.stopMonitoring(libraryID: libraryID)
    }

    func scheduleStopMonitoringBlockedLibrary(for libraryID: UUID) {
        blockedStopMonitoringTasks.removeValue(forKey: libraryID)?.cancel()
        let generation = monitoringGeneration
        blockedStopMonitoringTasks[libraryID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled, self.monitoringGeneration == generation {
                    self.blockedStopMonitoringTasks.removeValue(forKey: libraryID)
                }
            }
            await self.stopMonitoringBlockedLibraryIfNeeded(libraryID: libraryID, generation: generation)
        }
    }

    /// Clears stale reader, document, baseline, and history state from the prior root when a clean
    /// library (verified free of M4 data) transitions to a replacement directory, ensuring no stale
    /// loaded document, `ReviewInboxStore` record, or monitor baseline from the old root can persist.
    func clearStaleStateAfterCleanRootReplacement(for libraryID: UUID, restartMonitor: Bool, queueAlreadyReset: Bool = false) {
        guard let index = libraries.firstIndex(where: { $0.id == libraryID }) else { return }
        try? researchService.revokeFolderGrant(for: libraryID)
        clearBlockedMismatchedRootState(for: libraryID)
        libraries[index].pendingReviewReset = queueAlreadyReset ? .inboxOnly : .queueAndInbox
        libraries[index].pendingCollectionIndex = UUID()
        cleanReplacementResetState[libraryID] = .needsReviewResetAndBaseline
        discardFavorites(in: libraryID)
        if currentDocumentID?.libraryID == libraryID || loadedDocument?.id.libraryID == libraryID {
            clearActiveDocument()
        }
        libraries[index].lastDocumentPath = nil
        readingPositions.discard(in: libraryID)
        libraries[index].documentFolds = nil
        documentsByLibrary[libraryID] = nil
        folderTreesByLibrary[libraryID] = nil
        latestSnapshotsByLibrary[libraryID] = nil
        libraryBaselines[libraryID] = nil
        forgetCheckpoint(libraryID)
        history.removeLibrary(libraryID)
        pendingFullSearchResyncLibraryIDs.insert(libraryID)
        mcpCatchUpRescanAttemptsByLibrary.removeValue(forKey: libraryID)
        // Keep queue drains and Inbox refreshes away from the previous baseline.
        offlineLibraryIDs.insert(libraryID)
        mcpRescanTasks.removeValue(forKey: libraryID)?.task.cancel()
        mcpRescanScheduledLibraryIDs.remove(libraryID)
        inbox.invalidate(libraryID: libraryID)
        libraryStateDidChange(libraryID)
        invalidateRecentlyChangedItems(purgeStaleCache: true)

        scheduleReplacementReset(for: libraryID, restartMonitor: restartMonitor, queueAlreadyReset: queueAlreadyReset)
    }

    func scheduleReplacementReset(for libraryID: UUID, restartMonitor: Bool, queueAlreadyReset: Bool) {
        guard let index = libraries.firstIndex(where: { $0.id == libraryID }) else { return }
        // One reset per replacement. A snapshot arriving during the reset joins it.
        cleanReplacementResetTasks.removeValue(forKey: libraryID)?.cancel()
        let generation = monitoringGeneration
        let queue = mcpReviewQueue
        let edits = AgentEditStore(stateURL: mcpAccessStore.stateURL)
        let identity = libraries[index].rootIdentity
        cleanReplacementResetTasks[libraryID] = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer {
                if !Task.isCancelled { self.cleanReplacementResetTasks[libraryID] = nil }
            }
            guard self.monitoringGeneration == generation,
                  let registered = self.library(for: libraryID), registered.rootIdentity == identity else { return }
            do {
                if !queueAlreadyReset {
                    try await Task.detached(priority: .utility) {
                        try Self.resetReplacementQueue(queue, edits: edits, for: libraryID)
                    }.value
                }
                guard !Task.isCancelled, self.monitoringGeneration == generation,
                      let live = self.library(for: libraryID), live.rootIdentity == identity else { return }
                // The library stays out of Changes until it's published, after its saved edits are gone.
                self.recentChanges.forgetEdits(in: libraryID)
                guard let inbox = self.reviewInboxStore else { throw CocoaError(.fileReadUnknown) }
                try await inbox.removeLibrary(libraryID)
                guard !Task.isCancelled, self.monitoringGeneration == generation,
                      self.library(for: libraryID)?.rootIdentity == identity else { return }
                try await self.readingPositions.removeLibrary(libraryID)
                guard !Task.isCancelled, self.monitoringGeneration == generation,
                      let liveIndex = self.libraries.firstIndex(where: { $0.id == libraryID }),
                      self.libraries[liveIndex].rootIdentity == identity else { return }
                let pending = self.libraries[liveIndex].pendingReviewReset
                self.libraries[liveIndex].pendingReviewReset = nil
                do {
                    try self.persistCurrentState()
                } catch {
                    self.libraries[liveIndex].pendingReviewReset = pending
                    throw error
                }
            } catch {
                guard !Task.isCancelled, self.monitoringGeneration == generation,
                      let live = self.library(for: libraryID), live.rootIdentity == identity else { return }
                // Each newer reconnect cancels the preceding reset before taking ownership.
                self.scanningLibraryIDs.remove(libraryID)
                CrashReporting.record(error, operation: "review_store.reset_clean_replacement")
                let message = "Could not reset review state after folder replacement. Reconnect the folder to try again."
                self.reviewStoreErrorMessage = message
                self.showBanner(message, kind: .warning)
                return
            }
            guard !Task.isCancelled, self.monitoringGeneration == generation,
                  let live = self.library(for: libraryID), live.rootIdentity == identity else { return }
            self.cleanReplacementResetState[libraryID] = .needsBaselineOnly
            guard restartMonitor, await self.changeMonitor.isMonitoring(libraryID: libraryID),
                  !Task.isCancelled, self.monitoringGeneration == generation,
                  self.blockedMismatchedRootByLibrary[libraryID] == nil,
                  let currentLib = self.library(for: libraryID), currentLib.rootIdentity == identity else { return }
            _ = await self.changeMonitor.startMonitoring(currentLib, baseline: nil)
        }
    }

    /// The old folder's agent edits must not appear beside files in its replacement.
    nonisolated static func resetReplacementQueue(_ queue: MCPReviewQueue, edits: AgentEditStore, for libraryID: UUID) throws {
        try edits.removeLibrary(libraryID)
        try queue.removeLibrary(libraryID)
        guard try queue.pendingRequests(forLibraryID: libraryID).isEmpty else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    // MARK: - M4 Data Presence Inspection

    func inspectM4LibraryDataPresence(for libraryID: UUID) -> M4LibraryDataPresence {
        if let inMemoryPresence = inMemoryM4LibraryDataPresence(for: libraryID) {
            return inMemoryPresence
        }
        return storePresenceProbe(for: libraryID)()
    }

    /// Capture only the stores so snapshot and load tasks can check them off the main actor.
    private func storePresenceProbe(for libraryID: UUID) -> @Sendable () -> M4LibraryDataPresence {
        { [privateNoteStore, sharedCommentStore, revisionReviewStore, editorDraftStore] in
            guard let revisionReviewStore else { return .unverifiable }
            do {
                let present = try privateNoteStore.hasRecords(forLibraryID: libraryID)
                    || sharedCommentStore.hasRecords(forLibraryID: libraryID)
                    || revisionReviewStore.hasRecords(forLibraryID: libraryID)
                    || editorDraftStore.hasRecords(forLibraryID: libraryID)
                return present ? .present : .none
            } catch {
                return .unverifiable
            }
        }
    }

    private func inMemoryM4LibraryDataPresence(for libraryID: UUID) -> M4LibraryDataPresence? {
        if sourceEditor.libraryRemovalBlocker(for: libraryID) != nil {
            return .present
        }

        if currentDocumentID?.libraryID == libraryID,
           documentReview.state.operations.hasInFlightOperations {
            return .present
        }

        return nil
    }

    private func earlyRootGuardDecision(
        for library: LibraryRecord,
        match: LibraryReconnectIdentityMatch,
        context: M4RootGuardContext
    ) -> M4RootGuardDecision? {
        switch match {
        case .matched(let verifiedIdentity):
            return .allowed(candidateIdentity: verifiedIdentity, didReplaceRoot: false)
        case .missing:
            return .missing(message: Self.missingRootMessage(for: library, context: context))
        case .mismatched(_, let actual):
            if context == .automaticSnapshot,
               offlineLibraryIDs.contains(library.id),
               blockedMismatchedRootByLibrary[library.id]?.fingerprint == .mismatched(actual) {
                return .alreadyBlocked
            }
            return nil
        case .unverifiable:
            if context == .automaticSnapshot,
               offlineLibraryIDs.contains(library.id),
               blockedMismatchedRootByLibrary[library.id]?.fingerprint == .unverifiable {
                return .alreadyBlocked
            }
            return nil
        }
    }

    private static func resolveRootGuardDecision(
        library: LibraryRecord,
        match: LibraryReconnectIdentityMatch,
        candidateIdentity: LibraryRootIdentity?,
        presence: M4LibraryDataPresence,
        context: M4RootGuardContext
    ) -> M4RootGuardDecision {
        let fingerprint: M4BlockedRootFingerprint
        switch match {
        case .matched(let verifiedIdentity):
            return .allowed(candidateIdentity: verifiedIdentity, didReplaceRoot: false)
        case .missing:
            return .missing(message: missingRootMessage(for: library, context: context))
        case .mismatched(_, let actual):
            fingerprint = .mismatched(actual)
        case .unverifiable:
            fingerprint = .unverifiable
        }

        guard let candidateIdentity else {
            return .blocked(fingerprint: fingerprint, message: blockedRootMessage(
                for: library, context: context, reason: .unverifiableRoot
            ))
        }

        switch presence {
        case .none:
            let didReplaceRoot: Bool
            if case .mismatched = match {
                didReplaceRoot = true
            } else {
                didReplaceRoot = false
            }
            return .allowed(
                candidateIdentity: candidateIdentity,
                didReplaceRoot: didReplaceRoot
            )

        case .present:
            let reason: M4BlockedRootReason = if case .mismatched = match {
                .mismatchedRoot
            } else {
                .unverifiableRoot
            }
            return .blocked(
                fingerprint: fingerprint,
                message: blockedRootMessage(for: library, context: context, reason: reason)
            )

        case .unverifiable:
            return .blocked(
                fingerprint: fingerprint,
                message: blockedRootMessage(for: library, context: context, reason: .unverifiableStore)
            )
        }
    }

    // MARK: - Calm, Actionable User Guidance

    private static func blockedRootMessage(
        for library: LibraryRecord,
        context: M4RootGuardContext,
        reason: M4BlockedRootReason
    ) -> String {
        let verb: String
        let folderSubject: String
        switch context {
        case .reconnect: verb = "Could not reconnect"
        case .automaticSnapshot: verb = "Paused"
        case .mcpGrant: verb = "Could not share"
        case .documentLoad: verb = "Could not open"
        }
        folderSubject = context == .reconnect ? "the selected folder" : "the folder at its saved path"
        let guidance = "Keep this library to preserve your data. Reconnect the original folder, or move the replacement outside the saved path and add it as its own library."

        let clause: String
        switch reason {
        case .mismatchedRoot:
            clause = "because \(folderSubject) is a different directory and this library has local notes, comments, review history, or unsaved changes."
        case .unverifiableRoot:
            clause = "because Neon Ink could not verify that \(folderSubject) is the original directory for its local notes, comments, review history, or unsaved changes."
        case .unverifiableStore:
            if context == .reconnect {
                clause = "to a different folder because its local review or recovery storage could not be verified."
            } else {
                clause = "because \(folderSubject) changed and its local review or recovery storage could not be verified."
            }
        }

        return "\(verb) “\(library.displayName)” \(clause) \(guidance)"
    }

    private static func missingRootMessage(
        for library: LibraryRecord,
        context: M4RootGuardContext
    ) -> String {
        switch context {
        case .reconnect:
            return "Selected folder is unavailable."
        case .automaticSnapshot:
            return "“\(library.displayName)” is offline because its folder is unavailable."
        case .mcpGrant:
            return "Could not share “\(library.displayName)” because its folder is currently unavailable. Reconnect the folder or remount its drive first."
        case .documentLoad:
            return "Could not open “\(library.displayName)” because its folder is currently unavailable. Reconnect the folder or remount its drive to continue."
        }
    }
}
