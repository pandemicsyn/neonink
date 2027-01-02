import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class AgentConversationTests: XCTestCase {
    private let document = DocumentID(libraryID: UUID(), relativePath: "Iceland/Print list.md")

    private func connection(_ kind: SuggestionServiceKind, voice: Bool, askLibraries: Set<UUID>? = nil, instructions: WritingInstructions = WritingInstructions(), script: String) throws -> (AgentConnection, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("synthetic-agent")
        try Data("#!/bin/sh\nLOG='\(folder.path)'\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        let tool = CommandLineTool(command: file.lastPathComponent, title: "Synthetic", directories: [folder])
        let agent = try AgentConnection(choice: WritingChoice(kind: kind), port: 7854, document: voice ? document : nil,
                                        tool: tool, instructions: instructions, askLibraries: askLibraries, resolveHelper: { _ in folder.appendingPathComponent("helper") })
        return (agent, folder)
    }

    func testReadOnlyProviderIsolation() async throws {
        let library = document.libraryID
        let helper = URL(fileURLWithPath: "/tmp/synthetic-helper")
        for kind in [SuggestionServiceKind.codex, .claude] {
            let agent = try AgentConnection(choice: WritingChoice(kind: kind), port: 7854, askLibraries: [library])
            agent.approve = { _, _ in XCTFail("Ask cannot grant extra permissions"); return true }
            let reply = await agent.codexDecision("item/commandExecution/requestApproval", [:], files: nil, allowed: { true })
            XCTAssertEqual(reply?["decision"] as? String, "decline")
            if kind == .codex {
                let start = agent.codexStart(helper, tools: [["name": "search"]])
                XCTAssertEqual(start["isolatedDynamicTools"] as? Bool, true)
                XCTAssertEqual(start["environments"] as? [String], [])
                XCTAssertNil(start["config"])
                XCTAssertEqual(start["dynamicTools"] as? [[String: String]], [["name": "search"]])
                XCTAssertEqual(agent.bridgeArguments, ["mcp", "--port", "7854", "--ask-libraries", library.uuidString])
            } else {
                let args = try agent.claudeArguments(helper, file: helper)
                XCTAssertTrue(args.contains("--strict-mcp-config"))
                XCTAssertTrue(args.contains("--disable-slash-commands"))
                XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--tools")) + 1], "")
                let config = args[try XCTUnwrap(args.firstIndex(of: "--mcp-config")) + 1]
                XCTAssertTrue(config.contains("--ask-libraries"))
                XCTAssertTrue(config.contains(library.uuidString))
            }
        }
    }

    func testIsolatedCodexForwardsOnlyDiscoveredTools() async throws {
        let (agent, folder) = try connection(.codex, voice: false, askLibraries: [document.libraryID], script: #"""
        while IFS= read -r line; do
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
          case "$line" in
            *'"initialize"'*) echo '{"id":'$id',"result":{"userAgent":"neon_ink/0.180.0 (test)"}}' ;;
            *'account\/read'*) echo '{"id":'$id',"result":{"account":{"type":"chatgpt"}}}' ;;
            *'thread\/start'*)
              printf '%s' "$line" > "$LOG/start"
              echo '{"id":'$id',"result":{"modelProvider":"openai","thread":{"id":"t"}}}' ;;
            *'turn\/start'*)
              echo '{"id":'$id',"result":{"turn":{"id":"u"}}}'
              echo '{"method":"item/tool/call","id":99,"params":{"threadId":"t","tool":"search","arguments":{"query":"ferry"}}}' ;;
            *'contentItems'*)
              printf '%s' "$line" > "$LOG/result"
              echo '{"method":"item/completed","params":{"threadId":"t","item":{"type":"agentMessage","text":"At noon"}}}'
              echo '{"method":"turn/completed","params":{"threadId":"t","turn":{"status":"completed"}}}' ;;
          esac
        done
        """#)
        defer { agent.stop() }
        let helper = folder.appendingPathComponent("helper")
        try Data(#"""
        #!/bin/sh
        IFS= read -r list || exit 1
        echo '{"id":1,"result":{"tools":[{"name":"search","inputSchema":{"type":"object"},"description":"Search notes"}]}}'
        IFS= read -r call || exit 1
        echo '{"id":2,"result":{"content":[{"type":"text","text":"Meet at noon"}]}}'
        """#.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let answer = try await agent.turn("Which ferry?") { true }
        XCTAssertEqual(answer, "At noon")
        let start = try String(contentsOf: folder.appendingPathComponent("start"), encoding: .utf8)
        XCTAssertTrue(start.contains("isolatedDynamicTools"))
        XCTAssertTrue(start.contains("Search notes"))
        XCTAssertTrue(try String(contentsOf: folder.appendingPathComponent("result"), encoding: .utf8).contains("Meet at noon"))
    }

    func testCodexUsesOneThreadForTwoTurnsAndSeparatesInstructions() async throws {
        var instructions = WritingInstructions()
        instructions.general = "Shared guidance"
        instructions.ask = "Ask guidance"
        let (agent, folder) = try connection(.codex, voice: false, instructions: instructions, script: #"""
        while IFS= read -r line; do
          printf '%s\n' "$line" >> "$LOG/log"
          id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p')
          case "$line" in
            *'"initialize"'*) echo '{"id":'$id',"result":{}}' ;;
            *'account\/read'*) echo '{"id":'$id',"result":{"account":{"type":"chatgpt"}}}' ;;
            *'thread\/start'*) echo '{"id":'$id',"result":{"modelProvider":"openai","thread":{"id":"t"}}}' ;;
            *'turn\/start'*)
              n=$((n+1))
              echo '{"id":'$id',"result":{"turn":{"id":"u"}}}'
              echo '{"method":"item/completed","params":{"threadId":"t","item":{"type":"agentMessage","phase":"commentary","text":"Ignore"}}}'
              echo '{"method":"item/completed","params":{"threadId":"t","item":{"type":"agentMessage","text":"Answer '$n'"}}}'
              echo '{"method":"turn/completed","params":{"threadId":"t","turn":{"status":"completed"}}}' ;;
          esac
        done
        """#)
        defer { agent.stop() }
        for i in 1...2 {
            let text = try await agent.turn("Question \(i)") { true }
            XCTAssertEqual(text, "Answer \(i)")
        }
        let lines = try String(contentsOf: folder.appendingPathComponent("log"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.filter { $0.contains("mcp_servers.neonink_mac") }.count, 1)
        XCTAssertEqual(lines.filter { $0.contains("additionalContext") }.count, 2)
        for line in lines where line.contains("additionalContext") {
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            let params = try XCTUnwrap(object["params"] as? [String: Any])
            let context = try XCTUnwrap(params["additionalContext"] as? [String: [String: String]])
            XCTAssertEqual(context, AgentInstructions.context(instructions.chatPrompt))
        }
        XCTAssertTrue(lines.contains { $0.contains("experimentalApi") })
        XCTAssertFalse(lines.contains { $0.contains("baseInstructions") || $0.contains("read-only") })
    }

    func testReadOnlyClaudeFollowUpReusesTheConnectionWithoutAnotherInit() async throws {
        let (agent, folder) = try connection(.claude, voice: false, askLibraries: [document.libraryID], script: #"""
        if [ "$3" = auth ]; then
          echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}'
          exit 0
        fi
        for arg in "$@"; do
          if [ -f "$arg" ]; then cat "$arg" > "$LOG/system"; fi
        done
        echo '{"type":"system","subtype":"init","tools":["mcp__neonink_mac__search"],"mcp_servers":[{"name":"neonink_mac","status":"connected"}]}'
        while IFS= read -r line; do
          n=$((n+1))
          echo '{"type":"result","is_error":false,"result":"Answer '$n'"}'
        done
        """#)
        defer { agent.stop() }
        for i in 1...2 {
            let answer = try await agent.turn("Question \(i)") { true }
            XCTAssertEqual(answer, "Answer \(i)")
        }
        let system = try String(contentsOf: folder.appendingPathComponent("system"), encoding: .utf8)
        XCTAssertEqual(system, WritingInstructions().readOnlyPrompt)
        XCTAssertFalse(system.contains("Commit with preview false"))
    }

    func testClaudeVoiceDeclinesPromptsAndEditsTheSnapshot() async throws {
        let (agent, folder) = try connection(.claude, voice: true, script: #"""
        if [ "$3" = auth ]; then
          echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}'
          exit 0
        fi
        printf '%s\n' "$@" > "$LOG/arguments"
        for arg in "$@"; do
          if [ -f "$arg" ]; then cat "$arg" > "$LOG/system"; fi
        done
        IFS= read -r line || exit 1
        printf '%s' "$line" > "$LOG/request"
        echo '{"type":"system","subtype":"init","mcp_servers":[{"name":"neonink_mac","status":"connected"}]}'
        echo '{"type":"control_request","request_id":"1","request":{"subtype":"can_use_tool","tool_name":"AskUserQuestion","input":{}}}'
        IFS= read -r response || exit 1
        printf '%s' "$response" > "$LOG/response"
        printf '%s\n' '{"type":"result","is_error":false,"result":"{\"insert\":\"Frame 17\"}"}'
        """#)
        agent.approve = { _, _ in XCTFail("Voice must not ask questions"); return true }
        let edit = try VoiceEdit(note: "Print: ", selection: NSRange(location: 7, length: 0), transcript: "Add the chosen frame")
        var instructions = WritingInstructions()
        instructions.general = "Shared voice guidance"
        instructions.voice += "\nUse short headings."
        let system = instructions.voicePrompt(style: "Synthetic vocabulary", tools: true)
        let reply = try await agent.edit(edit.prompt, system: system) { true }
        XCTAssertEqual(try edit.replacement(for: reply).text, "Frame 17")
        func log(_ name: String) throws -> String { try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
        XCTAssertTrue(try log("response").contains("deny"))
        XCTAssertTrue(try log("request").contains("Print list.md"))
        XCTAssertEqual(try log("system"), system)
        XCTAssertTrue(try log("system").contains("Never ask questions"))
        XCTAssertTrue(try log("system").contains("Synthetic vocabulary"))
        XCTAssertFalse(try log("arguments").contains("Synthetic vocabulary"))
        XCTAssertTrue(try log("arguments").contains("--append-system-prompt-file"))
        XCTAssertTrue(agent.closed)
    }

    func testInstructionsStayBoundedAndContextIsData() throws {
        let text = String(repeating: "🌊", count: 2500)
        let context = AgentInstructions.context(text)
        XCTAssertTrue(context.values.allSatisfy { ($0["value"]?.utf8.count ?? .max) <= 3900 })
        XCTAssertEqual(context.keys.sorted().compactMap { context[$0]?["value"] }.joined(), text)
        let request = try AgentInstructions.input("Where?", document: nil, selection: "Excluded")
        XCTAssertFalse(request.contains("Excluded"))
        XCTAssertFalse(VoiceEdit.completedElsewhere(#"{"completedElsewhere":true,"insert":"wrong"}"#))
        XCTAssertTrue(VoiceEdit.completedElsewhere(#"{"completedElsewhere":true}"#))
    }

    func testApprovalsRequireFileDetailsAndCurrentAccess() async throws {
        let (agent, _) = try connection(.codex, voice: false, script: "")
        let method = "item/fileChange/requestApproval"
        let missing = await agent.codexDecision(method, [:], files: nil) { true }
        XCTAssertEqual(missing?["decision"] as? String, "decline")
        XCTAssertEqual(agent.waiting, false)
        var access = true
        agent.approve = { _, details in
            XCTAssertTrue(details.contains("Plan.md"))
            XCTAssertTrue(details.contains("+Frame 17"))
            access = false
            return true
        }
        let declined = await agent.codexDecision(method, [:], files: [["path": "Plan.md", "diff": "+Frame 17"]]) { access }
        XCTAssertEqual(declined?["decision"] as? String, "decline")
        agent.approve = { _, _ in true }
        let allowed = await agent.codexDecision("item/permissions/requestApproval", ["permissions": ["network": ["enabled": true]]], files: nil) { true }
        XCTAssertEqual(allowed?["scope"] as? String, "turn")
    }

    func testStopPreservesEarlierAnswersAndIgnoresLateResponse() async throws {
        let conversation = AgentConversation()
        conversation.stop()
        XCTAssertNil(conversation.error)
        let (agent, _) = try connection(.codex, voice: false, script: "")
        conversation.send("First", connect: { agent }) { _ in "Saved" }
        while conversation.busy { await Task.yield() }
        conversation.send("Next", connect: { agent }) { _ in
            try? await Task.sleep(for: .seconds(2))
            return "Late"
        }
        await Task.yield()
        conversation.stop()
        await Task.yield()
        XCTAssertTrue(agent.closed)
        XCTAssertTrue(conversation.ended)
        XCTAssertEqual(conversation.messages.map(\.answer), ["Saved"])
        conversation.reset()
        XCTAssertTrue(conversation.messages.isEmpty)
        XCTAssertFalse(conversation.ended)
    }

    func testReceiptsRequireActualNeonInkWrites() {
        var saves = AgentSaves()
        let saved = #"{"path":"Plan.md","resulting_revision":"r1","applied":true,"preview":false}"#
        var item: [String: Any] = ["type": "mcpToolCall", "server": "other", "tool": "update_section", "status": "completed",
                                   "result": ["content": [["text": saved]]]]
        saves.codex(item)
        item["server"] = "neonink_mac"
        item["status"] = "failed"
        saves.codex(item)
        XCTAssertTrue(saves.paths.isEmpty)
        item["status"] = "completed"
        saves.codex(item)
        XCTAssertEqual(saves.paths, ["Plan.md"])
        let call = ["type": "tool_use", "name": "mcp__neonink_mac__create_document", "id": "1"]
        let event = ["message": ["content": [["type": "tool_result", "tool_use_id": "1",
                                              "content": saved.replacingOccurrences(of: "Plan", with: "Print")]]]]
        saves.claudeResult(event)
        XCTAssertEqual(saves.paths, ["Plan.md"])
        saves.claudeCall(call)
        saves.claudeResult(event)
        XCTAssertEqual(saves.paths, ["Plan.md", "Print.md"])
    }

    func testVoiceSubmissionAndUnsupportedCompletion() async throws {
        for connected in [true, false] {
            let status = connected ? "connected" : "failed"
            let (agent, _) = try connection(.claude, voice: true, script: #"""
            if [ "$3" = auth ] && [ "$2" = user ]; then
              echo '{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}'
              exit 0
            fi
            IFS= read -r line || exit 1
            echo '{"type":"system","subtype":"init","mcp_servers":[{"name":"neonink_mac","status":"\#(status)"}]}'
            printf '%s\n' '{"type":"result","is_error":false,"result":"{\"completedElsewhere\":true}"}'
            """#)
            var sent = false
            agent.submitted = { sent = true }
            do {
                _ = try await agent.edit("{}", system: "Edit") { true }
                XCTFail("An unverified save must leave the transcript available")
            } catch AgentConnection.Failure.disconnected {
                XCTAssertFalse(connected)
            } catch VoiceEdit.Failure.invalid {
                XCTAssertTrue(connected)
            }
            XCTAssertTrue(sent)
            XCTAssertTrue(agent.closed)
        }
    }

    func testVoicePreflightFailureHasNoSubmission() async throws {
        let (agent, _) = try connection(.claude, voice: true, script: """
        echo '{"loggedIn":false}'
        exit 1
        """)
        agent.submitted = { XCTFail("No request should be sent") }
        do {
            _ = try await agent.edit("{}", system: "Edit") { true }
            XCTFail("Expected sign-in error")
        } catch SuggestionError.signedOut {}
    }
}
