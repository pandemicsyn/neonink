import Foundation
import MCP
@testable import NeonInkCore
@testable import NeonInkMCP
import XCTest

/// Protocol-level tests verifying that `NeonInkMCPTools.makeServer(handler:)` serves
/// strictly the latest stateless MCP specification (`2026-07-28`) via the official Swift MCP SDK,
/// rejects legacy handshake/session flows, and exposes complete tool schemas and metadata.
final class MCPServerProtocolTests: XCTestCase {
    func testBacklinksDecodeLegacyResponsesAndRoundTripOccurrences() throws {
        let id = UUID()
        let old = """
        {"library_id":"\(id.uuidString.lowercased())","path":"Plan.md","truncated":false,
         "backlinks":[{"library_id":"\(id.uuidString.lowercased())","source_path":"Index.md","source_title":"Index","link_text":"Plan.md"}]}
        """
        let legacy = try JSONDecoder().decode(MCPGetBacklinksResponse.self, from: Data(old.utf8))
        XCTAssertNil(legacy.targetRevision)
        XCTAssertFalse(legacy.incomplete)
        let legacyItem = try XCTUnwrap(legacy.backlinks.first)
        XCTAssertEqual(legacyItem.references, [])
        XCTAssertEqual(legacyItem.linkText, "Plan.md")
        XCTAssertNil(legacyItem.sourceRevision)
        XCTAssertFalse(legacyItem.referencesTruncated)
        let item = MCPBacklinkItem(libraryID: id, sourcePath: "Index.md", sourceTitle: "Index", sourceRevision: "source",
                                   references: [.init(rawHref: "[[Plan]]", fragment: nil, line: 7, context: "See [[Plan]]")], referencesTruncated: true)
        let response = MCPGetBacklinksResponse(libraryID: id, path: "Plan.md", backlinks: [item], truncated: false,
                                               targetRevision: "target", incomplete: true)
        let encoded = try JSONEncoder().encode(response)
        XCTAssertEqual(try JSONDecoder().decode(MCPGetBacklinksResponse.self, from: encoded), response)
        // A round trip cannot detect a renamed key.
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let rawItem = try XCTUnwrap((raw["backlinks"] as? [[String: Any]])?.first)
        XCTAssertEqual(rawItem["references_truncated"] as? Bool, true)
    }

    // MARK: - Helpers

    private func decodeHTTPJSON(_ response: MCP.HTTPResponse) throws -> [String: MCP.Value] {
        let data = try XCTUnwrap(response.bodyData, "Expected non-empty HTTP JSON body.")
        let decoded = try JSONDecoder().decode(MCP.Value.self, from: data)
        return try XCTUnwrap(decoded.objectValue)
    }

    // MARK: - Discovery & Latest-Only Enforcement (2026-07-28)

    func testServerDiscoveryAdvertisesLatestOnlyStatelessMetadataAndCapabilities() async throws {
        let server = try await NeonInkMCPTools.makeServer(handler: FakeMCPToolHandler())
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let response = await transport.handleRequest(
            try makeStatelessPOST(id: 1, method: MCP.DiscoverServer.name)
        )
        XCTAssertEqual(response.statusCode, 200)

        let envelope = try decodeHTTPJSON(response)
        XCTAssertNil(envelope["error"])
        let result = try XCTUnwrap(envelope["result"]?.objectValue)
        XCTAssertEqual(result["supportedVersions"]?.arrayValue, [.string(MCP.Version.v2026_07_28)])
        XCTAssertEqual(result["instructions"]?.stringValue, MCPServerConfiguration.defaultInstructions)

        let capabilities = try XCTUnwrap(result["capabilities"]?.objectValue)
        let toolsCap = try XCTUnwrap(capabilities["tools"]?.objectValue)
        XCTAssertNotEqual(toolsCap["listChanged"]?.boolValue, true)
        let resourcesCap = try XCTUnwrap(capabilities["resources"]?.objectValue)
        XCTAssertEqual(resourcesCap["subscribe"]?.boolValue, true)
        XCTAssertNotEqual(resourcesCap["listChanged"]?.boolValue, true)
        XCTAssertNil(capabilities["prompts"])
        XCTAssertNil(capabilities["logging"])

        let meta = try XCTUnwrap(result["_meta"]?.objectValue)
        let serverInfo = try XCTUnwrap(meta[MCP.MetaKey.serverInfo]?.objectValue)
        XCTAssertEqual(serverInfo["name"]?.stringValue, MCPServerInfo.defaultName)
        XCTAssertEqual(serverInfo["version"]?.stringValue, MCPServerInfo.defaultVersion)
        XCTAssertEqual(serverInfo["title"]?.stringValue, MCPServerInfo.defaultTitle)
    }

