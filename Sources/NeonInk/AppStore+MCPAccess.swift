import Foundation
import NeonInkCore

public extension AppStore {
    func mcpAccessLevel(for libraryID: UUID) -> MCPAccessLevel {
        mcpAccessLevelsByLibrary[libraryID] ?? .off
    }

    func mcpGrantStatus(for libraryID: UUID) -> MCPGrantStatus {
        mcpGrantStatusesByLibrary[libraryID] ?? .off
    }

    func openSharingSettings(for libraryID: UUID) {
        refreshMCPAccessState()
        sharingEditorLibrary = library(for: libraryID)
    }

    /// Explicitly updates a library's MCP access level (`.off`, `.readOnly`, or `.readWrite`).
    ///
    /// Persists `state.json` first so grants always bind to the real persisted registered library,
    /// then updates `<stateDir>/MCP/access.json` atomically.
    @discardableResult
    func setMCPAccessLevel(_ level: MCPAccessLevel, for libraryID: UUID) -> Bool {
        guard let targetLibrary = library(for: libraryID) else {
            return false
        }

        if level != .off {
            saveImmediately()
        }

        do {
            try mcpAccessStore.setAccessLevel(level, for: libraryID)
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
            mcpAccessStoreErrorMessage = nil
            refreshMCPAccessState()
            showBanner("Reset agent access settings. All libraries are now private.", kind: .info)
            return true
        } catch {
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
        mcpAccessStoreErrorMessage = diagnostics.error?.localizedDescription
    }

    internal func revokeMCPAccessOnLibraryRemoval(id: UUID) {
        if sharingEditorLibrary?.id == id {
            sharingEditorLibrary = nil
        }
        mcpAccessLevelsByLibrary[id] = nil
        mcpGrantStatusesByLibrary[id] = nil
        do {
            try mcpAccessStore.revokeAccess(for: id)
        } catch {
            mcpAccessStoreErrorMessage = error.localizedDescription
            showBanner("Could not clear agent access for removed library: \(error.localizedDescription)", kind: .warning)
        }
        refreshMCPAccessState()
    }

    @discardableResult
    internal func revokeMCPAccessOnLibraryReconnect(id: UUID) -> Bool {
        let liveConfigured = mcpAccessStore.diagnostics(for: libraries).statusByLibraryID[id]?.configuredLevel ?? .off
        let hadConfiguredGrant = (liveConfigured != .off) || (mcpGrantStatus(for: id).configuredLevel != .off)
        mcpAccessLevelsByLibrary[id] = .off
        mcpGrantStatusesByLibrary[id] = .off
        do {
            try mcpAccessStore.revokeAccess(for: id)
        } catch {
            mcpAccessStoreErrorMessage = error.localizedDescription
            showBanner("Could not clear agent access during reconnect: \(error.localizedDescription)", kind: .warning)
        }
        return hadConfiguredGrant
    }
}
