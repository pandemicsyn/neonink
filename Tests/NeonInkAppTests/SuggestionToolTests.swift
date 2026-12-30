import Foundation
@testable import NeonInk
@testable import NeonInkKit
import Synchronization
import XCTest

private extension SuggestionProvider {
    func reply(to request: SuggestionRequest) async throws -> String { try await reply(to: request) { true } }
}

/// Runs stand-ins for Claude Code and Codex that speak the same protocols.
final class SuggestionToolTests: XCTestCase {
    private var folder: URL!
    private let request = SuggestionRequest(before: "If they differ,", after: "")

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func tool(_ command: String, title: String, _ script: String) throws -> CommandLineTool {
        let file = folder.appendingPathComponent(command)
        try Data("#!/bin/sh\nLOG='\(folder.path)'\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        return CommandLineTool(command: command, title: title, directories: [folder])
    }

    private func log(_ name: String) -> String {
        (try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    private let claudeStatus = """
    if [ "$3" = auth ] && [ "$4" = status ]; then
      if [ -f "$LOG/account" ]; then cat "$LOG/account"; else
        echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}'
      fi
      exit 0
    fi
    """

    private func claude(_ reply: String, model: String = "haiku", timeout: Duration = .seconds(10)) throws -> ClaudeCodeSuggestions {
        try ClaudeCodeSuggestions(model: model, tool: tool("claude", title: "Claude Code", """
        \(claudeStatus)
        echo start >> "$LOG/starts"
        printf '%s\\n' "$@" > "$LOG/arguments"
        for arg in "$@"; do
          if [ -f "$arg" ]; then cat "$arg" > "$LOG/system"; fi
        done
        env > "$LOG/environment"
        pwd > "$LOG/folder"
        IFS= read -r line || exit 0
        printf '%s' "$line" > "$LOG/input"
        \(reply)
        """), timeout: timeout)
    }

    func testClaudeRejectsAChangedBillingMethodBeforeSharingAnyText() async throws {
        let provider = try claude(#"echo '{"type":"result","result":"Received"}'"#)
        await provider.prepare()
        let account = folder.appendingPathComponent("account")
        try Data(#"{"loggedIn":true,"authMethod":"api_key"}"#.utf8).write(to: account)
        for mode in ["autocomplete", "voice", "questions"] {
            do {
                switch mode {
                case "autocomplete": _ = try await provider.reply(to: request)
                case "voice": _ = try await provider.edit("Secret words", system: "Personal vocabulary") { true }
                default: _ = try await provider.complete("Private question", system: "Instructions", within: .seconds(3)) { true }
                }
                XCTFail("Unexpectedly sent \(mode)")
            } catch {
                XCTAssertEqual(error as? SuggestionError, .unverifiedClaudePlan)
            }
        }
        XCTAssertEqual(log("input"), "")
        XCTAssertEqual(log("system"), "")
        try FileManager.default.removeItem(at: account)
        let reply = try await provider.reply(to: request)
        XCTAssertEqual(reply, "Received")
        await provider.stop()
    }

    func testClaudeDoesNotPrepareAnUnconfirmedAccount() async throws {
        let provider = try claude(#"echo '{"type":"result","result":"Received"}'"#)
        let account = folder.appendingPathComponent("account")
        try Data(#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":null}"#.utf8).write(to: account)
        await provider.prepare()
        let unknown = await failure(provider)
        XCTAssertEqual(unknown, .unverifiedClaudePlan)
        try Data(#"{"loggedIn":false}"#.utf8).write(to: account)
        let signedOut = await failure(provider)
        XCTAssertEqual(signedOut, .signedOut("Claude Code"))
        XCTAssertTrue(log("starts").isEmpty)
    }

    private func codex(turn: String, model: String = "gpt-6-luna", account: String = #"{"type":"chatgpt"}"#, provider: String = "openai", timeout: Duration = .seconds(10), idleLimit: Duration = .seconds(120)) throws -> CodexSuggestions {
        try CodexSuggestions(model: model, tool: tool("codex", title: "Codex", """
        if [ -f "$LOG/profile" ]; then profile=$(cat "$LOG/profile"); fi
        while IFS= read -r line; do
          printf '%s\\n' "$line" >> "$LOG/input"
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p')
          case "$line" in
            *'"initialize"'*) echo "{\\"id\\":$id,\\"result\\":{}}" ;;
            *'account\\/read'*) echo '{"id":'$id',"result":{"account":\(account),"requiresOpenaiAuth":true}}' ;;
            *'config\\/read'*) echo start >> "$LOG/starts"
              echo '{"id":'$id',"result":{"config":{"mcp_servers":{"notes":{"command":"x"}}}}}' ;;
            *'thread\\/start'*) n=$((n+1)); [ -f "$LOG/slow" ] && sleep 0.5
              echo '{"id":'$id',"result":{"modelProvider":"\(provider)","thread":{"id":"t'$n'"}}}' ;;
            *'turn\\/start'*) echo '{"id":'$id',"result":{"turn":{"id":"u'$n'"}}}'
              t=$(printf '%s' "$line" | sed -n 's/.*"threadId":"\\([^"]*\\)".*/\\1/p')
              \(turn) ;;
          esac
        done
        """), timeout: timeout, idleLimit: idleLimit)
    }

    private let codexAnswer = """
    echo '{"method":"item/agentMessage/delta","params":{"threadId":"other","delta":"wrong"}}'
              echo '{"method":"item/agentMessage/delta","params":{"threadId":"'$t'","delta":"<fill> stop"}}'
              echo '{"method":"item/agentMessage/delta","params":{"threadId":"'$t'","delta":" here</fill>"}}'
              echo '{"method":"turn/completed","params":{"threadId":"'$t'","turn":{"id":"u'$n'","status":"completed","error":null}}}'
    """

    private func failure(_ provider: any SuggestionProvider) async -> SuggestionError? {
        do {
            _ = try await provider.reply(to: request)
            return nil
        } catch { return error as? SuggestionError }
    }

    func testClaudeStartupDoesNotCountAsAnAnswer() async throws {
        let provider = try claude(#"echo '{"type":"system"}'; exit 1"#)
        let meter = RequestMeter()
        _ = try? await RequestMeter.$current.withValue(meter) { try await provider.reply(to: request) }
        XCTAssertFalse(meter.reading.withLock { $0.sent })
    }

    func testClaudeAssistantErrorBeforeRejectionDoesNotCount() async throws {
        let provider = try claude("""
        echo '{"type":"assistant","error":"authentication_failed"}'
        echo '{"type":"result","is_error":true,"result":"Please run /login"}'
        """)
        let meter = RequestMeter()
        let error = await RequestMeter.$current.withValue(meter) { await failure(provider) }
        XCTAssertNotNil(error)
        XCTAssertFalse(meter.reading.withLock { $0.sent })
    }

    func testClaudeRejectionDoesNotCountUnlessUsageWasReported() async throws {
        for count in [nil, 0, 32] as [Int?] {
            let usage = count.map { #","usage":{"input_tokens":\#($0)}"# } ?? ""
            let provider = try claude(#"echo '{"type":"result","is_error":true,"result":"Please run /login"\#(usage)}'"#)
            let meter = RequestMeter()
            let error = await RequestMeter.$current.withValue(meter) { await failure(provider) }
            XCTAssertNotNil(error)
            XCTAssertEqual(meter.reading.withLock { $0.sent }, count == 32)
        }
    }

    func testSubscriptionMetersOnlyCountTokensForTheirOwnRequest() async throws {
        let updates = """
        echo '{"method":"thread/tokenUsage/updated","params":{"threadId":"'$t'","tokenUsage":{"total":{"totalTokens":25}}}}'
        echo '{"method":"thread/tokenUsage/updated","params":{"threadId":"other","tokenUsage":{"total":{"totalTokens":200}}}}'
        """
        let codex = try codex(turn: updates + "\n" + codexAnswer)
        let claude = try claude(#"echo '{"type":"result","result":"ok","usage":{"input_tokens":10,"output_tokens":6,"cache_read_input_tokens":13,"cache_creation_input_tokens":1}}'"#)
        for (provider, expected) in [(codex as any SuggestionProvider, 25), (claude as any SuggestionProvider, 30)] {
            let meter = RequestMeter()
            _ = try await RequestMeter.$current.withValue(meter) { try await provider.reply(to: request) }
            let reading = meter.reading.withLock { $0 }
            XCTAssertTrue(reading.sent)
            XCTAssertEqual(reading.tokens, expected)
            XCTAssertNil(reading.dollars)
        }
        await codex.stop()
    }

    func testRevokedVoiceEditNeverStartsATool() async throws {
        let providers: [any VoiceEditProvider] = [try claude("exit 1"), try codex(turn: codexAnswer)]
        for provider in providers {
            do {
                _ = try await provider.edit("secret", system: "private") { false }
                XCTFail("Expected cancellation")
            } catch is CancellationError {}
        }
        XCTAssertTrue(log("starts").isEmpty)
    }

    func testChosenModelsReachTheWritingTools() async throws {
        let claude = try claude(#"echo '{"type":"result","result":"ok"}'"#, model: "sonnet")
        _ = try await claude.reply(to: request)
        XCTAssertTrue(log("arguments").contains("--model\nsonnet"))
        await claude.stop()

        let codex = try codex(turn: codexAnswer, model: "gpt-6-sol")
        _ = try await codex.edit("spoken", system: "instructions") { true }
        XCTAssertTrue(log("input").contains(#""model":"gpt-6-sol""#))
        await codex.stop()
    }

    func testUtilityCompletionOutlivesCodexIdleTimer() async throws {
        let codex = try codex(turn: "sleep 0.2\n" + codexAnswer, idleLimit: .milliseconds(50))
        let reply = try await codex.complete("approved text", system: "Format", within: .seconds(5)) { true }
        XCTAssertEqual(reply, "<fill> stop here</fill>")
        await codex.stop()
    }

    func testVoiceEditsUseSeparateInstructionsFromPreparedSuggestions() async throws {
        let codex = try codex(turn: codexAnswer)
        await codex.prepare()
        let system = VoiceEdit.system(instructions: "Prefer checklists.")
        _ = try await codex.edit("spoken command", system: system) { true }
        let input = log("input")
        XCTAssertTrue(input.contains("Prefer checklists."))
        XCTAssertTrue(input.contains("spoken command"))
        XCTAssertTrue(input.contains(#""threadId":"t2""#))
        await codex.stop()
        let claude = try claude(#"echo '{"type":"result","result":"ok"}'"#)
        _ = try await claude.edit("private voice command", system: system) { true }
        XCTAssertEqual(log("system"), system)
        XCTAssertFalse(log("arguments").contains("Prefer checklists."))
        XCTAssertFalse(log("arguments").contains("private voice command"))
        XCTAssertTrue(log("input").contains("private voice command"))
    }

    func testClaudeAnswersFromAPreparedProcessWithNothingPersonalTurnedOn() async throws {
        let provider = try claude(#"echo '{"type":"system"}'; echo 'noise'; echo '{"type":"result","is_error":false,"result":"<fill> stop here</fill>"}'"#)
        await provider.prepare()
        await provider.prepare()
        let reply = try await provider.reply(to: request)
        XCTAssertEqual(reply, "<fill> stop here</fill>")
        XCTAssertEqual(log("starts"), "start\n", "Typing must not start a process for every key")
        let arguments = log("arguments")
        for flag in ["--strict-mcp-config", "--no-session-persistence", "--setting-sources\n\n", "--tools\n\n", "--model\nhaiku"] {
            XCTAssertTrue(arguments.contains(flag), flag)
        }
        XCTAssertFalse(arguments.contains("differ"), "Other apps can read a process’s arguments")
        XCTAssertTrue(log("input").contains("If they differ,"))
        XCTAssertTrue(log("folder").contains("NeonInk-Suggestions"))
        XCTAssertFalse(log("environment").contains("API_KEY"))
        _ = try await provider.reply(to: request)
        XCTAssertEqual(log("starts"), "start\nstart\n", "Each request gets a fresh conversation")
    }

    func testClaudeProblemsAreExplained() async throws {
        for (text, expected) in [
            ("Invalid API key · Please run /login", SuggestionError.signedOut("Claude Code")),
            ("You’ve hit your limit · resets 3pm", .usageLimit("Claude Code")),
            ("API Error: 529 overloaded", .busy), ("Something else", .unavailable)
        ] {
            let provider = try claude("echo '{\"type\":\"result\",\"is_error\":true,\"result\":\"\(text)\"}'")
            let problem = await failure(provider)
            XCTAssertEqual(problem, expected)
        }
        let crash = await failure(try claude("exit 1"))
        XCTAssertEqual(crash, .unavailable)
        let missing = await failure(ClaudeCodeSuggestions(tool: CommandLineTool(command: "claude", title: "Claude Code", directories: [])))
        XCTAssertEqual(missing, .notInstalled("Claude Code"))
        let slow = await failure(try claude("exec sleep 30", timeout: .milliseconds(200)))
        XCTAssertEqual(slow, .unavailable)
    }

    func testCancellingEitherToolReturnsPromptly() async throws {
        for provider in [try claude("exec sleep 30") as any SuggestionProvider, try codex(turn: ":")] {
            let task = Task { [request] in try await provider.reply(to: request) }
            try await Task.sleep(for: .milliseconds(300))
            let start = ContinuousClock.now
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("A cancelled request answered")
            } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
            if provider is CodexSuggestions {
                for _ in 0..<100 where !log("input").contains(#"turn\/interrupt"#) { try await Task.sleep(for: .milliseconds(20)) }
                XCTAssertTrue(log("input").contains(#"turn\/interrupt"#), "Codex should stop working too")
            }
            await provider.stop()
        }
    }

    func testCodexReusesOneServerForConversationsWithFreshThreadsAndNoPersonalServers() async throws {
        let provider = try codex(turn: codexAnswer)
        async let first: Void = provider.prepare()
        async let second: Void = provider.prepare()
        _ = await (first, second)
        for _ in 0..<2 {
            let reply = try await provider.reply(to: request)
            XCTAssertEqual(reply, "<fill> stop here</fill>")
        }
        XCTAssertEqual(log("starts"), "start\n")
        let input = log("input").replacingOccurrences(of: #"\/"#, with: "/")
        XCTAssertEqual(input.components(separatedBy: #""method":"thread/start""#).count - 1, 2)
        for setting in [#""notes":{"enabled":false}"#, #""ephemeral":true"#, #""approvalPolicy":"never""#, #""sandbox":"read-only""#, #""features.hooks":false"#] {
            XCTAssertTrue(input.contains(setting), setting)
        }
        XCTAssertTrue(input.contains(#""threadId":"t2""#))
        await provider.stop()
    }

    func testCodexProblemsAreExplainedAndItRecovers() async throws {
        func failing(_ info: String) -> String {
            #"echo '{"method":"turn/completed","params":{"threadId":"'$t'","turn":{"id":"u'$n'","status":"failed","error":{"message":"x","codexErrorInfo":"# + info + #"}}}}'"#
        }
        for (info, expected) in [
            (#""usageLimitExceeded""#, SuggestionError.usageLimit("Codex")), (#""unauthorized""#, .signedOut("Codex")),
            (#""modelNotFound""#, .outdated("Codex")), (#"{"httpConnectionFailed":{"httpStatusCode":500}}"#, .unavailable)
        ] {
            let provider = try codex(turn: failing(info))
            let problem = await failure(provider)
            XCTAssertEqual(problem, expected)
            await provider.stop()
        }
        let signedOut = await failure(try codex(turn: codexAnswer, account: "null"))
        XCTAssertEqual(signedOut, .signedOut("Codex"))
        let slow = await failure(try codex(turn: ":", timeout: .milliseconds(400)))
        XCTAssertEqual(slow, .unavailable)

        // The server quits during the first turn, and the next request starts another.
        let provider = try codex(turn: #"if [ ! -f "$LOG/crashed" ]; then touch "$LOG/crashed"; exit 1; fi; "# + codexAnswer)
        let crash = await failure(provider)
        XCTAssertEqual(crash, .unavailable)
        let reply = try await provider.reply(to: request)
        XCTAssertEqual(reply, "<fill> stop here</fill>")
        await provider.stop()
    }

    func testCodexOnlySendsNotesToTheAccountSettingsDescribes() async throws {
        for (account, provider) in [(#"{"type":"apiKey"}"#, "openai"), (#"{"type":"amazonBedrock"}"#, "openai"), (#"{"type":"chatgpt"}"#, "proxy")] {
            let codex = try codex(turn: codexAnswer, account: account, provider: provider)
            let problem = await failure(codex)
            XCTAssertEqual(problem, .notChatGPT, account + provider)
            await codex.stop()
        }
        XCTAssertFalse(log("input").contains("differ"))
        XCTAssertTrue(log("input").contains(#""modelProvider":"openai""#))
    }

    func testSigningInAfterCodexGotReadyIsNoticedAtOnce() async throws {
        let provider = try codex(turn: codexAnswer, account: #"'$([ -f "$LOG/in" ] && echo '{"type":"chatgpt"}' || echo null)'"#)
        await provider.prepare()
        try Data().write(to: folder.appendingPathComponent("in"))
        let reply = try await provider.reply(to: request)
        XCTAssertEqual(reply, "<fill> stop here</fill>")
        await provider.stop()
    }

    func testCodexChecksForAccountChangesOnTheRunningServer() async throws {
        let account = #"'$([ -f "$LOG/changed" ] && echo '{"type":"apiKey"}' || echo '{"type":"chatgpt"}')'"#
        let changed = folder.appendingPathComponent("changed")
        for autocomplete in [true, false] {
            let provider = try codex(turn: codexAnswer, account: account)
            await provider.prepare()
            try Data().write(to: changed)
            do {
                if autocomplete {
                    _ = try await provider.reply(to: request)
                } else {
                    _ = try await provider.edit("My transcript", system: "Personal instructions") { true }
                }
                XCTFail("Unexpectedly sent text after an account change")
            } catch {
                XCTAssertEqual(error as? SuggestionError, .notChatGPT)
            }
            XCTAssertFalse(log("input").contains("Personal instructions"))
            XCTAssertFalse(log("input").contains(#"turn\/start"#))
            try FileManager.default.removeItem(at: changed)
            let recovery = try await provider.reply(to: request)
            XCTAssertEqual(recovery, "<fill> stop here</fill>")
            XCTAssertEqual(log("starts"), "start\nstart\n", "A repaired sign-in needs a fresh server")
            await provider.stop()
            for name in ["input", "starts"] { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        }
    }

    func testCodexCanCacheThePreviousAccountEvenAfterSignOut() async throws {
        // Each process reads its profile just once, like Codex 0.180.0.
        let profile = folder.appendingPathComponent("profile")
        let initial = Data(#"{"type":"chatgpt","email":"one@example.com","planType":"team","workspaceName":"Lab"}"#.utf8)
        let changes: [(String, SuggestionError)] = [
            ("null", .signedOut("Codex")), (#"{"type":"apiKey"}"#, .notChatGPT),
            (#"{"type":"chatgpt","email":"two@example.com","planType":"team","workspaceName":"Lab"}"#, .chatGPTAccountChanged),
            (#"{"type":"chatgpt","email":"one@example.com","planType":"plus","workspaceName":"Lab"}"#, .chatGPTAccountChanged),
            (#"{"type":"chatgpt","email":"one@example.com","planType":"team","workspaceName":"Studio"}"#, .chatGPTAccountChanged),
            ("{}", .unavailable)
        ]
        for (current, error) in changes {
            try initial.write(to: profile)
            let provider = try codex(turn: codexAnswer, account: #"'$profile'"#)
            await provider.prepare()
            try Data(current.utf8).write(to: profile)
            do {
                if error == .chatGPTAccountChanged {
                    _ = try await provider.reply(to: request)
                } else {
                    _ = try await provider.edit("My transcript", system: "Private preferences") { true }
                }
                XCTFail("Sent personal text to a stale session")
            } catch let problem as SuggestionError { XCTAssertEqual(problem, error) }
            XCTAssertFalse(log("input").contains("Private preferences"))
            XCTAssertFalse(log("input").contains(#"turn\/start"#))
            try initial.write(to: profile)
            let recovery = try await provider.reply(to: request)
            XCTAssertEqual(recovery, "<fill> stop here</fill>")
            await provider.stop()
            try FileManager.default.removeItem(at: folder.appendingPathComponent("input"))
        }
    }

    func testAnInterruptedCodexAnswerIsNotUsed() async throws {
        let provider = try codex(turn: """
        echo '{"method":"item/agentMessage/delta","params":{"threadId":"'$t'","delta":"<fill> stop</fill>"}}'
              echo '{"method":"turn/completed","params":{"threadId":"'$t'","turn":{"id":"u'$n'","status":"interrupted","error":null}}}'
        """)
        let problem = await failure(provider)
        XCTAssertEqual(problem, .unavailable)
        await provider.stop()
    }

    @MainActor
    func testPermissionIsCheckedAfterEveryWait() async throws {
        final class Permission { var on = true }
        try Data().write(to: folder.appendingPathComponent("slow"))
        let codex = try codex(turn: codexAnswer)
        await codex.prepare()
        let permission = Permission()
        // Both ask at once. The second has to wait for a thread of its own, and permission goes away meanwhile.
        let requests = (0..<2).map { _ in Task { [request] in try await codex.reply(to: request) { permission.on } } }
        try await Task.sleep(for: .milliseconds(200))
        permission.on = false
        var answers = 0
        for task in requests { if await (try? task.value) != nil { answers += 1 } }
        XCTAssertEqual(answers, 1)
        XCTAssertEqual(log("input").components(separatedBy: "If they differ,").count - 1, 1)
        await codex.stop()

        let claude = try claude("exit 0")
        do {
            _ = try await claude.reply(to: request) { false }
            XCTFail("Sent without permission")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(log("input").components(separatedBy: "If they differ,").count - 1, 1)
    }

    func testCancellingNeverWaitsForASlowCodex() async throws {
        // One never starts a thread. The other never says the turn began.
        for stall in ["thread", "turn"] {
            let provider = try CodexSuggestions(tool: tool("codex", title: "Codex", """
            while IFS= read -r line; do
              id=$(printf '%s' "$line" | sed -n 's/.*"id":\\([0-9][0-9]*\\).*/\\1/p')
              case "$line" in
                *'"initialize"'*) echo "{\\"id\\":$id,\\"result\\":{}}" ;;
                *'account\\/read'*) echo '{"id":'$id',"result":{"account":{"type":"chatgpt"}}}' ;;
                *'config\\/read'*) echo '{"id":'$id',"result":{"config":{}}}' ;;
                *'\(stall)\\/start'*) touch "$LOG/\(stall)" ;;
                *'thread\\/start'*) echo '{"id":'$id',"result":{"modelProvider":"openai","thread":{"id":"t"}}}' ;;
              esac
            done
            """))
            let task = Task { [request] in try await provider.reply(to: request) }
            let reached = folder.appendingPathComponent(stall).path
            for _ in 0..<500 where !FileManager.default.fileExists(atPath: reached) { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertTrue(FileManager.default.fileExists(atPath: reached), stall)
            let start = ContinuousClock.now
            task.cancel()
            _ = await task.result
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1), stall)
            await provider.stop()
        }
    }

    func testTextWaitingForAStuckToolIsDroppedWhenItIsNoLongerWanted() async throws {
        // Reads nothing until it’s told to, then keeps everything.
        let helper = try tool("helper", title: "Helper", #"while [ ! -f "$LOG/go" ]; do sleep 0.05; done; exec cat > "$LOG/input""#).start([])
        try helper.send(["text": String(repeating: "x", count: 500_000)])
        let wanted = Mutex(true)
        try helper.send(["text": "private"]) { wanted.withLock { $0 } }
        try helper.send(["text": "last"])
        wanted.withLock { $0 = false }
        try Data().write(to: folder.appendingPathComponent("go"))
        for _ in 0..<300 where !log("input").contains("last") { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(log("input").contains("last"))
        XCTAssertFalse(log("input").contains("private"))
        helper.stop()
    }

    func testAClaudeLauncherThatLeavesSomethingRunningStillTimesOut() async throws {
        let provider = try claude("sleep 5 & exit 0", timeout: .milliseconds(300))
        let start = ContinuousClock.now
        let problem = await failure(provider)
        XCTAssertEqual(problem, .unavailable)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
    }

    func testAToolThatStopsReadingCannotHoldUpItsTimeout() async throws {
        // Far more than a pipe holds.
        let long = SuggestionRequest(before: String(repeating: "long ", count: 100_000), after: "")
        let stuck = "exec sleep 30"
        let claude = try ClaudeCodeSuggestions(tool: tool("claude", title: "Claude Code", claudeStatus + "\n" + stuck), timeout: .milliseconds(300))
        let process = try tool("helper", title: "Helper", "trap '' TERM; while :; do sleep 1; done").start([])
        let start = ContinuousClock.now
        do {
            _ = try await claude.reply(to: long)
            XCTFail("A stuck tool answered")
        } catch { XCTAssertEqual(error as? SuggestionError, .unavailable) }
        for _ in 0..<5 { try process.send(["text": long.before]) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        try await Task.sleep(for: .milliseconds(200))
        process.stop()
        for _ in 0..<400 where process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(process.isRunning, "Ignoring the first request to quit must not keep it alive")

        let codex = try CodexSuggestions(tool: tool("codex", title: "Codex", stuck), timeout: .milliseconds(300))
        let problem = await failure(codex)
        XCTAssertEqual(problem, .unavailable)
        await codex.stop()
    }

    /// Uses the real tools and account: NEONINK_LIVE_SUGGESTIONS=1 script/check --filter SuggestionToolTests
    func testLiveTools() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NEONINK_LIVE_SUGGESTIONS"] == "1")
        let sample = SuggestionRequest(before: "# Moving day\n\nPack the kitchen first. The boxes are in the", after: "\n")
        for (name, provider) in [("claude", ClaudeCodeSuggestions() as any SuggestionProvider), ("codex", CodexSuggestions())] {
            await provider.prepare()
            try await Task.sleep(for: .seconds(1))
            for _ in 0..<2 {
                let start = ContinuousClock.now
                let reply = try await provider.reply(to: sample)
                print("LIVE", name, ContinuousClock.now - start, reply)
                XCTAssertNotNil(SuggestionText.clean(reply, for: sample), "\(name): \(reply)")
            }
            await provider.stop()
        }
    }
}
