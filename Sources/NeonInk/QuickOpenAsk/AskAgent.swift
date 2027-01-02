import Foundation
import NeonInkCore
import NeonInkKit

/// External agents also need an MCP grant. The built-in host reads through Writing grants.
struct AskAgentScope: Equatable {
    let revision: UUID?
    let roots: [UUID: RouterLibrary]
    let server: AgentScope?
    let libraries: [String: String]

    @MainActor init?(_ store: AppStore) {
        guard let config = store.utilityConfiguration else { return nil }
        let router = config.choice.kind == .openRouter
        let server = router ? nil : AgentScope(store)
        guard router ? config.choice.model?.supportsTools != false : server != nil else { return nil }
        self.server = server
        revision = router ? store.suggestionService.keyRevision : nil
        let candidates = server.map { Set($0.libraries.keys) } ?? config.libraryIDs
        roots = Dictionary(uniqueKeysWithValues: candidates.compactMap { id in
            guard config.libraryIDs.contains(id), store.suggestionService.allowsUtility(in: id), let root = RouterLibrary(store, id) else { return nil }
            return (id, root)
        })
        libraries = Dictionary(uniqueKeysWithValues: roots.keys.map { ($0.uuidString, store.libraryLabel(for: $0)) })
        guard !libraries.isEmpty else { return nil }
    }

    var ids: Set<UUID> { Set(libraries.keys.compactMap(UUID.init(uuidString:))) }

    @MainActor func context(_ store: AppStore) -> DocumentID? {
        guard let id = store.currentDocumentID, ids.contains(id.libraryID), store.allowsUtility(for: id),
              let item = store.latestSnapshotsByLibrary[id.libraryID]?.documents[id], !item.item.isCloudOnly else { return nil }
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
