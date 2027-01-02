import Foundation

/// The host owns authentication, HTTP policy, usage metering and cancellation.
/// Exchange receives a chat/completions body and returns a successful response body.
public struct OpenRouter: Sendable {
    public typealias Exchange = @Sendable (Data) async throws -> Data
    let model: String
    let preferSpeed: Bool
    let exchange: Exchange

    public init(model: String, preferSpeed: Bool = false, exchange: @escaping Exchange) {
        self.preferSpeed = preferSpeed
        self.model = model
        self.exchange = exchange
    }

    func request(history: [Data], operations: [Operation], final: Bool) throws -> Data {
        let tools: [[String: Any]] = operations.map { op in
            let fields = Dictionary(uniqueKeysWithValues: op.fields.map { ($0, ["type": "string"]) })
            let schema: [String: Any] = ["type": "object", "properties": fields, "additionalProperties": false, "required": op.fields]
            let function: [String: Any] = ["name": op.rawValue, "description": op.purpose, "parameters": schema]
            return ["type": "function", "function": function]
        }
        let messages = try history.map { try JSONSerialization.jsonObject(with: $0) }
        var provider: [String: Any] = ["data_collection": "deny", "require_parameters": true]
        if preferSpeed { provider["sort"] = "latency" }
        var body: [String: Any] = ["model": model, "messages": messages, "tools": tools, "provider": provider, "max_tokens": 4096]
        if final { body["tool_choice"] = "none" }
        return try JSONSerialization.data(withJSONObject: body)
    }

    struct Reply {
        let message: Data
        let calls: [Call]
        let text: String?

        init(_ data: Data) throws {
            typealias Object = [String: Any]
            guard let body = try JSONSerialization.jsonObject(with: data) as? Object, body["error"] == nil,
                  let choice = (body["choices"] as? [Object])?.first, choice["error"] == nil,
                  let message = choice["message"] as? Object, message["role"] as? String == "assistant",
                  let reason = choice["finish_reason"] as? String else { throw AgentError.invalidResponse }
            // Replay the assistant message, including provider-specific reasoning details.
            self.message = try JSONSerialization.data(withJSONObject: message)
            calls = try JSONDecoder().decode(Assistant.self, from: self.message).tool_calls ?? []
            text = message["content"] as? String
            guard calls.isEmpty ? (reason == "stop" && text?.contains(where: { !$0.isWhitespace }) == true) : reason == "tool_calls"
            else { throw AgentError.invalidResponse }
        }
    }

    private struct Assistant: Decodable {
        let tool_calls: [Call]?
    }

    struct Call: Decodable {
        struct Function: Decodable {
            let name: String
            let arguments: String
        }

        let id: String
        let type: String
        let function: Function
    }
}
