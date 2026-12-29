import Foundation
import NeonInkCore

enum MCPRevocationOutcome {
    case revoked(hadConfiguredGrant: Bool)
    case grantStoreInvalidFailClosed(MCPAccessError)
    case failed(Error)
}

extension AppStore {
    var agentReachableLibraries: [LibraryRecord] {
        libraries.filter { mcpGrantStatus(for: $0.id).effectiveLevel != .off && !offlineLibraryIDs.contains($0.id) }
    }

    var agentSharingScope: AgentServicePresentation.SharingScope {
        AgentServicePresentation.sharingScope(
            libraries: libraries, grantStatuses: mcpGrantStatusesByLibrary,
            offlineLibraryIDs: offlineLibraryIDs, storeErrorMessage: mcpAccessStoreErrorMessage,
            serving: agentServer.isServing
        )
    }
}

public extension AppStore {
    func mcpAccessLevel(for libraryID: UUID) -> MCPAccessLevel {
        mcpAccessLevelsByLibrary[libraryID] ?? .off
    }

    func mcpGrantStatus(for libraryID: UUID) -> MCPGrantStatus {
        mcpGrantStatusesByLibrary[libraryID] ?? .off
    }

    internal func libraryAgentAccess(for libraryID: UUID) -> AgentServicePresentation.LibraryAccess {
        AgentServicePresentation.libraryAccess(
            grantStatus: mcpGrantStatus(for: libraryID), isOffline: offlineLibraryIDs.contains(libraryID),
            storeErrorMessage: mcpAccessStoreErrorMessage,
            enabled: agentServer.enabled, isPaused: agentServer.isPaused, serving: agentServer.isServing
        )
    }

    func openSharingSettings(for libraryID: UUID) {
        refreshMCPAccessState()
        sharingEditorLibrary = library(for: libraryID)
    }

    /// Explicitly updates a library's MCP access level (`.off`, `.readOnly`, or `.readWrite`).
    ///
    /// - Setting `.off` always revokes access without blocking on root identity checks.
    /// - Non-`.off` grants verify the live directory at the library's saved root path against its
    ///   bound `LibraryRootIdentity`. When a different or unverifiable directory is mounted at the
    ///   same path and the library has M4 state (or unverifiable M4 storage), the grant fails
    ///   closed and preserves original data. Clean replacements (verified free of M4 state) clear
    ///   any stale loaded document/baseline state before re-binding.
    /// - Non-`.off` grants require `state.json` persistence to succeed first and verify that the
    ///   persisted library registration matches the intended in-memory `LibraryRecord` (root path,
    ///   display name, and exclusions) before writing `<stateDir>/MCP/access.json`.
    @discardableResult
    func setMCPAccessLevel(_ level: MCPAccessLevel, for libraryID: UUID, preview: LibraryAccessPreview? = nil, automaticReview: Bool? = nil) -> Bool {
        guard let targetIndex = libraries.firstIndex(where: { $0.id == libraryID }) else {
            return false
        }
        let targetLibrary = libraries[targetIndex]

        var didReplaceRoot = false
        let previousRootIdentity = targetLibrary.rootIdentity
        let previousLastDocumentPath = targetLibrary.lastDocumentPath
        let previousDocumentFolds = targetLibrary.documentFolds
        let previousBaseline = libraryBaselines[libraryID]
        var didMutateLibraryState = false

        if level != .off {
            guard targetLibrary.pendingReviewReset == nil else {
                showBanner("Agent access is unavailable until review history has been reset.", kind: .warning)
                return false
            }
            switch evaluateM4RootGuard(
                for: targetLibrary,
                candidateURL: targetLibrary.rootURL,
                context: .mcpGrant
            ) {
            case .allowed(let candidateIdentity, let replacedRoot):
                if let preview, !preview.matches(targetLibrary, liveIdentity: candidateIdentity) {
                    refreshMCPAccessState()
                    showBanner("The folder or exclusions for “\(targetLibrary.displayName)” changed. Check which files agents can access before sharing.", kind: .warning)
                    return false
                }
                didReplaceRoot = replacedRoot
                if replacedRoot {
                    libraries[targetIndex].rootIdentity = candidateIdentity
                    libraries[targetIndex].pendingReviewReset = .queueAndInbox
                    libraries[targetIndex].lastDocumentPath = nil
                    libraries[targetIndex].documentFolds = nil
                    libraryBaselines[libraryID] = nil
                    didMutateLibraryState = true
                } else if libraries[targetIndex].rootIdentity == nil {
                    libraries[targetIndex].rootIdentity = candidateIdentity
                    didMutateLibraryState = true
                }
            case .missing(let message):
                markLibraryOfflineForMissingRootSynchronously(libraryID: libraryID, message: message)
                return false
            case .alreadyBlocked:
                if let message = blockedMismatchedRootByLibrary[libraryID]?.message {
                    showBanner(message, kind: .warning)
                }
                scheduleStopMonitoringBlockedLibrary(for: libraryID)
                return false
            case .blocked(let fingerprint, let message):
                blockLibraryForMismatchedRootSynchronously(
                    libraryID: libraryID,
                    fingerprint: fingerprint,
                    message: message,
                    stopMonitoring: true
                )
                return false
            }

            do {
                try persistCurrentState()
            } catch {
                if didMutateLibraryState, let idx = libraries.firstIndex(where: { $0.id == libraryID }) {
                    libraries[idx].pendingReviewReset = targetLibrary.pendingReviewReset
                    libraries[idx].rootIdentity = previousRootIdentity
                    libraries[idx].lastDocumentPath = previousLastDocumentPath
                    libraries[idx].documentFolds = previousDocumentFolds
                    libraryBaselines[libraryID] = previousBaseline
                }
                refreshMCPAccessState()
                showBanner(
                    "Could not update agent access for “\(targetLibrary.displayName)” because library state could not be saved: \(error.localizedDescription)",
                    kind: .warning
                )
                return false
            }
        }

        let liveTargetLibrary = libraries.first(where: { $0.id == libraryID }) ?? targetLibrary

        do {
            // Finish purging the old queue before the new grant can accept submissions.
            if didReplaceRoot {
                try Self.resetReplacementQueue(
                    mcpReviewQueue, edits: AgentEditStore(stateURL: mcpAccessStore.stateURL), for: libraryID
                )
                // Requests accepted under the new grant must survive an interrupted Inbox reset.
                libraries[targetIndex].pendingReviewReset = .inboxOnly
                try persistCurrentState()
            }
            try mcpAccessStore.setAccessLevel(
                level,
                for: libraryID,
                matching: level == .off ? nil : liveTargetLibrary, automaticReview: automaticReview
            )
            if level == .off { try? researchService.setAgents(false, for: libraryID) }
            if level != .off {
                clearBlockedMismatchedRootState(for: libraryID)
            }
            if didReplaceRoot {
                clearStaleStateAfterCleanRootReplacement(for: libraryID, restartMonitor: true, queueAlreadyReset: true)
                try? persistCurrentState()
            }
            refreshMCPAccessState()
            if level == .off {
                showBanner("Turned off agent access for “\(liveTargetLibrary.displayName)”.", kind: .info)
            } else {
                showBanner(
                    "Agent access for “\(liveTargetLibrary.displayName)” set to \(level.displayName).",
                    kind: .info
                )
            }
            return true
        } catch {
            if didMutateLibraryState, let idx = libraries.firstIndex(where: { $0.id == libraryID }) {
                libraries[idx].pendingReviewReset = targetLibrary.pendingReviewReset
                libraries[idx].rootIdentity = previousRootIdentity
                libraries[idx].lastDocumentPath = previousLastDocumentPath
                libraries[idx].documentFolds = previousDocumentFolds
                libraryBaselines[libraryID] = previousBaseline
                try? persistCurrentState()
            }
            refreshMCPAccessState()
            if let accessError = error as? MCPAccessError,
               accessError == .invalidGrantState || accessError == .invalidState {
                mcpAccessStoreError = accessError
                mcpAccessStoreErrorMessage = accessError.localizedDescription
            }
            showBanner(
                "Could not update agent access for “\(liveTargetLibrary.displayName)”: \(error.localizedDescription)",
                kind: .warning
            )
            return false
        }
    }

