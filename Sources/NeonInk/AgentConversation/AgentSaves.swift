import Foundation
import NeonInkCore

/// Only a successful write result from the configured Neon Ink bridge can
/// finish a voice edit without an active-note replacement.
struct AgentSaves {
    typealias Object = [String: Any]
    private var pending = Set<String>()
    private(set) var paths: [String] = []

    private func isWrite(_ tool: String) -> Bool {
        switch MCPToolName(rawValue: tool) {
        case .createDocument, .moveDocument, .replaceReport, .updateSection: true
        default: false
        }
    }

    mutating func codex(_ item: Object) {
        guard item["type"] as? String == "mcpToolCall", item["server"] as? String == "neonink_mac",
              item["status"] as? String == "completed", let tool = item["tool"] as? String, isWrite(tool),
              let result = item["result"] as? Object, result["isError"] as? Bool != true else { return }
        record(result["content"])
    }

    mutating func claudeCall(_ part: Object) {
        let prefix = "mcp__neonink_mac__"
        guard part["type"] as? String == "tool_use", let id = part["id"] as? String,
              let name = part["name"] as? String, name.hasPrefix(prefix), isWrite(String(name.dropFirst(prefix.count))) else { return }
        pending.insert(id)
    }

    mutating func claudeResult(_ event: Object) {
        for part in (event["message"] as? Object)?["content"] as? [Object] ?? [] {
            guard part["type"] as? String == "tool_result", let id = part["tool_use_id"] as? String,
                  pending.remove(id) != nil, part["is_error"] as? Bool != true else { continue }
            record(part["content"])
        }
    }

    private struct Receipt: Decodable {
        let applied: Bool
        let preview: Bool
        let path: String
        let destination_path: String?
        let resulting_revision: String
    }

    private mutating func record(_ content: Any?) {
        let text = content as? String ?? (content as? [Object])?.first?["text"] as? String
        guard let text, let receipt = try? JSONDecoder().decode(Receipt.self, from: Data(text.utf8)),
              receipt.applied, !receipt.preview, !receipt.resulting_revision.isEmpty else { return }
        let path = receipt.destination_path ?? receipt.path
        if !path.isEmpty, !paths.contains(path) { paths.append(path) }
    }
}
