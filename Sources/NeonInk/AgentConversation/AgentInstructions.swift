import Foundation
import NeonInkCore
import NeonInkKit

/// The provider keeps its own system prompt and tools. Document names and
/// selections travel as user data, separately from the configured instructions.
enum AgentInstructions {
    /// Codex truncates individual context entries at 4,000 UTF-8 bytes.
    static func context(_ system: String) -> [String: [String: String]] {
        var result: [String: [String: String]] = [:]
        var chunk = ""
        for scalar in system.unicodeScalars {
            if chunk.utf8.count + scalar.utf8.count > 3900 {
                result[String(format: "neon_ink_%04d", result.count)] = ["kind": "application", "value": chunk]
                chunk = ""
            }
            chunk.unicodeScalars.append(scalar)
        }
        result[String(format: "neon_ink_%04d", result.count)] = ["kind": "application", "value": chunk]
        return result
    }

    static func input(_ request: String, document: DocumentID?, selection: String? = nil) throws -> String {
        var data = ["request": request]
        if let document {
            data["activeLibraryID"] = document.libraryID.uuidString
            data["activeDocument"] = document.relativePath
            data["selection"] = selection
        }
        return try String(decoding: JSONEncoder().encode(data), as: UTF8.self)
    }
}

struct AgentScope: Equatable {
    let port: Int
    let generation: Int
    let libraries: [UUID: MCPAccessLevel]

    @MainActor init?(_ store: AppStore) {
        let server = store.agentServer
        guard server.isServing else { return nil }
        port = server.port
        generation = server.generation
        libraries = Dictionary(uniqueKeysWithValues: store.agentReachableLibraries.filter { !$0.isSample }.map {
            ($0.id, store.mcpGrantStatus(for: $0.id).effectiveLevel)
        })
        guard !libraries.isEmpty else { return nil }
    }

    @MainActor func context(_ store: AppStore) -> DocumentID? {
        guard let id = store.currentDocumentID, libraries[id.libraryID] != nil,
              let library = store.library(for: id.libraryID),
              !SearchExclusions.isExcluded(relativePath: id.relativePath, in: library),
              let item = store.latestSnapshotsByLibrary[id.libraryID]?.documents[id], !item.item.isCloudOnly else { return nil }
        return id
    }
}
