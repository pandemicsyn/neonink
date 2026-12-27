import Foundation

/// Copyable templates for connecting MCP clients to Neon Ink.
///
/// The loopback endpoint (`http://127.0.0.1:<port>/mcp`) serves MCP `2026-07-28` only. Clients that
/// still open with `initialize` run the bundled helper, which accepts both. Templates reference
/// `NEON_INK_MCP_TOKEN` using each client's declarative environment variable syntax and never embed
/// raw secrets or shell commands.
public enum MCPClientConfiguration: String, CaseIterable, Sendable {
    /// Codex started from a Terminal window, which passes the token along.
    case codex
    /// The Codex Mac app. It shares the configuration file and uses a saved sign-in.
    case codexApp
    case claudeCode
    case cursor
    case stdio
    case generic

    /// Environment variable name used across all generated client configuration templates.
    public static let tokenEnvironmentVariable = "NEON_INK_MCP_TOKEN"

    /// Default MCP server entry name used in declarative client configurations.
    public static let serverName = "neonink"

    public var title: String {
        switch self {
        case .codex:
            return "Codex in Terminal"
        case .codexApp:
            return "Codex app"
        case .claudeCode:
            return "Claude Code"
        case .cursor:
            return "Cursor"
        case .stdio:
            return "Generic stdio"
        case .generic:
            return "Generic HTTP"
        }
    }

    /// Whether the example launches the helper inside the app instead of using HTTP.
    public var usesHelper: Bool {
        switch self {
        case .codex, .codexApp, .cursor, .stdio: true
        case .claudeCode, .generic: false
        }
    }

    /// Quote a path for JSON or a TOML basic string, which share these escapes.
    private static func quoted(_ value: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    private static func helperJSON(_ helper: String, port: Int, token: String) -> String {
        """
        {
          "mcpServers": {
            "\(serverName)": {
              "command": \(quoted(helper)),
              "args": ["mcp"],
              "env": {
                "NEON_INK_MCP_PORT": "\(port)",
                "\(tokenEnvironmentVariable)": "\(token)"
              }
            }
          }
        }
        """
    }

    /// Returns a copyable example that references `NEON_INK_MCP_TOKEN` without embedding secrets or
    /// shell commands. `helper` is the absolute path to the app’s bundled `neonink`.
    public func snippet(port: Int, helper: String) -> String {
        let endpoint = "http://127.0.0.1:\(port)/mcp"
        let envVar = Self.tokenEnvironmentVariable
        let serverName = Self.serverName

        switch self {
        case .codex, .codexApp:
            return """
            [mcp_servers.\(serverName)]
            command = \(Self.quoted(helper))
            args = ["mcp"]
            env = { NEON_INK_MCP_PORT = "\(port)" }
            env_vars = ["\(envVar)"]
            """

        case .claudeCode:
            return """
            {
              "mcpServers": {
                "\(serverName)": {
                  "type": "http",
                  "url": "\(endpoint)",
                  "headers": {
                    "Authorization": "Bearer ${\(envVar)}"
                  }
                }
              }
            }
            """

        case .cursor:
            return Self.helperJSON(helper, port: port, token: "${env:\(envVar)}")

        case .stdio:
            return Self.helperJSON(helper, port: port, token: "${\(envVar)}")

        case .generic:
            return """
            {
              "url": "\(endpoint)",
              "headers": {
                "Authorization": "Bearer ${\(envVar)}"
              }
            }
            """
        }
    }
}
