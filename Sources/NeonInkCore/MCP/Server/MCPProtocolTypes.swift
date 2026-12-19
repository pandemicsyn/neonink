import Foundation

public enum MCPProtocolVersion {
    /// Supported MCP protocol revisions ordered newest-first.
    public static let supportedVersions: [String] = [
        "2025-11-25",
        "2025-06-18",
        "2025-03-26",
        "2024-11-05"
    ]

    public static let latestVersion: String = "2025-11-25"

    /// Negotiates the protocol version according to the MCP lifecycle specification:
    /// echo the client's requested version when supported; otherwise return the latest supported version.
    public static func negotiate(requested: String) -> String {
        if supportedVersions.contains(requested) {
            return requested
        }
        return latestVersion
    }

    public static func supportsToolAnnotations(_ version: String) -> Bool {
        version == "2025-11-25" || version == "2025-06-18" || version == "2025-03-26"
    }

    public static func supportsServerInfoTitle(_ version: String) -> Bool {
        version == "2025-11-25" || version == "2025-06-18"
    }

    public static func supportsStructuredContent(_ version: String) -> Bool {
        version == "2025-11-25" || version == "2025-06-18"
    }
}

/// JSON-RPC 2.0 / MCP request identifier (string or integer; never null for valid MCP requests).
public enum MCPRequestID: Equatable, Hashable, Sendable {
    case int(Int64)
    case string(String)
}

extension MCPRequestID: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else {
            throw DecodingError.typeMismatch(
                MCPRequestID.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "MCP request id must be an integer or string."
                )
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .int(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        }
    }
}

public enum MCPJSONRPCErrorCode: Int, Codable, Equatable, Sendable {
    case parseError = -32700
    case invalidRequest = -32600
    case methodNotFound = -32601
    case invalidParams = -32602
    case internalError = -32603
    case serverNotInitialized = -32002
}

public struct MCPJSONRPCErrorObject: Codable, Equatable, Sendable {
    public let code: Int
    public let message: String
    public let data: MCPJSONValue?

    public init(code: MCPJSONRPCErrorCode, message: String, data: MCPJSONValue? = nil) {
        self.code = code.rawValue
        self.message = message
        self.data = data
    }

    public init(code: Int, message: String, data: MCPJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct MCPJSONRPCResponse: Equatable, Sendable {
    public let jsonrpc: String
    public let id: MCPRequestID?
    public let result: MCPJSONValue?
    public let error: MCPJSONRPCErrorObject?

    public static func success(id: MCPRequestID, result: MCPJSONValue) -> MCPJSONRPCResponse {
        MCPJSONRPCResponse(jsonrpc: "2.0", id: id, result: result, error: nil)
    }

    public static func failure(
        id: MCPRequestID?,
        code: MCPJSONRPCErrorCode,
        message: String,
        data: MCPJSONValue? = nil
    ) -> MCPJSONRPCResponse {
        MCPJSONRPCResponse(
            jsonrpc: "2.0",
            id: id,
            result: nil,
            error: MCPJSONRPCErrorObject(code: code, message: message, data: data)
        )
    }
}

extension MCPJSONRPCResponse: Encodable {
    private enum CodingKeys: String, CodingKey {
        case jsonrpc
        case id
        case result
        case error
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(jsonrpc, forKey: .jsonrpc)
        if let id {
            try container.encode(id, forKey: .id)
        } else {
            try container.encodeNil(forKey: .id)
        }
        if let error {
            try container.encode(error, forKey: .error)
        } else if let result {
            try container.encode(result, forKey: .result)
        } else {
            try container.encode(MCPJSONValue.object([:]), forKey: .result)
        }
    }
}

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

public struct MCPClientInfo: Codable, Equatable, Sendable {
    public let name: String
    public let version: String

    public init(name: String, version: String) {
        self.name = name
        self.version = version
    }
}

public struct MCPToolCapabilities: Codable, Equatable, Sendable {
    public let listChanged: Bool

    public init(listChanged: Bool = false) {
        self.listChanged = listChanged
    }
}

public struct MCPServerCapabilities: Codable, Equatable, Sendable {
    public let tools: MCPToolCapabilities

    public init(tools: MCPToolCapabilities = MCPToolCapabilities(listChanged: false)) {
        self.tools = tools
    }
}

public struct MCPInitializeResult: Codable, Equatable, Sendable {
    public let protocolVersion: String
    public let capabilities: MCPServerCapabilities
    public let serverInfo: MCPServerInfo
    public let instructions: String?

    public init(
        protocolVersion: String,
        capabilities: MCPServerCapabilities = MCPServerCapabilities(),
        serverInfo: MCPServerInfo = MCPServerInfo(),
        instructions: String? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.capabilities = capabilities
        self.serverInfo = serverInfo
        self.instructions = instructions
    }
}

public struct MCPToolAnnotations: Codable, Equatable, Sendable {
    public let readOnlyHint: Bool?
    public let destructiveHint: Bool?
    public let idempotentHint: Bool?
    public let openWorldHint: Bool?

    public init(
        readOnlyHint: Bool? = nil,
        destructiveHint: Bool? = nil,
        idempotentHint: Bool? = nil,
        openWorldHint: Bool? = nil
    ) {
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

public struct MCPToolDefinition: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let inputSchema: MCPJSONValue
    public let annotations: MCPToolAnnotations?

    public init(
        name: String,
        description: String,
        inputSchema: MCPJSONValue,
        annotations: MCPToolAnnotations? = nil
    ) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
        self.annotations = annotations
    }
}

public struct MCPListToolsResult: Codable, Equatable, Sendable {
    public let tools: [MCPToolDefinition]

    public init(tools: [MCPToolDefinition]) {
        self.tools = tools
    }
}

public struct MCPToolContent: Codable, Equatable, Sendable {
    public let type: String
    public let text: String

    public static func text(_ value: String) -> MCPToolContent {
        MCPToolContent(type: "text", text: value)
    }

    public init(type: String, text: String) {
        self.type = type
        self.text = text
    }
}

public struct MCPToolCallResult: Codable, Equatable, Sendable {
    public let content: [MCPToolContent]
    public let structuredContent: MCPJSONValue?
    public let isError: Bool

    public init(
        content: [MCPToolContent],
        structuredContent: MCPJSONValue? = nil,
        isError: Bool = false
    ) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }
}
