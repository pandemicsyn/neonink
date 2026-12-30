import Foundation
import NeonInkKit

/// Claude Code handles sign-in. Neon Ink checks the billing method before sharing text.
/// Each process answers once, so notes never share a conversation. One waits ready while you type.
actor ClaudeCodeSuggestions: SuggestionProvider, VoiceEditProvider, UtilityProvider {
    private let model: String
    private var baseArguments: [String] { [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--model", model, "--effort", "low",
        // No tools, connected servers, personal settings or saved conversation.
        "--tools", "", "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence"
    ] }
    private var arguments: [String] { baseArguments + ["--system-prompt", SuggestionPrompt.system] }

    private let tool: CommandLineTool
    private let timeout: Duration
    private let idleLimit: Duration
    private var ready: JSONLineProcess?
    private var preparing: UUID?
    private var expiry: Task<Void, Never>?

    init(model: String = "haiku", tool: CommandLineTool = CommandLineTool(command: "claude", title: "Claude Code"),
         timeout: Duration = .seconds(15), idleLimit: Duration = .seconds(120)) {
        self.model = model
        self.tool = tool
        self.timeout = timeout
        self.idleLimit = idleLimit
    }

    func prepare() async {
        if ready?.isRunning != true {
            guard preparing == nil else { return }
            let id = UUID()
            preparing = id
            defer { if preparing == id { preparing = nil } }
            guard await (try? checkAccount(within: timeout)) != nil, preparing == id else { return }
            ready = try? tool.start(arguments)
        }
        expiry?.cancel()
        expiry = Task { [weak self, idleLimit] in
            do { try await Task.sleep(for: idleLimit) } catch { return }
            await self?.stop()
        }
    }

    func stop() async {
        preparing = nil
        expiry?.cancel()
        ready?.stop()
        ready = nil
    }

    /// A user may have changed accounts in Terminal since setup or while a helper was waiting.
    private func checkAccount(within limit: Duration) async throws {
        let status = await WritingAccountProbe.check(.claude, tool: tool, timeout: min(limit, .seconds(10)))
        try Task.checkCancellation()
        switch status {
        case .ready: return
        case .missing: throw SuggestionError.notInstalled("Claude Code")
        case .signedOut: throw SuggestionError.signedOut("Claude Code")
        case .unknown: throw SuggestionError.unavailable
        default: throw SuggestionError.unverifiedClaudePlan
        }
    }

    private struct Message: Decodable {
        let type: String
        let is_error: Bool?
        let error: String?
        let result: String?
    }

    func reply(to request: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard await allowed() else { throw CancellationError() }
        do { try await checkAccount(within: timeout) } catch {
            if !(error is CancellationError) { await stop() }
            throw error
        }
        guard await allowed() else { throw CancellationError() }
        try Task.checkCancellation()
        preparing = nil
        let process: JSONLineProcess
        if let ready, ready.isRunning { process = ready } else { process = try tool.start(arguments) }
        ready = nil
        return try await send(SuggestionPrompt.user(request), to: process, within: timeout, allowed: allowed)
    }

    func edit(_ prompt: String, system: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        try await complete(prompt, system: system, within: .seconds(60), allowed: allowed)
    }

    func complete(_ prompt: String, system: String, within timeout: Duration, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard await allowed() else { throw CancellationError() }
        try await checkAccount(within: timeout)
        guard await allowed() else { throw CancellationError() }
        try Task.checkCancellation()
        // Custom instructions can contain private vocabulary. Keep them out of process arguments.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("instructions.txt")
        try Data(system.utf8).write(to: file)
        guard await allowed() else { throw CancellationError() }
        try Task.checkCancellation()
        let process = try tool.start(baseArguments + ["--system-prompt-file", file.path])
        return try await send(prompt, to: process, within: timeout, allowed: allowed)
    }

    private func send(_ prompt: String, to process: JSONLineProcess, within timeout: Duration,
                      allowed: @escaping @MainActor () -> Bool) async throws -> String {
        defer { process.stop() }
        return try await answer(within: timeout) {
            guard await allowed() else { throw CancellationError() }
            try Task.checkCancellation()
            // Stopping the process also drops text it hasn’t read.
            try process.send(["type": "user", "message": ["role": "user", "content": prompt]])
            for await line in process.lines {
                guard let message = try? JSONDecoder().decode(Message.self, from: line) else { continue }
                // A process can exit with its input still in the pipe.
                if message.type == "assistant", message.error == nil, message.is_error != true {
                    RequestMeter.current?.sent()
                }
                guard message.type == "result" else { continue }
                if let meter = RequestMeter.current,
                   let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                   let usage = object["usage"] as? [String: Any] {
                    let counts = ["input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"].compactMap { usage[$0] as? Int }
                    if !counts.isEmpty, counts.allSatisfy({ (0...1_000_000_000).contains($0) }) {
                        let total = counts.reduce(0, +)
                        if total > 0 { meter.sent() }
                        meter.report(tokens: total)
                    }
                }
                let text = message.result ?? ""
                if message.is_error == true { throw Self.problem(text) }
                RequestMeter.current?.sent()
                return text
            }
            try Task.checkCancellation()
            throw SuggestionError.unavailable
        }
    }

    private static func problem(_ text: String) -> SuggestionError {
        func mentions(_ words: String...) -> Bool { words.contains { text.localizedCaseInsensitiveContains($0) } }
        if mentions("/login", "logged in", "log in", "authenticat", "401") { return .signedOut("Claude Code") }
        if mentions("usage limit", "hit your limit", "limit reached", "credit balance") { return .usageLimit("Claude Code") }
        if mentions("429", "overloaded", "529") { return .busy }
        return .unavailable
    }
}