    func testAutomaticAndStatelessClientsConnectAt20260728() async throws {
        for mode in [MCP.Client.ProtocolMode.automatic, .stateless(version: MCP.Version.v2026_07_28)] {
            let (server, client) = try await connectClient(
                handler: FakeMCPToolHandler(), clientName: "test-client", mode: mode
            )
            let info = await client.connectionInfo
            XCTAssertEqual(info?.isStateless, true)
            XCTAssertEqual(info?.protocolVersion, MCP.Version.v2026_07_28)
            XCTAssertEqual(info?.serverInfo?.name, MCPServerInfo.defaultName)
            XCTAssertEqual(info?.serverInfo?.version, MCPServerInfo.defaultVersion)
            XCTAssertEqual(info?.serverInfo?.title, MCPServerInfo.defaultTitle)
            XCTAssertEqual(info?.instructions, MCPServerConfiguration.defaultInstructions)
            XCTAssertEqual(info?.capabilities.resources?.subscribe, true)
            XCTAssertEqual(info?.capabilities.tools?.listChanged, false)
            await client.disconnect()
            await server.stop()
        }
    }

    func testRejectsLegacyHandshakeInitializeAndOlderProtocolVersions() async throws {
        // 1. Handshake client fails to connect with -32022 unsupportedProtocolVersion.
        let handshakeServer = try await NeonInkMCPTools.makeServer(handler: FakeMCPToolHandler())
        let (clientTransport, serverTransport) = InMemoryTransport.makePair()
        try await handshakeServer.start(transport: serverTransport)
        let handshakeClient = MCP.Client(
            name: "legacy-client",
            version: "1.0.0",
            configuration: .handshake
        )
        do {
            _ = try await handshakeClient.connect(transport: clientTransport)
            XCTFail("Handshake client must be rejected by latest-only 2026-07-28 server.")
        } catch let error as MCP.MCPError {
            XCTAssertEqual(error.code, .unsupportedProtocolVersion)
            if case .unsupportedProtocolVersion(let supported, _) = error {
                XCTAssertEqual(supported, [MCP.Version.v2026_07_28])
            } else {
                XCTFail("Expected unsupportedProtocolVersion, got \(error)")
            }
        }
        await handshakeClient.disconnect()
        await handshakeServer.stop()

        // 2. Over stateless HTTP transport, initialize, legacy versions, missing _meta, and legacy methods are rejected.
        let server = try await NeonInkMCPTools.makeServer(handler: FakeMCPToolHandler())
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        // initialize at 2026-07-28 -> -32601 (method not found)
        let initAtLatest = await transport.handleRequest(
            try makeStatelessPOST(
                id: 1,
                method: MCP.Initialize.name,
                params: [
                    "protocolVersion": .string(MCP.Version.v2025_11_25),
                    "capabilities": .object([:]),
                    "clientInfo": .object(["name": .string("legacy"), "version": .string("1.0")])
                ]
            )
        )
        XCTAssertEqual(initAtLatest.statusCode, 404)
        XCTAssertEqual(
            try decodeHTTPJSON(initAtLatest)["error"]?.objectValue?["code"]?.intValue,
            MCP.MCPError.Code.methodNotFound.rawValue
        )

        // Legacy protocol versions -> -32022 (unsupportedProtocolVersion)
        for (idx, legacyVersion) in MCP.Version.handshake.enumerated() {
            let legacyResp = await transport.handleRequest(
                try makeStatelessPOST(
                    id: 10 + idx,
                    method: MCP.ListTools.name,
                    protocolVersion: legacyVersion,
                    headerProtocolVersion: legacyVersion
                )
            )
            XCTAssertEqual(legacyResp.statusCode, 400)
            let errObj = try XCTUnwrap(try decodeHTTPJSON(legacyResp)["error"]?.objectValue)
            XCTAssertEqual(errObj["code"]?.intValue, MCP.MCPError.Code.unsupportedProtocolVersion.rawValue)
            XCTAssertEqual(
                errObj["data"]?.objectValue?["supported"]?.arrayValue,
                [.string(MCP.Version.v2026_07_28)]
            )
        }

        // Header/body protocol version mismatch -> -32020 (headerMismatch)
        let mismatchResp = await transport.handleRequest(
            try makeStatelessPOST(
                id: 25,
                method: MCP.ListTools.name,
                protocolVersion: MCP.Version.v2025_11_25,
                headerProtocolVersion: MCP.Version.v2026_07_28
            )
        )
        XCTAssertEqual(mismatchResp.statusCode, 400)
        XCTAssertEqual(
            try decodeHTTPJSON(mismatchResp)["error"]?.objectValue?["code"]?.intValue,
            MCP.MCPError.Code.headerMismatch.rawValue
        )

        // Request missing _meta.protocolVersion -> -32602
        let missingMetaResp = await transport.handleRequest(
            try makeStatelessPOST(
                id: 30,
                method: MCP.ListTools.name,
                protocolVersion: nil,
                headerProtocolVersion: MCP.Version.v2026_07_28
            )
        )
        XCTAssertEqual(missingMetaResp.statusCode, 400)
        XCTAssertEqual(
            try decodeHTTPJSON(missingMetaResp)["error"]?.objectValue?["code"]?.intValue,
            MCP.MCPError.Code.invalidParams.rawValue
        )

        // Legacy handshake-only methods and undeclared capabilities -> -32601 (HTTP 404)
        for (idx, method) in [
            MCP.Ping.name,
            MCP.SubscribeToResource.name,
            MCP.UnsubscribeFromResource.name,
            MCP.SetLoggingLevel.name,
            MCP.ListPrompts.name
        ].enumerated() {
            let resp = await transport.handleRequest(
                try makeStatelessPOST(id: 40 + idx, method: method)
            )
            XCTAssertEqual(resp.statusCode, 404, "Expected HTTP 404 for unsupported method '\(method)'")
            XCTAssertEqual(
                try decodeHTTPJSON(resp)["error"]?.objectValue?["code"]?.intValue,
                MCP.MCPError.Code.methodNotFound.rawValue,
                "Expected -32601 for unsupported method '\(method)'"
            )
        }
    }

