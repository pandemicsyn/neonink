import Foundation
import NeonInkKit
import Synchronization

/// Asks the Codex someone already installed and signed in to. Neon Ink never sees the sign-in.
/// One background server answers, with a fresh, unsaved thread for each request.
actor CodexSuggestions: SuggestionProvider, VoiceEditProvider, UtilityProvider {
    private let model: String
    private static let modelProvider = "openai"

    private let tool: CommandLineTool
    private let timeout: Duration
    private let idleLimit: Duration
    private var server: JSONLineProcess?
    private var connection: Task<[String], any Error>?
    /// Counts disconnections, so work begun before one can’t start or stop what comes after it.
    private var disconnections = 0
    /// A thread waiting for the next request.
    private var spare: Task<String, any Error>?
    private var expiry: Task<Void, Never>?
    private var nextID = 0
    private var calls: [Int: CheckedContinuation<Data, any Error>] = [:]
    private var turns: [String: Turn] = [:]

    private struct Turn {
        let meter = RequestMeter.current
        var id: String?
        var text = ""
        /// The answer can arrive before anything is waiting for it.
        var result: Result<String, any Error>?
        var continuation: CheckedContinuation<String, any Error>?
    }

    /// Set the moment a request is cancelled, without waiting for a turn on the actor.
    private final class Cancellation: Sendable {
        let flag = Mutex(false)
        var isSet: Bool { flag.withLock { $0 } }
        func set() { flag.withLock { $0 = true } }
    }

    init(model: String = "gpt-6-luna", tool: CommandLineTool = CommandLineTool(command: "codex", title: "Codex"),
         timeout: Duration = .seconds(15), idleLimit: Duration = .seconds(120)) {
        self.model = model
        self.tool = tool
        self.timeout = timeout
        self.idleLimit = idleLimit
    }

    // MARK: - Provider

    func prepare() async {
        extendLife()
        _ = try? await spareThread().value
    }

    func reply(to request: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        extendLife()
        return try await answer(within: timeout) { try await self.ask(SuggestionPrompt.user(request), on: self.takeThread(), allowed: allowed) }
    }

    func edit(_ prompt: String, system: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        try await complete(prompt, system: system, within: .seconds(60), allowed: allowed)
    }

    func complete(_ prompt: String, system: String, within timeout: Duration, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard await allowed() else { throw CancellationError() }
        try Task.checkCancellation()
        activeCompletions += 1
        expiry?.cancel()
        defer {
            activeCompletions -= 1
            extendLife()
        }
        return try await answer(within: timeout) {
            try await self.ask(prompt, on: self.startThread(system: system, allowed: allowed), allowed: allowed)
        }
    }

    /// Someone may have signed in or installed Codex since getting ready failed, so that failure gets one more try.
    private func takeThread() async throws -> String {
        let prepared = spare
        spare = nil
        if let thread = try? await prepared?.value { return thread }
        try Task.checkCancellation()
        let fresh = spareThread()
        spare = nil
        return try await fresh.value
    }

    private func ask(_ prompt: String, on thread: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        let cancellation = Cancellation()
        defer {
            turns[thread] = nil
            // Codex keeps a loaded thread in memory until nobody is listening.
            _ = try? send("thread/unsubscribe", ["threadId": thread])
        }
        return try await withTaskCancellationHandler {
            // The waiting thread can outlive the ChatGPT sign-in that created it.
            try await checkAccount()
            guard await allowed() else { throw CancellationError() }
            try Task.checkCancellation()
            turns[thread] = Turn()
            let begun: Begun = try await call("turn/start", [
                "threadId": thread, "effort": "low", "input": [["type": "text", "text": prompt]]
            ], cancellation)
            guard let turn = turns[thread] else { throw SuggestionError.unavailable }
            if let result = turn.result {
                if case .failure = result { interrupt(thread, begun.turn.id) }
                return try result.get()
            }
            turns[thread]?.id = begun.turn.id
            return try await withCheckedThrowingContinuation { turns[thread]?.continuation = $0 }
        } onCancel: {
            cancellation.set()
            Task { await self.finish(thread, .failure(CancellationError())) }
        }
    }

    func stop() async {
        expiry?.cancel()
        disconnect(SuggestionError.unavailable)
    }

    private var activeCompletions = 0

    private func extendLife() {
        guard activeCompletions == 0 else { return }
        expiry?.cancel()
        expiry = Task { [weak self, idleLimit] in
            do { try await Task.sleep(for: idleLimit) } catch { return }
            await self?.stop()
        }
    }

    // MARK: - Threads

    private struct Started: Decodable {
        struct Thread: Decodable { let id: String }
        let thread: Thread
        let modelProvider: String
    }

    private struct Begun: Decodable {
        struct Turn: Decodable { let id: String }
        let turn: Turn
    }

    private func spareThread() -> Task<String, any Error> {
        if let spare { return spare }
        let epoch = disconnections
        let task = Task {
            guard epoch == disconnections else { throw SuggestionError.unavailable }
            return try await startThread()
        }
        spare = task
        return task
    }

    private func startThread(system: String? = nil, allowed: @MainActor () -> Bool = { true }) async throws -> String {
        let servers = try await connect().value
        // Unlike the built-in autocomplete prompt, custom instructions can contain private text.
        if system != nil { try await checkAccount() }
        let off = ["shell_tool", "unified_exec", "apps", "plugins", "multi_agent", "image_generation", "hooks", "memories", "skills", "goals"]
        var config: [String: Any] = [
            "project_doc_max_bytes": 0, "web_search": "disabled",
            "include_environment_context": false, "include_permissions_instructions": false,
            "include_apps_instructions": false, "include_collaboration_mode_instructions": false,
            // An empty list keeps the servers in someone’s own settings. Each has to be turned off by name.
            "mcp_servers": Dictionary(uniqueKeysWithValues: servers.map { ($0, ["enabled": false]) })
        ]
        for name in off { config["features.\(name)"] = false }
        guard await allowed() else { throw CancellationError() }
        try Task.checkCancellation()
        let started: Started = try await call("thread/start", [
            "model": model, "modelProvider": Self.modelProvider, "ephemeral": true, "sandbox": "read-only", "approvalPolicy": "never",
            "baseInstructions": system ?? SuggestionPrompt.system, "developerInstructions": "", "config": config
        ])
        // Settings says who receives the text, so a setup that sends it elsewhere can’t be used.
        guard started.modelProvider == Self.modelProvider else {
            // Start over next time, in case the setup has changed.
            disconnect(SuggestionError.notChatGPT)
            throw SuggestionError.notChatGPT
        }
        return started.thread.id
    }

    private func finish(_ thread: String, _ result: Result<String, any Error>, interrupting: Bool = true) {
        guard let turn = turns[thread], turn.result == nil else { return }
        guard let continuation = turn.continuation else {
            turns[thread]?.result = result
            return
        }
        turns[thread] = nil
        if interrupting, case .failure = result, let id = turn.id { interrupt(thread, id) }
        continuation.resume(with: result)
    }

    private func interrupt(_ thread: String, _ turn: String) {
        _ = try? send("turn/interrupt", ["threadId": thread, "turnId": turn])
    }

    // MARK: - Connection

    private struct Settings: Decodable {
        struct Config: Decodable {
            struct Server: Decodable {}
            let mcp_servers: [String: Server]?
        }

        let config: Config
    }

    /// Returns the names of the reader’s own MCP servers, which every thread turns off.
    private func connect() -> Task<[String], any Error> {
        if let connection { return connection }
        let epoch = disconnections
        let task = Task {
            guard epoch == disconnections else { throw SuggestionError.unavailable }
            do { return try await openConnection() } catch {
                // The caller still holds the thread this was for, so it hears about the failure.
                // Another connection may have replaced this one already.
                if epoch == disconnections { disconnect(error, keepingSpare: true) }
                throw error
            }
        }
        connection = task
        return task
    }

    private func openConnection() async throws -> [String] {
        let process = try tool.start(["app-server"])
        server = process
        Task { [weak self] in
            for await line in process.lines { await self?.receive(line) }
            await self?.ended(process)
        }
        struct Ignored: Decodable {}
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
        let _: Ignored = try await call("initialize", ["clientInfo": ["name": "neon_ink", "title": "Neon Ink", "version": version]])
        try process.send(["method": "initialized"])
        try await checkAccount(newConnection: true)
        let settings: Settings = try await call("config/read", ["includeLayers": false, "excludeOrigins": true])
        return (settings.config.mcp_servers ?? [:]).keys.sorted()
    }

    private func checkAccount(newConnection: Bool = false) async throws {
        let epoch = disconnections
        let running: WritingAccountProbe.CodexAccount = try await call("account/read", ["refreshToken": false])
        // Check the actual conversation server and the sign-in a new process
        // sees. The second process never receives a thread or note text.
        let current = newConnection ? running : try await WritingAccountProbe.currentCodexAccount(using: tool)
        try Task.checkCancellation()
        guard epoch == disconnections else { throw SuggestionError.unavailable }
        let problem: SuggestionError
        if let active = running.account, let latest = current.account {
            if active.type != "chatgpt" || latest.type != "chatgpt" {
                problem = .notChatGPT
            } else if running != current {
                problem = .chatGPTAccountChanged
            } else { return }
        } else {
            problem = .signedOut(tool.title)
        }
        // Retry with a fresh server after the person signs back in.
        disconnect(problem)
        throw problem
    }

    private func ended(_ process: JSONLineProcess) {
        if server === process { disconnect(SuggestionError.unavailable) }
    }

    private func disconnect(_ error: any Error, keepingSpare: Bool = false) {
        disconnections += 1
        server?.stop()
        server = nil
        connection = nil
        if !keepingSpare { spare = nil }
        let waiting = calls.values
        calls = [:]
        waiting.forEach { $0.resume(throwing: error) }
        for thread in turns.keys { finish(thread, .failure(error)) }
    }

    // MARK: - Messages

    private struct Response<Value: Decodable>: Decodable { let result: Value }

    private func send(_ method: String, _ params: [String: Any], _ cancellation: Cancellation? = nil) throws -> Int {
        guard let server else { throw SuggestionError.unavailable }
        nextID += 1
        let id = nextID
        let meter = method == "turn/start" ? RequestMeter.current : nil
        try server.send(["id": id, "method": method, "params": params]) { [weak self] in
            guard cancellation?.isSet == true else {
                meter?.sent()
                return true
            }
            // It was never sent, so no reply is coming.
            Task { await self?.withdraw(id) }
            return false
        }
        return id
    }

    private func withdraw(_ id: Int) { calls.removeValue(forKey: id)?.resume(throwing: CancellationError()) }

    private func call<Value: Decodable>(_ method: String, _ params: [String: Any], _ cancellation: Cancellation? = nil) async throws -> Value {
        let id = try send(method, params, cancellation)
        let limit = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.expire(id)
        }
        defer { limit.cancel() }
        let data = try await withCheckedThrowingContinuation { calls[id] = $0 }
        guard let response = try? JSONDecoder().decode(Response<Value>.self, from: data) else { throw SuggestionError.unavailable }
        return response.result
    }

    /// The server answers these at once, even when a model is slow. If it doesn’t, it’s stuck, so the next request starts another.
    private func expire(_ id: Int) {
        if calls[id] != nil { disconnect(SuggestionError.unavailable) }
    }

    private struct Message: Decodable {
        struct Params: Decodable {
            struct Turn: Decodable {
                struct Failure: Decodable {
                    let kind: String?
                    enum CodingKeys: String, CodingKey { case codexErrorInfo }
                    init(from decoder: any Decoder) throws {
                        // Connection failures arrive as objects.
                        kind = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .codexErrorInfo)
                    }
                }

                let status: String
                let error: Failure?
            }

            let threadId: String?
            let delta: String?
            let turn: Turn?
        }

        let id: Int?
        let method: String?
        let params: Params?
    }

    private func receive(_ line: Data) {
        guard let message = try? JSONDecoder().decode(Message.self, from: line) else { return }
        guard let method = message.method else {
            if let id = message.id { calls.removeValue(forKey: id)?.resume(returning: line) }
            return
        }
        // Nothing here needs approval or tools, so turn down anything Codex asks for.
        if let id = message.id {
            try? server?.send(["id": id, "error": ["code": -32601, "message": "Not supported"]])
            return
        }
        guard let thread = message.params?.threadId, turns[thread] != nil else { return }
        switch method {
        case "thread/tokenUsage/updated":
            struct Update: Decodable {
                struct Params: Decodable {
                    struct Usage: Decodable {
                        struct Total: Decodable { let totalTokens: Int }
                        let total: Total
                    }

                    let tokenUsage: Usage
                }

                let params: Params
            }
            if let update = try? JSONDecoder().decode(Update.self, from: line) {
                turns[thread]?.meter?.report(tokens: update.params.tokenUsage.total.totalTokens)
            }
        case "item/agentMessage/delta": turns[thread]?.text += message.params?.delta ?? ""
        case "turn/completed":
            // Each thread is new and holds one turn, so this is always the answer to its request.
            guard let turn = message.params?.turn, let text = turns[thread]?.text else { return }
            finish(thread, turn.status == "completed" ? .success(text) : .failure(Self.problem(turn.error?.kind, title: tool.title)), interrupting: false)
        default: break
        }
    }

    static func problem(_ kind: String?, title: String) -> SuggestionError {
        switch kind {
        case "usageLimitExceeded", "sessionBudgetExceeded", "apiKeySpendLimitExceeded", "projectSpendLimitExceeded",
             "organizationSpendLimitExceeded", "gatewaySpendLimitExceeded": .usageLimit(title)
        case "rateLimitExceeded", "serverOverloaded": .busy
        case "unauthorized": .signedOut(title)
        case "modelNotFound": .outdated(title)
        default: .unavailable
        }
    }
}
