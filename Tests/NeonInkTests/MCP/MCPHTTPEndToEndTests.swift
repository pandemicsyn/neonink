import Foundation
import NeonInkCore
import Synchronization
import XCTest

/// Deterministic loopback end-to-end tests driving the embedded Streamable HTTP
/// `MCPHTTPService` (MCP 2026-07-28 stateless protocol only) with `MCPLiveToolHandler`
/// against isolated synthetic temporary libraries and an outside-library `state.json`.
final class MCPHTTPEndToEndTests: XCTestCase {
    // MARK: - Concise 2026-07-28 Loopback HTTP Test Harness

    private struct RawHTTPResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data

        var bodyText: String {
            String(decoding: body, as: UTF8.self)
        }
    }

    private struct ToolCallOutcome: Sendable {
        let httpStatus: Int
        let isError: Bool
        let payload: [String: MCPJSONValue]
        let rawText: String
    }

    private final class EventRecorder: Sendable {
        private let events = Mutex<[MCPHTTPEvent]>([])

        func record(_ event: MCPHTTPEvent) {
            events.withLock { $0.append(event) }
        }

        func snapshot() -> [MCPHTTPEvent] {
            events.withLock { $0 }
        }
    }

    private final class LoopbackMCPClient: Sendable {
        static let protocolVersion = "2026-07-28"

        let endpoint: URL
        let token: String
        let clientName: String
        private let session: URLSession
        private let nextID = Mutex<Int64>(1)

        init(port: Int, token: String, clientName: String = "neonink-http-e2e") {
            self.endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!
            self.token = token
            self.clientName = clientName
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 10
            configuration.timeoutIntervalForResource = 15
            configuration.httpShouldSetCookies = false
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(configuration: configuration)
        }

        func invalidate() {
            session.invalidateAndCancel()
        }

        func postRaw(
            method: String,
            toolName: String? = nil,
            params: [String: MCPJSONValue] = [:],
            authorization: String? = nil,
            includeDefaultAuth: Bool = true
        ) async throws -> RawHTTPResponse {
            let id = nextID.withLock { current -> Int64 in
                let assigned = current
                current += 1
                return assigned
            }

            var mergedParams = params
            mergedParams["_meta"] = .object([
                "io.modelcontextprotocol/protocolVersion": .string(Self.protocolVersion),
                "io.modelcontextprotocol/clientCapabilities": .object([:]),
                "io.modelcontextprotocol/clientInfo": .object([
                    "name": .string(clientName),
                    "version": .string("1.0.0")
                ])
            ])

            let bodyObject: [String: MCPJSONValue] = [
                "jsonrpc": .string("2.0"),
                "id": .int(id),
                "method": .string(method),
                "params": .object(mergedParams)
            ]

            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.setValue(Self.protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
            request.setValue(method, forHTTPHeaderField: "Mcp-Method")
            if let toolName {
                request.setValue(toolName, forHTTPHeaderField: "Mcp-Name")
            }
            if let authorization {
                request.setValue(authorization, forHTTPHeaderField: "Authorization")
            } else if includeDefaultAuth {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            request.httpBody = try MCPJSONCodec.encodeCompact(MCPJSONValue.object(bodyObject))

            let (data, response) = try await session.data(for: request)
            let http = try XCTUnwrap(response as? HTTPURLResponse)
            var lowercasedHeaders: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                lowercasedHeaders[String(describing: key).lowercased()] = String(describing: value)
            }
            return RawHTTPResponse(statusCode: http.statusCode, headers: lowercasedHeaders, body: data)
        }

        func discover(
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> [String: MCPJSONValue] {
            let response = try await postRaw(method: "server/discover")
            XCTAssertEqual(response.statusCode, 200, "server/discover body: \(response.bodyText)", file: file, line: line)
            XCTAssertTrue(
                response.headers["content-type"]?.lowercased().contains("application/json") == true,
                "Expected stateless JSON reply, got headers: \(response.headers)",
                file: file,
                line: line
            )
            XCTAssertNil(response.headers["mcp-session-id"], "2026-07-28 responses must not set Mcp-Session-Id.", file: file, line: line)
            let rpc = try decodeRPCObject(response.body)
            XCTAssertNil(rpc["error"], "Unexpected server/discover RPC error: \(rpc)", file: file, line: line)
            return try XCTUnwrap(rpc["result"]?.objectValue, file: file, line: line)
        }

        func listTools(
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> [String] {
            let response = try await postRaw(method: "tools/list")
            XCTAssertEqual(response.statusCode, 200, "tools/list body: \(response.bodyText)", file: file, line: line)
            XCTAssertNil(response.headers["mcp-session-id"], file: file, line: line)
            let rpc = try decodeRPCObject(response.body)
            XCTAssertNil(rpc["error"], "Unexpected tools/list RPC error: \(rpc)", file: file, line: line)
            let tools = try XCTUnwrap(rpc["result"]?.objectValue?["tools"]?.arrayValue, file: file, line: line)
            return tools.compactMap { $0.objectValue?["name"]?.stringValue }
        }

        func callTool(
            _ name: String,
            arguments: [String: MCPJSONValue] = [:],
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> ToolCallOutcome {
            let response = try await postRaw(
                method: "tools/call",
                toolName: name,
                params: [
                    "name": .string(name),
                    "arguments": .object(arguments)
                ]
            )
            XCTAssertEqual(
                response.statusCode,
                200,
                "tools/call(\(name)) returned HTTP \(response.statusCode): \(response.bodyText)",
                file: file,
                line: line
            )
            XCTAssertTrue(
                response.headers["content-type"]?.lowercased().contains("application/json") == true,
                "Expected JSON content-type for \(name), got \(response.headers)",
                file: file,
                line: line
            )
            XCTAssertNil(response.headers["mcp-session-id"], file: file, line: line)

            let rpc = try decodeRPCObject(response.body)
            XCTAssertNil(rpc["error"], "Unexpected JSON-RPC error for \(name): \(rpc)", file: file, line: line)
            let result = try XCTUnwrap(rpc["result"]?.objectValue, file: file, line: line)
            let isError = result["isError"]?.boolValue ?? false
            let text = try XCTUnwrap(
                result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue,
                "Missing text content for \(name): \(result)",
                file: file,
                line: line
            )
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
            let payload = try XCTUnwrap(decoded.objectValue, "Tool payload for \(name) was not JSON object: \(text)", file: file, line: line)
            return ToolCallOutcome(
                httpStatus: response.statusCode,
                isError: isError,
                payload: payload,
                rawText: text
            )
        }

        private func decodeRPCObject(_ data: Data) throws -> [String: MCPJSONValue] {
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: data)
            return try XCTUnwrap(decoded.objectValue)
        }
    }

    private static func makeBearerToken() -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: .min ... .max, using: &rng)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func withHTTPService<T>(
        stateURL: URL,
        body: (MCPHTTPService, LoopbackMCPClient, EventRecorder, String) async throws -> T
    ) async throws -> T {
        let token = Self.makeBearerToken()
        XCTAssertGreaterThanOrEqual(token.utf8.count, 32)
        let recorder = EventRecorder()
        let handler = MCPLiveToolHandler(stateURL: stateURL)
        let service = MCPHTTPService(handler: handler, token: token) { event in
            recorder.record(event)
        }
        let port = try await service.start(port: 0)
        XCTAssertGreaterThan(port, 0)
        let client = LoopbackMCPClient(port: port, token: token)
        do {
            let value = try await body(service, client, recorder, token)
            client.invalidate()
            await service.stop()
            return value
        } catch {
            client.invalidate()
            await service.stop()
            throw error
        }
    }

    // MARK: - Fixture Setup

    private struct TempWorkspace {
        let baseDir: URL
        let stateURL: URL
        let privateRoot: URL
        let readOnlyRoot: URL
        let readWriteRoot: URL
        let privateLibrary: LibraryRecord
        let readOnlyLibrary: LibraryRecord
        let readWriteLibrary: LibraryRecord
        let accessStore: MCPAccessStore
        let reviewQueue: MCPReviewQueue
    }

    private func makeTempWorkspace() throws -> TempWorkspace {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("neonink-mcp-http-e2e-\(UUID().uuidString)", isDirectory: true)
        let appStateDir = baseDir.appendingPathComponent("AppSupport", isDirectory: true)
        let privateRoot = baseDir.appendingPathComponent("PrivateVaultFolder", isDirectory: true)
        let readOnlyRoot = baseDir.appendingPathComponent("SharedReadOnlyDocs", isDirectory: true)
        let readWriteRoot = baseDir.appendingPathComponent("SharedProjectWorkspace", isDirectory: true)

        let fm = FileManager.default
        for dir in [appStateDir, privateRoot, readOnlyRoot, readWriteRoot] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let stateURL = appStateDir.appendingPathComponent("state.json", isDirectory: false)
        let privateLib = LibraryRecord(
            id: UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!,
            displayName: "Private Diary Vault",
            rootPath: privateRoot.path
        )
        let readOnlyLib = LibraryRecord(
            id: UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!,
            displayName: "Reference Handbook",
            rootPath: readOnlyRoot.path
        )
        let readWriteLib = LibraryRecord(
            id: UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!,
            displayName: "Engineering Workspace",
            rootPath: readWriteRoot.path
        )

        // Private library files (must never be discoverable or readable)
        try writeFile(
            at: privateRoot.appendingPathComponent("secret.md"),
            contents: "# Private Notes\n\nULTRA_PRIVATE_SECRET_TOKEN_991\n\nSee [Migration](../SharedProjectWorkspace/plans/migration.md).\n"
        )

        // Read-only library files
        try writeFile(
            at: readOnlyRoot.appendingPathComponent("guide.md"),
            contents: "# Handbook\n\n## Architecture\n\nReference rollback checklist.\n"
        )
        try writeFile(
            at: readOnlyRoot.appendingPathComponent("status.html"),
            contents: "<!doctype html><html><head><title>Status</title></head><body><h1>All Green</h1></body></html>\n"
        )

        // Read-write library files including ambiguous repeated headings, backlinks, excluded dir, and symlink escape
        try writeFile(
            at: readWriteRoot.appendingPathComponent("index.md"),
            contents: "# Workspace Index\n\nTrack rollout in [Migration Plan](plans/migration.md).\n"
        )
        try writeFile(
            at: readWriteRoot.appendingPathComponent("plans/migration.md"),
            contents: """
            # Migration Plan

            ## Phase 1

            ### Rollout

            First rollout instructions for phase one.

            ## Phase 2

            ### Rollout

            Second rollout instructions for phase two.

            ## Appendix

            Preserve these exact bytes verbatim!

            """
        )
        try writeFile(
            at: readWriteRoot.appendingPathComponent("reports/bench.html"),
            contents: "<!doctype html><html><head><title>Bench v1</title></head><body><h1>Latency 12ms</h1></body></html>\n"
        )
        try writeFile(
            at: readWriteRoot.appendingPathComponent(".git/internal.md"),
            contents: "# Hidden Git Metadata\n\nSHOULD_NEVER_APPEAR_IN_SEARCH\n"
        )
        try fm.createSymbolicLink(
            at: readWriteRoot.appendingPathComponent("escape-link.md"),
            withDestinationURL: privateRoot.appendingPathComponent("secret.md")
        )

        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(
            AppStateSnapshot(libraries: [privateLib, readOnlyLib, readWriteLib])
        )

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readOnly, for: readOnlyLib.id)
        try accessStore.setAccessLevel(.readWrite, for: readWriteLib.id)

        let reviewQueue = MCPReviewQueue(stateURL: stateURL)
        return TempWorkspace(
            baseDir: baseDir,
            stateURL: stateURL,
            privateRoot: privateRoot,
            readOnlyRoot: readOnlyRoot,
            readWriteRoot: readWriteRoot,
            privateLibrary: privateLib,
            readOnlyLibrary: readOnlyLib,
            readWriteLibrary: readWriteLib,
            accessStore: accessStore,
            reviewQueue: reviewQueue
        )
    }

    // MARK: - End-to-End Loopback HTTP Tests (2026-07-28 Stateless Only)

    func testAuthDiscoveryStatelessProtocolObserverAndStop() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        let token = Self.makeBearerToken()
        let recorder = EventRecorder()
        let service = MCPHTTPService(
            handler: MCPLiveToolHandler(stateURL: workspace.stateURL),
            token: token
        ) { event in
            recorder.record(event)
        }
        let port = try await service.start(port: 0)
        XCTAssertGreaterThan(port, 0)
        let client = LoopbackMCPClient(port: port, token: token)
        var serviceStopped = false

        do {
            // 1. Bearer auth is mandatory: missing and wrong tokens fail with 401 before invoking tools.
            let unauth = try await client.postRaw(method: "server/discover", includeDefaultAuth: false)
            XCTAssertEqual(unauth.statusCode, 401)

            let wrongAuth = try await client.postRaw(
                method: "tools/call",
                toolName: "list_libraries",
                params: ["name": .string("list_libraries"), "arguments": .object([:])],
                authorization: "Bearer \(Self.makeBearerToken())"
            )
            XCTAssertEqual(wrongAuth.statusCode, 401)

            // 2. Stateless 2026-07-28 discovery succeeds with JSON response and serverInfo metadata.
            let discovery = try await client.discover()
            let supportedVersions = try XCTUnwrap(discovery["supportedVersions"]?.arrayValue?.compactMap(\.stringValue))
            XCTAssertTrue(supportedVersions.contains(LoopbackMCPClient.protocolVersion))
            XCTAssertNotNil(discovery["capabilities"]?.objectValue?["tools"])
            let serverName = discovery["_meta"]?.objectValue?["io.modelcontextprotocol/serverInfo"]?.objectValue?["name"]?.stringValue
            XCTAssertFalse((serverName ?? "").isEmpty)

            // 3. Tool catalog lists all 11 M3 tools.
            let expectedTools: Set<String> = [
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
            ]
            let listedTools = try await Set(client.listTools())
            XCTAssertEqual(listedTools, expectedTools)

            // 4. Call a tool over loopback HTTP and trigger libraries-changed notification.
            let libs = try await client.callTool("list_libraries")
            XCTAssertFalse(libs.isError)
            XCTAssertFalse(libs.rawText.contains("Private Diary Vault"))
            XCTAssertFalse(libs.rawText.contains(workspace.privateRoot.path))

            await service.notifyLibrariesChanged()

            // 5. Observer records sanitized activity and never leaks tokens, paths, or private data.
            let events = recorder.snapshot()
            XCTAssertTrue(
                events.contains { event in
                    if case .request(let method, let tool, _, let status) = event {
                        return method == "tools/call" && tool == "list_libraries" && status == 200
                    }
                    return false
                },
                "Expected observer to record tools/call list_libraries request, got: \(events)"
            )
            for event in events {
                let description = String(describing: event)
                XCTAssertFalse(description.contains(token))
                XCTAssertFalse(description.contains(workspace.privateRoot.path))
                XCTAssertFalse(description.contains("ULTRA_PRIVATE_SECRET_TOKEN"))
            }

            // 6. Stopping the service closes the loopback listener cleanly.
            await service.stop()
            serviceStopped = true

            do {
                _ = try await client.postRaw(method: "server/discover")
                XCTFail("Expected stopped MCPHTTPService to refuse new loopback connections.")
            } catch is URLError {
                // Expected connection refused / cannotConnectToHost after stop().
            }
            client.invalidate()
        } catch {
            client.invalidate()
            if !serviceStopped {
                await service.stop()
            }
            throw error
        }
    }

    func testHTTPPrivateIsolationReadOnlySymlinkEscapeAndLiveRevoke() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        try await withHTTPService(stateURL: workspace.stateURL) { service, client, _, _ in
            _ = try await client.discover()

            // 1. list_libraries exposes only shared libraries with safe metadata (no root paths, no private library)
            let libs = try await client.callTool("list_libraries")
            XCTAssertFalse(libs.isError)
            XCTAssertFalse(libs.rawText.contains(workspace.privateRoot.path))
            XCTAssertFalse(libs.rawText.contains(workspace.readOnlyRoot.path))
            XCTAssertFalse(libs.rawText.contains(workspace.readWriteRoot.path))
            XCTAssertFalse(libs.rawText.contains("Private Diary Vault"))

            let libEntries = try XCTUnwrap(libs.payload["libraries"]?.arrayValue)
            XCTAssertEqual(libEntries.count, 2)
            let levelsByID = Dictionary(
                uniqueKeysWithValues: libEntries.compactMap { entry -> (String, String)? in
                    guard let id = entry.objectValue?["library_id"]?.stringValue,
                          let level = entry.objectValue?["access_level"]?.stringValue else { return nil }
                    return (id, level)
                }
            )
            XCTAssertEqual(levelsByID[workspace.readOnlyLibrary.id.uuidString.lowercased()], "read_only")
            XCTAssertEqual(levelsByID[workspace.readWriteLibrary.id.uuidString.lowercased()], "read_write")
            XCTAssertNil(levelsByID[workspace.privateLibrary.id.uuidString.lowercased()])

            // 2. Private library is invisible to unscoped search and direct reads (same error as unknown UUID)
            let privateSearch = try await client.callTool("search", arguments: [
                "query": .string("ULTRA_PRIVATE_SECRET_TOKEN_991")
            ])
            XCTAssertFalse(privateSearch.isError)
            XCTAssertEqual(privateSearch.payload["matches"]?.arrayValue, [])

            let hiddenSearch = try await client.callTool("search", arguments: [
                "query": .string("SHOULD_NEVER_APPEAR_IN_SEARCH")
            ])
            XCTAssertFalse(hiddenSearch.isError)
            XCTAssertEqual(hiddenSearch.payload["matches"]?.arrayValue, [])

            let privateRead = try await client.callTool("read_document", arguments: [
                "library_id": .string(workspace.privateLibrary.id.uuidString),
                "path": .string("secret.md")
            ])
            let unknownRead = try await client.callTool("read_document", arguments: [
                "library_id": .string(UUID().uuidString),
                "path": .string("secret.md")
            ])
            XCTAssertTrue(privateRead.isError)
            XCTAssertTrue(unknownRead.isError)
            XCTAssertEqual(privateRead.payload, unknownRead.payload)
            XCTAssertEqual(privateRead.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
            XCTAssertFalse(privateRead.rawText.contains("PrivateVaultFolder"))

            // 3. Traversal, symlink escape, and excluded paths are blocked with recoverable invalid_path tool errors
            for blockedPath in ["../PrivateVaultFolder/secret.md", "escape-link.md", ".git/internal.md"] {
                let blocked = try await client.callTool("read_document", arguments: [
                    "library_id": .string(workspace.readWriteLibrary.id.uuidString),
                    "path": .string(blockedPath)
                ])
                XCTAssertTrue(blocked.isError, "Blocked path \(blockedPath) must fail.")
                XCTAssertEqual(blocked.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")
                XCTAssertFalse(blocked.rawText.contains("ULTRA_PRIVATE_SECRET_TOKEN"))
                XCTAssertFalse(blocked.rawText.contains("PrivateVaultFolder"))
            }

            // 4. Read-only library allows reads/search/outline, blocks all writes and request_review
            let roRead = try await client.callTool("read_document", arguments: [
                "library_id": .string(workspace.readOnlyLibrary.id.uuidString),
                "path": .string("guide.md")
            ])
            XCTAssertFalse(roRead.isError)
            let roRevision = try XCTUnwrap(roRead.payload["revision"]?.stringValue)

            let roCreate = try await client.callTool("create_document", arguments: [
                "library_id": .string(workspace.readOnlyLibrary.id.uuidString),
                "path": .string("denied.md"),
                "content": .string("# Denied\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(roCreate.isError)
            XCTAssertEqual(roCreate.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: workspace.readOnlyRoot.appendingPathComponent("denied.md").path
            ))

            let roReview = try await client.callTool("request_review", arguments: [
                "library_id": .string(workspace.readOnlyLibrary.id.uuidString),
                "path": .string("guide.md"),
                "expected_revision": .string(roRevision)
            ])
            XCTAssertTrue(roReview.isError)
            XCTAssertEqual(roReview.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")

            // 5. Live downgrade (readWrite -> readOnly) and live revoke (readOnly -> off) take effect immediately
            try workspace.accessStore.setAccessLevel(.readOnly, for: workspace.readWriteLibrary.id)
            await service.notifyLibrariesChanged()

            let downgradedRead = try await client.callTool("read_document", arguments: [
                "library_id": .string(workspace.readWriteLibrary.id.uuidString),
                "path": .string("index.md")
            ])
            XCTAssertFalse(downgradedRead.isError)

            let downgradedWrite = try await client.callTool("create_document", arguments: [
                "library_id": .string(workspace.readWriteLibrary.id.uuidString),
                "path": .string("after-downgrade.md"),
                "content": .string("# Nope\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(downgradedWrite.isError)
            XCTAssertEqual(downgradedWrite.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")

            try workspace.accessStore.setAccessLevel(.off, for: workspace.readWriteLibrary.id)
            await service.notifyLibrariesChanged()

            let afterRevokeLibs = try await client.callTool("list_libraries")
            let remainingIDs = try XCTUnwrap(afterRevokeLibs.payload["libraries"]?.arrayValue)
                .compactMap { $0.objectValue?["library_id"]?.stringValue }
            XCTAssertEqual(remainingIDs, [workspace.readOnlyLibrary.id.uuidString.lowercased()])

            let revokedRead = try await client.callTool("read_document", arguments: [
                "library_id": .string(workspace.readWriteLibrary.id.uuidString),
                "path": .string("index.md")
            ])
            XCTAssertTrue(revokedRead.isError)
            XCTAssertEqual(revokedRead.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")

            let revokedSearch = try await client.callTool("search", arguments: [
                "query": .string("Phase 2")
            ])
            XCTAssertFalse(revokedSearch.isError)
            XCTAssertEqual(revokedSearch.payload["matches"]?.arrayValue, [])
        }
    }

    func testHTTPAmbiguousHeadingsReadWritePreviewCommitAndStaleConflict() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        try await withHTTPService(stateURL: workspace.stateURL) { _, client, _, _ in
            let rwID = workspace.readWriteLibrary.id.uuidString
            let migrationURL = workspace.readWriteRoot.appendingPathComponent("plans/migration.md")
            let initialDiskBytes = try Data(contentsOf: migrationURL)
            let initialDiskRevision = DocumentRevisionHasher.sha256Hex(data: initialDiskBytes)

            // 1. Backlinks stay strictly scoped to the shared library (index.md only, not private secret.md)
            let backlinks = try await client.callTool("get_backlinks", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(backlinks.isError)
            let backlinkEntries = try XCTUnwrap(backlinks.payload["backlinks"]?.arrayValue)
            XCTAssertEqual(backlinkEntries.count, 1)
            XCTAssertEqual(backlinkEntries[0].objectValue?["source_path"]?.stringValue, "index.md")

            // 2. Outline disambiguates repeated "### Rollout" headings under Phase 1 and Phase 2
            let outline = try await client.callTool("get_outline", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(outline.isError)
            XCTAssertEqual(outline.payload["revision"]?.stringValue, initialDiskRevision)

            let sections = try XCTUnwrap(outline.payload["sections"]?.arrayValue)
            let rolloutSections = sections.filter { $0.objectValue?["title"]?.stringValue == "Rollout" }
            XCTAssertEqual(rolloutSections.count, 2)

            let phase1RolloutID = try XCTUnwrap(rolloutSections[0].objectValue?["section_id"]?.stringValue)
            let phase2RolloutID = try XCTUnwrap(rolloutSections[1].objectValue?["section_id"]?.stringValue)
            XCTAssertNotEqual(phase1RolloutID, phase2RolloutID)
            XCTAssertEqual(
                rolloutSections[0].objectValue?["heading_path"]?.arrayValue?.compactMap(\.stringValue),
                ["Migration Plan", "Phase 1", "Rollout"]
            )
            XCTAssertEqual(
                rolloutSections[1].objectValue?["heading_path"]?.arrayValue?.compactMap(\.stringValue),
                ["Migration Plan", "Phase 2", "Rollout"]
            )

            // 3. read_section targets the exact second Rollout section
            let readSec = try await client.callTool("read_section", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "section_id": .string(phase2RolloutID),
                "expected_revision": .string(initialDiskRevision)
            ])
            XCTAssertFalse(readSec.isError)
            let secContent = try XCTUnwrap(readSec.payload["content"]?.stringValue)
            XCTAssertTrue(secContent.contains("Second rollout instructions for phase two."))
            XCTAssertFalse(secContent.contains("First rollout instructions"))

            // 4. update_section defaults to preview: true and leaves disk untouched
            let replacementSection = """
            ### Rollout

            Second rollout updated with automated rollback verification.

            """
            let previewUpdate = try await client.callTool("update_section", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(initialDiskRevision),
                "section_id": .string(phase2RolloutID),
                "content": .string(replacementSection)
            ])
            XCTAssertFalse(previewUpdate.isError)
            XCTAssertEqual(previewUpdate.payload["preview"]?.boolValue, true)
            XCTAssertEqual(previewUpdate.payload["applied"]?.boolValue, false)
            XCTAssertEqual(previewUpdate.payload["previous_revision"]?.stringValue, initialDiskRevision)
            XCTAssertTrue((previewUpdate.payload["diff"]?.stringValue ?? "").contains("+Second rollout updated"))
            XCTAssertEqual(try Data(contentsOf: migrationURL), initialDiskBytes, "Default preview must not mutate disk.")

            // 5. Explicit preview: false commits atomically and preserves untouched sections verbatim
            let commitUpdate = try await client.callTool("update_section", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(initialDiskRevision),
                "section_id": .string(phase2RolloutID),
                "content": .string(replacementSection),
                "preview": .bool(false)
            ])
            XCTAssertFalse(commitUpdate.isError)
            XCTAssertEqual(commitUpdate.payload["preview"]?.boolValue, false)
            XCTAssertEqual(commitUpdate.payload["applied"]?.boolValue, true)

            let committedRevision = try XCTUnwrap(commitUpdate.payload["resulting_revision"]?.stringValue)
            let updatedDiskBytes = try Data(contentsOf: migrationURL)
            XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: updatedDiskBytes), committedRevision)
            let updatedDiskText = try XCTUnwrap(String(data: updatedDiskBytes, encoding: .utf8))
            XCTAssertTrue(updatedDiskText.contains("First rollout instructions for phase one."))
            XCTAssertTrue(updatedDiskText.contains("Second rollout updated with automated rollback verification."))
            XCTAssertTrue(updatedDiskText.contains("Preserve these exact bytes verbatim!"))
            XCTAssertFalse(updatedDiskText.contains("Second rollout instructions for phase two."))

            // 6. External edit while service is running -> stale update returns conflict and preserves newer file
            let externalText = updatedDiskText + "\nHuman edited note.\n"
            try writeFile(at: migrationURL, contents: externalText)
            let externalDiskBytes = try Data(contentsOf: migrationURL)
            let externalRevision = DocumentRevisionHasher.sha256Hex(data: externalDiskBytes)

            let staleUpdate = try await client.callTool("update_section", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(committedRevision),
                "section_id": .string(phase2RolloutID),
                "content": .string("### Rollout\n\nStale overwrite attempt.\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleUpdate.isError)
            XCTAssertEqual(staleUpdate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleUpdate.payload["error"]?.objectValue?["current_revision"]?.stringValue, externalRevision)
            XCTAssertEqual(try Data(contentsOf: migrationURL), externalDiskBytes)

            // Stale request_review also fails with conflict and does not enqueue
            let staleReview = try await client.callTool("request_review", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(committedRevision)
            ])
            XCTAssertTrue(staleReview.isError)
            XCTAssertEqual(staleReview.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleReview.payload["error"]?.objectValue?["current_revision"]?.stringValue, externalRevision)
            XCTAssertEqual(try workspace.reviewQueue.pendingRequests().count, 0)
        }
    }

    func testHTTPCompleteHTMLReportCreateReplaceConflictAndReviewDeduplication() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        try await withHTTPService(stateURL: workspace.stateURL) { _, client, _, _ in
            let rwID = workspace.readWriteLibrary.id.uuidString
            let reportPath = "reports/generated-bench.html"
            let reportURL = workspace.readWriteRoot.appendingPathComponent(reportPath)
            let htmlV1 = "<!doctype html><html><head><title>Bench v1</title></head><body><p>p99: 14ms</p></body></html>\n"
            let htmlV2 = "<!doctype html><html><head><title>Bench v2</title></head><body><p>p99: 9ms</p></body></html>\n"

            // 1. create_document defaults to preview: true (and explicit preview: null also never commits)
            let createPreview = try await client.callTool("create_document", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "content": .string(htmlV1)
            ])
            XCTAssertFalse(createPreview.isError)
            XCTAssertEqual(createPreview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(createPreview.payload["applied"]?.boolValue, false)
            XCTAssertEqual(createPreview.payload["format"]?.stringValue, "html")
            XCTAssertFalse(FileManager.default.fileExists(atPath: reportURL.path))

            let createNullPreview = try await client.callTool("create_document", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "content": .string(htmlV1),
                "preview": .null
            ])
            XCTAssertFalse(createNullPreview.isError)
            XCTAssertEqual(createNullPreview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(createNullPreview.payload["applied"]?.boolValue, false)
            XCTAssertFalse(FileManager.default.fileExists(atPath: reportURL.path))

            // 2. create_document with preview: false creates the HTML file on disk
            let createCommit = try await client.callTool("create_document", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "content": .string(htmlV1),
                "preview": .bool(false)
            ])
            XCTAssertFalse(createCommit.isError)
            XCTAssertEqual(createCommit.payload["preview"]?.boolValue, false)
            XCTAssertEqual(createCommit.payload["applied"]?.boolValue, true)
            let rev1 = try XCTUnwrap(createCommit.payload["resulting_revision"]?.stringValue)
            let diskBytesV1 = try Data(contentsOf: reportURL)
            XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: diskBytesV1), rev1)

            // Creating same path again conflicts and preserves existing file
            let duplicateCreate = try await client.callTool("create_document", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "content": .string(htmlV2),
                "preview": .bool(false)
            ])
            XCTAssertTrue(duplicateCreate.isError)
            XCTAssertEqual(duplicateCreate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(duplicateCreate.payload["error"]?.objectValue?["current_revision"]?.stringValue, rev1)

            // 3. request_review on v1 enqueues once and deduplicates on repeat
            let review1 = try await client.callTool("request_review", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "expected_revision": .string(rev1)
            ])
            XCTAssertFalse(review1.isError)
            XCTAssertEqual(review1.payload["created"]?.boolValue, true)
            XCTAssertEqual(review1.payload["status"]?.stringValue, "pending")
            XCTAssertEqual(review1.payload["format"]?.stringValue, "html")

            let review1Dup = try await client.callTool("request_review", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "expected_revision": .string(rev1)
            ])
            XCTAssertFalse(review1Dup.isError)
            XCTAssertEqual(review1Dup.payload["created"]?.boolValue, false)

            let pendingAfterV1 = try workspace.reviewQueue.pendingRequests(forLibraryID: workspace.readWriteLibrary.id)
            XCTAssertEqual(pendingAfterV1.count, 1)
            XCTAssertEqual(pendingAfterV1[0].path, reportPath)
            XCTAssertEqual(pendingAfterV1[0].revision, rev1)

            // 4. replace_report previews by default, then commits complete HTML replacement with preview: false
            let replacePreview = try await client.callTool("replace_report", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "expected_revision": .string(rev1),
                "content": .string(htmlV2)
            ])
            XCTAssertFalse(replacePreview.isError)
            XCTAssertEqual(replacePreview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(replacePreview.payload["applied"]?.boolValue, false)
            XCTAssertEqual(try Data(contentsOf: reportURL), diskBytesV1)

            let replaceCommit = try await client.callTool("replace_report", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "expected_revision": .string(rev1),
                "content": .string(htmlV2),
                "preview": .bool(false)
            ])
            XCTAssertFalse(replaceCommit.isError)
            XCTAssertEqual(replaceCommit.payload["preview"]?.boolValue, false)
            XCTAssertEqual(replaceCommit.payload["applied"]?.boolValue, true)
            let rev2 = try XCTUnwrap(replaceCommit.payload["resulting_revision"]?.stringValue)
            XCTAssertNotEqual(rev1, rev2)
            let diskBytesV2 = try Data(contentsOf: reportURL)
            XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: diskBytesV2), rev2)
            XCTAssertEqual(String(data: diskBytesV2, encoding: .utf8), htmlV2)

            // Stale replace_report with rev1 fails with conflict carrying rev2
            let staleReplace = try await client.callTool("replace_report", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "expected_revision": .string(rev1),
                "content": .string("<!doctype html><html><body>stale</body></html>"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleReplace.isError)
            XCTAssertEqual(staleReplace.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleReplace.payload["error"]?.objectValue?["current_revision"]?.stringValue, rev2)
            XCTAssertEqual(try Data(contentsOf: reportURL), diskBytesV2)

            // 5. Submitting review for updated v2 creates a new pending request
            let review2 = try await client.callTool("request_review", arguments: [
                "library_id": .string(rwID),
                "path": .string(reportPath),
                "expected_revision": .string(rev2)
            ])
            XCTAssertFalse(review2.isError)
            XCTAssertEqual(review2.payload["created"]?.boolValue, true)

            let pendingAfterV2 = try workspace.reviewQueue.pendingRequests(forLibraryID: workspace.readWriteLibrary.id)
            XCTAssertEqual(Set(pendingAfterV2.map(\.revision)), [rev1, rev2])

            // 6. Verify zero app state/locks/review files leaked inside any user library directory
            for root in [workspace.privateRoot, workspace.readOnlyRoot, workspace.readWriteRoot] {
                let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
                XCTAssertFalse(entries.contains("MCP"))
                XCTAssertFalse(entries.contains("Review"))
                XCTAssertFalse(entries.contains("state.json"))
                XCTAssertFalse(entries.contains(where: { $0.hasPrefix(".neonink-tmp-") }))
            }
        }
    }

    // MARK: - Helpers

    private func writeFile(at url: URL, contents: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url, options: .atomic)
    }
}