    // MARK: - Tool Discovery & Schemas

    func testToolsListExposesAllToolsWithSchemasAnnotationsAndStatelessMetadata() async throws {
        let server = try await NeonInkMCPTools.makeServer(handler: FakeMCPToolHandler())
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let listHTTPResp = await transport.handleRequest(
            try makeStatelessPOST(id: 1, method: MCP.ListTools.name)
        )
        XCTAssertEqual(listHTTPResp.statusCode, 200)
        let listEnvelope = try decodeHTTPJSON(listHTTPResp)
        let listResult = try XCTUnwrap(listEnvelope["result"]?.objectValue)
        XCTAssertEqual(
            listResult["_meta"]?.objectValue?[MCP.MetaKey.serverInfo]?.objectValue?["name"]?.stringValue,
            MCPServerInfo.defaultName
        )

        let toolsJSON = try XCTUnwrap(listResult["tools"]?.arrayValue)
        let names = toolsJSON.compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertEqual(names, [
            "list_libraries",
            "list_documents",
            "list_tags",
            "search",
            "research_web",
            "get_metadata",
            "get_outline",
            "read_document",
            "read_section",
            "get_backlinks",
            "create_document",
            "update_section",
            "replace_report",
            "request_review",
            "get_comments",
            "reply_to_comment"
        ])
        XCTAssertEqual(names, MCPToolName.allCases.map(\.rawValue))

        for catalogTool in MCPToolCatalog.tools() {
            XCTAssertTrue(MCP.Tool.isValidName(catalogTool.name))
            XCTAssertTrue(try catalogTool.headerParameters().isEmpty)
        }

        let writeTools: Set<String> = [
            "create_document",
            "update_section",
            "replace_report",
            "request_review",
            "reply_to_comment"
        ]

        let expectedRequired: [String: Set<String>] = [
            "list_libraries": [],
            "list_documents": ["library_id"],
            "list_tags": [],
            "search": ["query"],
            "research_web": ["library_id", "query", "objective"],
            "get_metadata": ["library_id", "path"],
            "get_outline": ["library_id", "path"],
            "read_document": ["library_id", "path"],
            "read_section": ["library_id", "path", "section_id"],
            "get_backlinks": ["library_id", "path"],
            "create_document": ["library_id", "path", "content"],
            "update_section": ["library_id", "path", "section_id", "content"],
            "replace_report": ["library_id", "path", "expected_revision", "content"],
            "request_review": ["library_id", "path", "expected_revision"],
            "get_comments": ["library_id", "path"],
            "reply_to_comment": ["library_id", "path", "expected_revision", "thread_id", "body"]
        ]
        // Repeating any of these can spend credits, conflict or add content again.
        let nonIdempotentTools: Set<String> = [
            "research_web",
            "create_document",
            "update_section",
            "replace_report",
            "reply_to_comment"
        ]

        for toolValue in toolsJSON {
            let obj = try XCTUnwrap(toolValue.objectValue)
            let name = try XCTUnwrap(obj["name"]?.stringValue)
            let schema = try XCTUnwrap(obj["inputSchema"]?.objectValue)
            XCTAssertEqual(schema["type"]?.stringValue, "object")
            XCTAssertEqual(schema["additionalProperties"]?.boolValue, false)

            let annotations = try XCTUnwrap(obj["annotations"]?.objectValue)
            XCTAssertEqual(
                annotations["readOnlyHint"]?.boolValue,
                !writeTools.contains(name) && name != "research_web",
                "Unexpected readOnlyHint for tool '\(name)'"
            )
            if name == "replace_report" || name == "request_review" {
                let description = try XCTUnwrap(obj["description"]?.stringValue)
                XCTAssertTrue(description.contains("HTML file"))
            }
            let expectedDestructive = name == "update_section" || name == "replace_report"
            XCTAssertEqual(
                annotations["destructiveHint"]?.boolValue,
                expectedDestructive,
                "Unexpected destructiveHint for tool '\(name)'"
            )
            XCTAssertEqual(
                annotations["idempotentHint"]?.boolValue,
                name == "request_review" || (!writeTools.contains(name) && name != "research_web"),
                "Unexpected idempotentHint for tool '\(name)'"
            )
            XCTAssertEqual(annotations["openWorldHint"]?.boolValue, name == "research_web")
            XCTAssertEqual(
                annotations["idempotentHint"]?.boolValue,
                !nonIdempotentTools.contains(name),
                "Unexpected idempotentHint for tool '\(name)'"
            )
            if name == "research_web" {
                XCTAssertTrue(schema["required"]?.arrayValue?.contains(.string("objective")) == true)
                XCTAssertEqual(
                    schema["properties"]?.objectValue?["objective"]?.objectValue?["description"]?.stringValue,
                    "Goal for this search turn; say which documents should rank first, which should be excluded, and what specific facts or figures to pull from them."
                )
            }

            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let requiredNames = Set((schema["required"]?.arrayValue ?? []).compactMap(\.stringValue))
            XCTAssertEqual(requiredNames, expectedRequired[name], "Unexpected required arguments for tool '\(name)'")
            for requiredName in requiredNames {
                XCTAssertNotNil(properties[requiredName]?.objectValue, "Missing schema for '\(name).\(requiredName)'")
            }
            if name == "read_section" || name == "update_section" {
                XCTAssertNil(properties["expected_revision"])
                let required = try XCTUnwrap(schema["required"]?.arrayValue)
                XCTAssertTrue(required.contains(.string("section_id")))
                XCTAssertFalse(required.contains(.string("expected_revision")))
            }
            for (propName, propValue) in properties {
                let propObj = try XCTUnwrap(propValue.objectValue)
                if ["path", "path_prefix", "query", "section_id", "content", "body"].contains(propName) {
                    XCTAssertNil(
                        propObj["maxLength"],
                        "UTF-8-byte-bounded property '\(name).\(propName)' must not advertise code-point maxLength."
                    )
                    let desc = try XCTUnwrap(propObj["description"]?.stringValue)
                    XCTAssertTrue(
                        desc.contains("UTF-8 bytes"),
                        "Property '\(name).\(propName)' description should document UTF-8 byte limit: \(desc)"
                    )
                } else if propName == "expected_revision" {
                    XCTAssertEqual(propObj["minLength"]?.intValue, 64)
                    XCTAssertEqual(propObj["maxLength"]?.intValue, 64)
                    XCTAssertEqual(propObj["pattern"]?.stringValue, "^[0-9a-f]{64}$")
                }
            }
        }

        // Verify strict bounded schemas and hints for get_comments and reply_to_comment.
        let toolsByName = Dictionary(
            try toolsJSON.map { value -> (String, [String: MCP.Value]) in
                let obj = try XCTUnwrap(value.objectValue)
                return (try XCTUnwrap(obj["name"]?.stringValue), obj)
            },
            uniquingKeysWith: { first, _ in first }
        )

        let getCommentsTool = try XCTUnwrap(toolsByName["get_comments"])
        let getCommentsAnnotations = try XCTUnwrap(getCommentsTool["annotations"]?.objectValue)
        XCTAssertEqual(getCommentsAnnotations["idempotentHint"]?.boolValue, true)
        let getCommentsSchema = try XCTUnwrap(getCommentsTool["inputSchema"]?.objectValue)
        XCTAssertEqual(
            Set((getCommentsSchema["required"]?.arrayValue ?? []).compactMap(\.stringValue)),
            ["library_id", "path"]
        )
        let getCommentsProps = try XCTUnwrap(getCommentsSchema["properties"]?.objectValue)
        XCTAssertEqual(
            Set(getCommentsProps.keys),
            ["library_id", "path", "include_resolved", "limit", "offset", "max_messages_per_thread"]
        )
        XCTAssertEqual(getCommentsProps["include_resolved"]?.objectValue?["default"]?.boolValue, true)
        XCTAssertEqual(getCommentsProps["limit"]?.objectValue?["minimum"]?.intValue, 1)
        XCTAssertEqual(
            getCommentsProps["limit"]?.objectValue?["maximum"]?.intValue,
            MCPFeedbackLimits.default.maxThreadsLimit
        )
        XCTAssertEqual(getCommentsProps["offset"]?.objectValue?["minimum"]?.intValue, 0)
        XCTAssertEqual(
            getCommentsProps["offset"]?.objectValue?["maximum"]?.intValue,
            MCPFeedbackLimits.default.maxOffset
        )
        XCTAssertEqual(getCommentsProps["max_messages_per_thread"]?.objectValue?["minimum"]?.intValue, 1)
        XCTAssertEqual(
            getCommentsProps["max_messages_per_thread"]?.objectValue?["maximum"]?.intValue,
            MCPFeedbackLimits.default.maxMessagesPerThread
        )

        let replyTool = try XCTUnwrap(toolsByName["reply_to_comment"])
        let replyAnnotations = try XCTUnwrap(replyTool["annotations"]?.objectValue)
        XCTAssertEqual(replyAnnotations["idempotentHint"]?.boolValue, false)
        let replySchema = try XCTUnwrap(replyTool["inputSchema"]?.objectValue)
        XCTAssertEqual(
            Set((replySchema["required"]?.arrayValue ?? []).compactMap(\.stringValue)),
            ["library_id", "path", "expected_revision", "thread_id", "body"]
        )
        let replyProps = try XCTUnwrap(replySchema["properties"]?.objectValue)
        XCTAssertEqual(
            Set(replyProps.keys),
            ["library_id", "path", "expected_revision", "thread_id", "body"]
        )
        XCTAssertEqual(replyProps["thread_id"]?.objectValue?["format"]?.stringValue, "uuid")
        XCTAssertEqual(replyProps["body"]?.objectValue?["minLength"]?.intValue, 1)
        let bodyDesc = try XCTUnwrap(replyProps["body"]?.objectValue?["description"]?.stringValue)
        XCTAssertTrue(bodyDesc.contains("Maximum \(MCPFeedbackLimits.default.maxReplyBodyBytes) UTF-8 bytes."))

        // Unsupported pagination cursor returns -32602
        let cursorResp = await transport.handleRequest(
            try makeStatelessPOST(id: 2, method: MCP.ListTools.name, params: ["cursor": .string("opaque")])
        )
        XCTAssertEqual(cursorResp.statusCode, 400)
        XCTAssertEqual(
            try decodeHTTPJSON(cursorResp)["error"]?.objectValue?["code"]?.intValue,
            MCP.MCPError.Code.invalidParams.rawValue
        )
    }

