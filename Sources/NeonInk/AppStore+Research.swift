import Foundation
import NeonInkCore
import NeonInkKit

extension AppStore {
    func canUseExa(for id: UUID) -> Bool {
        library(for: id)?.isSample == false && researchService.eligible(for: id, search: false) && !offlineLibraryIDs.contains(id)
    }

    func canSearchExa(for id: UUID) -> Bool {
        library(for: id)?.isSample == false && researchService.eligible(for: id, search: true) && !offlineLibraryIDs.contains(id)
    }

    func makeResearchService() -> ExaResearchService {
        let file = persistence.fileURL
        let service = ExaResearchService(stateURL: file, keys: APIKeychain(service: "com.neonink.research.exa", label: "Neon Ink Exa API key", file: file), registeredRoot: { [weak self] id in
            self?.personalLibraries.first { $0.id == id }?.rootIdentity
        }) { [weak self] id in
            guard let self, let library = library(for: id), !library.isSample, !offlineLibraryIDs.contains(id),
                  let live = LibraryRootIdentity.capture(at: library.rootURL),
                  library.rootIdentity?.matches(live) != false else { return nil }
            return live
        }
        service.usage = usage
        return service
    }
}
