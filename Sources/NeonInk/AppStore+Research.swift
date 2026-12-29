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

    /// Explain a saved research permission next to the switch that controls it.
    func agentResearchDetail(for id: UUID) -> String {
        let saved = allowsAgentSpending(in: id)
        if saved && (offlineLibraryIDs.contains(id) || mcpGrantStatus(for: id).isBlocked) {
            return "Searches are paused while this folder is offline. Access resumes if the original folder returns. Reconnect Folder turns off agent access and spending."
        }
        guard mcpAccessLevel(for: id) != .off else {
            return "Share this library in Agents before allowing agents to search."
        }
        let effect = "Any connected agent can send note text to Exa and spend your credits without asking, even with Read Only access."
        guard saved else { return "If you turn this on, any connected agent can send note text to Exa and spend your credits without asking, even with Read Only access." }
        if !researchService.eligible(for: id, search: true) {
            return "Searches are paused because they would exceed this month’s limit. Your permission is saved."
        }
        guard agentServer.isServing else {
            return "Searches are paused until the agent server is running. Your permission is saved."
        }
        return effect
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
