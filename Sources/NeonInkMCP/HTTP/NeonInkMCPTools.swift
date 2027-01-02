import Foundation
import MCP
import NeonInkCore
import NeonInkDesktop

/// Registers Neon Ink's MCP tools and subscribable library resource on an official Swift MCP SDK `Server`,
/// configured strictly for the latest stateless MCP protocol revision (`2026-07-28`).
enum NeonInkMCPTools {
    static let librariesResourceURI = "neonink://libraries"

    static func makeServer(
        handler: any MCPToolHandler,
        configuration: MCPServerConfiguration = MCPServerConfiguration()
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
            let allowedKeys = try closedPropertyNames(of: tool)
            await server.addTool(tool) { rawArguments, _ in
                try await executeTool(
                    toolName,
                    rawArguments: rawArguments,
                    allowedKeys: allowedKeys,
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

    /// The discovery schema is the only list of top-level arguments a tool accepts.
    private static func closedPropertyNames(of tool: MCP.Tool) throws -> Set<String> {
        guard let schema = tool.inputSchema.objectValue,
              schema["additionalProperties"] == .bool(false),
              let properties = schema["properties"]?.objectValue else {
            throw MCP.MCPError.internalError("Catalog tool '\(tool.name)' must declare a closed object schema.")
        }
        return Set(properties.keys)
    }

    private static func executeTool(
        _ tool: MCPToolName,
        rawArguments: [String: MCP.Value],
        allowedKeys: Set<String>,
        handler: any MCPToolHandler,
        limits: MCPInputLimits
    ) async throws -> MCP.CallTool.Result {
        do {
            try MCPArgumentValidator.validateTree(rawArguments, maxDepth: limits.maxJSONDepth)
            try MCPArgumentValidator.validateAllowedKeys(rawArguments, allowed: allowedKeys)
            return try await dispatchTool(tool, arguments: rawArguments, handler: handler, limits: limits)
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
        arguments: [String: MCP.Value],
        handler: any MCPToolHandler,
        limits: MCPInputLimits
    ) async throws -> MCP.CallTool.Result {
        switch tool {
        case .getMarkdownGuide:
            return try makeToolSuccessResult(["markdown": MarkdownGuide.text])

        case .listLibraries:
            let response = try await handler.listLibraries(MCPListLibrariesRequest())
            return try makeToolSuccessResult(response)

        case .listDocuments:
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
                    default: limits.defaultListLimit,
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
            var prefix: String?
            if let value = arguments["prefix"], value != .null {
                prefix = try MCPArgumentValidator.requiredNonEmptyString("prefix", in: arguments, maxBytes: limits.maxQueryBytes)
            }
            let request = MCPListTagsRequest(
                libraryID: try MCPArgumentValidator.optionalUUID("library_id", in: arguments),
                prefix: prefix,
                limit: try MCPArgumentValidator.optionalBoundedInt(
                    "limit", in: arguments, default: limits.defaultListLimit, range: 1...limits.maxListLimit
                ),
                offset: try MCPArgumentValidator.optionalBoundedInt(
                    "offset", in: arguments, default: 0, range: 0...limits.maxListOffset
                )
            )
            return try await makeToolSuccessResult(handler.listTags(request))

        case .search:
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
                    default: limits.defaultSearchLimit,
                    range: 1...limits.maxSearchLimit
                )
            )
            let response = try await handler.search(request)
            return try makeToolSuccessResult(response)

        case .getMetadata, .getOutline:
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
                )
            )
            let response = try await handler.readSection(request)
            return try makeToolSuccessResult(response)

        case .getBacklinks:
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
                    default: limits.defaultBacklinksLimit,
                    range: 1...limits.maxBacklinksLimit
                )
            )
            let response = try await handler.getBacklinks(request)
            return try makeToolSuccessResult(response)

        case .createDocument:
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

        case .moveDocument:
            let preview = try MCPArgumentValidator.optionalBool("preview", in: arguments, default: true)
            let request = MCPMoveDocumentRequest(
                libraryID: try MCPArgumentValidator.requiredUUID("library_id", in: arguments),
                path: try MCPArgumentValidator.requiredDocumentPath(
                    "path", in: arguments, allowedFormats: .markdownOnly, maxBytes: limits.maxPathBytes
                ),
                destinationPath: try MCPArgumentValidator.requiredDocumentPath(
                    "destination_path", in: arguments, allowedFormats: .markdownOnly, maxBytes: limits.maxPathBytes
                ),
                expectedRevision: try MCPArgumentValidator.requiredRevision("expected_revision", in: arguments),
                preview: preview,
                previewID: preview && (arguments["preview_id"] == nil || arguments["preview_id"] == .null) ? nil :
                    try MCPArgumentValidator.requiredRevision("preview_id", in: arguments),
                allowUnrepairedLinks: try MCPArgumentValidator.optionalBool("allow_unrepaired_links", in: arguments, default: false),
                meta: try MCPArgumentValidator.optionalReviewMetadata("meta", in: arguments, limits: limits)
            )
            let response = try await handler.moveDocument(request)
            return try makeToolSuccessResult(response)

        case .updateSection:
            let request = MCPUpdateSectionRequest(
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

    // MARK: - Result Encoding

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
