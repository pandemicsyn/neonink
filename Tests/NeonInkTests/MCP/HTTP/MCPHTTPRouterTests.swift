import Foundation
import MCP
@testable import NeonInkCore
@testable import NeonInkMCP
import Synchronization
import XCTest

private extension MCPHTTPRouter {
    /// Runs `handle` on the router up to its first suspension before returning, so the caller knows
    /// the request has arrived without relying on the order of queued actor calls.
    func beginHandling(_ request: MCP.HTTPRequest, port: Int) -> Task<MCP.HTTPResponse, Never> {
        Task.immediate { await self.handle(request, port: port) }
    }
}

final class MCPHTTPRouterTests: XCTestCase {
    private static let testPort = 49152
    private static let validToken = "nk_test_synthetic_token_0123456789abcdef"

    private struct SyntheticFailure: Error, LocalizedError {
        var errorDescription: String? {
            "SENSITIVE_FACTORY_ERROR_SECRET_DETAIL"
        }
    }

    // MARK: - Request Builders

    private func makeHeaders(
        host: String? = nil,
        origin: String? = nil,
        authorization: String? = "Bearer \(validToken)",
        accept: String? = "application/json, text/event-stream",
        contentType: String? = "application/json",
        protocolVersion: String? = Version.v2026_07_28,
        mcpMethod: String? = nil,
        mcpName: String? = nil,
        extra: [(String, String)] = []
    ) -> [(String, String)] {
        var fields: [(String, String)] = []
        if let host {
            fields.append((HTTPHeaderName.host, host))
        } else {
            fields.append((HTTPHeaderName.host, "127.0.0.1:\(Self.testPort)"))
        }
        if let origin {
            fields.append((HTTPHeaderName.origin, origin))
        }
        if let authorization {
            fields.append((HTTPHeaderName.authorization, authorization))
        }
        if let accept {
            fields.append((HTTPHeaderName.accept, accept))
        }
        if let contentType {
            fields.append((HTTPHeaderName.contentType, contentType))
        }
        if let protocolVersion {
            fields.append((HTTPHeaderName.protocolVersion, protocolVersion))
        }
        if let mcpMethod {
            fields.append((HTTPHeaderName.mcpMethod, mcpMethod))
        }
        if let mcpName {
            fields.append((HTTPHeaderName.mcpName, mcpName))
        }
        fields.append(contentsOf: extra)
        return fields
    }

