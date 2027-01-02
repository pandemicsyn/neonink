import Foundation
import NeonInkCore
import NeonInkKit

/// One process per conversation. Never share a worker with background writing
/// features. The stdio helper reads its own saved sign-in for every MCP call.
@MainActor
final class AgentConnection: VoiceEditProvider {
    typealias Object = [String: Any]
    typealias Permission = @MainActor (String, String) async -> Bool
    let choice: WritingChoice
    let port: Int
    let document: DocumentID?
    let askLibraries: Set<UUID>?
    private let chatPrompt: String
    private let tool: CommandLineTool
    private let resolveHelper: @MainActor (Int) async throws -> URL
    private var process: JSONLineProcess?
    private var askBridge: AskToolBridge?
    private var askAccount: WritingAccountProbe.CodexAccount?
    private var thread: String?
    private var nextID = 0
    private(set) var closed = false
    private var active = false
    private var connected = false
    private var instructionsFolder: URL?
    private var workspace: URL?
    private var stoppedFor: Failure?
    var submitted: () -> Void = {}
    var waiting = false
    var notice: (String) -> Void = { _ in }
    var saves = AgentSaves()
    var progress: (String) -> Void = { _ in }
    var approve: Permission = { _, _ in false }

    init(choice: WritingChoice, port: Int, document: DocumentID? = nil, tool: CommandLineTool? = nil,
         instructions: WritingInstructions = WritingInstructions(), askLibraries: Set<UUID>? = nil,
         resolveHelper: @escaping @MainActor (Int) async throws -> URL = AgentConnection.bundledHelper) throws {
        if let askLibraries, askLibraries.isEmpty || document != nil { throw SuggestionError.unavailable }
        self.askLibraries = askLibraries
        chatPrompt = askLibraries == nil ? instructions.chatPrompt : instructions.readOnlyPrompt
        self.resolveHelper = resolveHelper
        guard let executable = tool ?? CommandLineTool.writingTool(choice.kind), let model = choice.tool,
              WritingChoice.options(choice.kind).contains(model) else { throw SuggestionError.unavailable }
        self.choice = choice
        self.port = port
        self.document = document
        self.tool = executable
    }

    func stop() {
        closed = true
        askBridge?.stop()
        askBridge = nil
        process?.stop()
        process = nil
        clearInstructions()
        if let workspace { try? FileManager.default.removeItem(at: workspace) }
        workspace = nil
    }

    func edit(_ prompt: String, system: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        defer { stop() }
        guard let document else { throw SuggestionError.unavailable }
        guard var data = try JSONSerialization.jsonObject(with: Data(prompt.utf8)) as? Object else { throw VoiceEdit.Failure.invalid }
        data["activeDocument"] = document.relativePath
        data["activeLibraryID"] = document.libraryID.uuidString
        let input = try JSONSerialization.data(withJSONObject: data)
        let reply = try await turn(String(decoding: input, as: UTF8.self), instructions: system, allowed: allowed)
        if VoiceEdit.completedElsewhere(reply), saves.paths.isEmpty { throw VoiceEdit.Failure.invalid }
        return reply
    }