    /// Resets the persisted MCP grant file to an empty fail-closed state (all libraries Off).
    @discardableResult
    func resetAllMCPAccessGrants() -> Bool {
        do {
            try mcpAccessStore.resetAllGrants()
            for library in libraries { try? researchService.setAgents(false, for: library.id) }
            mcpAccessStoreError = nil
            mcpAccessStoreErrorMessage = nil
            refreshMCPAccessState()
            if let remainingError = mcpAccessStoreError {
                showBanner(
                    "Cleared sharing file, but \(remainingError.localizedDescription) All libraries remain private.",
                    kind: .warning
                )
                return false
            }
            showBanner("Sharing settings reset. All libraries are private in Neon Ink.", kind: .info)
            return true
        } catch {
            mcpAccessStoreError = (error as? MCPAccessError) ?? .persistenceFailed
            mcpAccessStoreErrorMessage = error.localizedDescription
            showBanner("Could not reset sharing settings: \(error.localizedDescription)", kind: .warning)
            return false
        }
    }

    /// Refreshes cached UI grant levels and diagnostics from `MCPAccessStore`.
    func refreshMCPAccessState() {
        // Parsing a large workspace's state.json here would stall every library's launch scan.
        let registered = mcpAccessStore.stateURL == persistence.fileURL ? persistence.unchangedLibraries : nil
        let diagnostics = mcpAccessStore.diagnostics(for: libraries, registered: registered)
        automaticReviewLibraryIDs = diagnostics.automaticReviewLibraryIDs
        mcpSharingIDsByLibrary = diagnostics.sharingIDs
        mcpGrantStatusesByLibrary = diagnostics.statusByLibraryID
        mcpAccessLevelsByLibrary = diagnostics.statusByLibraryID.mapValues(\.effectiveLevel)
        mcpAccessStoreError = diagnostics.error
        mcpAccessStoreErrorMessage = diagnostics.error?.localizedDescription
        publishSharedCatalogIfChanged(libraries)
    }

    /// A private library change or a reading position save must never produce
    /// an observable event on the shared catalog subscription.
    internal func publishSharedCatalogIfChanged(_ records: [LibraryRecord]) {
        let visible = records.compactMap { library -> MCPSharedLibrarySummary? in
            guard let level = MCPWireAccessLevel(rawValue: mcpAccessLevel(for: library.id).wireValue) else {
                return nil
            }
            return MCPSharedLibrarySummary(
                libraryID: library.id, displayName: library.displayName, accessLevel: level
            )
        }
        guard visible != lastSharedCatalog else { return }
        lastSharedCatalog = visible
        agentServer.librariesChanged()
    }
}

extension AppStore {
    func prepareRevokeMCPAccess(for id: UUID) -> MCPRevocationOutcome {
        try? researchService.setAgents(false, for: id)
        do {
            let hadGrant = try mcpAccessStore.revokeAccess(for: id)
            return .revoked(hadConfiguredGrant: hadGrant)
        } catch let accessError as MCPAccessError where accessError == .invalidGrantState {
            return .grantStoreInvalidFailClosed(accessError)
        } catch {
            return .failed(error)
        }
    }
}
