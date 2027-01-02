import Foundation
import NeonInkKit

/// Codex's regular read-only sandbox still advertises built-in tools. In an
/// isolated thread the only functions come from our scoped stdio helper.
@MainActor
final class AskToolBridge {
    typealias Object = [String: Any]
    private let process: JSONLineProcess
    private var sequence = 0
    private var names = Set<String>()

    init(helper: URL, arguments: [String]) throws {
        process = try JSONLineProcess(executable: helper, arguments: arguments, environment: [:],
                                      folder: FileManager.default.temporaryDirectory)
    }

    func stop() { process.stop() }

    private func request(_ method: String, params: Object) async throws -> Object {
        sequence += 1
        try process.send(["jsonrpc": "2.0", "id": sequence, "method": method, "params": params])
        for await line in process.lines {
            try Task.checkCancellation()
            guard let response = try JSONSerialization.jsonObject(with: line) as? Object,
                  response["id"] as? Int == sequence, let result = response["result"] as? Object else {
                throw SuggestionError.unavailable
            }
            return result
        }
        throw SuggestionError.unavailable
    }

    func tools() async throws -> [Object] {
        let list = try await request("tools/list", params: [:])
        guard let tools = list["tools"] as? [Object], !tools.isEmpty else { throw SuggestionError.unavailable }
        return try tools.map { tool in
            guard let name = tool["name"] as? String, let schema = tool["inputSchema"] as? Object,
                  let description = tool["description"] as? String else { throw SuggestionError.unavailable }
            names.insert(name)
            return ["type": "function", "name": name, "description": description, "inputSchema": schema]
        }
    }

    func call(_ params: Object, allowed: @MainActor () -> Bool, progress: (String) -> Void) async throws -> Object {
        guard allowed(), !Task.isCancelled, let name = params["tool"] as? String, names.contains(name),
              let arguments = params["arguments"] as? Object else { throw SuggestionError.unavailable }
        progress(name)
        let result = try await request("tools/call", params: ["name": name, "arguments": arguments])
        guard allowed(), !Task.isCancelled, let content = result["content"] as? [Object] else { throw CancellationError() }
        let items = content.compactMap { item -> [String: String]? in
            guard let text = item["text"] as? String else { return nil }
            return ["type": "inputText", "text": text]
        }
        return ["success": result["isError"] as? Bool != true, "contentItems": items]
    }
}