    private func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func decodeJSON(_ data: Data?) throws -> [String: Any] {
        let unwrapped = try XCTUnwrap(data)
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: unwrapped) as? [String: Any])
    }

    private func decodeSSEJSON(_ chunk: Data) throws -> [String: Any] {
        let text = try XCTUnwrap(String(data: chunk, encoding: .utf8))
        let dataLines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.hasPrefix("data:") }
            .map { line in
                var payload = line.dropFirst(5)
                if payload.first == " " {
                    payload = payload.dropFirst()
                }
                return String(payload)
            }
        let joined = dataLines.joined(separator: "\n")
        return try decodeJSON(Data(joined.utf8))
    }

    private func makeMeta(
        protocolVersion: String? = Version.v2026_07_28,
        includeCapabilities: Bool = true,
        clientName: String? = "test-agent"
    ) -> [String: Any] {
        var meta: [String: Any] = [:]
        if let protocolVersion {
            meta[MetaKey.protocolVersion] = protocolVersion
        }
        if includeCapabilities {
            meta[MetaKey.clientCapabilities] = [:]
        }
        if let clientName {
            meta[MetaKey.clientInfo] = ["name": clientName, "version": "1.0.0"]
        }
        return meta
    }

    private func makeDiscoverRequest(
        id: Int = 1,
        host: String? = nil,
        origin: String? = nil,
        authorization: String? = "Bearer \(validToken)",
        path: String? = "/mcp",
        clientName: String? = "claude-code",
        extraHeaders: [(String, String)] = []
    ) throws -> MCP.HTTPRequest {
        let body = try jsonData([
            "jsonrpc": "2.0",
            "id": id,
            "method": DiscoverServer.name,
            "params": ["_meta": makeMeta(clientName: clientName)]
        ])
        return MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(
                host: host,
                origin: origin,
                authorization: authorization,
                mcpMethod: DiscoverServer.name,
                extra: extraHeaders
            ),
            body: body,
            path: path
        )
    }

    private func makeToolCallRequest(
        id: Int = 2,
        toolName: String,
        arguments: [String: Any] = [:],
        mcpNameHeader: String? = nil,
        clientName: String? = "codex"
    ) throws -> MCP.HTTPRequest {
        let body = try jsonData([
            "jsonrpc": "2.0",
            "id": id,
            "method": CallTool.name,
            "params": [
                "name": toolName,
                "arguments": arguments,
                "_meta": makeMeta(clientName: clientName)
            ]
        ])
        return MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(
                mcpMethod: CallTool.name,
                mcpName: mcpNameHeader ?? toolName
            ),
            body: body,
            path: "/mcp"
        )
    }

    private func makeListenRequest(
        id: Int = 10,
        resourceURIs: [String] = [MCPHTTPRouter.librariesResourceURI],
        toolsListChanged: Bool = false,
        accept: String = "application/json, text/event-stream",
        clientName: String? = "sub-client"
    ) throws -> MCP.HTTPRequest {
        var notifications: [String: Any] = [:]
        if !resourceURIs.isEmpty {
            notifications["resourceSubscriptions"] = resourceURIs
        }
        if toolsListChanged {
            notifications["toolsListChanged"] = true
        }
        let body = try jsonData([
            "jsonrpc": "2.0",
            "id": id,
            "method": OpenSubscriptionStream.name,
            "params": [
                "notifications": notifications,
                "_meta": makeMeta(clientName: clientName)
            ]
        ])
        return MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(
                accept: accept,
                mcpMethod: OpenSubscriptionStream.name
            ),
            body: body,
            path: "/mcp"
        )
    }

    private static func makeTestServer(
        onSlowToolStarted: (@Sendable () -> Void)? = nil,
        onSlowToolCancelled: (@Sendable () -> Void)? = nil
    ) async -> MCP.Server {
        let handler = FakeMCPToolHandler()
        let server = MCP.Server(
            name: "com.neonink.test/mcp",
            version: "0.1.0",
            capabilities: [
                .tools(listChanged: true),
                .resources(subscribe: true, listChanged: false)
            ],
            configuration: [.protocolVersions([Version.v2026_07_28])]
        )

        let listLibrariesTool = Tool(
            name: MCPToolName.listLibraries.rawValue,
            description: "List shared libraries.",
            inputSchema: ["type": "object", "properties": [:]]
        )
        await server.addTool(listLibrariesTool) { _, _ in
            let response = try await handler.listLibraries(MCPListLibrariesRequest())
            let data = try JSONEncoder().encode(response)
            return .text(String(decoding: data, as: UTF8.self))
        }

        let searchTool = Tool(
            name: MCPToolName.search.rawValue,
            description: "Search shared libraries.",
            inputSchema: [
                "type": "object",
                "properties": ["query": ["type": "string"]],
                "required": ["query"]
            ]
        )
        await server.addTool(searchTool) { arguments, _ in
            if let onSlowToolStarted {
                onSlowToolStarted()
                do {
                    try await Task.sleep(for: .seconds(30))
                } catch is CancellationError {
                    onSlowToolCancelled?()
                    throw CancellationError()
                }
            }
            let query = arguments["query"]?.stringValue ?? ""
            let response = try await handler.search(MCPSearchRequest(query: query))
            let data = try JSONEncoder().encode(response)
            return .text(String(decoding: data, as: UTF8.self))
        }

        await server.addResource(
            Resource(
                name: "Libraries",
                uri: MCPHTTPRouter.librariesResourceURI,
                description: "Shared libraries",
                mimeType: "application/json"
            )
        ) { _ in
            [.text("[]", uri: MCPHTTPRouter.librariesResourceURI, mimeType: "application/json")]
        }

        return server
    }

    private func makeRouter() -> MCPHTTPRouter {
        MCPHTTPRouter(
            token: Self.validToken,
            onEvent: { _ in },
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer()
        }
    }

    /// Keep the XCTest metatype out of the task capture for toolchains
    /// whose isolation checker cannot analyze Self.testPort here.
    private func startRequest(_ request: MCP.HTTPRequest, on router: MCPHTTPRouter) -> Task<MCP.HTTPResponse, Never> {
        let port = Self.testPort
        return Task { @Sendable [router, request, port] in
            await router.handle(request, port: port)
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        condition: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    // MARK: - 2026-07-28 Stateless Discovery, Tools & Shared Server

    func testDiscoverAndToolCallViaHandlerInitializer() async throws {
        let handler = FakeMCPToolHandler()
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(handler: handler, token: Self.validToken, onEvent: recorder.observer)

        let discoverResponse = await router.handle(try makeDiscoverRequest(clientName: "claude-code"), port: Self.testPort)
        XCTAssertEqual(discoverResponse.statusCode, 200)
        let discoverBody = try decodeJSON(discoverResponse.bodyData)
        let discoverResult = try XCTUnwrap(discoverBody["result"] as? [String: Any])
        let versions = try XCTUnwrap(discoverResult["supportedVersions"] as? [String])
        XCTAssertEqual(versions, [Version.v2026_07_28])

        let toolResponse = await router.handle(
            try makeToolCallRequest(
                toolName: MCPToolName.listLibraries.rawValue,
                arguments: ["secret_param": "DO_NOT_RECORD"],
                clientName: "codex"
            ),
            port: Self.testPort
        )
        XCTAssertEqual(toolResponse.statusCode, 200)
        let reply = try decodeJSON(toolResponse.bodyData)
        let result = try XCTUnwrap(reply["result"] as? [String: Any])
        XCTAssertEqual(result["isError"] as? Bool, true)
        XCTAssertTrue(handler.recordedCalls.listLibraries.isEmpty)

        let valid = await router.handle(
            try makeToolCallRequest(id: 3, toolName: MCPToolName.listLibraries.rawValue),
            port: Self.testPort
        )
        XCTAssertEqual(valid.statusCode, 200)
        XCTAssertEqual(handler.recordedCalls.listLibraries.count, 1)

        XCTAssertEqual(
            recorder.recorded,
            [
                .request(method: DiscoverServer.name, tool: nil, client: "claude-code", status: 200),
                .request(method: CallTool.name, tool: MCPToolName.listLibraries.rawValue, client: "codex", status: 200, outcome: .failed),
                .request(method: CallTool.name, tool: MCPToolName.listLibraries.rawValue, client: "codex", status: 200)
            ]
        )

        XCTAssertEqual(recorder.observations.map { $0 != nil }, [true, false, true])
        await router.stop()
    }

    func testManualSetupExcludesDesktopEvenWhenItReportsTheSameName() async throws {
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(handler: FakeMCPToolHandler(), token: Self.validToken, desktopToken: "paired", onEvent: recorder.observer)
        for token in ["paired", "wrong", Self.validToken] {
            _ = await router.handle(try makeDiscoverRequest(authorization: "Bearer \(token)", clientName: "codex"), port: Self.testPort)
        }
        let observations = recorder.observations
        XCTAssertNil(observations[0])
        guard case .rejected = observations[1], case .succeeded = observations[2] else {
            return XCTFail("Expected rejection followed by general-token success")
        }
        await router.stop()
    }

    func testSharedStatelessServerReusedAcrossConcurrentRequests() async throws {
        let factoryCalls = Mutex(0)
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: { _ in },
            keepAliveInterval: nil
        ) {
            factoryCalls.withLock { $0 += 1 }
            return await Self.makeTestServer()
        }

        let req1 = try makeDiscoverRequest(id: 1, clientName: "agent-a")
        let req2 = try makeDiscoverRequest(id: 2, clientName: "agent-b")
        let req3 = try makeToolCallRequest(id: 3, toolName: MCPToolName.listLibraries.rawValue, clientName: "agent-c")

        async let r1 = router.handle(req1, port: Self.testPort)
        async let r2 = router.handle(req2, port: Self.testPort)
        async let r3 = router.handle(req3, port: Self.testPort)
        let responses = await [r1, r2, r3]

        XCTAssertEqual(responses.map(\.statusCode), [200, 200, 200])
        XCTAssertEqual(factoryCalls.withLock { $0 }, 1)

        await router.stop()
    }

    func testUnknownMethodUnknownToolAndUnsafeClientNamesSanitizedInEvents() async throws {
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: recorder.observer,
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer()
        }

        let secretMethodBody = try jsonData([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "secret/private-method-token",
            "params": ["_meta": makeMeta(clientName: "agent")]
        ])
        let secretMethodRequest = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: "secret/private-method-token"),
            body: secretMethodBody,
            path: "/mcp"
        )
        let unknownMethodResp = await router.handle(secretMethodRequest, port: Self.testPort)
        XCTAssertEqual(unknownMethodResp.statusCode, 404)

        let secretToolResp = await router.handle(
            try makeToolCallRequest(
                id: 2,
                toolName: "secret_tool_with_private_path",
                arguments: ["path": "/Users/private/secret.md"],
                clientName: "agent"
            ),
            port: Self.testPort
        )
        XCTAssertEqual(secretToolResp.statusCode, 400)
        let secretToolError = try XCTUnwrap(decodeJSON(secretToolResp.bodyData)["error"] as? [String: Any])
        XCTAssertEqual(secretToolError["code"] as? Int, MCP.MCPError.Code.invalidParams.rawValue)

        // Client name containing the bearer token must be suppressed.
        let tokenInClientResp = await router.handle(
            try makeDiscoverRequest(id: 3, clientName: "agent-\(Self.validToken)"),
            port: Self.testPort
        )
        XCTAssertEqual(tokenInClientResp.statusCode, 200)

        // Path-like and URI-like client names must be suppressed.
        for pathLikeName in ["/Users/alice/notes", "~/Documents", "../secret", "C:\\Users\\alice", "file:///etc/hosts"] {
            let resp = await router.handle(
                try makeDiscoverRequest(id: 4, clientName: pathLikeName),
                port: Self.testPort
            )
            XCTAssertEqual(resp.statusCode, 200)
        }

        // Bidi override and C0/C1 control characters must be stripped.
        let bidiResp = await router.handle(
            try makeDiscoverRequest(id: 5, clientName: "agent\u{202E}\u{0007}\u{0085}-clean"),
            port: Self.testPort
        )
        XCTAssertEqual(bidiResp.statusCode, 200)

        // Single grapheme with thousands of combining marks must be strictly scalar/byte bounded.
        let combiningBomb = "a" + String(repeating: "\u{0301}", count: 5000)
        let combiningResp = await router.handle(
            try makeDiscoverRequest(id: 6, clientName: combiningBomb),
            port: Self.testPort
        )
        XCTAssertEqual(combiningResp.statusCode, 200)

        let events = recorder.recorded
        XCTAssertEqual(events.count, 10)
        XCTAssertEqual(events[0], .request(method: "unknown", tool: nil, client: "agent", status: 404))
        XCTAssertEqual(events[1], .request(method: CallTool.name, tool: nil, client: "agent", status: 400))
        XCTAssertEqual(events[2], .request(method: DiscoverServer.name, tool: nil, client: nil, status: 200))
        for index in 3...7 {
            XCTAssertEqual(events[index], .request(method: DiscoverServer.name, tool: nil, client: nil, status: 200))
        }
        XCTAssertEqual(events[8], .request(method: DiscoverServer.name, tool: nil, client: "agent-clean", status: 200))

        guard case .request(let method, let tool, let boundedClient, let status, _, _) = events[9] else {
            return XCTFail("Expected request event for combining-mark test")
        }
        XCTAssertEqual(method, DiscoverServer.name)
        XCTAssertNil(tool)
        XCTAssertEqual(status, 200)
        let clientValue = try XCTUnwrap(boundedClient)
        XCTAssertLessThanOrEqual(clientValue.unicodeScalars.count, 64)
        XCTAssertLessThanOrEqual(clientValue.utf8.count, 64)

        await router.stop()
    }

    // MARK: - Strict 2026-07-28 Enforcement & Legacy Rejection

    func testRejectsLegacyInitializeAndLegacyProtocolVersions() async throws {
        let factoryCalls = Mutex(0)
        let setups = Mutex<[MCPSetupObservation?]>([])
        let router = MCPHTTPRouter(
            token: Self.validToken,
            desktopToken: "paired",
            onEvent: { event in
                if case .request(_, _, _, _, _, let setup) = event { setups.withLock { $0.append(setup) } }
            },
            keepAliveInterval: nil
        ) {
            factoryCalls.withLock { $0 += 1 }
            return await Self.makeTestServer()
        }

        let legacyInitBody = try jsonData([
            "jsonrpc": "2.0",
            "id": 1,
            "method": Initialize.name,
            "params": [
                "protocolVersion": "2025-11-25",
                "capabilities": [:],
                "clientInfo": ["name": "legacy-client", "version": "1.0"]
            ]
        ])

        // 1. Legacy initialize without MCP-Protocol-Version header -> 400 (-32022)
        let noVersionReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(protocolVersion: nil),
            body: legacyInitBody,
            path: "/mcp"
        )
        let noVersionResp = await router.handle(noVersionReq, port: Self.testPort)
        XCTAssertEqual(noVersionResp.statusCode, 400)
        let noVersionError = try XCTUnwrap(try decodeJSON(noVersionResp.bodyData)["error"] as? [String: Any])
        XCTAssertEqual(noVersionError["code"] as? Int, MCPError.Code.unsupportedProtocolVersion.rawValue)
        let noVersionData = try XCTUnwrap(noVersionError["data"] as? [String: Any])
        XCTAssertEqual(noVersionData["supported"] as? [String], [Version.v2026_07_28])

        // 2. Legacy handshake version header 2025-11-25 -> 400 (-32022)
        let legacyVersionReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(protocolVersion: "2025-11-25"),
            body: legacyInitBody,
            path: "/mcp"
        )
        let legacyVersionResp = await router.handle(legacyVersionReq, port: Self.testPort)
        XCTAssertEqual(legacyVersionResp.statusCode, 400)
        let legacyError = try XCTUnwrap(try decodeJSON(legacyVersionResp.bodyData)["error"] as? [String: Any])
        XCTAssertEqual(legacyError["code"] as? Int, MCPError.Code.unsupportedProtocolVersion.rawValue)

        // Setup hears about an old version only from a client that has the shared token.
        for (token, expected) in [(Self.validToken, true), ("paired", false), ("wrong", false)] {
            let request = MCP.HTTPRequest(
                method: "POST",
                headerFields: makeHeaders(authorization: "Bearer " + token, protocolVersion: "2025-06-18"),
                body: legacyInitBody,
                path: "/mcp"
            )
            _ = await router.handle(request, port: Self.testPort)
            let last = setups.withLock { $0.last ?? nil }
            if case .unsupportedVersion = last { XCTAssertTrue(expected, token) } else { XCTAssertFalse(expected, token) }
        }

        // 3. Legacy MCP-Session-Id header on POST -> 400
        let legacySessionReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(
                mcpMethod: DiscoverServer.name,
                extra: [(HTTPHeaderName.sessionID, "legacy-session-123")]
            ),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 2,
                "method": DiscoverServer.name,
                "params": ["_meta": makeMeta()]
            ]),
            path: "/mcp"
        )
        let legacySessionResp = await router.handle(legacySessionReq, port: Self.testPort)
        XCTAssertEqual(legacySessionResp.statusCode, 400)

        // None of the above legacy rejections should have started the server.
        XCTAssertEqual(factoryCalls.withLock { $0 }, 0)

        // 4. initialize sent with 2026-07-28 headers -> 404 (-32601 removed method)
        let statelessInitBody = try jsonData([
            "jsonrpc": "2.0",
            "id": 3,
            "method": Initialize.name,
            "params": ["_meta": makeMeta()]
        ])
        let statelessInitReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: Initialize.name),
            body: statelessInitBody,
            path: "/mcp"
        )
        let statelessInitResp = await router.handle(statelessInitReq, port: Self.testPort)
        XCTAssertEqual(statelessInitResp.statusCode, 404)
        let initErr = try XCTUnwrap(try decodeJSON(statelessInitResp.bodyData)["error"] as? [String: Any])
        XCTAssertEqual(initErr["code"] as? Int, MCPError.Code.methodNotFound.rawValue)

        // 5. resources/subscribe (removed in 2026-07-28) -> 404 (-32601)
        let legacySubscribeBody = try jsonData([
            "jsonrpc": "2.0",
            "id": 4,
            "method": SubscribeToResource.name,
            "params": [
                "uri": MCPHTTPRouter.librariesResourceURI,
                "_meta": makeMeta()
            ]
        ])
        let legacySubscribeReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: SubscribeToResource.name),
            body: legacySubscribeBody,
            path: "/mcp"
        )
        let legacySubscribeResp = await router.handle(legacySubscribeReq, port: Self.testPort)
        XCTAssertEqual(legacySubscribeResp.statusCode, 404)

        // 6. Authenticated GET and DELETE -> 405 Method Not Allowed (Allow: POST)
        let getReq = MCP.HTTPRequest(
            method: "GET",
            headerFields: makeHeaders(accept: "text/event-stream", contentType: nil, protocolVersion: nil),
            path: "/mcp"
        )
        let getResp = await router.handle(getReq, port: Self.testPort)
        XCTAssertEqual(getResp.statusCode, 405)
        XCTAssertEqual(getResp.headers[HTTPHeaderName.allow], "POST")

        let deleteReq = MCP.HTTPRequest(
            method: "DELETE",
            headerFields: makeHeaders(accept: nil, contentType: nil, protocolVersion: nil),
            path: "/mcp"
        )
        let deleteResp = await router.handle(deleteReq, port: Self.testPort)
        XCTAssertEqual(deleteResp.statusCode, 405)
        XCTAssertEqual(deleteResp.headers[HTTPHeaderName.allow], "POST")

        await router.stop()
    }

    func testEnforces2026HeaderAndMetadataMatching() async throws {
        let router = makeRouter()

        // Missing Mcp-Method -> 400 (-32020)
        let missingMethodReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: nil),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 1,
                "method": DiscoverServer.name,
                "params": ["_meta": makeMeta()]
            ]),
            path: "/mcp"
        )
        let missingMethodResp = await router.handle(missingMethodReq, port: Self.testPort)
        XCTAssertEqual(missingMethodResp.statusCode, 400)
        XCTAssertEqual(
            (try decodeJSON(missingMethodResp.bodyData)["error"] as? [String: Any])?["code"] as? Int,
            MCPError.Code.headerMismatch.rawValue
        )

        // Mismatched Mcp-Name on tools/call -> 400 (-32020)
        let mismatchedNameResp = await router.handle(
            try makeToolCallRequest(
                id: 2,
                toolName: MCPToolName.listLibraries.rawValue,
                mcpNameHeader: MCPToolName.search.rawValue
            ),
            port: Self.testPort
        )
        XCTAssertEqual(mismatchedNameResp.statusCode, 400)
        XCTAssertEqual(
            (try decodeJSON(mismatchedNameResp.bodyData)["error"] as? [String: Any])?["code"] as? Int,
            MCPError.Code.headerMismatch.rawValue
        )

        // Missing _meta.protocolVersion -> 400 (-32602)
        let missingMetaVersionReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: DiscoverServer.name),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 3,
                "method": DiscoverServer.name,
                "params": ["_meta": makeMeta(protocolVersion: nil)]
            ]),
            path: "/mcp"
        )
        let missingMetaVersionResp = await router.handle(missingMetaVersionReq, port: Self.testPort)
        XCTAssertEqual(missingMetaVersionResp.statusCode, 400)
        XCTAssertEqual(
            (try decodeJSON(missingMetaVersionResp.bodyData)["error"] as? [String: Any])?["code"] as? Int,
            MCPError.Code.invalidParams.rawValue
        )

        // Mismatched _meta.protocolVersion -> 400 (-32020)
        let mismatchedMetaVersionReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: DiscoverServer.name),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 4,
                "method": DiscoverServer.name,
                "params": ["_meta": makeMeta(protocolVersion: "2025-11-25")]
            ]),
            path: "/mcp"
        )
        let mismatchedMetaVersionResp = await router.handle(mismatchedMetaVersionReq, port: Self.testPort)
        XCTAssertEqual(mismatchedMetaVersionResp.statusCode, 400)
        XCTAssertEqual(
            (try decodeJSON(mismatchedMetaVersionResp.bodyData)["error"] as? [String: Any])?["code"] as? Int,
            MCPError.Code.headerMismatch.rawValue
        )

        // Missing _meta.clientCapabilities -> 400 (-32602)
        let missingCapsReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: DiscoverServer.name),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 5,
                "method": DiscoverServer.name,
                "params": ["_meta": makeMeta(includeCapabilities: false)]
            ]),
            path: "/mcp"
        )
        let missingCapsResp = await router.handle(missingCapsReq, port: Self.testPort)
        XCTAssertEqual(missingCapsResp.statusCode, 400)
        XCTAssertEqual(
            (try decodeJSON(missingCapsResp.bodyData)["error"] as? [String: Any])?["code"] as? Int,
            MCPError.Code.invalidParams.rawValue
        )

        // Wrong Content-Type -> 415
        let badContentTypeReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(contentType: "text/plain", mcpMethod: DiscoverServer.name),
            body: Data("{}".utf8),
            path: "/mcp"
        )
        let badContentTypeResp = await router.handle(badContentTypeReq, port: Self.testPort)
        XCTAssertEqual(badContentTypeResp.statusCode, 415)

        // Wrong Accept -> 406
        let badAcceptReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(accept: "text/plain", mcpMethod: DiscoverServer.name),
            body: Data("{}".utf8),
            path: "/mcp"
        )
        let badAcceptResp = await router.handle(badAcceptReq, port: Self.testPort)
        XCTAssertEqual(badAcceptResp.statusCode, 406)

        await router.stop()
    }

    // MARK: - Security: Path, Host, Origin, Duplicate Headers, Bearer Auth, JSON Depth

    func testValidatesExactPathAndRejectsTokensInURL() async throws {
        let router = makeRouter()

        let notFoundPaths: [String?] = [nil, "/", "/mcp/", "/mcp/server-card", "/other"]
        for path in notFoundPaths {
            let response = await router.handle(try makeDiscoverRequest(path: path), port: Self.testPort)
            XCTAssertEqual(response.statusCode, 404, "Expected 404 for path \(String(describing: path))")
        }

        // Token in URL must be rejected both without Authorization header and with a valid one.
        let queryWithoutAuth = try makeDiscoverRequest(
            authorization: nil,
            path: "/mcp?token=\(Self.validToken)"
        )
        let queryWithoutAuthResp = await router.handle(queryWithoutAuth, port: Self.testPort)
        XCTAssertEqual(queryWithoutAuthResp.statusCode, 400)

        let queryWithAuth = try makeDiscoverRequest(
            authorization: "Bearer \(Self.validToken)",
            path: "/mcp?access_token=\(Self.validToken)"
        )
        let queryWithAuthResp = await router.handle(queryWithAuth, port: Self.testPort)
        XCTAssertEqual(queryWithAuthResp.statusCode, 400)

        let fragmentWithAuth = try makeDiscoverRequest(path: "/mcp#frag")
        let fragmentResp = await router.handle(fragmentWithAuth, port: Self.testPort)
        XCTAssertEqual(fragmentResp.statusCode, 400)

        await router.stop()
    }

    func testValidatesLoopbackHostAtActualPortAndOrigins() async throws {
        let router = makeRouter()

        // Valid numeric loopback + localhost hosts at exact port
        for validHost in ["127.0.0.1:\(Self.testPort)", "[::1]:\(Self.testPort)", "localhost:\(Self.testPort)"] {
            let resp = await router.handle(try makeDiscoverRequest(host: validHost), port: Self.testPort)
            XCTAssertEqual(resp.statusCode, 200, "Expected 200 for Host \(validHost)")
        }

        // Valid matching loopback origins at exact port
        for validOrigin in [
            "http://127.0.0.1:\(Self.testPort)",
            "http://[::1]:\(Self.testPort)",
            "http://localhost:\(Self.testPort)"
        ] {
            let resp = await router.handle(try makeDiscoverRequest(origin: validOrigin), port: Self.testPort)
            XCTAssertEqual(resp.statusCode, 200, "Expected 200 for Origin \(validOrigin)")
        }

        // Missing Host -> 400
        let missingHostReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: [
                (HTTPHeaderName.authorization, "Bearer \(Self.validToken)"),
                (HTTPHeaderName.contentType, "application/json"),
                (HTTPHeaderName.accept, "application/json"),
                (HTTPHeaderName.protocolVersion, Version.v2026_07_28),
                (HTTPHeaderName.mcpMethod, DiscoverServer.name)
            ],
            body: Data("{}".utf8),
            path: "/mcp"
        )
        let missingHostResp = await router.handle(missingHostReq, port: Self.testPort)
        XCTAssertEqual(missingHostResp.statusCode, 400)

        // Invalid Hosts -> 421
        let badHosts = [
            "127.0.0.1:9999",
            "localhost:9999",
            "[::1]:9999",
            "127.0.0.1",
            "localhost",
            "0.0.0.0:\(Self.testPort)",
            "127.0.0.2:\(Self.testPort)",
            "evil.example:\(Self.testPort)",
            "localhost.evil.example:\(Self.testPort)"
        ]
        for badHost in badHosts {
            let resp = await router.handle(try makeDiscoverRequest(host: badHost), port: Self.testPort)
            XCTAssertEqual(resp.statusCode, 421, "Expected 421 for Host \(badHost)")
        }

        // Invalid port argument -> 421
        let badPortResp = await router.handle(try makeDiscoverRequest(), port: 0)
        XCTAssertEqual(badPortResp.statusCode, 421)

        // Invalid Origins -> 403
        let badOrigins = [
            "https://127.0.0.1:\(Self.testPort)",
            "http://127.0.0.1:3000",
            "http://localhost:3000",
            "http://evil.example",
            "https://evil.example",
            "null",
            ""
        ]
        for badOrigin in badOrigins {
            let resp = await router.handle(try makeDiscoverRequest(origin: badOrigin), port: Self.testPort)
            XCTAssertEqual(resp.statusCode, 403, "Expected 403 for Origin \(badOrigin)")
        }

        await router.stop()
    }

    func testRejectsDuplicateHeaders() async throws {
        let router = makeRouter()

        // Duplicate Host
        let dupHost = try makeDiscoverRequest(extraHeaders: [(HTTPHeaderName.host, "127.0.0.1:\(Self.testPort)")])
        let dupHostResp = await router.handle(dupHost, port: Self.testPort)
        XCTAssertEqual(dupHostResp.statusCode, 400)

        // Duplicate Origin
        let dupOrigin = try makeDiscoverRequest(
            origin: "http://127.0.0.1:\(Self.testPort)",
            extraHeaders: [(HTTPHeaderName.origin, "http://127.0.0.1:\(Self.testPort)")]
        )
        let dupOriginResp = await router.handle(dupOrigin, port: Self.testPort)
        XCTAssertEqual(dupOriginResp.statusCode, 400)

        // Duplicate Authorization
        let dupAuth = try makeDiscoverRequest(extraHeaders: [(HTTPHeaderName.authorization, "Bearer \(Self.validToken)")])
        let dupAuthResp = await router.handle(dupAuth, port: Self.testPort)
        XCTAssertEqual(dupAuthResp.statusCode, 400)

        // Duplicate Content-Type (including charset smuggling attempt)
        let dupContentType = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(
                contentType: "application/json; charset=utf-8",
                mcpMethod: DiscoverServer.name,
                extra: [(HTTPHeaderName.contentType, "text/plain")]
            ),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 1,
                "method": DiscoverServer.name,
                "params": ["_meta": makeMeta()]
            ]),
            path: "/mcp"
        )
        let dupContentTypeResp = await router.handle(dupContentType, port: Self.testPort)
        XCTAssertEqual(dupContentTypeResp.statusCode, 400)

        // Duplicate MCP-Protocol-Version
        let dupVersion = try makeDiscoverRequest(extraHeaders: [(HTTPHeaderName.protocolVersion, Version.v2026_07_28)])
        let dupVersionResp = await router.handle(dupVersion, port: Self.testPort)
        XCTAssertEqual(dupVersionResp.statusCode, 400)

        // Duplicate Mcp-Method (caught by SDK StatelessHTTPServerTransport)
        let dupMethod = try makeDiscoverRequest(extraHeaders: [(HTTPHeaderName.mcpMethod, DiscoverServer.name)])
        let dupMethodResp = await router.handle(dupMethod, port: Self.testPort)
        XCTAssertEqual(dupMethodResp.statusCode, 400)

        // Duplicate Mcp-Name (caught by SDK StatelessHTTPServerTransport)
        let dupName = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(
                mcpMethod: CallTool.name,
                mcpName: MCPToolName.listLibraries.rawValue,
                extra: [(HTTPHeaderName.mcpName, MCPToolName.listLibraries.rawValue)]
            ),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 2,
                "method": CallTool.name,
                "params": [
                    "name": MCPToolName.listLibraries.rawValue,
                    "arguments": [:],
                    "_meta": makeMeta()
                ]
            ]),
            path: "/mcp"
        )
        let dupNameResp = await router.handle(dupName, port: Self.testPort)
        XCTAssertEqual(dupNameResp.statusCode, 400)

        await router.stop()
    }

    func testRequiresExactNonemptyBearerTokenOnEveryMethod() async throws {
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: recorder.observer,
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer()
        }

        let badAuthValues: [String?] = [
            nil,
            "",
            "Bearer",
            "Bearer ",
            "Basic \(Self.validToken)",
            "Bearer wrong_token",
            "Bearer \(Self.validToken) extra",
            "Bearer  \(Self.validToken)",
            "Bearer \(Self.validToken)\n"
        ]

        for badAuth in badAuthValues {
            let postResp = await router.handle(
                try makeDiscoverRequest(authorization: badAuth, clientName: "should-not-appear"),
                port: Self.testPort
            )
            XCTAssertEqual(postResp.statusCode, 401, "Expected 401 for POST auth \(String(describing: badAuth))")
            XCTAssertNotNil(postResp.headers[HTTPHeaderName.wwwAuthenticate])
        }

        // Unauthenticated GET and DELETE must return 401 (not 405).
        let unauthGet = MCP.HTTPRequest(
            method: "GET",
            headerFields: makeHeaders(authorization: nil, accept: "text/event-stream", contentType: nil, protocolVersion: nil),
            path: "/mcp"
        )
        let unauthGetResp = await router.handle(unauthGet, port: Self.testPort)
        XCTAssertEqual(unauthGetResp.statusCode, 401)

        let unauthDelete = MCP.HTTPRequest(
            method: "DELETE",
            headerFields: makeHeaders(authorization: nil, accept: nil, contentType: nil, protocolVersion: nil),
            path: "/mcp"
        )
        let unauthDeleteResp = await router.handle(unauthDelete, port: Self.testPort)
        XCTAssertEqual(unauthDeleteResp.statusCode, 401)

        let unauthToolCall = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(authorization: nil, mcpMethod: CallTool.name, mcpName: MCPToolName.search.rawValue),
            body: try jsonData([
                "jsonrpc": "2.0",
                "id": 3,
                "method": CallTool.name,
                "params": [
                    "name": MCPToolName.search.rawValue,
                    "arguments": ["query": "plan"],
                    "_meta": makeMeta(clientName: "should-not-appear")
                ]
            ]),
            path: "/mcp"
        )
        let unauthToolCallResp = await router.handle(unauthToolCall, port: Self.testPort)
        XCTAssertEqual(unauthToolCallResp.statusCode, 401)

        // Pre-auth rejections must each be recorded, and never parse body or expose client/method/tool.
        var methods: [String] = []
        for event in recorder.recorded {
            guard case .request(let method, let tool, let client, let status, _, _) = event else {
                XCTFail("Unexpected non-request event: \(event)")
                continue
            }
            methods.append(method)
            XCTAssertEqual(status, 401)
            XCTAssertNil(tool)
            XCTAssertNil(client)
        }
        XCTAssertEqual(methods, badAuthValues.map { _ in "POST" } + ["GET", "DELETE", "POST"])

        // Router initialized with empty or whitespace token fails closed.
        for invalidServerToken in ["", "   ", "bad token"] {
            let closedRouter = MCPHTTPRouter(
                token: invalidServerToken,
                desktopToken: "paired",
                onEvent: { _ in },
                keepAliveInterval: nil
            ) {
                await Self.makeTestServer()
            }
            // A valid desktop token must not open a router whose own token is unusable.
            for presented in [invalidServerToken, "paired"] {
                let req = try makeDiscoverRequest(authorization: "Bearer \(presented)")
                let closedResp = await closedRouter.handle(req, port: Self.testPort)
                XCTAssertEqual(closedResp.statusCode, 401, "Server token '\(invalidServerToken)', presented '\(presented)'")
            }
            await closedRouter.stop()
        }

        await router.stop()
    }

    func testRejectsJSONDeeperThan32LevelsBeforeDecoding() async throws {
        let factoryCalls = Mutex(0)
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: recorder.observer,
            keepAliveInterval: nil
        ) {
            factoryCalls.withLock { $0 += 1 }
            return await Self.makeTestServer()
        }

        let deepJSON = String(repeating: "{\"a\":", count: 33) + "1" + String(repeating: "}", count: 33)
        let deepReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: DiscoverServer.name),
            body: Data(deepJSON.utf8),
            path: "/mcp"
        )
        let resp = await router.handle(deepReq, port: Self.testPort)
        XCTAssertEqual(resp.statusCode, 400)
        XCTAssertEqual(factoryCalls.withLock { $0 }, 0)
        XCTAssertEqual(recorder.recorded, [.request(method: "POST", tool: nil, client: nil, status: 400)])

        // Exactly 32 levels is allowed: the request object, its params, its arguments and 29 nested objects.
        var nested: [String: Any] = [:]
        for _ in 1..<29 { nested = ["a": nested] }
        let deepest = try makeToolCallRequest(toolName: MCPToolName.listLibraries.rawValue, arguments: ["a": nested])
        let deepestBody = try XCTUnwrap(deepest.body)
        XCTAssertNoThrow(try MCPJSONCodec.validateDepth(in: deepestBody, maxDepth: 32))
        XCTAssertThrowsError(try MCPJSONCodec.validateDepth(in: deepestBody, maxDepth: 31))
        let allowed = await router.handle(deepest, port: Self.testPort)
        XCTAssertEqual(allowed.statusCode, 200)
        XCTAssertEqual(factoryCalls.withLock { $0 }, 1)

        await router.stop()
    }

    func testFactoryErrorIsSanitizedAndRecoversOnRetry() async throws {
        let shouldFail = Mutex(true)
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: { _ in },
            keepAliveInterval: nil
        ) {
            if shouldFail.withLock({ $0 }) {
                throw SyntheticFailure()
            }
            return await Self.makeTestServer()
        }

        let failedResp = await router.handle(try makeDiscoverRequest(id: 1), port: Self.testPort)
        XCTAssertEqual(failedResp.statusCode, 500)
        let failedText = String(decoding: failedResp.bodyData ?? Data(), as: UTF8.self)
        XCTAssertFalse(failedText.contains("SENSITIVE_FACTORY_ERROR_SECRET_DETAIL"))

        shouldFail.withLock { $0 = false }
        let okResp = await router.handle(try makeDiscoverRequest(id: 2), port: Self.testPort)
        XCTAssertEqual(okResp.statusCode, 200)

        await router.stop()
    }

    // MARK: - Subscriptions, notifyLibrariesChanged, Overflow, Cap, Cancellation & Stop

    func testSubscriptionListenReceivesLibrariesUpdateAndCountsAccurately() async throws {
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: recorder.observer,
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer()
        }

        // Calling notifyLibrariesChanged before any client starts is a safe no-op.
        await router.notifyLibrariesChanged()

        // subscriptions/listen without Accept: text/event-stream -> 406, count stays 0.
        let badAcceptListen = try makeListenRequest(id: 9, accept: "application/json")
        let badAcceptResp = await router.handle(badAcceptListen, port: Self.testPort)
        XCTAssertEqual(badAcceptResp.statusCode, 406)
        XCTAssertTrue(recorder.subscriptionCounts().isEmpty)

        // Open first stream subscribed to neonink://libraries.
        let resp1 = await router.handle(try makeListenRequest(id: 10, clientName: "agent-1"), port: Self.testPort)
        XCTAssertEqual(resp1.statusCode, 200)
        guard case .stream(let stream1) = resp1.body else {
            return XCTFail("Expected SSE stream for subscriptions/listen")
        }

        // Open second stream subscribed only to toolsListChanged (NOT neonink://libraries).
        let resp2 = await router.handle(
            try makeListenRequest(id: 11, resourceURIs: [], toolsListChanged: true, clientName: "agent-2"),
            port: Self.testPort
        )
        XCTAssertEqual(resp2.statusCode, 200)
        guard case .stream(let stream2) = resp2.body else {
            return XCTFail("Expected SSE stream for second subscriptions/listen")
        }

        XCTAssertEqual(recorder.subscriptionCounts(), [1, 2])

        var iter1 = stream1.makeAsyncIterator()
        var iter2 = stream2.makeAsyncIterator()

        // First chunk on each stream is notifications/subscriptions/acknowledged.
        let ack1Chunk = try await iter1.next()
        let ack1 = try decodeSSEJSON(try XCTUnwrap(ack1Chunk))
        XCTAssertEqual(ack1["method"] as? String, SubscriptionsAcknowledgedNotification.name)
        let ack1Params = try XCTUnwrap(ack1["params"] as? [String: Any])
        let ack1Notifications = try XCTUnwrap(ack1Params["notifications"] as? [String: Any])
        XCTAssertEqual(ack1Notifications["resourceSubscriptions"] as? [String], [MCPHTTPRouter.librariesResourceURI])

        let ack2Chunk = try await iter2.next()
        let ack2 = try decodeSSEJSON(try XCTUnwrap(ack2Chunk))
        XCTAssertEqual(ack2["method"] as? String, SubscriptionsAcknowledgedNotification.name)

        // Trigger notifyLibrariesChanged(): stream1 receives notifications/resources/updated.
        await router.notifyLibrariesChanged()
        let update1Chunk = try await iter1.next()
        let update1 = try decodeSSEJSON(try XCTUnwrap(update1Chunk))
        XCTAssertEqual(update1["method"] as? String, ResourceUpdatedNotification.name)
        let update1Params = try XCTUnwrap(update1["params"] as? [String: Any])
        XCTAssertEqual(update1Params["uri"] as? String, MCPHTTPRouter.librariesResourceURI)
        let update1Meta = try XCTUnwrap(update1Params["_meta"] as? [String: Any])
        XCTAssertEqual(update1Meta[MetaKey.subscriptionID] as? Int, 10)

        // Cancel stream1 by cancelling its consumer task -> count drops from 2 to 1.
        let consumer1 = Task {
            while let _ = try await iter1.next() {}
        }
        try await Task.sleep(for: .milliseconds(30))
        consumer1.cancel()
        _ = try? await consumer1.value

        let droppedToOne = await waitUntil {
            recorder.subscriptionCounts().last == 1
        }
        XCTAssertTrue(droppedToOne, "Expected active subscriptions to drop to 1 after stream1 cancellation")

        // Cancel stream2 via notifications/cancelled -> count drops from 1 to 0.
        let cancelBody = try jsonData([
            "jsonrpc": "2.0",
            "method": CancelledNotification.name,
            "params": ["requestId": 11, "reason": "Client closed"]
        ])
        let cancelReq = MCP.HTTPRequest(
            method: "POST",
            headerFields: makeHeaders(mcpMethod: CancelledNotification.name),
            body: cancelBody,
            path: "/mcp"
        )
        let cancelResp = await router.handle(cancelReq, port: Self.testPort)
        XCTAssertEqual(cancelResp.statusCode, 202)

        // stream2 should end cleanly without receiving the libraries update.
        let next2 = try await iter2.next()
        XCTAssertNil(next2)

        let droppedToZero = await waitUntil {
            recorder.subscriptionCounts().last == 0
        }
        XCTAssertTrue(droppedToZero, "Expected active subscriptions to drop to 0 after notifications/cancelled")

        await router.stop()
    }

    func testSlowConsumerOverflowClosesStreamPreservingAckAndReleasesCount() async throws {
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: recorder.observer,
            maxBufferedSubscriptionChunks: 2,
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer()
        }

        let listenResp = await router.handle(try makeListenRequest(id: 21), port: Self.testPort)
        XCTAssertEqual(listenResp.statusCode, 200)
        guard case .stream(let stream) = listenResp.body else {
            return XCTFail("Expected SSE stream")
        }
        XCTAssertEqual(recorder.subscriptionCounts(), [1])

        // Do not read yet; push enough updates to overflow the 2-chunk buffer (ack + 2 updates).
        for _ in 0..<5 {
            await router.notifyLibrariesChanged()
        }

        let closedOnOverflow = await waitUntil {
            recorder.subscriptionCounts().last == 0
        }
        XCTAssertTrue(closedOnOverflow, "Expected slow-consumer overflow to close stream and decrement count")

        // Contiguous buffered prefix begins with the intact acknowledgement, then clean EOF.
        var chunks: [Data] = []
        for try await chunk in stream {
            chunks.append(chunk)
        }
        XCTAssertEqual(chunks.count, 2)
        let first = try decodeSSEJSON(chunks[0])
        XCTAssertEqual(first["method"] as? String, SubscriptionsAcknowledgedNotification.name)
        let second = try decodeSSEJSON(chunks[1])
        XCTAssertEqual(second["method"] as? String, ResourceUpdatedNotification.name)

        await router.stop()
    }

    func testCapsConcurrentSubscriptionStreamsAndReleasesOnCancel() async throws {
        XCTAssertEqual(MCPHTTPRouter.defaultMaxSubscriptionStreams, 16)

        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: recorder.observer,
            maxSubscriptionStreams: 2,
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer()
        }

        let resp1 = await router.handle(try makeListenRequest(id: 1), port: Self.testPort)
        let resp2 = await router.handle(try makeListenRequest(id: 2), port: Self.testPort)
        XCTAssertEqual(resp1.statusCode, 200)
        XCTAssertEqual(resp2.statusCode, 200)

        // 3rd stream exceeds cap -> 503.
        let resp3 = await router.handle(try makeListenRequest(id: 3), port: Self.testPort)
        XCTAssertEqual(resp3.statusCode, 503)

        // Cancel stream 1 -> slot becomes free -> new stream succeeds.
        guard case .stream(let stream1) = resp1.body else {
            return XCTFail("Expected stream1")
        }
        let reader1 = Task {
            for try await _ in stream1 {}
        }
        try await Task.sleep(for: .milliseconds(30))
        reader1.cancel()
        _ = try? await reader1.value

        let freed = await waitUntil {
            recorder.subscriptionCounts().last == 1
        }
        XCTAssertTrue(freed)

        let resp4 = await router.handle(try makeListenRequest(id: 4), port: Self.testPort)
        XCTAssertEqual(resp4.statusCode, 200)

        await router.stop()
        XCTAssertEqual(recorder.subscriptionCounts().last, 0)
    }

    func testCancellationFlowsIntoInFlightToolHandler() async throws {
        let started = Mutex(false)
        let cancelled = Mutex(false)
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: { _ in },
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer(
                onSlowToolStarted: { started.withLock { $0 = true } },
                onSlowToolCancelled: { cancelled.withLock { $0 = true } }
            )
        }

        let req = try makeToolCallRequest(
            id: 77,
            toolName: MCPToolName.search.rawValue,
            arguments: ["query": "slow"]
        )
        let handleTask = startRequest(req, on: router)

        let didStart = await waitUntil { started.withLock { $0 } }
        XCTAssertTrue(didStart, "Expected slow tool handler to start")

        handleTask.cancel()
        _ = await handleTask.value

        let didCancel = await waitUntil { cancelled.withLock { $0 } }
        XCTAssertTrue(didCancel, "Expected cancellation to propagate to in-flight tool handler")

        await router.stop()
    }

    func testRequestsDuringShutdownDoNotStartNewExchanges() async throws {
        let recorder = MCPEventRecorder()
        let entered = Mutex(false)
        let cancelled = Mutex(false)
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        // Hold the factory even when its task is cancelled so stop is suspended.
        let release = Task { for await _ in gate.stream { break } }
        let router = MCPHTTPRouter(token: Self.validToken, onEvent: recorder.observer) {
            await withTaskCancellationHandler {
                entered.withLock { $0 = true }
                await release.value
                return await Self.makeTestServer()
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
        }
        let request = try makeDiscoverRequest(id: 40)
        let listen = try makeListenRequest(id: 41)
        let first = startRequest(request, on: router)
        let wasStarting = await waitUntil { entered.withLock { $0 } }
        XCTAssertTrue(wasStarting)
        let stop = Task { await router.stop() }
        let wasCancelled = await waitUntil { cancelled.withLock { $0 } }
        XCTAssertTrue(wasCancelled)
        let otherStop = Task { await router.stop() }
        // The gate still holds shutdown open, so this request arrives before teardown can finish.
        let duringStop = await router.beginHandling(listen, port: Self.testPort)
        let unauthorized = await router.handle(
            try makeDiscoverRequest(id: 42, authorization: nil), port: Self.testPort
        )
        XCTAssertEqual(unauthorized.statusCode, 401)
        gate.continuation.finish()
        await stop.value
        await otherStop.value
        let initialResponse = await first.value
        let lateResponse = await duringStop.value
        XCTAssertEqual(initialResponse.statusCode, 404)
        XCTAssertEqual(lateResponse.statusCode, 404)
        XCTAssertTrue(recorder.subscriptionCounts().isEmpty)
    }

    func testStopClosesStreamsIsIdempotentAndRejectsSubsequentAuthenticatedRequests() async throws {
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            token: Self.validToken,
            onEvent: recorder.observer,
            keepAliveInterval: nil
        ) {
            await Self.makeTestServer()
        }

        let listenResp = await router.handle(try makeListenRequest(id: 50), port: Self.testPort)
        XCTAssertEqual(listenResp.statusCode, 200)
        guard case .stream(let stream) = listenResp.body else {
            return XCTFail("Expected stream")
        }

        var iterator = stream.makeAsyncIterator()
        _ = try await iterator.next() // ack
        XCTAssertEqual(recorder.subscriptionCounts(), [1])

        await router.stop()
        await router.stop() // idempotent

        // Subscription count transitions to 0 exactly once.
        XCTAssertEqual(recorder.subscriptionCounts(), [1, 0])

        // Stream finishes after stop.
        var remainingChunks = 0
        do {
            while try await iterator.next() != nil {
                remainingChunks += 1
                XCTAssertLessThanOrEqual(remainingChunks, 4)
            }
        } catch {
            // Stream may terminate with connectionClosed on stop.
        }

        // notifyLibrariesChanged after stop is a safe no-op.
        await router.notifyLibrariesChanged()

        // Authenticated request after stop gets 404 (transport terminated), unauthenticated still gets 401.
        let postAfterStop = await router.handle(try makeDiscoverRequest(id: 51), port: Self.testPort)
        XCTAssertEqual(postAfterStop.statusCode, 404)

        let unauthAfterStop = await router.handle(
            try makeDiscoverRequest(id: 52, authorization: nil),
            port: Self.testPort
        )
        XCTAssertEqual(unauthAfterStop.statusCode, 401)
    }

    func testFeedbackToolsRouteOverStatelessHTTPWithZeroInputLogging() async throws {
        struct ToolCallJSONRPCEnvelope: Decodable {
            let result: MCP.CallTool.Result?
            let error: MCP.Value?
        }

        let handler = FakeMCPToolHandler()
        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(handler: handler, token: Self.validToken, onEvent: recorder.observer)
        defer { Task { await router.stop() } }

        let libraryUUID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let libraryID = libraryUUID.uuidString
        let threadID = FakeMCPToolHandler.sampleThreadID.uuidString
        let revision = FakeMCPToolHandler.sampleRevisionA
        let secretBodyMarker = "SYNTHETIC_REPLY_SECRET_DO_NOT_LOG_4821"
        let secretPathMarker = "plans/secret-rollout-4821.md"
        let secretExcessMarker = "EXCESS_PRIVATE_ARG_4821"

        // 1. Valid get_comments over 2026-07-28 stateless HTTP.
        let getResp = await router.handle(
            try makeToolCallRequest(
                id: 60,
                toolName: MCPToolName.getComments.rawValue,
                arguments: [
                    "library_id": libraryID,
                    "path": secretPathMarker,
                    "include_resolved": false
                ],
                clientName: "codex"
            ),
            port: Self.testPort
        )
        XCTAssertEqual(getResp.statusCode, 200)
        let getBodyData = try XCTUnwrap(getResp.bodyData)
        let getEnvelope = try JSONDecoder().decode(ToolCallJSONRPCEnvelope.self, from: getBodyData)
        XCTAssertNil(getEnvelope.error)
        let getResult = try XCTUnwrap(getEnvelope.result)
        XCTAssertFalse(getResult.isError)
        let getStructured = try XCTUnwrap(getResult.structuredContent?.objectValue)
        XCTAssertEqual(getStructured["library_id"]?.stringValue, libraryID.lowercased())
        XCTAssertEqual(getStructured["path"]?.stringValue, secretPathMarker)
        XCTAssertEqual(getStructured["revision"]?.stringValue, revision)
        XCTAssertEqual(getStructured["total_count"]?.intValue, 1)
        let getThreads = try XCTUnwrap(getStructured["threads"]?.arrayValue)
        XCTAssertEqual(getThreads.count, 1)
        XCTAssertEqual(getThreads.first?.objectValue?["thread_id"]?.stringValue, threadID.lowercased())
        XCTAssertEqual(handler.recordedCalls.getComments.count, 1)
        let dispatchedGet = try XCTUnwrap(handler.recordedCalls.getComments.first)
        XCTAssertEqual(dispatchedGet.libraryID, libraryUUID)
        XCTAssertEqual(dispatchedGet.path, secretPathMarker)
        XCTAssertEqual(dispatchedGet.includeResolved, false)

        // 2. Rejected get_comments with unknown argument -> isError: true, outcome: .failed.
        let badGetResp = await router.handle(
            try makeToolCallRequest(
                id: 61,
                toolName: MCPToolName.getComments.rawValue,
                arguments: [
                    "library_id": libraryID,
                    "path": secretPathMarker,
                    "private_notes": secretExcessMarker
                ],
                clientName: "codex"
            ),
            port: Self.testPort
        )
        XCTAssertEqual(badGetResp.statusCode, 200)
        let badGetResult = try XCTUnwrap((try decodeJSON(badGetResp.bodyData))["result"] as? [String: Any])
        XCTAssertEqual(badGetResult["isError"] as? Bool, true)
        XCTAssertEqual(handler.recordedCalls.getComments.count, 1)

        // 3. Valid reply_to_comment over 2026-07-28 stateless HTTP.
        let replyResp = await router.handle(
            try makeToolCallRequest(
                id: 62,
                toolName: MCPToolName.replyToComment.rawValue,
                arguments: [
                    "library_id": libraryID,
                    "path": secretPathMarker,
                    "expected_revision": revision,
                    "thread_id": threadID,
                    "body": secretBodyMarker
                ],
                clientName: "claude-code"
            ),
            port: Self.testPort
        )
        XCTAssertEqual(replyResp.statusCode, 200)
        let replyBodyData = try XCTUnwrap(replyResp.bodyData)
        let replyEnvelope = try JSONDecoder().decode(ToolCallJSONRPCEnvelope.self, from: replyBodyData)
        XCTAssertNil(replyEnvelope.error)
        let replyResult = try XCTUnwrap(replyEnvelope.result)
        XCTAssertFalse(replyResult.isError)
        let replyStructured = try XCTUnwrap(replyResult.structuredContent?.objectValue)
        XCTAssertEqual(replyStructured["library_id"]?.stringValue, libraryID.lowercased())
        XCTAssertEqual(replyStructured["path"]?.stringValue, secretPathMarker)
        XCTAssertEqual(replyStructured["revision"]?.stringValue, revision)
        XCTAssertEqual(replyStructured["thread"]?.objectValue?["thread_id"]?.stringValue, threadID.lowercased())
        XCTAssertEqual(replyStructured["thread"]?.objectValue?["message_count"]?.intValue, 2)
        XCTAssertEqual(
            replyStructured["reply"]?.objectValue?["message_id"]?.stringValue,
            FakeMCPToolHandler.sampleReplyID.uuidString.lowercased()
        )
        XCTAssertEqual(replyStructured["reply"]?.objectValue?["author"]?.stringValue, "agent")
        XCTAssertEqual(replyStructured["reply"]?.objectValue?["body"]?.stringValue, secretBodyMarker)
        XCTAssertEqual(handler.recordedCalls.replyToComment.count, 1)
        let dispatchedReply = try XCTUnwrap(handler.recordedCalls.replyToComment.first)
        XCTAssertEqual(dispatchedReply.libraryID, libraryUUID)
        XCTAssertEqual(dispatchedReply.path, secretPathMarker)
        XCTAssertEqual(dispatchedReply.expectedRevision, revision)
        XCTAssertEqual(dispatchedReply.threadID, FakeMCPToolHandler.sampleThreadID)
        XCTAssertEqual(dispatchedReply.body, secretBodyMarker)

        // 4. Rejected reply_to_comment attempting unauthorized resolution -> isError: true, outcome: .failed.
        let badReplyResp = await router.handle(
            try makeToolCallRequest(
                id: 63,
                toolName: MCPToolName.replyToComment.rawValue,
                arguments: [
                    "library_id": libraryID,
                    "path": secretPathMarker,
                    "expected_revision": revision,
                    "thread_id": threadID,
                    "body": secretBodyMarker,
                    "is_resolved": true
                ],
                clientName: "claude-code"
            ),
            port: Self.testPort
        )
        XCTAssertEqual(badReplyResp.statusCode, 200)
        let badReplyResult = try XCTUnwrap((try decodeJSON(badReplyResp.bodyData))["result"] as? [String: Any])
        XCTAssertEqual(badReplyResult["isError"] as? Bool, true)
        XCTAssertEqual(handler.recordedCalls.replyToComment.count, 1)

        // Verify exact sanitized telemetry and zero logging of any input arguments.
        let events = recorder.recorded
        XCTAssertEqual(
            events,
            [
                .request(method: CallTool.name, tool: MCPToolName.getComments.rawValue, client: "codex", status: 200),
                .request(method: CallTool.name, tool: MCPToolName.getComments.rawValue, client: "codex", status: 200, outcome: .failed),
                .request(method: CallTool.name, tool: MCPToolName.replyToComment.rawValue, client: "claude-code", status: 200),
                .request(method: CallTool.name, tool: MCPToolName.replyToComment.rawValue, client: "claude-code", status: 200, outcome: .failed)
            ]
        )

        let serializedEvents = events.map { String(describing: $0) }.joined(separator: "\n")
        for forbidden in [secretBodyMarker, secretPathMarker, secretExcessMarker, threadID, libraryID, revision] {
            XCTAssertFalse(
                serializedEvents.contains(forbidden),
                "Router events must never log tool input '\(forbidden)': \(serializedEvents)"
            )
        }
    }
}
