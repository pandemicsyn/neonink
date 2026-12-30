import Foundation
@testable import NeonInk
@testable import NeonInkKit
import XCTest

final class WritingAccountTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    private func fake(_ script: String) throws -> CommandLineTool {
        let file = folder.appendingPathComponent("fake")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return CommandLineTool(command: "fake", title: "Fake", directories: [folder])
    }

    func testMissingAndSeparateOpenRouter() async {
        let tool = CommandLineTool(command: "fake", title: "Fake", directories: [])
        let missing = await WritingAccountProbe.check(.codex, tool: tool, timeout: .seconds(5))
        let separate = await WritingAccountProbe.check(.openRouter, tool: tool, timeout: .seconds(5))
        XCTAssertEqual(missing, .missing)
        XCTAssertEqual(separate, .unknown)
    }

    func testClaudeRequiresKnownFirstPartySubscription() async throws {
        let cases: [(String, Int, WritingAccountStatus)] = [
            (#"{"loggedIn":false,"authMethod":"none"}"#, 1, .signedOut),
            (#"{"loggedIn":true,"authMethod":"api_key"}"#, 0, .otherAccount),
            (#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"bedrock","subscriptionType":"max"}"#, 0, .otherAccount),
            (#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":null}"#, 0, .unconfirmedPlan),
            (#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"new"}"#, 0, .unconfirmedPlan),
            (#"{"loggedIn":true,"authMethod":"unknown","apiProvider":"firstParty","subscriptionType":"max"}"#, 0, .unknown),
            (#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}"#, 0, .ready(models: WritingChoice.options(.claude))),
            (#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"max","apiKeySource":"api_key_helper"}"#, 0, .otherAccount),
            (#"{"loggedIn":true,"authMethod":"claude.ai","apiProvider":"firstParty","subscriptionType":"pro"}"#, 2, .unknown),
            ("invalid", 0, .unknown)
        ]
        for (json, code, expected) in cases {
            let tool = try fake("""
            [ "$#" = 4 ] && [ "$1" = --setting-sources ] && [ -z "$2" ] && [ "$3" = auth ] && [ "$4" = status ] || exit 2
            printf '%s' '\(json.replacingOccurrences(of: ",", with: ",\n"))'
            exit \(code)
            """)
            let status = await WritingAccountProbe.check(.claude, tool: tool, timeout: .seconds(5))
            XCTAssertEqual(status, expected, json)
        }
    }

    private func server(_ account: String, pages: [String] = []) throws -> CommandLineTool {
        var script = """
        [ "$1" = app-server ] || exit 2
        receive() {
          IFS= read -r line || exit 1
          printf '%s\\n' "$line" >> "$0.requests"
        }
        receive
        echo 'Starting up'
        echo '{"method":"notice"}'
        echo '{"id":1,"result":{}}'
        receive
        receive
        echo '{"id":2,"result":\(account)}'
        """
        for (index, page) in pages.enumerated() {
            script += "\nreceive\necho '{\"id\":\(index + 3),\"result\":\(page)}'"
        }
        return try fake(script)
    }

    func testCodexOnlyReadsAccountAndAvailableModels() async throws {
        let tool = try server(#"{"account":{"type":"chatgpt"}}"#, pages: [
            #"{"data":[{"model":"gpt-6-astra"},{"model":"unrelated"}],"nextCursor":"more"}"#,
            #"{"data":[{"model":"gpt-6-sol","hidden":true},{"model":"gpt-6-luna"},{"model":"gpt-6-astra"}]}"#
        ])
        let status = await WritingAccountProbe.check(.codex, tool: tool, timeout: .seconds(5))
        XCTAssertEqual(status, .ready(models: ["gpt-6-luna", "gpt-6-astra"]))
        let log = try Data(contentsOf: folder.appendingPathComponent("fake.requests"))
        let calls = try log.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(calls.compactMap { $0["method"] as? String }, ["initialize", "initialized", "account/read", "model/list", "model/list"])
        guard calls.count == 5 else { return }
        XCTAssertEqual(calls[2]["params"] as? [String: Bool], ["refreshToken": false])
        XCTAssertEqual((calls[4]["params"] as? [String: Any])?["cursor"] as? String, "more")
    }

    func testFreshCodexAccountOnlyChecksTheSignInAndDetectsADifferentUser() async throws {
        let tool = try server(#"{"account":{"type":"chatgpt"},"userId":"first"}"#)
        let first = try await WritingAccountProbe.currentCodexAccount(using: tool)
        let other = try server(#"{"account":{"type":"chatgpt"},"userId":"second"}"#)
        let second = try await WritingAccountProbe.currentCodexAccount(using: other)
        XCTAssertNotEqual(first, second)
        let log = try Data(contentsOf: folder.appendingPathComponent("fake.requests"))
        let calls = try log.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        let signIn = ["initialize", "initialized", "account/read"]
        XCTAssertEqual(calls.compactMap { $0["method"] as? String }, signIn + signIn)
    }

    func testCodexNeedsChatGPTAndCompatibleModel() async throws {
        let cases: [(String, WritingAccountStatus)] = [
            (#"{"account":null}"#, .signedOut),
            (#"{"account":{"type":"apiKey"}}"#, .otherAccount),
            ("{}", .unknown),
            (#"{"account":{"type":"chatgpt"}}"#, .unsupported)
        ]
        for (account, expected) in cases {
            let tool = try server(account, pages: [#"{"data":[{"model":"unrelated"}]}"#])
            let status = await WritingAccountProbe.check(.codex, tool: tool, timeout: .seconds(5))
            XCTAssertEqual(status, expected)
        }
    }

    func testTimeoutAndCancellationStopHelper() async throws {
        for cancel in [false, true] {
            let tool = try fake("""
            trap 'touch "$0.stopped"; exit 0' TERM
            touch "$0.started"
            while :; do sleep 0.05; done
            """)
            let timeout: Duration = cancel ? .seconds(20) : .seconds(1)
            let task = Task { await WritingAccountProbe.check(.codex, tool: tool, timeout: timeout) }
            try await waitForFile("fake.started")
            if cancel { task.cancel() }
            let status = await task.value
            XCTAssertEqual(status, .unknown)
            try await waitForFile("fake.stopped")
        }
    }

    private func waitForFile(_ name: String) async throws {
        let file = folder.appendingPathComponent(name)
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("Missing \(name)")
    }

    @MainActor
    func testLoginQuotesPathsAndUsesOnlyExplicitEnvironment() {
        let path = URL(fileURLWithPath: "/tmp/it's $(false)/claude")
        let script = WritingAccountSetup.loginScript(.claude, executable: path, environment: ["HOME": "/tmp/a'b"])
        XCTAssertTrue(script.contains(#"exec /usr/bin/env -i 'HOME=/tmp/a'\''b' 'TERM=xterm-256color' '/tmp/it'\''s $(false)/claude' auth login"#))
        let codex = WritingAccountSetup.loginScript(.codex, executable: URL(fileURLWithPath: "/tmp/codex"), environment: [:])
        XCTAssertTrue(WritingAccountSetup.loginInstructions(.claude).contains("claude auth login"))
        XCTAssertTrue(WritingAccountSetup.loginInstructions(.codex).contains("codex login"))
        XCTAssertTrue(codex.contains("'/tmp/codex' login"))
    }
}
