import Foundation
import NeonInkCore

enum MCPRevocationOutcome {
    case revoked(hadConfiguredGrant: Bool)
    case grantStoreInvalidFailClosed(MCPAccessError)
    case failed(Error)
}

public extension AppStore {
    func mcpAccessLevel(for libraryID: UUID) -> MCPAccessLevel {
        mcpAccessLevelsByLibrary[libraryID] ?? .off
    }

    func mcpGrantStatus(for libraryID: UUID) -> MCPGrantStatus {
        mcpGrantStatusesByLibrary[libraryID] ?? .off
    }

    func openSharingSettings(for libraryID: UUID) {
        pendingExclusionsEditorLibraryID = nil
        refreshMCPAccessState()
        sharingEditorLibrary = library(for: libraryID)
    }

    /// Explicitly updates a library's MCP access level (`.off`, `.readOnly`, or `.readWrite`).
    ///
    /// Non-`.off` grants require `state.json` persistence to succeed first and verify that the
    /// persisted library registration matches the intended in-memory `LibraryRecord` (root path,
    /// display name, and exclusions) before writing `<stateDir>/MCP/access.json`.
    @discardableResult
    func setMCPAccessLevel(_ level: MCPAccessLevel, for libraryID: UUID) -> Bool {
        guard let targetLibrary = library(for: libraryID) else {
            return false
        }

        if level != .off {
            do {
                try persistCurrentState()
            } catch {
                refreshMCPAccessState()
                showBanner(
                    "Could not update agent access for “\(targetLibrary.displayName)” because library state could not be saved: \(error.localizedDescription)",
                    kind: .warning
                )
                return false
            }
        }

        do {
            try mcpAccessStore.setAccessLevel(
                level,
                for: libraryID,
                matching: level == .off ? nil : targetLibrary
            )
            refreshMCPAccessState()
            if level == .off {
                showBanner("Turned off agent access for “\(targetLibrary.displayName)”.", kind: .info)
            } else {
                showBanner(
                    "Agent access for “\(targetLibrary.displayName)” set to \(level.displayName).",
                    kind: .info
                )
            }
            return true
        } catch {
            refreshMCPAccessState()
            if let accessError = error as? MCPAccessError,
               accessError == .invalidGrantState || accessError == .invalidState {
                mcpAccessStoreError = accessError
                mcpAccessStoreErrorMessage = accessError.localizedDescription
            }
            showBanner(
                "Could not update agent access for “\(targetLibrary.displayName)”: \(error.localizedDescription)",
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
            showBanner("Reset agent access settings. All libraries are now private.", kind: .info)
            return true
        } catch {
            mcpAccessStoreError = (error as? MCPAccessError) ?? .persistenceFailed
            mcpAccessStoreErrorMessage = error.localizedDescription
            showBanner("Could not reset agent access settings: \(error.localizedDescription)", kind: .warning)
            return false
        }
    }

    /// Refreshes cached UI grant levels and diagnostics from `MCPAccessStore`.
    func refreshMCPAccessState() {
        let diagnostics = mcpAccessStore.diagnostics(for: libraries)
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
