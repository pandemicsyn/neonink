import Foundation
import NeonInkCore
import NeonInkKit

/// Neither a Writing grant nor an MCP grant alone authorizes autonomous reading.
struct AskAgentScope: Equatable {
    let server: AgentScope
    let libraries: [String: String]

    @MainActor init?(_ store: AppStore) {
        guard let config = store.utilityConfiguration, config.choice.kind != .openRouter,
              let server = AgentScope(store) else { return nil }
        self.server = server
        libraries = Dictionary(uniqueKeysWithValues: server.libraries.keys.compactMap { id -> (String, String)? in
            guard config.libraryIDs.contains(id), store.suggestionService.allowsUtility(in: id),
                  !store.offlineLibraryIDs.contains(id), let library = store.library(for: id),
                  library.pendingReviewReset == nil, library.pendingCollectionIndex == nil else { return nil }
            return (id.uuidString, store.libraryLabel(for: id))
        })
        guard !libraries.isEmpty else { return nil }
    }

    var ids: Set<UUID> { Set(libraries.keys.compactMap(UUID.init(uuidString:))) }

    @MainActor func context(_ store: AppStore) -> DocumentID? {
        guard let id = server.context(store), ids.contains(id.libraryID) else { return nil }
        return id
    }

    @MainActor func input(_ question: String, store: AppStore) throws -> String {
        var data: [String: Any] = ["request": question, "libraries": libraries]
        if let id = context(store) {
            data["activeLibraryID"] = id.libraryID.uuidString
            data["activeDocument"] = id.relativePath
        }
        return try String(decoding: JSONSerialization.data(withJSONObject: data), as: UTF8.self)
    }
}

struct AskAgentReply: Decodable {
    struct Source: Decodable {
        let library_id: UUID
        let path: String
        let quote: String
    }

    let answer: String
    let sources: [Source]

    static func parse(_ text: String) throws -> Self {
        var json = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if json.hasPrefix("```"), json.hasSuffix("```"), let newline = json.firstIndex(of: "\n") {
            json = String(json[newline...].dropLast(3))
        }
        guard let reply = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)),
              !reply.answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              reply.sources.count <= 32 else { throw UtilityRequest.Failure.response }
        return reply
    }
}
