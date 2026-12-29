import Foundation
import NeonInkMCP
import XCTest

final class MCPClientConfigurationTests: XCTestCase {
    private let helper = "/Applications/Neon Ink.app/Contents/Helpers/neonink"

    func testAllCasesMetadataAndProtocolVersion() {
        XCTAssertEqual(
            MCPClientConfiguration.allCases,
            [.codex, .codexApp, .claudeCode, .cursor, .stdio, .generic]
        )
        XCTAssertEqual(MCPClientConfiguration.tokenEnvironmentVariable, "NEON_INK_MCP_TOKEN")
        XCTAssertEqual(MCPServerConfiguration.protocolVersion, "2026-07-28")

        let titles = MCPClientConfiguration.allCases.map(\.title)
        XCTAssertEqual(titles, ["Codex in Terminal", "Codex app", "Claude Code", "Cursor", "Generic stdio", "Generic HTTP"])
    }

    func testCodexSnippetRunsHelperAndForwardsTokenByName() {
        let snippet = MCPClientConfiguration.codex.snippet(port: 43123, helper: helper)
        let expected = """
        [mcp_servers.neonink]
        command = "/Applications/Neon Ink.app/Contents/Helpers/neonink"
        args = ["mcp"]
        env = { NEON_INK_MCP_PORT = "43123" }
        env_vars = ["NEON_INK_MCP_TOKEN"]
        """
        XCTAssertEqual(snippet, expected)
        // Both read ~/.codex/config.toml, so one entry has to work for each.
        XCTAssertEqual(MCPClientConfiguration.codexApp.snippet(port: 43123, helper: helper), expected)
    }

