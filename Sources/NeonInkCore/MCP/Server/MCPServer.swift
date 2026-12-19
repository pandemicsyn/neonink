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
    Neon Ink local MCP server for Markdown and standalone HTML documents in explicitly shared libraries. \
    No libraries are shared by default. Write tools default to preview: true; pass preview: false explicitly to commit changes. \
    Edits and review requests require expected_revision (lowercase 64-character SHA-256).
    """
}

public struct MCPServerSessionState: Equatable, Sendable {
    public let isInitialized: Bool
    public let negotiatedProtocolVersion: String?
    public let clientInfo: MCPClientInfo?
    public let receivedInitializedNotification: Bool

    public init(
        isInitialized: Bool,
        negotiatedProtocolVersion: String?,
        clientInfo: MCPClientInfo?,
        receivedInitializedNotification: Bool
    ) {
        self.isInitialized = isInitialized
        self.negotiatedProtocolVersion = negotiatedProtocolVersion
        self.clientInfo = clientInfo
        self.receivedInitializedNotification = receivedInitializedNotification
    }
}

/// Protocol engine for the Neon Ink MCP stdio server.
///
/// Handles JSON-RPC 2.0 framing validation, MCP lifecycle (`initialize`,
/// `notifications/initialized`, `ping`), tool discovery (`tools/list`), strict input
/// bounds and argument validation, and dispatch to an injectable `MCPToolHandler`.
public actor MCPServer {
    private let handler: any MCPToolHandler
    private let configuration: MCPServerConfiguration
    private let logger: MCPDiagnosticLogger?

    private var negotiatedProtocolVersion: String?
    private var clientInfo: MCPClientInfo?
    private var receivedInitializedNotification: Bool = false

    public init(
        handler: any MCPToolHandler,
        configuration: MCPServerConfiguration = MCPServerConfiguration(),
        logger: MCPDiagnosticLogger? = nil
    ) {
        self.handler = handler
        self.configuration = configuration
        self.logger = logger
    }

    public var sessionState: MCPServerSessionState {
        MCPServerSessionState(
            isInitialized: negotiatedProtocolVersion != nil,
            negotiatedProtocolVersion: negotiatedProtocolVersion,
            clientInfo: clientInfo,
            receivedInitializedNotification: receivedInitializedNotification
        )
    }

    /// Processes a single JSON-RPC message line (without trailing newline) and returns
    /// a compact UTF-8 JSON response line, or `nil` for notifications and blank lines.
    public func handleMessageLine(_ lineData: Data) async -> Data? {
        if isWhitespaceOnly(lineData) {
            return nil
        }

        if lineData.count > configuration.limits.maxMessageBytes {
            return encodeResponse(
                .failure(
                    id: nil,
                    code: .invalidRequest,
                    message: "Message exceeds maximum allowed size of \(configuration.limits.maxMessageBytes) bytes."
                )
            )
        }

        let decodedValue: MCPJSONValue
        do {
            decodedValue = try MCPJSONCodec.decodeValue(
                from: lineData,
                maxDepth: configuration.limits.maxJSONDepth
            )
        } catch MCPJSONDepthError.depthExceeded(let limit) {
            return encodeResponse(
                .failure(
                    id: nil,
                    code: .invalidRequest,
                    message: "JSON nesting depth exceeds maximum limit of \(limit)."
                )
            )
        } catch {
            return encodeResponse(
                .failure(id: nil, code: .parseError, message: "Parse error: invalid JSON.")
            )
        }

        guard let response = await handleDecodedMessage(decodedValue) else {
            return nil
        }
        return encodeResponse(response)
    }

    /// Processes an already-decoded JSON value and returns a JSON-RPC response, or `nil` for notifications.
    public func handleDecodedMessage(_ value: MCPJSONValue) async -> MCPJSONRPCResponse? {
        guard case .object(let envelope) = value else {
            return .failure(
                id: nil,
                code: .invalidRequest,
                message: "Invalid Request: JSON-RPC message must be a JSON object."
            )
        }

        let requestID: MCPRequestID?
        let isNotification: Bool
        if let rawID = envelope["id"] {
            switch rawID {
            case .int(let intValue):
                requestID = .int(intValue)
                isNotification = false
            case .string(let stringValue):
                guard !stringValue.isEmpty, stringValue.utf8.count <= 256 else {
                    return .failure(
                        id: nil,
                        code: .invalidRequest,
                        message: "Invalid Request: string request id must be 1..256 bytes."
                    )
                }
                requestID = .string(stringValue)
                isNotification = false
            case .null, .bool, .double, .array, .object:
                return .failure(
                    id: nil,
                    code: .invalidRequest,
                    message: "Invalid Request: request id must be an integer or string."
                )
            }
        } else {
            requestID = nil
            isNotification = true
        }

        guard case .string("2.0") = envelope["jsonrpc"] else {
            return .failure(
                id: requestID,
                code: .invalidRequest,
                message: "Invalid Request: 'jsonrpc' must be '2.0'."
            )
        }

        guard case .string(let method) = envelope["method"],
              !method.isEmpty,
              method.utf8.count <= 128 else {
            return .failure(
                id: requestID,
                code: .invalidRequest,
                message: "Invalid Request: 'method' must be a non-empty string."
            )
        }

        let paramsObject: [String: MCPJSONValue]
        if let rawParams = envelope["params"] {
            switch rawParams {
            case .object(let dictionary):
                paramsObject = dictionary
            case .null:
                paramsObject = [:]
            default:
                if isNotification {
                    return nil
                }
                return .failure(
                    id: requestID,
                    code: .invalidParams,
                    message: "Invalid params: 'params' must be a JSON object."
                )
            }
        } else {
            paramsObject = [:]
        }

        if isNotification {
            handleNotification(method: method, params: paramsObject)
            return nil
        }

        guard let id = requestID else {
            return .failure(
                id: nil,
                code: .invalidRequest,
                message: "Invalid Request: missing request id."
            )
        }

        return await handleRequest(id: id, method: method, params: paramsObject)
    }

    // MARK: - Notifications

    private func handleNotification(method: String, params: [String: MCPJSONValue]) {
        switch method {
        case "notifications/initialized":
            if negotiatedProtocolVersion != nil {
                receivedInitializedNotification = true
            }
        case "notifications/cancelled":
            logger?.log("Received cancellation notification.")
        default:
            // Per JSON-RPC 2.0, notifications never receive a response.
            break
        }
    }

    // MARK: - Requests

    private func handleRequest(
        id: MCPRequestID,
        method: String,
        params: [String: MCPJSONValue]
    ) async -> MCPJSONRPCResponse {
        switch method {
        case "ping":
            return .success(id: id, result: .object([:]))

        case "initialize":
            return handleInitialize(id: id, params: params)

        case "tools/list":
            guard negotiatedProtocolVersion != nil else {
                return notInitializedResponse(id: id)
            }
            return handleToolsList(id: id, params: params)

        case "tools/call":
            guard negotiatedProtocolVersion != nil else {
                return notInitializedResponse(id: id)
            }
            return await handleToolsCall(id: id, params: params)

        default:
            guard negotiatedProtocolVersion != nil else {
                return notInitializedResponse(id: id)
            }
            return .failure(
                id: id,
                code: .methodNotFound,
                message: "Method not found."
            )
        }
    }

    private func notInitializedResponse(id: MCPRequestID) -> MCPJSONRPCResponse {
        .failure(
            id: id,
            code: .serverNotInitialized,
            message: "Server is not initialized. Call 'initialize' first."
        )
    }

    private func handleInitialize(
        id: MCPRequestID,
        params: [String: MCPJSONValue]
    ) -> MCPJSONRPCResponse {
        guard negotiatedProtocolVersion == nil else {
            return .failure(
                id: id,
                code: .invalidRequest,
                message: "Server is already initialized."
            )
        }

        guard case .string(let requestedVersion) = params["protocolVersion"],
              !requestedVersion.isEmpty,
              requestedVersion.utf8.count <= 64 else {
            return .failure(
                id: id,
                code: .invalidParams,
                message: "Invalid params: 'protocolVersion' must be a non-empty string."
            )
        }

        if let rawCapabilities = params["capabilities"] {
            guard case .object = rawCapabilities else {
                return .failure(
                    id: id,
                    code: .invalidParams,
                    message: "Invalid params: 'capabilities' must be an object."
                )
            }
        } else {
            return .failure(
                id: id,
                code: .invalidParams,
                message: "Invalid params: missing required 'capabilities' object."
            )
        }

        guard case .object(let clientInfoDict) = params["clientInfo"],
              case .string(let clientName) = clientInfoDict["name"],
              !clientName.isEmpty,
              clientName.utf8.count <= 256,
              case .string(let clientVersion) = clientInfoDict["version"],
              !clientVersion.isEmpty,
              clientVersion.utf8.count <= 128 else {
            return .failure(
                id: id,
                code: .invalidParams,
                message: "Invalid params: 'clientInfo' must contain non-empty 'name' and 'version' strings."
            )
        }

        let negotiated = MCPProtocolVersion.negotiate(requested: requestedVersion)
        self.negotiatedProtocolVersion = negotiated
        self.clientInfo = MCPClientInfo(name: clientName, version: clientVersion)

        let negotiatedServerInfo = MCPProtocolVersion.supportsServerInfoTitle(negotiated)
            ? configuration.serverInfo
            : MCPServerInfo(
                name: configuration.serverInfo.name,
                version: configuration.serverInfo.version,
                title: nil
            )

        let result = MCPInitializeResult(
            protocolVersion: negotiated,
            capabilities: MCPServerCapabilities(tools: MCPToolCapabilities(listChanged: false)),
            serverInfo: negotiatedServerInfo,
            instructions: configuration.instructions
        )

        do {
            return .success(id: id, result: try MCPJSONCodec.toJSONValue(result))
        } catch {
            logger?.log("Failed to encode initialize result.")
            return .failure(id: id, code: .internalError, message: "Internal server error.")
        }
    }

    private func handleToolsList(
        id: MCPRequestID,
        params: [String: MCPJSONValue]
    ) -> MCPJSONRPCResponse {
        do {
            try MCPArgumentValidator.validateAllowedKeys(params, allowed: ["cursor", "_meta"])
        } catch let error as MCPArgumentValidationError {
            return .failure(id: id, code: .invalidParams, message: error.message)
        } catch {
            return .failure(id: id, code: .invalidParams, message: "Invalid params.")
        }

        if let rawMeta = params["_meta"], rawMeta != .null {
            guard case .object = rawMeta else {
                return .failure(
                    id: id,
                    code: .invalidParams,
                    message: "Invalid params: '_meta' must be a JSON object."
                )
            }
        }

        if let rawCursor = params["cursor"], rawCursor != .null {
            guard case .string(let cursor) = rawCursor, cursor.isEmpty else {
                return .failure(
                    id: id,
                    code: .invalidParams,
                    message: "Invalid params: unsupported pagination cursor."
                )
            }
        }

        let includeAnnotations = negotiatedProtocolVersion
            .map(MCPProtocolVersion.supportsToolAnnotations) ?? false
        let result = MCPListToolsResult(
            tools: MCPToolCatalog.definitions(
                limits: configuration.limits,
                includeAnnotations: includeAnnotations
            )
        )
        do {
            return .success(id: id, result: try MCPJSONCodec.toJSONValue(result))
        } catch {
            logger?.log("Failed to encode tools/list result.")
            return .failure(id: id, code: .internalError, message: "Internal server error.")
        }
    }

    private func handleToolsCall(
        id: MCPRequestID,
        params: [String: MCPJSONValue]
    ) async -> MCPJSONRPCResponse {
        do {
            try MCPArgumentValidator.validateAllowedKeys(
                params,
                allowed: ["name", "arguments", "_meta"]
            )
        } catch let error as MCPArgumentValidationError {
            return .failure(id: id, code: .invalidParams, message: error.message)
        } catch {
            return .failure(id: id, code: .invalidParams, message: "Invalid params.")
        }

        if let rawMeta = params["_meta"], rawMeta != .null {
            guard case .object = rawMeta else {
                return .failure(
                    id: id,
                    code: .invalidParams,
                    message: "Invalid params: '_meta' must be a JSON object."
                )
            }
        }

        guard case .string(let rawName) = params["name"],
              !rawName.isEmpty,
              rawName.utf8.count <= 128 else {
            return .failure(
                id: id,
                code: .invalidParams,
                message: "Invalid params: 'name' must be a non-empty string."
            )
        }

        guard let toolName = MCPToolName(rawValue: rawName) else {
            return .failure(
                id: id,
                code: .invalidParams,
                message: "Unknown tool."
            )
        }

        let arguments: [String: MCPJSONValue]
        if let rawArguments = params["arguments"], rawArguments != .null {
            guard case .object(let dict) = rawArguments else {
                return .failure(
                    id: id,
                    code: .invalidParams,
                    message: "Invalid params: 'arguments' must be a JSON object."
                )
            }
            arguments = dict
        } else {
            arguments = [:]
        }

        do {
            let toolCallResult = try await dispatchTool(toolName, arguments: arguments)
            return .success(id: id, result: try MCPJSONCodec.toJSONValue(toolCallResult))
        } catch let validationError as MCPArgumentValidationError {
            let errorResult = makeToolErrorResult(
                MCPToolExecutionError(
                    code: validationError.code,
                    message: validationError.message
                )
            )
            do {
                return .success(id: id, result: try MCPJSONCodec.toJSONValue(errorResult))
            } catch {
                return .failure(id: id, code: .internalError, message: "Internal server error.")
            }
        } catch let executionError as MCPToolExecutionError {
            let errorResult = makeToolErrorResult(executionError)
            do {
                return .success(id: id, result: try MCPJSONCodec.toJSONValue(errorResult))
            } catch {
                return .failure(id: id, code: .internalError, message: "Internal server error.")
            }
        } catch {
            // Never forward raw OS/filesystem errors that might contain private paths.
            logger?.log("Unhandled tool error for '\(toolName.rawValue)': \(String(describing: type(of: error)))")
            let sanitized = makeToolErrorResult(
                MCPToolExecutionError(code: .internalError, message: "Internal server error.")
            )
            do {
                return .success(id: id, result: try MCPJSONCodec.toJSONValue(sanitized))
            } catch {
                return .failure(id: id, code: .internalError, message: "Internal server error.")
            }
        }
    }

    // MARK: - Tool Argument Parsing & Dispatch

    private func dispatchTool(
        _ tool: MCPToolName,
        arguments: [String: MCPJSONValue]
    ) async throws -> MCPToolCallResult {
        let limits = configuration.limits

        switch tool {
        case .listLibraries:
            try MCPArgumentValidator.validateAllowedKeys(arguments, allowed: [])
            let response = try await handler.listLibraries(MCPListLibrariesRequest())
            return try makeToolSuccessResult(response)

        case .listDocuments:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path_prefix", "format", "limit", "offset"]
            )
            let request = MCPListDocumentsRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                pathPrefix: try MCPArgumentValidator.optionalPathPrefix(
                    "path_prefix",
                    in: arguments,
                    maxBytes: limits.maxPathBytes
                ),
                format: try MCPArgumentValidator.optionalFormat("format", in: arguments),
                limit: try MCPArgumentValidator.optionalBoundedInt(
                    "limit",
                    in: arguments,
                    default: 100,
                    range: 1...limits.maxListLimit
                ),
                offset: try MCPArgumentValidator.optionalBoundedInt(
                    "offset",
                    in: arguments,
                    default: 0,
                    range: 0...limits.maxListOffset
                )
            )
            let response = try await handler.listDocuments(request)
            return try makeToolSuccessResult(response)

        case .search:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["query", "library_id", "format", "limit"]
            )
            let request = MCPSearchRequest(
                query: try MCPArgumentValidator.requiredNonEmptyString(
                    "query",
                    in: arguments,
                    maxBytes: limits.maxQueryBytes
                ),
                libraryID: try MCPArgumentValidator.optionalUUID("library_id", in: arguments),
                format: try MCPArgumentValidator.optionalFormat("format", in: arguments),
                limit: try MCPArgumentValidator.optionalBoundedInt(
                    "limit",
                    in: arguments,
                    default: 20,
                    range: 1...limits.maxSearchLimit
                )
            )
            let response = try await handler.search(request)
            return try makeToolSuccessResult(response)

        case .getOutline:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path"]
            )
            let request = MCPGetOutlineRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOrHTML,
                    maxBytes: limits.maxPathBytes
                )
            )
            let response = try await handler.getOutline(request)
            return try makeToolSuccessResult(response)

        case .readDocument:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "max_bytes"]
            )
            let request = MCPReadDocumentRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOrHTML,
                    maxBytes: limits.maxPathBytes
                ),
                maxBytes: try MCPArgumentValidator.optionalNilableBoundedInt(
                    "max_bytes",
                    in: arguments,
                    range: 1...limits.maxContentBytes
                )
            )
            let response = try await handler.readDocument(request)
            return try makeToolSuccessResult(response)

        case .readSection:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "section_id", "expected_revision"]
            )
            let request = MCPReadSectionRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOnly,
                    maxBytes: limits.maxPathBytes
                ),
                sectionID: try MCPArgumentValidator.requiredNonEmptyString(
                    "section_id",
                    in: arguments,
                    maxBytes: limits.maxSectionIDBytes
                ),
                expectedRevision: try MCPArgumentValidator.optionalRevision(
                    "expected_revision",
                    in: arguments
                )
            )
            let response = try await handler.readSection(request)
            return try makeToolSuccessResult(response)

        case .getBacklinks:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "limit"]
            )
            let request = MCPGetBacklinksRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOrHTML,
                    maxBytes: limits.maxPathBytes
                ),
                limit: try MCPArgumentValidator.optionalBoundedInt(
                    "limit",
                    in: arguments,
                    default: 50,
                    range: 1...limits.maxBacklinksLimit
                )
            )
            let response = try await handler.getBacklinks(request)
            return try makeToolSuccessResult(response)

        case .createDocument:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "content", "preview"]
            )
            let request = MCPCreateDocumentRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOrHTML,
                    maxBytes: limits.maxPathBytes
                ),
                content: try MCPArgumentValidator.requiredContent(
                    "content",
                    in: arguments,
                    maxBytes: limits.maxContentBytes
                ),
                preview: try MCPArgumentValidator.optionalBool(
                    "preview",
                    in: arguments,
                    default: true
                )
            )
            let response = try await handler.createDocument(request)
            return try makeToolSuccessResult(response)

        case .updateSection:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "expected_revision", "section_id", "content", "preview"]
            )
            let request = MCPUpdateSectionRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOnly,
                    maxBytes: limits.maxPathBytes
                ),
                expectedRevision: try MCPArgumentValidator.requiredRevision(
                    "expected_revision",
                    in: arguments
                ),
                sectionID: try MCPArgumentValidator.requiredNonEmptyString(
                    "section_id",
                    in: arguments,
                    maxBytes: limits.maxSectionIDBytes
                ),
                content: try MCPArgumentValidator.requiredContent(
                    "content",
                    in: arguments,
                    maxBytes: limits.maxContentBytes
                ),
                preview: try MCPArgumentValidator.optionalBool(
                    "preview",
                    in: arguments,
                    default: true
                )
            )
            let response = try await handler.updateSection(request)
            return try makeToolSuccessResult(response)

        case .replaceReport:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "expected_revision", "content", "preview"]
            )
            let request = MCPReplaceReportRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .htmlOnly,
                    maxBytes: limits.maxPathBytes
                ),
                expectedRevision: try MCPArgumentValidator.requiredRevision(
                    "expected_revision",
                    in: arguments
                ),
                content: try MCPArgumentValidator.requiredContent(
                    "content",
                    in: arguments,
                    maxBytes: limits.maxContentBytes
                ),
                preview: try MCPArgumentValidator.optionalBool(
                    "preview",
                    in: arguments,
                    default: true
                )
            )
            let response = try await handler.replaceReport(request)
            return try makeToolSuccessResult(response)

        case .requestReview:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "expected_revision"]
            )
            let request = MCPRequestReviewRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOrHTML,
                    maxBytes: limits.maxPathBytes
                ),
                expectedRevision: try MCPArgumentValidator.requiredRevision(
                    "expected_revision",
                    in: arguments
                )
            )
            let response = try await handler.requestReview(request)
            return try makeToolSuccessResult(response)
        }
    }

    // MARK: - Result Encoding

    private func makeToolSuccessResult(_ payload: some Encodable) throws -> MCPToolCallResult {
        let jsonText = try MCPJSONCodec.encodeCompactString(payload)
        let structured: MCPJSONValue?
        if let negotiated = negotiatedProtocolVersion,
           MCPProtocolVersion.supportsStructuredContent(negotiated) {
            structured = try MCPJSONCodec.toJSONValue(payload)
        } else {
            structured = nil
        }
        return MCPToolCallResult(
            content: [.text(jsonText)],
            structuredContent: structured,
            isError: false
        )
    }

    private func makeToolErrorResult(_ executionError: MCPToolExecutionError) -> MCPToolCallResult {
        let payload = MCPToolErrorPayload(executionError)
        let text = (try? MCPJSONCodec.encodeCompactString(payload))
            ?? "{\"error\":{\"code\":\"internal_error\",\"message\":\"Internal server error.\"}}"
        return MCPToolCallResult(
            content: [.text(text)],
            structuredContent: nil,
            isError: true
        )
    }

    private func encodeResponse(_ response: MCPJSONRPCResponse) -> Data {
        if let encoded = try? MCPJSONCodec.encodeCompact(response) {
            return encoded
        }
        return Data("{\"error\":{\"code\":-32603,\"message\":\"Internal server error.\"},\"id\":null,\"jsonrpc\":\"2.0\"}".utf8)
    }

    private func isWhitespaceOnly(_ data: Data) -> Bool {
        for byte in data {
            if byte != 0x20 && byte != 0x09 && byte != 0x0D && byte != 0x0A {
                return false
            }
        }
        return true
    }
}
