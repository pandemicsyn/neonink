import Foundation
import NeonInkCore
import XCTest

final class MCPServerProtocolTests: XCTestCase {
    private let sampleLibraryID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let sampleRevision = String(repeating: "a", count: 64)

    // MARK: - Helpers

    private func send(
        _ server: MCPServer,
        _ payload: [String: MCPJSONValue]
    ) async throws -> [String: MCPJSONValue]? {
        let data = try MCPJSONCodec.encodeCompact(MCPJSONValue.object(payload))
        guard let responseData = await server.handleMessageLine(data) else {
            return nil
        }
        XCTAssertFalse(responseData.contains(0x0A), "JSON-RPC response must be single-line without embedded newlines.")
        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: responseData)
        return try XCTUnwrap(decoded.objectValue)
    }

    private func sendRequired(
        _ server: MCPServer,
        _ payload: [String: MCPJSONValue]
    ) async throws -> [String: MCPJSONValue] {
        let response = try await send(server, payload)
        return try XCTUnwrap(response)
    }

    private func handleLineRequired(
        _ server: MCPServer,
        _ line: Data
    ) async throws -> [String: MCPJSONValue] {
        let responseData = await server.handleMessageLine(line)
        let unwrapped = try XCTUnwrap(responseData)
        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: unwrapped)
        return try XCTUnwrap(decoded.objectValue)
    }

    private func initializeServer(
        _ server: MCPServer,
        protocolVersion: String = MCPProtocolVersion.latestVersion
    ) async throws -> [String: MCPJSONValue] {
        let response = try await send(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(1),
            "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string(protocolVersion),
                "capabilities": .object([:]),
                "clientInfo": .object([
                    "name": .string("test-client"),
                    "version": .string("1.0.0")
                ])
            ])
        ])
        let unwrapped = try XCTUnwrap(response)
        let initializedNotif = try await send(server, [
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/initialized")
        ])
        XCTAssertNil(initializedNotif)
        return unwrapped
    }

    private func callTool(
        _ server: MCPServer,
        id: Int64 = 10,
        name: String,
        arguments: [String: MCPJSONValue] = [:]
    ) async throws -> [String: MCPJSONValue] {
        let response = try await send(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(id),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string(name),
                "arguments": .object(arguments)
            ])
        ])
        return try XCTUnwrap(response)
    }

    private func decodeToolPayloadText(_ response: [String: MCPJSONValue]) throws -> [String: MCPJSONValue] {
        let result = try XCTUnwrap(response["result"]?.objectValue)
        let content = try XCTUnwrap(result["content"]?.arrayValue)
        let first = try XCTUnwrap(content.first?.objectValue)
        XCTAssertEqual(first["type"]?.stringValue, "text")
        let text = try XCTUnwrap(first["text"]?.stringValue)
        let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
        return try XCTUnwrap(decoded.objectValue)
    }

    // MARK: - Lifecycle & Protocol Errors

    func testRejectsToolRequestsBeforeInitializeButAllowsPing() async throws {
        let server = MCPServer(handler: FakeMCPToolHandler())

        let pingResponse = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .string("ping-1"),
            "method": .string("ping")
        ])
        XCTAssertEqual(pingResponse["id"], .string("ping-1"))
        XCTAssertEqual(pingResponse["result"], .object([:]))

        let listBeforeInit = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(2),
            "method": .string("tools/list")
        ])
        let errorObj = try XCTUnwrap(listBeforeInit["error"]?.objectValue)
        XCTAssertEqual(errorObj["code"]?.intValue, Int64(MCPJSONRPCErrorCode.serverNotInitialized.rawValue))

        let callBeforeInit = try await callTool(server, id: 3, name: "list_libraries")
        XCTAssertEqual(
            callBeforeInit["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.serverNotInitialized.rawValue)
        )
    }

    func testInitializeNegotiationAndDuplicateRejection() async throws {
        let server = MCPServer(handler: FakeMCPToolHandler())
        let initResponse = try await initializeServer(server, protocolVersion: "2025-06-18")
        let result = try XCTUnwrap(initResponse["result"]?.objectValue)
        XCTAssertEqual(result["protocolVersion"]?.stringValue, "2025-06-18")
        XCTAssertEqual(result["serverInfo"]?.objectValue?["name"]?.stringValue, MCPServerInfo.defaultName)
        XCTAssertEqual(
            result["capabilities"]?.objectValue?["tools"]?.objectValue?["listChanged"]?.boolValue,
            false
        )

        let state = await server.sessionState
        XCTAssertTrue(state.isInitialized)
        XCTAssertEqual(state.negotiatedProtocolVersion, "2025-06-18")
        XCTAssertEqual(state.clientInfo, MCPClientInfo(name: "test-client", version: "1.0.0"))
        XCTAssertTrue(state.receivedInitializedNotification)

        // Second initialize must fail
        let secondInit = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(2),
            "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string("2025-11-25"),
                "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("c"), "version": .string("1")])
            ])
        ])
        XCTAssertEqual(
            secondInit["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidRequest.rawValue)
        )

        // Unsupported version falls back to latestVersion
        let server2 = MCPServer(handler: FakeMCPToolHandler())
        let fallbackInit = try await initializeServer(server2, protocolVersion: "2099-01-01")
        XCTAssertEqual(
            fallbackInit["result"]?.objectValue?["protocolVersion"]?.stringValue,
            MCPProtocolVersion.latestVersion
        )
    }

    func testProtocolErrorsForMalformedAndInvalidMessages() async throws {
        let limits = MCPInputLimits(maxMessageBytes: 2048, maxJSONDepth: 6)
        let server = MCPServer(
            handler: FakeMCPToolHandler(),
            configuration: MCPServerConfiguration(limits: limits)
        )

        // Blank line yields no response
        let blankResponse = await server.handleMessageLine(Data("   \t ".utf8))
        XCTAssertNil(blankResponse)

        // Malformed JSON -> -32700 with id: null
        let malformed = try await handleLineRequired(server, Data("{not-json".utf8))
        XCTAssertEqual(malformed["id"], .null)
        XCTAssertEqual(
            malformed["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.parseError.rawValue)
        )

        // JSON array (batch not supported) -> -32600
        let batch = try await handleLineRequired(server, Data("[]".utf8))
        XCTAssertEqual(
            batch["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidRequest.rawValue)
        )

        // Nesting depth exceeded -> -32600
        let deepJSON = Data("{\"a\":{\"b\":{\"c\":{\"d\":{\"e\":{\"f\":{\"g\":1}}}}}}}".utf8)
        let deep = try await handleLineRequired(server, deepJSON)
        XCTAssertEqual(
            deep["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidRequest.rawValue)
        )

        // Oversized message -> -32600
        let huge = Data(("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"" + String(repeating: "x", count: 3000) + "\"}").utf8)
        let hugeResp = try await handleLineRequired(server, huge)
        XCTAssertEqual(
            hugeResp["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidRequest.rawValue)
        )

        // Null id -> -32600
        let nullID = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .null,
            "method": .string("ping")
        ])
        XCTAssertEqual(
            nullID["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidRequest.rawValue)
        )

        // Wrong jsonrpc version -> -32600
        let wrongVersion = try await sendRequired(server, [
            "jsonrpc": .string("1.0"),
            "id": .int(5),
            "method": .string("ping")
        ])
        XCTAssertEqual(
            wrongVersion["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidRequest.rawValue)
        )

        // Unknown notification produces no response
        let unknownNotif = try await send(server, [
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/custom")
        ])
        XCTAssertNil(unknownNotif)

        // Initialize then test unknown method -> -32601
        _ = try await initializeServer(server)
        let unknownMethod = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(99),
            "method": .string("resources/list")
        ])
        XCTAssertEqual(
            unknownMethod["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.methodNotFound.rawValue)
        )
    }

    // MARK: - Tool Discovery

    func testToolsListExposesAllElevenM3ToolsWithSchemas() async throws {
        let server = MCPServer(handler: FakeMCPToolHandler())
        _ = try await initializeServer(server)

        let listResponse = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(2),
            "method": .string("tools/list")
        ])
        let tools = try XCTUnwrap(listResponse["result"]?.objectValue?["tools"]?.arrayValue)
        let names = tools.compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertEqual(names, [
            "list_libraries",
            "list_documents",
            "search",
            "get_outline",
            "read_document",
            "read_section",
            "get_backlinks",
            "create_document",
            "update_section",
            "replace_report",
            "request_review"
        ])

        for tool in tools {
            let obj = try XCTUnwrap(tool.objectValue)
            let name = try XCTUnwrap(obj["name"]?.stringValue)
            let schema = try XCTUnwrap(obj["inputSchema"]?.objectValue)
            XCTAssertEqual(schema["type"]?.stringValue, "object")
            XCTAssertEqual(schema["additionalProperties"]?.boolValue, false)

            let annotations = try XCTUnwrap(obj["annotations"]?.objectValue)
            let expectedDestructive = name == "update_section" || name == "replace_report"
            XCTAssertEqual(
                annotations["destructiveHint"]?.boolValue,
                expectedDestructive,
                "Unexpected destructiveHint for tool '\(name)'"
            )

            let properties = try XCTUnwrap(schema["properties"]?.objectValue)
            for (propName, propValue) in properties {
                let propObj = try XCTUnwrap(propValue.objectValue)
                if ["path", "path_prefix", "query", "section_id", "content"].contains(propName) {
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
                }
            }
        }
    }

    // MARK: - Dispatch Across All 11 Tools

    func testAllElevenToolsDispatchAndEncodeSnakeCaseWirePayloads() async throws {
        let fake = FakeMCPToolHandler()
        let server = MCPServer(handler: fake)
        _ = try await initializeServer(server, protocolVersion: "2025-11-25")

        // 1. list_libraries
        let libsResp = try await callTool(server, id: 1, name: "list_libraries")
        let libsPayload = try decodeToolPayloadText(libsResp)
        let libs = try XCTUnwrap(libsPayload["libraries"]?.arrayValue)
        XCTAssertEqual(libs.count, 2)
        XCTAssertNil(libs[0].objectValue?["root_path"])
        XCTAssertEqual(libs[0].objectValue?["access_level"]?.stringValue, "read_write")
        // Verify structuredContent is included for 2025-11-25
        XCTAssertNotNil(libsResp["result"]?.objectValue?["structuredContent"])

        // 2. list_documents
        let docsResp = try await callTool(server, id: 2, name: "list_documents", arguments: [
            "library_id": .string(sampleLibraryID.uuidString.uppercased()),
            "path_prefix": .string("plans/"),
            "format": .string("markdown"),
            "limit": .int(25),
            "offset": .int(5)
        ])
        let docsPayload = try decodeToolPayloadText(docsResp)
        XCTAssertEqual(docsPayload["library_id"]?.stringValue, sampleLibraryID.uuidString.lowercased())
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.pathPrefix, "plans")
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.limit, 25)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.offset, 5)

        // 3. search
        let searchResp = try await callTool(server, id: 3, name: "search", arguments: [
            "query": .string("rollback"),
            "limit": .int(10)
        ])
        let searchPayload = try decodeToolPayloadText(searchResp)
        XCTAssertEqual(searchPayload["query"]?.stringValue, "rollback")
        XCTAssertEqual(fake.recordedCalls.search.last?.libraryID, nil)
        XCTAssertEqual(fake.recordedCalls.search.last?.limit, 10)

        // 4. get_outline
        let outlineResp = try await callTool(server, id: 4, name: "get_outline", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md")
        ])
        let outlinePayload = try decodeToolPayloadText(outlineResp)
        XCTAssertEqual(outlinePayload["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(outlinePayload["sections"]?.arrayValue?.count, 2)

        // 5. read_document
        let readDocResp = try await callTool(server, id: 5, name: "read_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "max_bytes": .int(4096)
        ])
        let readDocPayload = try decodeToolPayloadText(readDocResp)
        XCTAssertEqual(readDocPayload["revision"]?.stringValue, sampleRevision)
        XCTAssertEqual(fake.recordedCalls.readDocument.last?.maxBytes, 4096)

        // 6. read_section
        let readSecResp = try await callTool(server, id: 6, name: "read_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "section_id": .string("sec:\(sampleRevision):1"),
            "expected_revision": .string(sampleRevision)
        ])
        let readSecPayload = try decodeToolPayloadText(readSecResp)
        XCTAssertEqual(readSecPayload["section_id"]?.stringValue, "sec:\(sampleRevision):1")
        XCTAssertEqual(fake.recordedCalls.readSection.last?.expectedRevision, sampleRevision)

        // 7. get_backlinks
        let backlinksResp = try await callTool(server, id: 7, name: "get_backlinks", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "limit": .int(15)
        ])
        let backlinksPayload = try decodeToolPayloadText(backlinksResp)
        XCTAssertEqual(backlinksPayload["backlinks"]?.arrayValue?.count, 1)
        XCTAssertEqual(fake.recordedCalls.getBacklinks.last?.limit, 15)

        // 8. create_document (default preview: true, then explicit preview: false)
        let createPreviewResp = try await callTool(server, id: 8, name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/new.md"),
            "content": .string("# New\n")
        ])
        let createPreviewPayload = try decodeToolPayloadText(createPreviewResp)
        XCTAssertEqual(createPreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(createPreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(createPreviewPayload["previous_revision"], .null)
        XCTAssertEqual(fake.recordedCalls.createDocument.last?.preview, true)

        let createCommitResp = try await callTool(server, id: 9, name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/new.md"),
            "content": .string("# New\n"),
            "preview": .bool(false)
        ])
        let createCommitPayload = try decodeToolPayloadText(createCommitResp)
        XCTAssertEqual(createCommitPayload["preview"]?.boolValue, false)
        XCTAssertEqual(createCommitPayload["applied"]?.boolValue, true)
        XCTAssertEqual(fake.recordedCalls.createDocument.last?.preview, false)

        // 9. update_section (default preview: true, then explicit preview: false)
        let updatePreviewResp = try await callTool(server, id: 10, name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "section_id": .string("sec:\(sampleRevision):1"),
            "content": .string("## Rollout\n\nUpdated.\n")
        ])
        let updatePreviewPayload = try decodeToolPayloadText(updatePreviewResp)
        XCTAssertEqual(updatePreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(updatePreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, true)

        _ = try await callTool(server, id: 11, name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "section_id": .string("sec:\(sampleRevision):1"),
            "content": .string("## Rollout\n\nCommitted.\n"),
            "preview": .bool(false)
        ])
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, false)

        // 10. replace_report (default preview: true, then explicit preview: false)
        let replacePreviewResp = try await callTool(server, id: 12, name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<!doctype html><html><body>ok</body></html>")
        ])
        let replacePreviewPayload = try decodeToolPayloadText(replacePreviewResp)
        XCTAssertEqual(replacePreviewPayload["preview"]?.boolValue, true)
        XCTAssertEqual(replacePreviewPayload["applied"]?.boolValue, false)
        XCTAssertEqual(replacePreviewPayload["format"]?.stringValue, "html")
        XCTAssertEqual(fake.recordedCalls.replaceReport.last?.preview, true)

        _ = try await callTool(server, id: 13, name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<!doctype html><html><body>v2</body></html>"),
            "preview": .bool(false)
        ])
        XCTAssertEqual(fake.recordedCalls.replaceReport.last?.preview, false)

        // 11. request_review
        let reviewResp = try await callTool(server, id: 14, name: "request_review", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision)
        ])
        let reviewPayload = try decodeToolPayloadText(reviewResp)
        XCTAssertEqual(reviewPayload["created"]?.boolValue, true)
        XCTAssertEqual(reviewPayload["status"]?.stringValue, "pending")
        XCTAssertEqual(reviewPayload["revision"]?.stringValue, sampleRevision)
    }

    func testProtocolVersionGatingAcrossSupportedRevisions() async throws {
        // 2024-11-05: omit serverInfo.title, tools[].annotations, and structuredContent
        let server2024 = MCPServer(handler: FakeMCPToolHandler())
        let init2024 = try await initializeServer(server2024, protocolVersion: "2024-11-05")
        let serverInfo2024 = try XCTUnwrap(init2024["result"]?.objectValue?["serverInfo"]?.objectValue)
        XCTAssertEqual(serverInfo2024["name"]?.stringValue, MCPServerInfo.defaultName)
        XCTAssertEqual(serverInfo2024["version"]?.stringValue, MCPServerInfo.defaultVersion)
        XCTAssertNil(serverInfo2024["title"])

        let list2024 = try await sendRequired(server2024, [
            "jsonrpc": .string("2.0"),
            "id": .int(2),
            "method": .string("tools/list")
        ])
        let tools2024 = try XCTUnwrap(list2024["result"]?.objectValue?["tools"]?.arrayValue)
        XCTAssertEqual(tools2024.count, 11)
        for tool in tools2024 {
            XCTAssertNil(tool.objectValue?["annotations"])
        }

        let call2024 = try await callTool(server2024, id: 3, name: "list_libraries")
        let result2024 = try XCTUnwrap(call2024["result"]?.objectValue)
        XCTAssertNil(result2024["structuredContent"])
        let payload2024 = try decodeToolPayloadText(call2024)
        XCTAssertEqual(payload2024["libraries"]?.arrayValue?.count, 2)

        // 2025-03-26: omit serverInfo.title and structuredContent, include tools[].annotations
        let server202503 = MCPServer(handler: FakeMCPToolHandler())
        let init202503 = try await initializeServer(server202503, protocolVersion: "2025-03-26")
        let serverInfo202503 = try XCTUnwrap(init202503["result"]?.objectValue?["serverInfo"]?.objectValue)
        XCTAssertNil(serverInfo202503["title"])

        let list202503 = try await sendRequired(server202503, [
            "jsonrpc": .string("2.0"),
            "id": .int(2),
            "method": .string("tools/list")
        ])
        let tools202503 = try XCTUnwrap(list202503["result"]?.objectValue?["tools"]?.arrayValue)
        XCTAssertEqual(tools202503.count, 11)
        for tool in tools202503 {
            XCTAssertNotNil(tool.objectValue?["annotations"])
        }

        let call202503 = try await callTool(server202503, id: 3, name: "list_libraries")
        XCTAssertNil(call202503["result"]?.objectValue?["structuredContent"])

        // 2025-06-18 & 2025-11-25: include serverInfo.title, tools[].annotations, and structuredContent
        for modernVersion in ["2025-06-18", "2025-11-25"] {
            let modernServer = MCPServer(handler: FakeMCPToolHandler())
            let initResp = try await initializeServer(modernServer, protocolVersion: modernVersion)
            let serverInfo = try XCTUnwrap(initResp["result"]?.objectValue?["serverInfo"]?.objectValue)
            XCTAssertEqual(serverInfo["title"]?.stringValue, MCPServerInfo.defaultTitle)

            let listResp = try await sendRequired(modernServer, [
                "jsonrpc": .string("2.0"),
                "id": .int(2),
                "method": .string("tools/list")
            ])
            let tools = try XCTUnwrap(listResp["result"]?.objectValue?["tools"]?.arrayValue)
            XCTAssertEqual(tools.count, 11)
            for tool in tools {
                XCTAssertNotNil(tool.objectValue?["annotations"])
            }

            let callResp = try await callTool(modernServer, id: 3, name: "list_libraries")
            XCTAssertNotNil(callResp["result"]?.objectValue?["structuredContent"])
        }
    }

    func testExplicitNullHandlingForProtocolAndOptionalToolFields() async throws {
        let fake = FakeMCPToolHandler()
        let server = MCPServer(handler: fake)

        // ping with explicit params: null succeeds
        let pingNull = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(1),
            "method": .string("ping"),
            "params": .null
        ])
        XCTAssertEqual(pingNull["result"], .object([:]))

        // initialize with params: null or required fields null still fails with -32602
        let initNullParams = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(2),
            "method": .string("initialize"),
            "params": .null
        ])
        XCTAssertEqual(
            initNullParams["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidParams.rawValue)
        )

        let initNullCaps = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(3),
            "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string(MCPProtocolVersion.latestVersion),
                "capabilities": .null,
                "clientInfo": .object(["name": .string("test"), "version": .string("1.0")])
            ])
        ])
        XCTAssertEqual(
            initNullCaps["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidParams.rawValue)
        )

        // Valid initialize followed by notifications/initialized with params: null
        _ = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(4),
            "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string(MCPProtocolVersion.latestVersion),
                "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("null-test"), "version": .string("1.0")])
            ])
        ])
        let initializedNullParams = try await send(server, [
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/initialized"),
            "params": .null
        ])
        XCTAssertNil(initializedNullParams)
        let state = await server.sessionState
        XCTAssertTrue(state.receivedInitializedNotification)

        // tools/list with params: null, cursor: null, _meta: null succeeds
        let listNullParams = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(5),
            "method": .string("tools/list"),
            "params": .null
        ])
        XCTAssertEqual(listNullParams["result"]?.objectValue?["tools"]?.arrayValue?.count, 11)

        let listNullCursor = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(6),
            "method": .string("tools/list"),
            "params": .object(["cursor": .null, "_meta": .null])
        ])
        XCTAssertEqual(listNullCursor["result"]?.objectValue?["tools"]?.arrayValue?.count, 11)

        // tools/list with non-object _meta fails with -32602
        let listBadMeta = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(7),
            "method": .string("tools/list"),
            "params": .object(["_meta": .string("invalid")])
        ])
        XCTAssertEqual(
            listBadMeta["error"]?.objectValue?["code"]?.intValue,
            Int64(MCPJSONRPCErrorCode.invalidParams.rawValue)
        )

        // tools/call with arguments: null and _meta: null succeeds for parameterless tool
        let callNullArgs = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(8),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("list_libraries"),
                "arguments": .null,
                "_meta": .null
            ])
        ])
        XCTAssertEqual(callNullArgs["result"]?.objectValue?["isError"]?.boolValue, false)

        // tools/call with arguments: null for a tool with required args returns recoverable isError=true
        let callNullArgsRequiredTool = try await sendRequired(server, [
            "jsonrpc": .string("2.0"),
            "id": .int(9),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("read_document"),
                "arguments": .null
            ])
        ])
        XCTAssertEqual(callNullArgsRequiredTool["result"]?.objectValue?["isError"]?.boolValue, true)
        XCTAssertEqual(
            try decodeToolPayloadText(callNullArgsRequiredTool)["error"]?.objectValue?["code"]?.stringValue,
            "invalid_arguments"
        )

        // Optional tool arguments set to null fall back to defaults cleanly
        let listDocsNullOpts = try await callTool(server, id: 10, name: "list_documents", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path_prefix": .null,
            "format": .null,
            "limit": .null,
            "offset": .null
        ])
        XCTAssertEqual(listDocsNullOpts["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.pathPrefix, nil)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.format, nil)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.limit, 100)
        XCTAssertEqual(fake.recordedCalls.listDocuments.last?.offset, 0)

        let searchNullOpts = try await callTool(server, id: 11, name: "search", arguments: [
            "query": .string("rollback"),
            "library_id": .null,
            "format": .null,
            "limit": .null
        ])
        XCTAssertEqual(searchNullOpts["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.search.last?.libraryID, nil)
        XCTAssertEqual(fake.recordedCalls.search.last?.format, nil)
        XCTAssertEqual(fake.recordedCalls.search.last?.limit, 20)

        let readDocNullMax = try await callTool(server, id: 12, name: "read_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "max_bytes": .null
        ])
        XCTAssertEqual(readDocNullMax["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertNil(fake.recordedCalls.readDocument.last?.maxBytes)

        let readSecNullRev = try await callTool(server, id: 13, name: "read_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "section_id": .string("sec:1"),
            "expected_revision": .null
        ])
        XCTAssertEqual(readSecNullRev["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertNil(fake.recordedCalls.readSection.last?.expectedRevision)

        let backlinksNullLimit = try await callTool(server, id: 14, name: "get_backlinks", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "limit": .null
        ])
        XCTAssertEqual(backlinksNullLimit["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.getBacklinks.last?.limit, 50)

        // preview: null on write tools defaults safely to preview: true (NEVER commits)
        let createNullPreview = try await callTool(server, id: 15, name: "create_document", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/null-preview.md"),
            "content": .string("# Preview\n"),
            "preview": .null
        ])
        XCTAssertEqual(createNullPreview["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(try decodeToolPayloadText(createNullPreview)["preview"]?.boolValue, true)
        XCTAssertEqual(try decodeToolPayloadText(createNullPreview)["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.createDocument.last?.preview, true)

        let updateNullPreview = try await callTool(server, id: 16, name: "update_section", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision),
            "section_id": .string("sec:1"),
            "content": .string("## Rollout\n"),
            "preview": .null
        ])
        XCTAssertEqual(updateNullPreview["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(try decodeToolPayloadText(updateNullPreview)["preview"]?.boolValue, true)
        XCTAssertEqual(try decodeToolPayloadText(updateNullPreview)["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.updateSection.last?.preview, true)

        let replaceNullPreview = try await callTool(server, id: 17, name: "replace_report", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("reports/bench.html"),
            "expected_revision": .string(sampleRevision),
            "content": .string("<html></html>"),
            "preview": .null
        ])
        XCTAssertEqual(replaceNullPreview["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(try decodeToolPayloadText(replaceNullPreview)["preview"]?.boolValue, true)
        XCTAssertEqual(try decodeToolPayloadText(replaceNullPreview)["applied"]?.boolValue, false)
        XCTAssertEqual(fake.recordedCalls.replaceReport.last?.preview, true)

        // Required tool arguments set to null are still rejected with invalid_arguments
        let nullRequiredCases: [(String, [String: MCPJSONValue])] = [
            ("list_documents", ["library_id": .null]),
            ("search", ["query": .null]),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .null]),
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/new.md"),
                "content": .null
            ]),
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plans/migration.md"),
                "expected_revision": .null
            ])
        ]
        for (offset, entry) in nullRequiredCases.enumerated() {
            let resp = try await callTool(server, id: Int64(20 + offset), name: entry.0, arguments: entry.1)
            XCTAssertEqual(resp["result"]?.objectValue?["isError"]?.boolValue, true)
            XCTAssertEqual(
                try decodeToolPayloadText(resp)["error"]?.objectValue?["code"]?.stringValue,
                "invalid_arguments",
                "Expected invalid_arguments for null required field on '\(entry.0)'"
            )
        }
    }

    // MARK: - Strict Validation & Input Bounds

    func testRejectsMalformedRPCWithInvalidParamsAndToolInputErrorsAsRecoverableToolResults() async throws {
        let limits = MCPInputLimits(
            maxMessageBytes: 64 * 1024,
            maxPathBytes: 64,
            maxQueryBytes: 32,
            maxSectionIDBytes: 32,
            maxContentBytes: 1024,
            maxListLimit: 50
        )
        let server = MCPServer(
            handler: FakeMCPToolHandler(),
            configuration: MCPServerConfiguration(limits: limits)
        )
        _ = try await initializeServer(server)

        // Malformed RPC parameters and unknown tools remain JSON-RPC -32602
        let protocolInvalidParamsRequests: [[String: MCPJSONValue]] = [
            // Unknown tool
            [
                "jsonrpc": .string("2.0"),
                "id": .int(1),
                "method": .string("tools/call"),
                "params": .object(["name": .string("delete_everything"), "arguments": .object([:])])
            ],
            // Missing / null tool name
            [
                "jsonrpc": .string("2.0"),
                "id": .int(2),
                "method": .string("tools/call"),
                "params": .object(["name": .null, "arguments": .object([:])])
            ],
            // Non-object / non-null arguments
            [
                "jsonrpc": .string("2.0"),
                "id": .int(3),
                "method": .string("tools/call"),
                "params": .object(["name": .string("list_libraries"), "arguments": .array([])])
            ],
            // Unknown top-level key in tools/call params
            [
                "jsonrpc": .string("2.0"),
                "id": .int(4),
                "method": .string("tools/call"),
                "params": .object(["name": .string("list_libraries"), "unexpected": .bool(true)])
            ],
            // Non-object _meta in tools/call params
            [
                "jsonrpc": .string("2.0"),
                "id": .int(5),
                "method": .string("tools/call"),
                "params": .object(["name": .string("list_libraries"), "_meta": .int(1)])
            ],
            // Non-object / non-null top-level params
            [
                "jsonrpc": .string("2.0"),
                "id": .int(6),
                "method": .string("tools/list"),
                "params": .array([])
            ]
        ]

        for request in protocolInvalidParamsRequests {
            let response = try await sendRequired(server, request)
            XCTAssertEqual(
                response["error"]?.objectValue?["code"]?.intValue,
                Int64(MCPJSONRPCErrorCode.invalidParams.rawValue),
                "Expected JSON-RPC -32602 for malformed RPC request: \(request)"
            )
        }

        // Invalid tool inputs on known tools return recoverable CallToolResult(isError: true)
        let invalidToolCalls: [(String, [String: MCPJSONValue], String)] = [
            // Unknown argument on list_libraries
            ("list_libraries", ["unexpected": .bool(true)], "invalid_arguments"),
            // Invalid UUID
            ("list_documents", ["library_id": .string("not-a-uuid")], "invalid_arguments"),
            // Limit out of bounds
            ("list_documents", ["library_id": .string(sampleLibraryID.uuidString), "limit": .int(51)], "invalid_arguments"),
            // Path traversal variants
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("../secret.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("a/../b.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("/etc/passwd.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("~/notes.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("a\\b.md")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("notes.md\n")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("notes.md\0")], "invalid_path"),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("")], "invalid_path"),
            ("list_documents", ["library_id": .string(sampleLibraryID.uuidString), "path_prefix": .string("../outside")], "invalid_path"),
            // Unsupported file extension
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("notes.txt")], "unsupported_format"),
            // HTML passed to read_section / update_section (Markdown only)
            ("read_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("report.html"),
                "section_id": .string("sec:1")
            ], "unsupported_format"),
            ("update_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("report.html"),
                "expected_revision": .string(sampleRevision),
                "section_id": .string("sec:1"),
                "content": .string("## Heading\n")
            ], "unsupported_format"),
            // Markdown passed to replace_report (HTML only)
            ("replace_report", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(sampleRevision),
                "content": .string("<html></html>")
            ], "unsupported_format"),
            // Missing expected_revision on update_section / replace_report / request_review
            ("update_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "section_id": .string("sec:1"),
                "content": .string("## H\n")
            ], "invalid_arguments"),
            ("replace_report", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("report.html"),
                "content": .string("<html></html>")
            ], "invalid_arguments"),
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md")
            ], "invalid_arguments"),
            // Uppercase / malformed revision hex
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string(String(repeating: "A", count: 64))
            ], "invalid_arguments"),
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "expected_revision": .string("abc123")
            ], "invalid_arguments"),
            // Non-boolean preview
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "content": .string("# Hi"),
                "preview": .string("false")
            ], "invalid_arguments"),
            // Oversized content
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "content": .string(String(repeating: "x", count: 1025))
            ], "payload_too_large"),
            // Oversized query (ASCII and multi-byte UTF-8)
            ("search", ["query": .string(String(repeating: "q", count: 33))], "payload_too_large"),
            ("search", ["query": .string(String(repeating: "é", count: 17))], "payload_too_large"),
            // Oversized path & section_id
            ("read_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string(String(repeating: "a", count: 62) + ".md")
            ], "payload_too_large"),
            ("read_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("plan.md"),
                "section_id": .string(String(repeating: "s", count: 33))
            ], "payload_too_large"),
            // Empty whitespace query
            ("search", ["query": .string("   \t  ")], "invalid_arguments")
        ]

        for (index, entry) in invalidToolCalls.enumerated() {
            let response = try await callTool(
                server,
                id: Int64(100 + index),
                name: entry.0,
                arguments: entry.1
            )
            XCTAssertNil(
                response["error"],
                "Tool input error for '\(entry.0)' should return CallToolResult(isError: true), not JSON-RPC error: \(response)"
            )
            let result = try XCTUnwrap(response["result"]?.objectValue)
            XCTAssertEqual(
                result["isError"]?.boolValue,
                true,
                "Expected isError: true for tool '\(entry.0)' with args \(entry.1)"
            )
            let errorBody = try decodeToolPayloadText(response)["error"]?.objectValue
            XCTAssertEqual(
                errorBody?["code"]?.stringValue,
                entry.2,
                "Expected error code '\(entry.2)' for tool '\(entry.0)' with args \(entry.1)"
            )
        }
    }

    // MARK: - Error Sanitization & Fail-Closed Unconfigured Handler

    func testConflictErrorIncludesCurrentRevisionAndUnexpectedErrorIsSanitized() async throws {
        let conflictRevision = String(repeating: "f", count: 64)
        let conflictHandler = FakeMCPToolHandler(
            injectedError: MCPToolExecutionError(
                code: .conflict,
                message: "Revision mismatch; reread document before writing.",
                currentRevision: conflictRevision
            )
        )
        let conflictServer = MCPServer(handler: conflictHandler)
        _ = try await initializeServer(conflictServer)

        let conflictResp = try await callTool(conflictServer, id: 1, name: "request_review", arguments: [
            "library_id": .string(sampleLibraryID.uuidString),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(sampleRevision)
        ])
        XCTAssertEqual(conflictResp["result"]?.objectValue?["isError"]?.boolValue, true)
        let conflictBody = try decodeToolPayloadText(conflictResp)["error"]?.objectValue
        XCTAssertEqual(conflictBody?["code"]?.stringValue, "conflict")
        XCTAssertEqual(conflictBody?["current_revision"]?.stringValue, conflictRevision)

        // Unexpected error containing a private filesystem path must never leak onto the wire
        struct LeakyError: Error, LocalizedError {
            var errorDescription: String? {
                "Failed to read /Users/alice/PrivateDiary/secret.md"
            }
        }
        let leakyServer = MCPServer(handler: FakeMCPToolHandler(injectedError: LeakyError()))
        _ = try await initializeServer(leakyServer)

        let sanitizedResp = try await callTool(leakyServer, id: 2, name: "list_libraries")
        XCTAssertEqual(sanitizedResp["result"]?.objectValue?["isError"]?.boolValue, true)
        let encoded = try MCPJSONCodec.encodeCompactString(MCPJSONValue.object(sanitizedResp))
        XCTAssertFalse(encoded.contains("PrivateDiary"))
        XCTAssertFalse(encoded.contains("/Users/alice"))
        let errorBody = try decodeToolPayloadText(sanitizedResp)["error"]?.objectValue
        XCTAssertEqual(errorBody?["code"]?.stringValue, "internal_error")
    }

    func testUnconfiguredHandlerFailsClosedWithNoFabricatedSuccesses() async throws {
        let tempState = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-unconfigured-\(UUID().uuidString)/state.json")
        let handler = MCPUnconfiguredToolHandler(stateURL: tempState)
        let server = MCPServer(handler: handler)
        _ = try await initializeServer(server)

        let calls: [(String, [String: MCPJSONValue])] = [
            ("list_libraries", [:]),
            ("list_documents", ["library_id": .string(sampleLibraryID.uuidString)]),
            ("search", ["query": .string("plan")]),
            ("get_outline", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("a.md")]),
            ("read_document", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("a.md")]),
            ("read_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("a.md"),
                "section_id": .string("sec:1")
            ]),
            ("get_backlinks", ["library_id": .string(sampleLibraryID.uuidString), "path": .string("a.md")]),
            ("create_document", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("a.md"),
                "content": .string("# Hello")
            ]),
            ("update_section", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("a.md"),
                "expected_revision": .string(sampleRevision),
                "section_id": .string("sec:1"),
                "content": .string("## H\n")
            ]),
            ("replace_report", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("r.html"),
                "expected_revision": .string(sampleRevision),
                "content": .string("<html></html>")
            ]),
            ("request_review", [
                "library_id": .string(sampleLibraryID.uuidString),
                "path": .string("r.html"),
                "expected_revision": .string(sampleRevision)
            ])
        ]

        for (idx, entry) in calls.enumerated() {
            let response = try await callTool(
                server,
                id: Int64(idx + 1),
                name: entry.0,
                arguments: entry.1
            )
            XCTAssertEqual(
                response["result"]?.objectValue?["isError"]?.boolValue,
                true,
                "Unconfigured tool '\(entry.0)' must fail closed."
            )
            let errBody = try decodeToolPayloadText(response)["error"]?.objectValue
            XCTAssertEqual(errBody?["code"]?.stringValue, "service_unavailable")
        }
    }
}
