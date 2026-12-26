import Foundation
import MCP
import NeonInkCore

/// Registers Neon Ink's MCP tools and subscribable library resource on an official Swift MCP SDK `Server`,
/// configured strictly for the latest stateless MCP protocol revision (`2026-07-28`).
enum NeonInkMCPTools {
    static let librariesResourceURI = "neonink://libraries"

    static func makeServer(handler: any MCPToolHandler) async throws -> MCP.Server {
        try await makeServer(handler: handler, configuration: MCPServerConfiguration())
    }

    static func makeServer(
        handler: any MCPToolHandler,
        configuration: MCPServerConfiguration
    ) async throws -> MCP.Server {
        let server = MCP.Server(
            info: MCP.Implementation(
                name: configuration.serverInfo.name,
                version: configuration.serverInfo.version,
                title: configuration.serverInfo.title
            ),
            instructions: configuration.instructions,
            capabilities: [
                .tools(listChanged: false),
                .resources(subscribe: true, listChanged: false)
            ],
            configuration: [
                .protocolVersions([MCPServerConfiguration.protocolVersion])
            ]
        )

        let limits = configuration.limits
        for tool in MCPToolCatalog.tools(limits: limits) {
            _ = try tool.headerParameters()
            guard let toolName = MCPToolName(rawValue: tool.name) else {
                throw MCP.MCPError.internalError("Unrecognized catalog tool '\(tool.name)'.")
            }
            await server.addTool(tool) { rawArguments, _ in
                try await executeTool(
                    toolName,
                    rawArguments: rawArguments,
                    handler: handler,
                    limits: limits
                )
            }
        }

        let librariesResource = MCP.Resource(
            name: "libraries",
            uri: librariesResourceURI,
            title: "Shared Libraries",
            description: "Libraries explicitly shared with MCP and their granted access level. Private libraries are never included.",
            mimeType: "application/json"
        )
        await server.addResource(librariesResource) { _ in
            do {
                let response = try await handler.listLibraries(MCPListLibrariesRequest())
                let jsonText = try MCPJSONCodec.encodeCompactString(response)
                return [
                    .text(jsonText, uri: librariesResourceURI, mimeType: "application/json")
                ]
            } catch let error as CancellationError {
                throw error
            } catch where Task.isCancelled {
                throw CancellationError()
            } catch let error as MCP.MCPError {
                throw error
            } catch let executionError as MCPToolExecutionError {
                throw MCP.MCPError.internalError(executionError.message)
            } catch {
                // Never forward raw OS/filesystem errors that might contain private paths.
                throw MCP.MCPError.internalError("Internal server error.")
            }
        }

        return server
    }

    static func notifyLibrariesUpdated(on server: MCP.Server) async throws {
        try await server.notify(
            MCP.ResourceUpdatedNotification.message(uri: librariesResourceURI)
        )
    }

    // MARK: - Tool Dispatch & Strict Validation

    private static func executeTool(
        _ tool: MCPToolName,
        rawArguments: [String: MCP.Value],
        handler: any MCPToolHandler,
        limits: MCPInputLimits
    ) async throws -> MCP.CallTool.Result {
        do {
            let arguments = try convertArguments(rawArguments, maxDepth: limits.maxJSONDepth)
            return try await dispatchTool(tool, arguments: arguments, handler: handler, limits: limits)
        } catch let error as CancellationError {
            throw error
        } catch where Task.isCancelled {
            throw CancellationError()
        } catch let validationError as MCPArgumentValidationError {
            return makeToolErrorResult(
                MCPToolExecutionError(
                    code: validationError.code,
                    message: validationError.message
                )
            )
        } catch let executionError as MCPToolExecutionError {
            return makeToolErrorResult(executionError)
        } catch let feedbackError as MCPFeedbackError {
            return makeToolErrorResult(feedbackError.toolExecutionError)
        } catch {
            // Never forward raw OS/filesystem or LocalizedError descriptions that might contain private paths.
            return makeToolErrorResult(
                MCPToolExecutionError(code: .internalError, message: "Internal server error.")
            )
        }
    }

