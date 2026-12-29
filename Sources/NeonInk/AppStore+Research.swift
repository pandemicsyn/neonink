import Foundation
import NeonInkCore
import NeonInkKit

extension AppStore {
    func canUseExa(for id: UUID) -> Bool {
        researchService.eligible(for: id, search: false) && !offlineLibraryIDs.contains(id)
    }

    func canSearchExa(for id: UUID) -> Bool {
        researchService.eligible(for: id, search: true) && !offlineLibraryIDs.contains(id)
    }

    /// The saved choice survives an offline folder, but doesn't apply to a replacement at the same path.
    func allowsAgentSpending(in id: UUID) -> Bool {
        switch mcpGrantStatus(for: id) {
        case .active, .inactiveRootUnavailable:
            researchService.enabled(for: id) && researchService.agentsEnabled(for: id, sharingID: mcpSharingIDsByLibrary[id])
        case .off, .invalidatedRootMismatch:
            false
        }
    }

    var agentReachableLibraries: [LibraryRecord] {
        libraries.filter { mcpGrantStatus(for: $0.id).effectiveLevel != .off && !offlineLibraryIDs.contains($0.id) }
    }

    /// The original folder can come back in place. Reconnect Folder explicitly revokes access.
    var disconnectedSpendingCount: Int {
        libraries.count { library in
            allowsAgentSpending(in: library.id)
                && (offlineLibraryIDs.contains(library.id) || mcpGrantStatus(for: library.id).isBlocked)
        }
    }

    var agentSpendingNotice: String {
        let spending = agentReachableLibraries.filter { allowsAgentSpending(in: $0.id) }
        return AgentServicePresentation.spendingNotice(
            libraryNames: spending.map(\.displayName),
            disconnected: disconnectedSpendingCount,
            settingsUnreadable: researchService.storageFailed,
            limitReached: spending.contains { !researchService.eligible(for: $0.id, search: true) },
            serving: agentServer.isServing
        )
    }

    /// The saved permission stays on while the monthly limit pauses searches.
    func agentSpendingLimitReached(in id: UUID) -> Bool {
        allowsAgentSpending(in: id) && !researchService.eligible(for: id, search: true)
    }

    /// What connected agents can do right now, separate from what's saved for later.
    var agentSharingScope: AgentServicePresentation.SharingScope {
        AgentServicePresentation.sharingScope(
            libraries: libraries,
            grantStatuses: mcpGrantStatusesByLibrary,
            offlineLibraryIDs: offlineLibraryIDs,
            storeErrorMessage: mcpAccessStoreErrorMessage,
            serving: agentServer.isServing,
            spendingCount: agentReachableLibraries.count {
                allowsAgentSpending(in: $0.id) && !agentSpendingLimitReached(in: $0.id)
            }
        )
    }

    func makeResearchService() -> ExaResearchService {
        let file = persistence.fileURL
        let service = ExaResearchService(stateURL: file, keys: APIKeychain(service: "com.neonink.research.exa", label: "Neon Ink Exa API key", file: file), registeredRoot: { [weak self] id in
            self?.library(for: id)?.rootIdentity
        }, sharingID: { [mcpAccessStore] id in
            try? mcpAccessStore.sharingID(for: id)
        }) { [weak self] id, requester in
            guard let self, let library = library(for: id), !offlineLibraryIDs.contains(id),
                  let live = LibraryRootIdentity.capture(at: library.rootURL),
                  library.rootIdentity?.matches(live) != false else { return nil }
            if case .agent = requester {
                guard agentServer.enabled, agentServer.isRunning, !agentServer.isPaused, !agentServer.isStopping,
                      let authorized = try? mcpAccessStore.authorizeRead(libraryID: id),
                      authorized.rootIdentity?.matches(live) == true else { return nil }
            }
            return live
        }
        service.usage = usage
        return service
    }
}
