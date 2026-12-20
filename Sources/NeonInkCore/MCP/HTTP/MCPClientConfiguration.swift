import Foundation

/// Copyable Streamable HTTP configuration templates for connecting MCP clients to Neon Ink's
/// loopback endpoint (`http://127.0.0.1:<port>/mcp`).
///
/// Neon Ink's embedded Streamable HTTP service targets MCP `2026-07-28` only. Templates reference
/// `NEON_INK_MCP_TOKEN` using each client's declarative environment variable syntax and never embed
/// raw secrets or shell commands.
///
/// Claude Desktop only launches local stdio servers, so its template starts a pinned
/// ``claudeDesktopBridgePackage`` with `npx` (no shell). The bridge speaks the `2026-07-28` era to
/// Neon Ink with `--protocol auto` and expands `${NEON_INK_MCP_TOKEN}` from the `env` entry itself,
/// which keeps the token out of the process arguments.
public enum MCPClientConfiguration: String, CaseIterable, Sendable {
    case codex
    case claudeCode
    case claudeDesktop
    case cursor
    case generic

    /// Environment variable name used across all generated client configuration templates.
    public static let tokenEnvironmentVariable = "NEON_INK_MCP_TOKEN"

    /// Default MCP server entry name used in declarative client configurations.
    public static let serverName = "neonink"

    /// Exact `mcp-remote` release launched by the Claude Desktop template. Pinned so a bridge
    /// update is a reviewed change rather than whatever `npx` resolves at launch.
    public static let claudeDesktopBridgePackage = "mcp-remote@0.19.0"

    /// Placeholder the person replaces with the value from **Copy Token**.
    public static let tokenPlaceholder = "<paste token from Copy Token>"

    public var title: String {
        switch self {
        case .codex:
            return "Codex"
        case .claudeCode:
            return "Claude Code"
        case .claudeDesktop:
            return "Claude Desktop"
        case .cursor:
            return "Cursor"
        case .generic:
            return "Generic HTTP"
        }
    }

    /// Short setup guidance shown below the snippet, or `nil` when the snippet speaks for itself.
    public var setupNote: String? {
        switch self {
        case .claudeDesktop:
            return """
            Add this to claude_desktop_config.json, replace the placeholder with your token and \
            restart Claude Desktop. Claude Desktop reaches Neon Ink through the mcp-remote bridge, \
            which needs Node.js.
            """
        case .codex, .claudeCode, .cursor, .generic:
            return nil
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

        case .claudeDesktop:
            return """
            {
              "mcpServers": {
                "\(serverName)": {
                  "command": "npx",
                  "args": [
                    "-y",
                    "\(Self.claudeDesktopBridgePackage)",
                    "\(endpoint)",
                    "--transport",
                    "http-only",
                    "--protocol",
                    "auto",
                    "--no-oauth",
                    "--header",
                    "Authorization: Bearer ${\(envVar)}"
                  ],
                  "env": {
                    "\(envVar)": "\(Self.tokenPlaceholder)"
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