    private static func dispatchTool(
        _ tool: MCPToolName,
        arguments: [String: MCPJSONValue],
        handler: any MCPToolHandler,
        limits: MCPInputLimits
    ) async throws -> MCP.CallTool.Result {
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

        case .listTags:
            try MCPArgumentValidator.validateAllowedKeys(arguments, allowed: ["library_id", "prefix", "limit", "offset"])
            var prefix: String?
            if let value = arguments["prefix"], value != .null {
                prefix = try MCPArgumentValidator.requiredNonEmptyString("prefix", in: arguments, maxBytes: limits.maxQueryBytes)
            }
            let request = MCPListTagsRequest(
                libraryID: try MCPArgumentValidator.optionalUUID("library_id", in: arguments),
                prefix: prefix,
                limit: try MCPArgumentValidator.optionalBoundedInt(
                    "limit", in: arguments, default: min(100, limits.maxListLimit), range: 1...limits.maxListLimit
                ),
                offset: try MCPArgumentValidator.optionalBoundedInt(
                    "offset", in: arguments, default: 0, range: 0...limits.maxListOffset
                )
            )
            return try await makeToolSuccessResult(handler.listTags(request))

        case .search:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["query", "library_id", "path_prefix", "format", "limit"]
            )
            let request = MCPSearchRequest(
                query: try MCPArgumentValidator.requiredNonEmptyString(
                    "query",
                    in: arguments,
                    maxBytes: limits.maxQueryBytes
                ),
                libraryID: try MCPArgumentValidator.optionalUUID("library_id", in: arguments),
                pathPrefix: try MCPArgumentValidator.optionalPathPrefix("path_prefix", in: arguments, maxBytes: limits.maxPathBytes),
                format: try MCPArgumentValidator.optionalFormat("format", in: arguments),
                limit: try MCPArgumentValidator.optionalBoundedInt(
                    "limit",
                    in: arguments,
                    default: min(20, limits.maxSearchLimit),
                    range: 1...limits.maxSearchLimit
                )
            )
            let response = try await handler.search(request)
            return try makeToolSuccessResult(response)

        case .researchWeb:
            guard arguments.keys.allSatisfy({ $0 == "library_id" || $0 == "query" || $0 == "objective" }) else {
                throw MCPArgumentValidationError("Web research accepts only library_id, query and objective.")
            }
            let libraryID = try MCPArgumentValidator.requiredUUID("library_id", in: arguments)
            let query = try MCPArgumentValidator.requiredNonEmptyString("query", in: arguments, maxBytes: limits.maxQueryBytes)
            let objective = try MCPArgumentValidator.requiredNonEmptyString("objective", in: arguments, maxBytes: 4096)
            return try await makeToolSuccessResult(handler.researchWeb(libraryID: libraryID, query: query, objective: objective))