    func testLibrariesResourceReadsOverStatelessHTTP() async throws {
        let server = try await NeonInkMCPTools.makeServer(handler: FakeMCPToolHandler())
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let uri = "neonink://libraries"
        let request = try makeStatelessPOST(id: 1, method: MCP.ReadResource.name, params: ["uri": .string(uri)])
        XCTAssertEqual(request.headers[MCP.HTTPHeaderName.mcpName], uri)
        let response = await transport.handleRequest(request)
        XCTAssertEqual(response.statusCode, 200)
        let envelope = try decodeHTTPJSON(response)
        XCTAssertNil(envelope["error"])
        let contents = try XCTUnwrap(envelope["result"]?.objectValue?["contents"]?.arrayValue)
        XCTAssertEqual(contents.count, 1)
        XCTAssertEqual(contents.first?.objectValue?["uri"]?.stringValue, uri)
        XCTAssertEqual(contents.first?.objectValue?["text"]?.stringValue?.contains("Project Docs"), true)
    }

    func testWriteAndReviewToolSchemasExposeOptionalMetaAndSessionGuidance() async throws {
        let server = try await NeonInkMCPTools.makeServer(handler: FakeMCPToolHandler())
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        let listHTTPResp = await transport.handleRequest(
            try makeStatelessPOST(id: 1, method: MCP.ListTools.name)
        )
        XCTAssertEqual(listHTTPResp.statusCode, 200)
        let listEnvelope = try decodeHTTPJSON(listHTTPResp)
        let listResult = try XCTUnwrap(listEnvelope["result"]?.objectValue)
        let toolsJSON = try XCTUnwrap(listResult["tools"]?.arrayValue)

        let metaEnabledTools: Set<String> = [
            "create_document",
            "update_section",
            "replace_report",
            "request_review"
        ]

        let expectedTopLevelMetaBytes: [String: Int] = [
            "title": 160,
            "message": 1000,
            "agent": 80
        ]
        let expectedSessionBytes: [String: Int] = [
            "provider": 64,
            "id": 256
        ]

        for toolValue in toolsJSON {
            let obj = try XCTUnwrap(toolValue.objectValue)
            let name = try XCTUnwrap(obj["name"]?.stringValue)
            let description = try XCTUnwrap(obj["description"]?.stringValue)
            let schema = try XCTUnwrap(obj["inputSchema"]?.objectValue)
            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            let required = Set((schema["required"]?.arrayValue ?? []).compactMap(\.stringValue))

            if !metaEnabledTools.contains(name) {
                XCTAssertNil(properties["meta"], "Tool '\(name)' must not expose 'meta'.")
                continue
            }

            XCTAssertFalse(required.contains("meta"), "'meta' must be optional on '\(name)'.")
            XCTAssertTrue(
                description.lowercased().contains("never invent"),
                "Tool '\(name)' description must instruct agents never to invent session references."
            )
            XCTAssertTrue(
                description.lowercased().contains("omit if unknown"),
                "Tool '\(name)' description must instruct agents to omit unknown session references."
            )

            let metaSchema = try XCTUnwrap(
                properties["meta"]?.objectValue,
                "Tool '\(name)' must expose optional top-level 'meta' schema."
            )
            XCTAssertEqual(metaSchema["type"]?.stringValue, "object")
            XCTAssertEqual(metaSchema["additionalProperties"]?.boolValue, false)
            XCTAssertNil(metaSchema["required"])

            let metaProps = try XCTUnwrap(metaSchema["properties"]?.objectValue)
            XCTAssertEqual(Set(metaProps.keys), ["title", "message", "agent", "session"])

            for (field, expectedMaxBytes) in expectedTopLevelMetaBytes {
                let fieldSchema = try XCTUnwrap(metaProps[field]?.objectValue)
                XCTAssertEqual(fieldSchema["type"]?.stringValue, "string")
                XCTAssertNil(
                    fieldSchema["maxLength"],
                    "UTF-8-byte-bounded '\(name).meta.\(field)' must not set code-point maxLength."
                )
                let fieldDesc = try XCTUnwrap(fieldSchema["description"]?.stringValue)
                XCTAssertTrue(
                    fieldDesc.contains("Maximum \(expectedMaxBytes) UTF-8 bytes."),
                    "Expected UTF-8 byte limit \(expectedMaxBytes) in '\(name).meta.\(field)' description: \(fieldDesc)"
                )
            }

            let sessionSchema = try XCTUnwrap(metaProps["session"]?.objectValue)
            XCTAssertEqual(sessionSchema["type"]?.stringValue, "object")
            XCTAssertEqual(sessionSchema["additionalProperties"]?.boolValue, false)
            XCTAssertEqual(Set(try XCTUnwrap(sessionSchema["required"]?.arrayValue).compactMap(\.stringValue)), ["provider", "id"])
            let sessionDesc = try XCTUnwrap(sessionSchema["description"]?.stringValue)
            XCTAssertTrue(sessionDesc.lowercased().contains("never invent"))

            let sessionProps = try XCTUnwrap(sessionSchema["properties"]?.objectValue)
            XCTAssertEqual(Set(sessionProps.keys), ["provider", "id"])

            for (field, expectedMaxBytes) in expectedSessionBytes {
                let fieldSchema = try XCTUnwrap(sessionProps[field]?.objectValue)
                XCTAssertEqual(fieldSchema["type"]?.stringValue, "string")
                XCTAssertNil(
                    fieldSchema["maxLength"],
                    "UTF-8-byte-bounded '\(name).meta.session.\(field)' must not set code-point maxLength."
                )
                let fieldDesc = try XCTUnwrap(fieldSchema["description"]?.stringValue)
                XCTAssertTrue(
                    fieldDesc.contains("Maximum \(expectedMaxBytes) UTF-8 bytes."),
                    "Expected UTF-8 byte limit \(expectedMaxBytes) in '\(name).meta.session.\(field)' description: \(fieldDesc)"
                )
            }
        }
    }

