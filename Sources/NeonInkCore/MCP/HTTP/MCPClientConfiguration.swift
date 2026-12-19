import Foundation

/// Copyable Streamable HTTP configuration templates for connecting MCP clients to Neon Ink's
/// loopback endpoint (`http://127.0.0.1:<port>/mcp`).
///
/// Neon Ink's embedded Streamable HTTP service targets MCP `2026-07-28` only. Templates reference
/// `NEON_INK_MCP_TOKEN` using each client's declarative environment variable syntax and never embed
/// raw secrets or shell commands.
public enum MCPClientConfiguration: String, CaseIterable, Sendable {
    case codex
    case claudeCode
    case cursor
    case generic

    /// Environment variable name used across all generated client configuration templates.
    public static let tokenEnvironmentVariable = "NEON_INK_MCP_TOKEN"

    /// Default MCP server entry name used in declarative client configurations.
    public static let serverName = "neonink"

    /// Minimum required MCP protocol revision for Neon Ink's embedded Streamable HTTP endpoint.
    public static let minimumProtocolVersion = "2026-07-28"

    public var title: String {
        switch self {
        case .codex:
            return "Codex"
        case .claudeCode:
            return "Claude Code"
        case .cursor:
            return "Cursor"
        case .generic:
            return "Generic HTTP"
        }
    }

    /// Returns a copyable Streamable HTTP configuration snippet pointing to `127.0.0.1:<port>/mcp`
    /// and referencing `NEON_INK_MCP_TOKEN` without embedding secrets or shell commands.
    public func snippet(port: Int) -> String {
        let endpoint = "http://127.0.0.1:\(port)/mcp"
        let envVar = Self.tokenEnvironmentVariable
        let serverName = Self.serverName

        switch self {
        case .codex:
            return """
            [mcp_servers.\(serverName)]
            url = "\(endpoint)"
            bearer_token_env_var = "\(envVar)"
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
            return """
            {
              "mcpServers": {
                "\(serverName)": {
                  "url": "\(endpoint)",
                  "headers": {
                    "Authorization": "Bearer ${env:\(envVar)}"
                  }
                }
              }
            }
            """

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
