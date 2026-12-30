import Foundation
import NeonInkKit

enum WritingAccountStatus: Equatable, Sendable {
    case checking, missing, signedOut, otherAccount, unconfirmedPlan, unsupported, unknown
    case ready(models: [String])

    var title: String {
        switch self {
        case .ready: "Signed in"
        case .checking: "Checking…"
        case .missing: "Not found"
        case .otherAccount: "Switch account"
        case .unconfirmedPlan: "Plan unconfirmed"
        case .signedOut: "Signed out"
        case .unknown: "Status unknown"
        case .unsupported: "Signed in, no supported models"
        }
    }

    func tools(_ kind: SuggestionServiceKind) -> [String] {
        guard case .ready(let models) = self else { return [] }
        return WritingChoice.options(kind).filter(models.contains)
    }
}

extension CommandLineTool {
    static func writingTool(_ kind: SuggestionServiceKind) -> Self? {
        switch kind {
        case .claude: Self(command: "claude", title: "Claude Code")
        case .codex: Self(command: "codex", title: "Codex")
        case .openRouter: nil
        }
    }
}

/// Only account and model metadata. Preparing a writing provider would also start a conversation.
enum WritingAccountProbe {
    static func check(_ kind: SuggestionServiceKind) async -> WritingAccountStatus {
        await check(kind, tool: nil, timeout: .seconds(10))
    }

    static func check(_ kind: SuggestionServiceKind, tool: CommandLineTool?, timeout: Duration, agentSettings: Bool = false) async -> WritingAccountStatus {
        do {
            try Task.checkCancellation()
            return try await answer(within: timeout) {
                guard kind != .openRouter, let tool = tool ?? CommandLineTool.writingTool(kind) else { return .unknown }
                try Task.checkCancellation()
                // Claude treats --setting-sources as a global option, before the auth subcommand.
                let claudeArguments = ["--setting-sources", agentSettings ? "user" : "", "auth", "status"]
                let process = try tool.start(kind == .claude ? claudeArguments : ["app-server"])
                defer { process.stop() }
                if kind == .claude { return try await claude(process) }
                return try await codex(process)
            }
        } catch SuggestionError.notInstalled { return .missing } catch { return .unknown }
    }

    private struct ClaudeAccount: Decodable {
        let loggedIn: Bool
        let authMethod: String?
        let apiProvider: String?
        let subscriptionType: String?
        let apiKeySource: String?
    }

    /// Claude prints a single pretty-printed JSON object and exits with 1 when signed out.
    private static func claude(_ process: JSONLineProcess) async throws -> WritingAccountStatus {
        var data = Data()
        for await line in process.lines {
            try Task.checkCancellation()
            guard data.count + line.count < 65536 else { return .unknown }
            data.append(line)
            data.append(10)
        }
        while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        let account = try JSONDecoder().decode(ClaudeAccount.self, from: data)
        guard account.loggedIn else { return process.exitStatus == 1 || process.exitStatus == 0 ? .signedOut : .unknown }
        guard process.exitStatus == 0, let method = account.authMethod else { return .unknown }
        guard method == "claude.ai" else {
            return ["api_key", "api_key_helper", "third_party", "oauth_token"].contains(method) ? .otherAccount : .unknown
        }
        guard let provider = account.apiProvider else { return .unknown }
        guard provider == "firstParty", account.apiKeySource == nil || account.apiKeySource == "none" else { return .otherAccount }
        guard let plan = account.subscriptionType, ["pro", "max", "team", "enterprise"].contains(plan.lowercased()) else { return .unconfirmedPlan }
        return .ready(models: WritingChoice.options(.claude))
    }

    /// Compare the sign-in and workspace metadata Codex supplies in memory
    /// only. Never log or persist these values.
    struct CodexAccount: Decodable, Sendable, Equatable {
        struct Details: Decodable, Sendable, Equatable {
            let type: String
            let email: String?
            let planType: String?
            let workspaceName: String?
        }

        let account: Details?
        let userID: String?

        // Only an explicit null means signed out. A missing field could be a protocol change.
        enum CodingKeys: String, CodingKey { case account, userID = "userId" }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            account = try values.decode(Details?.self, forKey: .account)
            userID = try values.decodeIfPresent(String.self, forKey: .userID)
        }
    }

    private struct Models: Decodable {
        struct Model: Decodable {
            let model: String
            let hidden: Bool?
        }

        let data: [Model]
        let nextCursor: String?
    }

    /// A running app-server can keep reporting an old sign-in after the user
    /// signs out in Terminal. A fresh process sees the current account.
    static func currentCodexAccount(using tool: CommandLineTool) async throws -> CodexAccount {
        try Task.checkCancellation()
        let process = try tool.start(["app-server"])
        defer { process.stop() }
        return try await codexAccount(process)
    }

    private static func codexAccount(_ process: JSONLineProcess) async throws -> CodexAccount {
        struct Initialized: Decodable {}
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let _: Initialized = try await call(process, 1, "initialize", ["clientInfo": ["name": "neon_ink", "title": "Neon Ink", "version": version]])
        try process.send(["method": "initialized"])
        return try await call(process, 2, "account/read", ["refreshToken": false])
    }

    private static func codex(_ process: JSONLineProcess) async throws -> WritingAccountStatus {
        let result = try await codexAccount(process)
        guard let account = result.account else { return .signedOut }
        guard account.type == "chatgpt" else { return .otherAccount }

        var available = Set<String>()
        var cursors = Set<String>()
        var params: [String: Any] = ["includeHidden": false]
        repeat {
            let page: Models = try await call(process, 3 + cursors.count, "model/list", params)
            for model in page.data where model.hidden != true { available.insert(model.model) }
            guard let next = page.nextCursor else { break }
            guard cursors.insert(next).inserted else { return .unknown }
            params["cursor"] = next
        } while true
        let choices = WritingChoice.options(.codex).filter(available.contains)
        return choices.isEmpty ? .unsupported : .ready(models: choices)
    }

    private struct Message: Decodable {
        let method: String?
        let id: Int?
    }

    private struct Response<Value: Decodable>: Decodable { let result: Value }

    private static func call<Value: Decodable>(_ process: JSONLineProcess, _ id: Int, _ method: String, _ params: [String: Any]) async throws -> Value {
        try Task.checkCancellation()
        try process.send(["id": id, "method": method, "params": params])
        for await line in process.lines {
            try Task.checkCancellation()
            guard let message = try? JSONDecoder().decode(Message.self, from: line),
                  message.method == nil, message.id == id else { continue }
            guard let response = try? JSONDecoder().decode(Response<Value>.self, from: line) else { throw SuggestionError.unavailable }
            return response.result
        }
        throw SuggestionError.unavailable
    }
}