    func testClaudeCodeSnippetIsValidJSONWithDollarBraceInterpolation() throws {
        let snippet = MCPClientConfiguration.claudeCode.snippet(port: 43123, helper: helper)
        XCTAssertFalse(snippet.contains("\\/"), "URL slashes should remain unescaped for copyability")

        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any]
        )
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let neonink = try XCTUnwrap(servers["neonink"] as? [String: Any])
        let headers = try XCTUnwrap(neonink["headers"] as? [String: String])

        XCTAssertEqual(neonink["type"] as? String, "http")
        XCTAssertEqual(neonink["url"] as? String, "http://127.0.0.1:43123/mcp")
        XCTAssertEqual(headers["Authorization"], "Bearer ${NEON_INK_MCP_TOKEN}")
    }

    func testLocalSetupUsesTheSavedLoginAndOnlySetsThePort() throws {
        let path = "/Users/sam/My \"Apps\" \\ é/Neon Ink.app/Contents/Helpers/neonink"
        let snippet = MCPClientConfiguration.localSnippet(port: 43123, helper: path)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: [String: Any]])
        let server = try XCTUnwrap(servers["neonink"])
        XCTAssertEqual(server["command"] as? String, path)
        XCTAssertEqual(server["args"] as? [String], ["mcp"])
        XCTAssertEqual(server["env"] as? [String: String], ["NEON_INK_MCP_PORT": "43123"])
        XCTAssertFalse(snippet.contains("TOKEN"))
    }

    func testHelperSnippetsAreValidJSONAndEscapePaths() throws {
        let path = "/Users/sam/My \"Apps\" \\ é/Neon Ink.app/Contents/Helpers/neonink"
        for (client, token) in [(MCPClientConfiguration.cursor, "${env:NEON_INK_MCP_TOKEN}"), (.stdio, "${NEON_INK_MCP_TOKEN}")] {
            let root = try JSONSerialization.jsonObject(with: Data(client.snippet(port: 43123, helper: path).utf8)) as? [String: Any]
            let servers = try XCTUnwrap(root?["mcpServers"] as? [String: Any])
            let neonink = try XCTUnwrap(servers["neonink"] as? [String: Any])
            XCTAssertEqual(neonink["command"] as? String, path)
            XCTAssertEqual(neonink["args"] as? [String], ["mcp"])
            XCTAssertEqual(neonink["env"] as? [String: String], ["NEON_INK_MCP_PORT": "43123", "NEON_INK_MCP_TOKEN": token])
        }
        XCTAssertTrue(MCPClientConfiguration.codex.snippet(port: 43123, helper: path)
            .contains(#"command = "/Users/sam/My \"Apps\" \\ é/Neon Ink.app/Contents/Helpers/neonink""#))
    }

    func testLocalConfigurationOnlyNeedsCommandAndArgumentsOnDefaultPort() throws {
        let snippet = MCPClientConfiguration.localSnippet(port: MCPServerConfiguration.defaultPort, helper: helper)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: [String: Any]])
        let server = try XCTUnwrap(servers["neonink"])
        XCTAssertEqual(Set(server.keys), ["command", "args"])
        XCTAssertEqual(server["command"] as? String, helper)
        XCTAssertEqual(server["args"] as? [String], ["mcp"])
    }

    func testPrivateHTTPConfigurationOnlyUsesTheAuthorizationHeaderForCredentials() throws {
        let token = "synthetic-bearer_for-PRIVATE-settings"
        let text = MCPClientConfiguration.generic.privateConfiguration(port: 43123, helper: "", token: token)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(object["url"] as? String, "http://127.0.0.1:43123/mcp")
        XCTAssertEqual(object["headers"] as? [String: String], ["Authorization": "Bearer \(token)"])
        XCTAssertFalse(text.contains("NEON_INK_MCP_TOKEN"))
        XCTAssertFalse(text.contains("\\/"))
    }

    func testAllManualCopiesMatchTheirMaskedPreviewAndNeedNoSubstitution() throws {
        let token = "synthetic_test_token_00000000000000000000000"
        for client in MCPClientConfiguration.allCases {
            let preview = client.maskedConfiguration(port: 43123, helper: helper)
            let copy = client.privateConfiguration(port: 43123, helper: helper, token: token)
            XCTAssertEqual(copy.components(separatedBy: token).count, 2, client.rawValue)
            XCTAssertEqual(copy.replacingOccurrences(of: token, with: "••••••••"), preview)
            XCTAssertFalse(copy.contains("${"))
            XCTAssertFalse(copy.contains("••••"))
            if client == .codex || client == .codexApp {
                XCTAssertTrue(copy.contains("NEON_INK_MCP_TOKEN = \"\(token)\""))
                XCTAssertFalse(copy.contains("env_vars"))
                continue
            }
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(copy.utf8)) as? [String: Any])
            let server = (root["mcpServers"] as? [String: [String: Any]])?["neonink"] ?? root
            if client.usesHelper {
                XCTAssertEqual((server["env"] as? [String: String])?["NEON_INK_MCP_TOKEN"], token)
            } else {
                XCTAssertEqual((server["headers"] as? [String: String])?["Authorization"], "Bearer " + token)
            }
        }
    }

    func testGenericSnippetIsValidJSONWithLoopbackEndpointAndBearerPlaceholder() throws {
        let snippet = MCPClientConfiguration.generic.snippet(port: 43123, helper: helper)
        XCTAssertFalse(snippet.contains("\\/"), "URL slashes should remain unescaped for copyability")

        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any]
        )
        let headers = try XCTUnwrap(root["headers"] as? [String: String])

        XCTAssertEqual(root["url"] as? String, "http://127.0.0.1:43123/mcp")
        XCTAssertEqual(headers["Authorization"], "Bearer ${NEON_INK_MCP_TOKEN}")
    }

    func testAllSnippetsUseLoopbackPlaceholderOnlyAndAvoidSecretsShellAndLegacyTransports() {
        let forbiddenFragments = [
            "0.0.0.0",
            "localhost",
            "neonink-mcp",
            "/sse",
            "\"sse\"",
            "curl ",
            "export ",
            "bash",
            "zsh",
            "`",
            "$("
        ]

        for port in [8080, 43123, 65535] {
            let expectedEndpoint = "http://127.0.0.1:\(port)/mcp"
            for configuration in MCPClientConfiguration.allCases {
                let snippet = configuration.snippet(port: port, helper: helper)
                XCTAssertEqual(snippet.contains(expectedEndpoint), !configuration.usesHelper)
                XCTAssertEqual(snippet.contains(helper), configuration.usesHelper)
                XCTAssertTrue(snippet.contains(String(port)))
                XCTAssertTrue(
                    snippet.contains(MCPClientConfiguration.tokenEnvironmentVariable),
                    "\(configuration.rawValue) must reference NEON_INK_MCP_TOKEN"
                )
                for forbidden in forbiddenFragments {
                    XCTAssertFalse(
                        snippet.contains(forbidden),
                        "\(configuration.rawValue) must not contain \(forbidden)"
                    )
                }
            }
        }
    }
}
