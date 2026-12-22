import Foundation
@testable import NeonInkCore
import NeonInkMCP
import XCTest

final class MCPClientConfigurationTests: XCTestCase {
    func testAllCasesMetadataAndProtocolVersion() {
        XCTAssertEqual(
            MCPClientConfiguration.allCases,
            [.codex, .claudeCode, .claudeDesktop, .cursor, .generic]
        )
        XCTAssertEqual(MCPClientConfiguration.tokenEnvironmentVariable, "NEON_INK_MCP_TOKEN")
        XCTAssertEqual(MCPServerConfiguration.protocolVersion, "2026-07-28")

        let titles = MCPClientConfiguration.allCases.map(\.title)
        XCTAssertEqual(titles, ["Codex", "Claude Code", "Claude Desktop", "Cursor", "Generic HTTP"])
        XCTAssertEqual(Set(titles).count, MCPClientConfiguration.allCases.count)
    }

    func testCodexSnippetUsesTOMLAndBearerTokenEnvVar() {
        let snippet = MCPClientConfiguration.codex.snippet(port: 43123)
        let expected = """
        [mcp_servers.neonink]
        url = "http://127.0.0.1:43123/mcp"
        bearer_token_env_var = "NEON_INK_MCP_TOKEN"
        """
        XCTAssertEqual(snippet, expected)
    }

    func testClaudeCodeSnippetIsValidJSONWithDollarBraceInterpolation() throws {
        let snippet = MCPClientConfiguration.claudeCode.snippet(port: 43123)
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

    func testClaudeDesktopSnippetLaunchesPinnedBridgeWithModernProtocolAndTokenPlaceholder() throws {
        let snippet = MCPClientConfiguration.claudeDesktop.snippet(port: 43123)
        XCTAssertFalse(snippet.contains("\\/"), "URL slashes should remain unescaped for copyability")

        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any]
        )
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let neonink = try XCTUnwrap(servers["neonink"] as? [String: Any])
        let args = try XCTUnwrap(neonink["args"] as? [String])
        let env = try XCTUnwrap(neonink["env"] as? [String: String])

        XCTAssertEqual(neonink["command"] as? String, "npx")
        XCTAssertNil(neonink["url"], "Claude Desktop config entries launch stdio servers only")
        XCTAssertEqual(
            args,
            [
                "-y",
                "mcp-remote@0.19.0",
                "http://127.0.0.1:43123/mcp",
                "--transport",
                "http-only",
                "--protocol",
                "auto",
                "--no-oauth",
                "--header",
                "Authorization: Bearer ${NEON_INK_MCP_TOKEN}"
            ]
        )
        XCTAssertEqual(env, ["NEON_INK_MCP_TOKEN": "<paste token from Copy Token>"])
        XCTAssertEqual(MCPClientConfiguration.claudeDesktopBridgePackage, "mcp-remote@0.19.0")
    }

    func testOnlyClaudeDesktopHasSetupNote() throws {
        let note = try XCTUnwrap(MCPClientConfiguration.claudeDesktop.setupNote)
        XCTAssertTrue(note.contains("claude_desktop_config.json"))
        XCTAssertTrue(note.contains("Node.js"))
        XCTAssertFalse(note.contains("\\"), "Line continuations should not leak into the note")

        for configuration in MCPClientConfiguration.allCases where configuration != .claudeDesktop {
            XCTAssertNil(configuration.setupNote, "\(configuration.rawValue) should not show a setup note")
        }
    }

    func testCursorSnippetIsValidJSONWithEnvColonInterpolation() throws {
        let snippet = MCPClientConfiguration.cursor.snippet(port: 43123)
        XCTAssertFalse(snippet.contains("\\/"), "URL slashes should remain unescaped for copyability")

        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any]
        )
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        let neonink = try XCTUnwrap(servers["neonink"] as? [String: Any])
        let headers = try XCTUnwrap(neonink["headers"] as? [String: String])

        XCTAssertNil(neonink["type"])
        XCTAssertEqual(neonink["url"] as? String, "http://127.0.0.1:43123/mcp")
        XCTAssertEqual(headers["Authorization"], "Bearer ${env:NEON_INK_MCP_TOKEN}")
    }

    func testGenericSnippetIsValidJSONWithLoopbackEndpointAndBearerPlaceholder() throws {
        let snippet = MCPClientConfiguration.generic.snippet(port: 43123)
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
                let snippet = configuration.snippet(port: port)
                XCTAssertTrue(
                    snippet.contains(expectedEndpoint),
                    "\(configuration.rawValue) must include \(expectedEndpoint)"
                )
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
                // Only Claude Desktop needs a launched bridge, because its config file is stdio-only.
                if configuration != .claudeDesktop {
                    for launchKey in ["\"command\"", "\"args\"", "\"env\""] {
                        XCTAssertFalse(
                            snippet.contains(launchKey),
                            "\(configuration.rawValue) must not contain \(launchKey)"
                        )
                    }
                }
            }
        }
    }
}
