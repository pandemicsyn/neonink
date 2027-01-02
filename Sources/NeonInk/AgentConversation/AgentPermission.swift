import Foundation

extension AgentConnection {
    private func decision(_ name: String, _ input: Object, allowed: @MainActor () -> Bool) async -> Bool {
        guard askLibraries == nil, document == nil, allowed(), !Task.isCancelled,
              let data = try? JSONSerialization.data(withJSONObject: input, options: [.prettyPrinted, .sortedKeys]) else { return false }
        guard data.count <= 32000 else {
            notice("Declined a request that was too large to display safely.")
            return false
        }
        waiting = true
        defer { waiting = false }
        let accepted = await approve(name, String(decoding: data, as: UTF8.self))
        return accepted && allowed() && !Task.isCancelled
    }

    func claudeRequest(_ event: Object, process: JSONLineProcess, allowed: @MainActor () -> Bool) async throws {
        guard let id = event["request_id"] as? String else { return }
        var response: Object = ["behavior": "deny", "message": "Permission denied."]
        if let request = event["request"] as? Object, request["subtype"] as? String == "can_use_tool",
           let name = request["tool_name"] as? String, let input = request["input"] as? Object,
           await decision(name, input, allowed: allowed) {
            response = ["behavior": "allow", "updatedInput": input]
        }
        try process.send(["type": "control_response", "response": [
            "subtype": "success", "request_id": id, "response": response
        ] as Object])
    }

    func codexDecision(_ method: String, _ params: Object, files: [Object]?, allowed: @MainActor () -> Bool) async -> Object? {
        switch method {
        case "item/commandExecution/requestApproval":
            return await ["decision": decision("Run command", params, allowed: allowed) ? "accept" : "decline"]
        case "item/fileChange/requestApproval":
            guard let files, !files.isEmpty, files.allSatisfy({ $0["path"] is String && $0["diff"] is String }) else {
                notice("Declined a file change because its details weren’t available.")
                return ["decision": "decline"]
            }
            var details = params
            details["changes"] = files
            return await ["decision": decision("Change files", details, allowed: allowed) ? "accept" : "decline"]
        case "item/permissions/requestApproval":
            let requested = params["permissions"] as? Object ?? [:]
            let accepted = await decision("Grant access for this turn", params, allowed: allowed)
            return ["permissions": accepted ? requested : Object(), "scope": "turn"]
        case "mcpServer/elicitation/request":
            guard params["mode"] as? String == "form", let schema = params["requestedSchema"] as? Object,
                  (schema["properties"] as? Object)?.isEmpty == true else {
                notice("Declined a tool request that needs a form or a browser.")
                return ["action": "decline"]
            }
            let name = params["serverName"] as? String ?? "Tool request"
            let accepted = await decision(name, params, allowed: allowed)
            return ["action": accepted ? "accept" : "decline", "content": Object()]
        default: return nil
        }
    }
}
