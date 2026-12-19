import Foundation
import MCP

public struct MCPServerConfiguration: Equatable, Sendable {
    /// The endpoint serves one protocol revision. Use it for both the SDK
    /// and HTTP validation so the setup instructions match the running app.
    public static let protocolVersion = MCP.Version.v2026_07_28
    public static let defaultPort = 7483

    public let serverInfo: MCPServerInfo
    public let limits: MCPInputLimits
    public let instructions: String

    public init(
        serverInfo: MCPServerInfo = MCPServerInfo(),
        limits: MCPInputLimits = .default,
        instructions: String = MCPServerConfiguration.defaultInstructions
    ) {
        self.serverInfo = serverInfo
        self.limits = limits
        self.instructions = instructions
    }

    public static let defaultInstructions = """
    Neon Ink local MCP service for Markdown and standalone HTML documents in explicitly shared libraries. \
    No libraries are shared by default. Write tools default to preview: true; pass preview: false explicitly to commit changes. \
    Edits and review requests require expected_revision (lowercase 64-character SHA-256).
    """
}
