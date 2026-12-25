import Foundation

public struct MCPServerInfo: Codable, Equatable, Sendable {
    public static let defaultName = "neonink-mcp"
    /// Version of the tool set, independent of the Mac app and the MCP protocol revision.
    public static let defaultVersion = "0.2.0"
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