    func turn(_ input: String, instructions: String? = nil,
              allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard !closed, !active, allowed(), !Task.isCancelled else { throw CancellationError() }
        active = true
        defer { active = false }
        let access = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                if !allowed() {
                    stoppedFor = .accessChanged
                    stop()
                    return
                }
                if document != nil, !waiting { ticks += 1 }
                if ticks >= 1200 {
                    stoppedFor = .voiceTimeout
                    stop()
                    return
                }
            }
        }
        defer { access.cancel() }
        do {
            let result = try await withTaskCancellationHandler {
                try await perform(input, instructions: instructions ?? chatPrompt, allowed: allowed)
            } onCancel: {
                Task { @MainActor in self.stop() }
            }
            guard allowed(), !Task.isCancelled, !closed else { throw CancellationError() }
            guard !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SuggestionError.noAnswer }
            return result
        } catch {
            stop()
            if let stoppedFor { throw stoppedFor }
            if !allowed() { throw Failure.accessChanged }
            throw error
        }
    }

    private func perform(_ input: String, instructions: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        let helper = try await resolveHelper(port)
        guard !closed, allowed(), !Task.isCancelled else { throw CancellationError() }
        let system = instructions
        if choice.kind == .claude {
            switch await WritingAccountProbe.check(.claude, tool: tool, timeout: .seconds(10), agentSettings: askLibraries == nil) {
            case .ready: break
            case .missing: throw SuggestionError.notInstalled("Claude Code")
            case .signedOut: throw SuggestionError.signedOut("Claude Code")
            case .unknown: throw SuggestionError.unavailable
            default: throw SuggestionError.unverifiedClaudePlan
            }
            guard !closed, allowed(), !Task.isCancelled else { throw CancellationError() }
            if process == nil { process = try startClaude(helper, system: system) }
        } else {
            let current = try await answer(within: .seconds(10)) { [tool] in
                try await WritingAccountProbe.currentCodexAccount(using: tool)
            }
            guard current.account?.type == "chatgpt" else { throw SuggestionError.notChatGPT }
            guard !closed, allowed(), !Task.isCancelled else { throw CancellationError() }
            if process == nil {
                process = try launch(["app-server"])
                let initialized = try await call("initialize", ["capabilities": ["experimentalApi": true], "clientInfo": ["name": "neon_ink", "version": "1"]])
                if askLibraries != nil {
                    guard let agent = initialized["userAgent"] as? String,
                          let version = agent.split(separator: " ").first?.split(separator: "/").last,
                          version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+.*/) != nil,
                          String(version).compare("0.180.0", options: .numeric) != .orderedAscending else { throw Failure.updateCodex }
                }
                try process?.send(["method": "initialized"])
            }
            let account = try await call("account/read", ["refreshToken": false])
            let data = try JSONSerialization.data(withJSONObject: account)
            guard try JSONDecoder().decode(WritingAccountProbe.CodexAccount.self, from: data) == current else {
                throw SuggestionError.chatGPTAccountChanged
            }
            if askLibraries != nil {
                if let askAccount, askAccount != current { throw SuggestionError.chatGPTAccountChanged }
                askAccount = current
            }
            if thread == nil {
                var tools: [Object] = []
                if askLibraries != nil {
                    let bridge = try AskToolBridge(helper: helper, arguments: bridgeArguments)
                    askBridge = bridge
                    tools = try await bridge.tools()
                }
                guard allowed(), !closed, !Task.isCancelled else { throw CancellationError() }
                let started = try await call("thread/start", codexStart(helper, tools: tools))
                guard started["modelProvider"] as? String == "openai",
                      let id = (started["thread"] as? Object)?["id"] as? String else { throw SuggestionError.notChatGPT }
                thread = id
            }
        }
        guard !closed, allowed(), !Task.isCancelled, let process else { throw CancellationError() }
        return try await exchange(input, system: system, process: process, allowed: allowed)
    }

    enum Failure: LocalizedError {
        case signIn, disconnected, voiceTimeout, accessChanged, updateCodex
        var errorDescription: String? {
            switch self {
            case .updateCodex: "Update Codex to 0.180.0 or later to ask about your notes."
            case .voiceTimeout: "The voice edit stopped after five minutes."
            case .accessChanged: "The request stopped because access or the active note changed."
            case .signIn: "Choose Save Sign-In in Settings → Agents → Command Line and check your shared libraries."
            case .disconnected: "Claude Code couldn’t connect to Neon Ink. Check Settings → Agents."
            }
        }
    }

    static func bundledHelper(port: Int) async throws -> URL {
        if let block = AgentHelper.helperAvailability().helperBlock { throw block }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/neonink")
        return try await answer(within: .seconds(12)) {
            let check = try JSONLineProcess(executable: helper, arguments: ["doctor", "--json"],
                                            environment: ["NEON_INK_MCP_PORT": String(port)], folder: FileManager.default.temporaryDirectory)
            defer { check.stop() }
            var connected = false
            for await line in check.lines {
                if let info = try? JSONSerialization.jsonObject(with: line) as? Object,
                   info["connected"] as? Bool == true, (info["shared_libraries"] as? Int ?? 0) > 0,
                   (info["missing_tools"] as? [String]) == [] { connected = true }
            }
            while check.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            guard connected, check.exitStatus == 0 else { throw Failure.signIn }
            return helper
        }
    }

    var bridgeArguments: [String] {
        var args = ["mcp", "--port", String(port)]
        if let askLibraries { args += ["--ask-libraries", askLibraries.map(\.uuidString).sorted().joined(separator: ",")] }
        return args
    }

    private func bridge(_ url: URL) -> Object {
        ["command": url.path, "args": bridgeArguments, "env": ["NEON_INK_MCP_TOKEN": ""]]
    }

    func codexStart(_ helper: URL, tools: [Object] = []) -> Object {
        if askLibraries != nil {
            return ["model": choice.tool ?? "", "modelProvider": "openai", "ephemeral": true,
                    "isolatedDynamicTools": true, "dynamicTools": tools, "environments": [String](),
                    "baseInstructions": chatPrompt, "developerInstructions": "Use only the supplied read-only note tools."]
        }
        var server = bridge(helper)
        server["required"] = true
        server["default_tools_approval_mode"] = "approve"
        return ["model": choice.tool ?? "", "modelProvider": "openai", "ephemeral": true,
                "config": ["mcp_servers.neonink_mac": server]]
    }

    func claudeArguments(_ helper: URL, file: URL) throws -> [String] {
        let data = try JSONSerialization.data(withJSONObject: ["mcpServers": ["neonink_mac": bridge(helper)]])
        if askLibraries != nil {
            return ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--model", choice.tool ?? "", "--no-session-persistence", "--system-prompt-file", file.path,
                    "--mcp-config", String(decoding: data, as: UTF8.self), "--permission-prompt-tool", "stdio",
                    "--strict-mcp-config", "--setting-sources", "", "--disable-slash-commands", "--tools", "",
                    "--allowedTools", "mcp__neonink_mac"]
        }
        return ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                "--model", choice.tool ?? "", "--no-session-persistence", "--append-system-prompt-file", file.path,
                "--mcp-config", String(decoding: data, as: UTF8.self), "--permission-prompt-tool", "stdio",
                "--setting-sources", "user", "--disallowedTools", "AskUserQuestion", "--allowedTools", "mcp__neonink_mac"]
    }

    private func launch(_ arguments: [String]) throws -> JSONLineProcess {
        guard let executable = tool.executable else { throw SuggestionError.notInstalled(tool.title) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        workspace = folder
        return try JSONLineProcess(executable: executable, arguments: arguments, environment: tool.environment(for: executable), folder: folder)
    }

    private func startClaude(_ helper: URL, system: String) throws -> JSONLineProcess {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        instructionsFolder = folder
        let file = folder.appendingPathComponent("instructions.txt")
        try Data(system.utf8).write(to: file)
        // Claude reads the appended instructions during startup.
        let arguments = try claudeArguments(helper, file: file)
        return try launch(arguments)
    }

    private func clearInstructions() {
        if let instructionsFolder { try? FileManager.default.removeItem(at: instructionsFolder) }
        instructionsFolder = nil
    }

    private func call(_ method: String, _ params: Object) async throws -> Object {
        guard let process else { throw CancellationError() }
        nextID += 1
        try process.send(["id": nextID, "method": method, "params": params])
        for await line in process.lines {
            try Task.checkCancellation()
            guard let message = try JSONSerialization.jsonObject(with: line) as? Object else { continue }
            if message["method"] != nil {
                if let id = message["id"] { try process.send(["id": id, "error": ["code": -32601, "message": "Unsupported"]]) }
                continue
            }
            if message["id"] as? Int == nextID, let result = message["result"] as? Object { return result }
            throw SuggestionError.unavailable
        }
        throw SuggestionError.unavailable
    }

    func exchange(_ input: String, system: String, process: JSONLineProcess,
                  allowed: @escaping @MainActor () -> Bool) async throws -> String {
        if let thread {
            nextID += 1
            let context = askLibraries == nil ? AgentInstructions.context(system) : [:]
            try process.send(["id": nextID, "method": "turn/start", "params": [
                "threadId": thread, "additionalContext": context, "input": [["type": "text", "text": input]]
            ] as Object])
        } else {
            try process.send(["type": "user", "message": ["role": "user", "content": input]])
        }
        submitted()
        RequestMeter.current?.sent()
        var last = ""
        var changes: [String: [Object]] = [:]
        for await line in process.lines {
            guard !Task.isCancelled, !closed, allowed() else { throw CancellationError() }
            guard let event = try JSONSerialization.jsonObject(with: line) as? Object else { continue }
            if let thread {
                if let id = event["id"], let method = event["method"] as? String {
                    let params = event["params"] as? Object ?? [:]
                    if method == "item/tool/call", let askBridge, params["threadId"] as? String == thread {
                        let result = try await askBridge.call(params, allowed: allowed, progress: progress)
                        try process.send(["id": id, "result": result])
                        continue
                    }
                    let files = changes.removeValue(forKey: params["itemId"] as? String ?? "")
                    let reply = await codexDecision(method, params, files: files, allowed: allowed)
                    try process.send(reply.map { ["id": id, "result": $0] } ?? ["id": id, "error": ["code": -32601, "message": "Unsupported request"]])
                    continue
                }
                if event["error"] != nil { throw SuggestionError.unavailable }
                guard let params = event["params"] as? Object, params["threadId"] as? String == thread else { continue }
                let item = params["item"] as? Object
                switch event["method"] as? String {
                case "item/started":
                    if item?["type"] as? String == "fileChange", let id = item?["id"] as? String {
                        changes[id] = item?["changes"] as? [Object]
                    }
                    if let name = item?["tool"] as? String ?? item?["type"] as? String { progress(name) }
                case "item/completed":
                    if let item { saves.codex(item) }
                    if item?["type"] as? String == "agentMessage", item?["phase"] as? String != "commentary" {
                        last = item?["text"] as? String ?? ""
                    }
                case "turn/completed":
                    let turn = params["turn"] as? Object
                    guard turn?["status"] as? String == "completed" else {
                        throw CodexSuggestions.problem((turn?["error"] as? Object)?["codexErrorInfo"] as? String, title: tool.title)
                    }
                    return last
                default: break
                }
            } else {
                switch event["type"] as? String {
                case "system":
                    guard event["subtype"] as? String == "init" else { continue }
                    clearInstructions()
                    if askLibraries != nil {
                        guard let tools = event["tools"] as? [String], !tools.isEmpty,
                              tools.allSatisfy({ $0.hasPrefix("mcp__neonink_mac__") }) else { throw Failure.disconnected }
                    }
                    connected = (event["mcp_servers"] as? [Object])?.contains {
                        $0["name"] as? String == "neonink_mac" && $0["status"] as? String == "connected"
                    } == true
                    guard connected else { throw Failure.disconnected }
                case "user": saves.claudeResult(event)
                case "control_request":
                    try await claudeRequest(event, process: process, allowed: allowed)
                case "assistant":
                    for part in (event["message"] as? Object)?["content"] as? [Object] ?? [] {
                        saves.claudeCall(part)
                        if let name = part["name"] as? String { progress(name) }
                    }
                case "result":
                    let text = event["result"] as? String ?? ""
                    guard event["is_error"] as? Bool == false else { throw ClaudeCodeSuggestions.problem(text) }
                    guard connected else { throw Failure.disconnected }
                    return text
                default: break
                }
            }
        }
        throw SuggestionError.unavailable
    }
}