    // MARK: - Protocol Errors for Malformed RPC Requests

    func testMalformedRPCRequestsAndUnknownToolsReturnProtocolErrors() async throws {
        let server = try await NeonInkMCPTools.makeServer(handler: FakeMCPToolHandler())
        let transport = MCP.StatelessHTTPServerTransport()
        try await server.start(transport: transport)
        defer { Task { await server.stop() } }

        // Malformed JSON -> -32700 parseError
        let malformedReq = MCP.HTTPRequest(
            method: "POST",
            headers: [
                MCP.HTTPHeaderName.contentType: "application/json",
                MCP.HTTPHeaderName.accept: "application/json, text/event-stream",
                MCP.HTTPHeaderName.protocolVersion: MCP.Version.v2026_07_28,
                MCP.HTTPHeaderName.mcpMethod: MCP.ListTools.name
            ],
            body: Data("{not-json".utf8),
            path: "/mcp"
        )
        let malformedResp = await transport.handleRequest(malformedReq)
        XCTAssertEqual(
            try decodeHTTPJSON(malformedResp)["error"]?.objectValue?["code"]?.intValue,
            MCP.MCPError.Code.parseError.rawValue
        )

        // Unknown tool name -> -32602
        let unknownToolResp = await transport.handleRequest(
            try makeStatelessPOST(
                id: 1,
                method: MCP.CallTool.name,
                params: ["name": .string("delete_everything"), "arguments": .object([:])]
            )
        )
        XCTAssertEqual(unknownToolResp.statusCode, 400)
        XCTAssertEqual(
            try decodeHTTPJSON(unknownToolResp)["error"]?.objectValue?["code"]?.intValue,
            MCP.MCPError.Code.invalidParams.rawValue
        )

        // Non-object arguments -> -32602
        let badArgsResp = await transport.handleRequest(
            try makeStatelessPOST(
                id: 2,
                method: MCP.CallTool.name,
                params: ["name": .string("list_libraries"), "arguments": .array([])]
            )
        )
        XCTAssertEqual(badArgsResp.statusCode, 400)
        XCTAssertEqual(
            try decodeHTTPJSON(badArgsResp)["error"]?.objectValue?["code"]?.intValue,
            MCP.MCPError.Code.invalidParams.rawValue
        )
    }
}
