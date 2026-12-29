import Foundation

/// Configuration for connecting MCP clients to Neon Ink.
///
/// The loopback endpoint (`http://127.0.0.1:<port>/mcp`) serves MCP `2026-07-28` only. Clients that
/// still open with `initialize` run the bundled helper, which accepts both. Templates reference
/// `NEON_INK_MCP_TOKEN` using each client's declarative environment variable syntax and never embed
/// raw secrets or shell commands. Only an explicit private copy includes a credential.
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

    /// The helper reads its saved sign-in. No environment placeholder is needed.
    public static func localSnippet(port: Int, helper: String) -> String {
        helperJSON(helper, port: port, token: nil)
    }

    private static func helperJSON(_ helper: String, port: Int, token: String?) -> String {
        let credential = token.map { ",\n        \"\(tokenEnvironmentVariable)\": \(quoted($0))" } ?? ""
        let environment = port == MCPServerConfiguration.defaultPort && token == nil ? "" : """
        ,
              "env": {
                "NEON_INK_MCP_PORT": "\(port)"\(credential)
              }
        """
        return
            """
            {
              "mcpServers": {
                "\(serverName)": {
                  "command": \(quoted(helper)),
                  "args": ["mcp"]\(environment)
                }
              }
            }
            """
    }

    /// Returns a copyable example that references `NEON_INK_MCP_TOKEN` without embedding secrets or
    /// shell commands. `helper` is the absolute path to the app’s bundled `neonink`.
    public func snippet(port: Int, helper: String) -> String {
        configuration(port: port, helper: helper, token: nil)
    }

    /// Never read a secret to draw the preview.
    package func maskedConfiguration(port: Int, helper: String) -> String {
        configuration(port: port, helper: helper, token: "••••••••")
    }

    /// Only the private clipboard action should supply a token.
    package func privateConfiguration(port: Int, helper: String, token: String) -> String {
        configuration(port: port, helper: helper, token: token)
    }

    private func configuration(port: Int, helper: String, token: String?) -> String {
        let endpoint = "http://127.0.0.1:\(port)/mcp"
        let envVar = Self.tokenEnvironmentVariable
        let serverName = Self.serverName
        let bearer = Self.quoted("Bearer " + (token ?? "${\(envVar)}"))

        switch self {
        case .codex, .codexApp:
            let environment = token.map {
                "env = { NEON_INK_MCP_PORT = \"\(port)\", \(envVar) = \(Self.quoted($0)) }"
            } ?? """
            env = { NEON_INK_MCP_PORT = "\(port)" }
            env_vars = ["\(envVar)"]
            """
            return """
            [mcp_servers.\(serverName)]
            command = \(Self.quoted(helper))
            args = ["mcp"]
            \(environment)
            """

        case .claudeCode:
            return """
            {
              "mcpServers": {
                "\(serverName)": {
                  "type": "http",
                  "url": "\(endpoint)",
                  "headers": {
                    "Authorization": \(bearer)
                  }
                }
              }
            }
            """

        case .cursor:
            return Self.helperJSON(helper, port: port, token: token ?? "${env:\(envVar)}")

        case .stdio:
            return Self.helperJSON(helper, port: port, token: token ?? "${\(envVar)}")

        case .generic:
            return """
            {
              "url": "\(endpoint)",
              "headers": {
                "Authorization": \(bearer)
              }
            }
            """
        }
    }
}
