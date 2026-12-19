import Foundation

public struct MCPServerConfiguration: Equatable, Sendable {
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