        case .getMetadata, .getOutline:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path"]
            )
            let libraryID = try MCPArgumentValidator.requiredUUID("library_id", in: arguments)
            let path = try MCPArgumentValidator.requiredDocumentPath(
                "path",
                in: arguments,
                allowedFormats: .markdownOrHTML,
                maxBytes: limits.maxPathBytes
            )
            if tool == .getMetadata {
                let response = try await handler.getMetadata(.init(libraryID: libraryID, path: path))
                return try makeToolSuccessResult(response)
            }
            let response = try await handler.getOutline(.init(libraryID: libraryID, path: path))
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
                allowed: ["library_id", "path", "content", "preview", "meta"]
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
                ),
                meta: try MCPArgumentValidator.optionalReviewMetadata(
                    "meta",
                    in: arguments,
                    limits: limits
                )
            )
            let response = try await handler.createDocument(request)
            return try makeToolSuccessResult(response)

        case .updateSection:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "expected_revision", "section_id", "content", "preview", "meta"]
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
                ),
                meta: try MCPArgumentValidator.optionalReviewMetadata(
                    "meta",
                    in: arguments,
                    limits: limits
                )
            )
            let response = try await handler.updateSection(request)
            return try makeToolSuccessResult(response)

        case .replaceReport:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "expected_revision", "content", "preview", "meta"]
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
                ),
                meta: try MCPArgumentValidator.optionalReviewMetadata(
                    "meta",
                    in: arguments,
                    limits: limits
                )
            )
            let response = try await handler.replaceReport(request)
            return try makeToolSuccessResult(response)

        case .requestReview:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: ["library_id", "path", "expected_revision", "meta"]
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
                ),
                meta: try MCPArgumentValidator.optionalReviewMetadata(
                    "meta",
                    in: arguments,
                    limits: limits
                )
            )
            let response = try await handler.requestReview(request)
            return try makeToolSuccessResult(response)

        case .getComments:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: [
                    "library_id",
                    "path",
                    "include_resolved",
                    "limit",
                    "offset",
                    "max_messages_per_thread"
                ]
            )
            let defaultLimit = limits.defaultCommentsPageLimit
            let request = MCPGetCommentsRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path",
                    in: arguments,
                    allowedFormats: .markdownOrHTML,
                    maxBytes: limits.maxPathBytes
                ),
                includeResolved: try MCPArgumentValidator.optionalBool(
                    "include_resolved",
                    in: arguments,
                    default: true
                ),
                limit: try MCPArgumentValidator.optionalBoundedInt(
                    "limit",
                    in: arguments,
                    default: defaultLimit,
                    range: 1...limits.maxCommentsLimit
                ),
                offset: try MCPArgumentValidator.optionalBoundedInt(
                    "offset",
                    in: arguments,
                    default: 0,
                    range: 0...limits.maxListOffset
                ),
                maxMessagesPerThread: try MCPArgumentValidator.optionalNilableBoundedInt(
                    "max_messages_per_thread",
                    in: arguments,
                    range: 1...limits.maxMessagesPerThread
                )
            )
            let response = try await handler.getComments(request)
            return try makeToolSuccessResult(response)

        case .replyToComment:
            try MCPArgumentValidator.validateAllowedKeys(
                arguments,
                allowed: [
                    "library_id",
                    "path",
                    "expected_revision",
                    "thread_id",
                    "body"
                ]
            )
            let request = MCPReplyToCommentRequest(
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
                ),
                threadID: try MCPArgumentValidator.requiredUUID("thread_id", in: arguments),
                body: try MCPArgumentValidator.requiredNonEmptyString(
                    "body",
                    in: arguments,
                    maxBytes: limits.maxReplyBodyBytes
                )
            )
            let response = try await handler.replyToComment(request)
            return try makeToolSuccessResult(response)
        }
    }

    // MARK: - Value Conversion & Result Encoding

    private static func convertArguments(
        _ arguments: [String: MCP.Value],
        maxDepth: Int
    ) throws -> [String: MCPJSONValue] {
        let limit = max(1, maxDepth)
        var converted: [String: MCPJSONValue] = [:]
        converted.reserveCapacity(arguments.count)
        for (key, value) in arguments {
            converted[key] = try convertValue(value, currentDepth: 1, maxDepth: limit)
        }
        return converted
    }

    private static func convertValue(
        _ value: MCP.Value,
        currentDepth: Int,
        maxDepth: Int
    ) throws -> MCPJSONValue {
        switch value {
        case .null:
            return .null
        case .bool(let boolValue):
            return .bool(boolValue)
        case .int(let intValue):
            return .int(Int64(intValue))
        case .double(let doubleValue):
            guard doubleValue.isFinite else {
                throw MCPArgumentValidationError(
                    "Argument must not contain non-finite floating-point values."
                )
            }
            return .double(doubleValue)
        case .string(let stringValue):
            return .string(stringValue)
        case .array(let elements):
            let nextDepth = currentDepth + 1
            guard nextDepth <= maxDepth else {
                throw MCPArgumentValidationError(
                    "JSON nesting depth exceeds maximum limit of \(maxDepth)."
                )
            }
            return .array(try elements.map { try convertValue($0, currentDepth: nextDepth, maxDepth: maxDepth) })
        case .object(let dictionary):
            let nextDepth = currentDepth + 1
            guard nextDepth <= maxDepth else {
                throw MCPArgumentValidationError(
                    "JSON nesting depth exceeds maximum limit of \(maxDepth)."
                )
            }
            var converted: [String: MCPJSONValue] = [:]
            converted.reserveCapacity(dictionary.count)
            for (key, nestedValue) in dictionary {
                converted[key] = try convertValue(nestedValue, currentDepth: nextDepth, maxDepth: maxDepth)
            }
            return .object(converted)
        }
    }

    private static func makeToolSuccessResult(_ payload: some Encodable) throws -> MCP.CallTool.Result {
        let jsonData = try MCPJSONCodec.encodeCompact(payload)
        guard let jsonText = String(data: jsonData, encoding: .utf8) else {
            throw MCPToolExecutionError(code: .internalError, message: "Internal server error.")
        }
        let structured = try JSONDecoder().decode(MCP.Value.self, from: jsonData)
        return MCP.CallTool.Result(
            content: [.text(jsonText)],
            structuredContent: structured,
            isError: false
        )
    }

    private static func makeToolErrorResult(_ executionError: MCPToolExecutionError) -> MCP.CallTool.Result {
        let payload = MCPToolErrorPayload(executionError)
        let text = (try? MCPJSONCodec.encodeCompactString(payload))
            ?? "{\"error\":{\"code\":\"internal_error\",\"message\":\"Internal server error.\"}}"
        return MCP.CallTool.Result(
            content: [.text(text)],
            structuredContent: nil,
            isError: true
        )
    }
}
