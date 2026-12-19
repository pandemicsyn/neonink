import Foundation

public struct MCPServerInfo: Codable, Equatable, Sendable {
    public static let defaultName = "neonink-mcp"
    public static let defaultVersion = "0.1.0"
    public static let defaultTitle = "Neon Ink MCP Server"

    public let name: String
    public let version: String
    public let title: String?

    public init(
        name: String = MCPServerInfo.defaultName,
        version: String = MCPServerInfo.defaultVersion,
        title: String? = MCPServerInfo.defaultTitle
    ) {
        self.name = name
        self.version = version
        self.title = title
    }
}
