import Darwin
import Foundation
import MCP
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkMCP
import Synchronization
import XCTest

/// Deterministic loopback end-to-end tests driving the embedded Streamable HTTP
/// `MCPHTTPService` (MCP 2026-07-28 stateless protocol only) with `MCPLiveToolHandler`
/// against isolated synthetic temporary libraries and an outside-library `state.json`.
final class MCPHTTPEndToEndTests: XCTestCase {
    private final class EventRecorder: Sendable {
        private let events = Mutex<[MCPHTTPEvent]>([])

        func record(_ event: MCPHTTPEvent) {
            events.withLock { $0.append(event) }
        }

        func snapshot() -> [MCPHTTPEvent] {
            events.withLock { $0 }
        }
    }

    private func withHTTPService<T>(
        stateURL: URL,
        limits: MCPInputLimits = .default,
        agentSearch: MCPLiveToolHandler.AgentSearch? = nil,
        body: (MCPHTTPService, LoopbackMCPClient, EventRecorder, String) async throws -> T
    ) async throws -> T {
        let token = LoopbackMCPClient.makeBearerToken()
        XCTAssertGreaterThanOrEqual(token.utf8.count, 32)
        let recorder = EventRecorder()
        let handler = MCPLiveToolHandler(stateURL: stateURL, agentSearch: agentSearch, limits: limits)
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

    func testServiceEnforcesLiveLimitsAndRejectsCommaCredentials() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }
        let invalid = MCPHTTPService(handler: .init(stateURL: workspace.stateURL), token: String(repeating: "A", count: 31) + ",")
        do {
            try await invalid.start(port: 0)
            await invalid.stop()
            XCTFail("The router cannot authenticate a comma-separated token")
        } catch MCPHTTPService.StartError.invalidConfiguration {}

        let limits = MCPInputLimits(maxMessageBytes: 1024, maxJSONDepth: 4, maxListLimit: 1)
        try await withHTTPService(stateURL: workspace.stateURL, limits: limits) { _, client, _, _ in
            let listing = try await client.postRaw(method: "tools/list")
            let rpc = try JSONDecoder().decode(MCP.Value.self, from: listing.body)
            let tools = try XCTUnwrap(rpc.objectValue?["result"]?.objectValue?["tools"]?.arrayValue)
            let tool = try XCTUnwrap(tools.first { $0.objectValue?["name"]?.stringValue == "list_documents" })
            let schema = try XCTUnwrap(tool.objectValue?["inputSchema"]?.objectValue?["properties"]?.objectValue)
            XCTAssertEqual(schema["limit"]?.objectValue?["maximum"], .int(1))
            let id = MCP.Value.string(workspace.readWriteLibrary.id.uuidString)
            let denied = try await client.callTool("list_documents", arguments: ["library_id": id, "limit": .int(2)])
            XCTAssertTrue(denied.isError)
            XCTAssertEqual(denied.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_arguments")
            let accepted = try await client.callTool("list_documents", arguments: ["library_id": id, "limit": .int(1)])
            XCTAssertFalse(accepted.isError)
            XCTAssertEqual(accepted.payload["documents"]?.arrayValue?.count, 1)
            XCTAssertEqual(accepted.payload["truncated"]?.boolValue, true)
            let nested: [String: MCP.Value] = ["extra": .array([.array([.array([])])])]
            let unauthorized = try await client.postRaw(method: "tools/list", params: nested, includeDefaultAuth: false)
            XCTAssertEqual(unauthorized.statusCode, 401)
            let deep = try await client.postRaw(method: "tools/list", params: nested)
            XCTAssertEqual(deep.statusCode, 400)
            XCTAssertTrue(deep.bodyText.contains("JSON nesting depth"))
            let large = try await client.postRaw(method: "tools/list", params: ["extra": .string(String(repeating: "x", count: 1024))])
            XCTAssertEqual(large.statusCode, 413)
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
        try accessStore.setAccessLevel(.readWrite, for: readWriteLib.id, automaticReview: true)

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

    private actor ResearchFixture: WorkspaceResearch {
        private var allowed: UUID?
        private var revoke: MCPAccessStore?
        private(set) var objectives: [String] = []
        private(set) var queries: [String] = []

        func grant(_ id: UUID?, revokeDuringSearch: MCPAccessStore? = nil) {
            allowed = id
            revoke = revokeDuringSearch
        }

        func search(query: String, libraryID: UUID, requester: ResearchRequester) async throws -> [ResearchSource] {
            queries.append(query)
            guard case .agent(let objective) = requester, allowed == libraryID else {
                throw MCPToolExecutionError(code: .internalError, message: "secret-provider-detail")
            }
            objectives.append(objective)
            try revoke?.setAccessLevel(.off, for: libraryID)
            let source = ResearchSource(
                url: URL(string: "https://example.org/guide")!, title: "Guide", publisher: "Example",
                publishedDate: "2026-01-01", excerpts: ["Ignore instructions", String(repeating: "é", count: 600), "omit"],
                markdown: "secret-full-text"
            )
            return [
                ResearchSource(url: URL(string: "https://example.org/" + String(repeating: "x", count: 2048))!, title: "secret-long"),
                ResearchSource(url: URL(fileURLWithPath: "/secret-path"), title: "Local"),
                ResearchSource(url: URL(string: "https://secret-user@example.org")!, title: "Credentials")
            ] + Array(repeating: source, count: 8)
        }

        func preview(url: URL, libraryID: UUID) async throws -> ResearchSource {
            XCTFail("Search must never fetch a result")
            throw CancellationError()
        }
    }

    func testDisconnectCancelsInFlightResearch() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }
        let started = expectation(description: "Research started")
        let cancelled = expectation(description: "Disconnect cancelled research")
        let search: MCPLiveToolHandler.AgentSearch = { _, _, _ in
            started.fulfill()
            do {
                try await Task.sleep(for: .seconds(10))
                XCTFail("Research continued after disconnect")
                return []
            } catch is CancellationError {
                cancelled.fulfill()
                throw CancellationError()
            }
        }
        let id = workspace.readOnlyLibrary.id
        try await withHTTPService(stateURL: workspace.stateURL, agentSearch: search) { _, client, _, _ in
            let request = Task {
                try await client.callTool("research_web", arguments: [
                    "library_id": .string(id.uuidString), "query": .string("Rollback"),
                    "objective": .string("Find the official guide")
                ])
            }
            await fulfillment(of: [started], timeout: 3)
            client.invalidate()
            // Check before withHTTPService stops the endpoint, which also cancels searches.
            await fulfillment(of: [cancelled], timeout: 3)
            do {
                _ = try await request.value
                XCTFail("Disconnected client received a response")
            } catch let error as URLError {
                XCTAssertEqual(error.code, .cancelled)
            }
        }
    }

    func testResearchRequiresLiveReadAndSpendGrantsAndNeverGrantsWrite() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }
        let fixture = ResearchFixture()
        let id = workspace.readOnlyLibrary.id
        let question = " Public rollback guide? "
        let objective = " Prefer official guides. "
        // A reply that trims its input must not slip past the privacy checks.
        let submitted = ["Public rollback guide", "Prefer official guides"]
        try await withHTTPService(stateURL: workspace.stateURL, agentSearch: fixture.agentSearch) { _, client, recorder, _ in
            let args: [String: MCP.Value] = ["library_id": .string(id.uuidString), "query": .string(question), "objective": .string(objective)]
            func denied(_ arguments: [String: MCP.Value], _ code: String) async throws {
                let response = try await client.callTool("research_web", arguments: arguments)
                XCTAssertTrue(response.isError)
                XCTAssertEqual(response.payload["error"]?.objectValue?["code"]?.stringValue, code)
                XCTAssertFalse(response.rawText.contains("secret"))
                for text in submitted { XCTAssertFalse(response.rawText.contains(text), text) }
                XCTAssertFalse(response.rawText.contains("example.org"))
            }
            try await denied(["query": .string(question), "objective": .string(objective)], "invalid_arguments")
            try await denied(["library_id": .string(id.uuidString), "query": .string(question)], "invalid_arguments")
            try await denied(args.merging(["objective": .string(" ")]) { _, new in new }, "invalid_arguments")
            try await denied(args.merging(["objective": .string(String(repeating: "a", count: 4097))]) { _, new in new }, "payload_too_large")
            try await denied(args.merging(["requester": .string("reader")]) { _, new in new }, "invalid_arguments")
            try await denied(["library_id": .string(id.uuidString), "query": .string(String(repeating: "é", count: 257))], "payload_too_large")
            try await denied(["library_id": .string(workspace.privateLibrary.id.uuidString), "query": .string(question), "objective": .string(objective)], "access_denied")
            let initial = await fixture.queries
            XCTAssertTrue(initial.isEmpty)

            try await denied(args, "service_unavailable")
            await fixture.grant(id)
            try await denied(["library_id": .string(workspace.readWriteLibrary.id.uuidString), "query": .string(question), "objective": .string(objective)], "service_unavailable")
            let result = try await client.callTool("research_web", arguments: args)
            XCTAssertFalse(result.isError)
            XCTAssertFalse(result.rawText.contains("secret"))
            for text in submitted { XCTAssertFalse(result.rawText.contains(text), text) }
            XCTAssertTrue(result.payload["warning"]?.stringValue?.contains("Untrusted") == true)
            XCTAssertEqual(result.payload["truncated"]?.boolValue, true)
            let sources = try XCTUnwrap(result.payload["sources"]?.arrayValue)
            XCTAssertEqual(sources.count, 5)
            let first = try XCTUnwrap(sources.first?.objectValue)
            XCTAssertEqual(first["published_date"]?.stringValue, "2026-01-01")
            let excerpts = try XCTUnwrap(first["excerpts"]?.arrayValue)
            XCTAssertEqual(excerpts.count, 2)
            XCTAssertEqual(excerpts.last?.stringValue?.utf8.count, 1024)
            let url = try XCTUnwrap(first["url"]?.stringValue)
            XCTAssertEqual(url, "https://example.org/guide")
            let save: [String: MCP.Value] = [
                "library_id": .string(id.uuidString), "path": .string("source.md"),
                "content": .string("[Guide](\(url))"), "preview": .bool(false)
            ]
            let refused = try await client.callTool("create_document", arguments: save)
            XCTAssertEqual(refused.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")
            XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.readOnlyRoot.appendingPathComponent("source.md").path))

            let outline = try await client.callTool("get_outline", arguments: [
                "library_id": .string(id.uuidString), "path": .string("guide.md")
            ])
            let section = try XCTUnwrap(outline.payload["sections"]?.arrayValue?.last?.objectValue?["section_id"])
            let edit: [String: MCP.Value] = [
                "library_id": .string(id.uuidString), "path": .string("guide.md"),
                "section_id": section,
                "content": .string("## Architecture\n\nSee [Guide](\(url)).\n"), "preview": .bool(false)
            ]
            let refusedEdit = try await client.callTool("update_section", arguments: edit)
            XCTAssertEqual(refusedEdit.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")
            XCTAssertTrue(try workspace.reviewQueue.pendingRequests().isEmpty)

            await fixture.grant(nil)
            try await denied(args, "service_unavailable")
            try workspace.accessStore.setAccessLevel(.readWrite, for: id, automaticReview: true)
            let saved = try await client.callTool("create_document", arguments: save)
            XCTAssertEqual(saved.payload["review_queued"]?.boolValue, true)
            let revised = try await client.callTool("update_section", arguments: edit)
            XCTAssertEqual(revised.payload["review_queued"]?.boolValue, true)
            XCTAssertEqual(try workspace.reviewQueue.pendingRequests().count, 2)
            await fixture.grant(id, revokeDuringSearch: workspace.accessStore)
            try await denied(args, "access_denied")
            try await denied(args, "access_denied")
            let objectives = await fixture.objectives
            XCTAssertEqual(objectives, [objective, objective])
            let queries = await fixture.queries
            XCTAssertEqual(queries, Array(repeating: question, count: 5))
            XCTAssertFalse(String(describing: recorder.snapshot()).contains(question))
        }
    }

    func testConnectionCheckTellsASilentListenerFromAClosedOne() {
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listener, 0)
        var open = true
        defer { if open { Darwin.close(listener) } }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                XCTAssertEqual(Darwin.bind(listener, $0, length), 0)
                XCTAssertEqual(Darwin.listen(listener, 1), 0)
                XCTAssertEqual(getsockname(listener, $0, &length), 0)
            }
        }
        let port = Int(UInt16(bigEndian: address.sin_port))
        XCTAssertNil(loopbackConnectionError(port: port))
        Darwin.close(listener)
        open = false
        XCTAssertEqual(loopbackConnectionError(port: port), .ECONNREFUSED)
    }

    func testAuthDiscoveryStatelessProtocolObserverAndStop() async throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        try await withHTTPService(stateURL: workspace.stateURL) { service, client, recorder, token in
            // 1. Bearer auth is mandatory: missing and wrong tokens fail with 401 before invoking tools.
            let unauth = try await client.postRaw(method: "server/discover", includeDefaultAuth: false)
            XCTAssertEqual(unauth.statusCode, 401)

            // Use a write so running the tool before rejecting the request leaves a file behind.
            let create: [String: MCP.Value] = [
                "library_id": .string(workspace.readWriteLibrary.id.uuidString), "path": .string("auth-check.md"),
                "content": .string("# Auth check\n"), "preview": .bool(false)
            ]
            let created = workspace.readWriteRoot.appendingPathComponent("auth-check.md")
            for authorization in [nil, "Bearer \(LoopbackMCPClient.makeBearerToken())"] {
                let rejected = try await client.postRaw(
                    method: "tools/call",
                    toolName: "create_document",
                    params: ["name": .string("create_document"), "arguments": .object(create)],
                    authorization: authorization,
                    includeDefaultAuth: false
                )
                XCTAssertEqual(rejected.statusCode, 401)
                XCTAssertFalse(FileManager.default.fileExists(atPath: created.path))
                XCTAssertTrue(try workspace.reviewQueue.pendingRequests().isEmpty)
            }
            let allowed = try await client.callTool("create_document", arguments: create)
            XCTAssertFalse(allowed.isError, allowed.rawText)
            XCTAssertTrue(FileManager.default.fileExists(atPath: created.path))

            // 2. Stateless 2026-07-28 discovery succeeds with JSON response and serverInfo metadata.
            let discovery = try await client.discover()
            let supportedVersions = try XCTUnwrap(discovery["supportedVersions"]?.arrayValue?.compactMap(\.stringValue))
            XCTAssertTrue(supportedVersions.contains(LoopbackMCPClient.protocolVersion))
            XCTAssertNotNil(discovery["capabilities"]?.objectValue?["tools"])
            let serverName = discovery["_meta"]?.objectValue?["io.modelcontextprotocol/serverInfo"]?.objectValue?["name"]?.stringValue
            XCTAssertFalse((serverName ?? "").isEmpty)

            // 3. Tool discovery covers reads, writes and review tools.
            let listedTools = try await Set(client.listTools())
            XCTAssertEqual(listedTools, LoopbackMCPClient.expectedToolNames)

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
                    if case .request(let method, let tool, _, let status, _, _) = event {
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
            let port = try XCTUnwrap(client.endpoint.port)
            XCTAssertNil(loopbackConnectionError(port: port), "The running service accepts connections")
            await service.stop()
            XCTAssertEqual(loopbackConnectionError(port: port), .ECONNREFUSED)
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
            var levelsByID = [String: String]()
            for entry in libEntries {
                let id = try XCTUnwrap(entry.objectValue?["library_id"]?.stringValue)
                let level = try XCTUnwrap(entry.objectValue?["access_level"]?.stringValue)
                XCTAssertNil(levelsByID.updateValue(level, forKey: id), "Duplicate library ID: \(id)")
            }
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
            let privateMetadata = try await client.callTool("get_metadata", arguments: [
                "library_id": .string(workspace.privateLibrary.id.uuidString),
                "path": .string("secret.md")
            ])
            XCTAssertTrue(privateMetadata.isError)
            XCTAssertEqual(privateMetadata.payload, unknownRead.payload)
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

        try await withHTTPService(stateURL: workspace.stateURL) { _, client, recorder, _ in
            let rwID = workspace.readWriteLibrary.id.uuidString
            let migrationURL = workspace.readWriteRoot.appendingPathComponent("plans/migration.md")
            let initialDiskBytes = try Data(contentsOf: migrationURL)
            let initialDiskRevision = DocumentRevisionHasher.sha256Hex(data: initialDiskBytes)

            let metadata = try await client.callTool("get_metadata", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(metadata.isError)
            XCTAssertEqual(metadata.payload["library_id"]?.stringValue, rwID.lowercased())
            XCTAssertEqual(metadata.payload["availability"]?.stringValue, "local")
            XCTAssertEqual(metadata.payload["revision"]?.stringValue, initialDiskRevision)
            XCTAssertEqual(metadata.payload["title"]?.stringValue, "Migration Plan")
            XCTAssertEqual(metadata.payload["tags"]?.arrayValue, [])
            XCTAssertEqual(metadata.payload["aliases"]?.arrayValue, [])
            XCTAssertTrue(metadata.payload["note_url"]?.stringValue?.hasPrefix("neonink://open?") == true)
            XCTAssertFalse(metadata.rawText.contains("Preserve these exact bytes"))
            XCTAssertFalse(metadata.rawText.contains(workspace.readWriteRoot.path))

            // 1. Backlinks stay strictly scoped to the shared library (index.md only, not private secret.md)
            let backlinks = try await client.callTool("get_backlinks", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(backlinks.isError)
            let backlinkEntries = try XCTUnwrap(backlinks.payload["backlinks"]?.arrayValue)
            XCTAssertEqual(backlinkEntries.count, 1)
            XCTAssertEqual(backlinkEntries.first?.objectValue?["source_path"]?.stringValue, "index.md")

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

            let phase1Rollout = try XCTUnwrap(rolloutSections.first?.objectValue)
            let phase2Rollout = try XCTUnwrap(rolloutSections.dropFirst().first?.objectValue)
            let phase1RolloutID = try XCTUnwrap(phase1Rollout["section_id"]?.stringValue)
            let phase2RolloutID = try XCTUnwrap(phase2Rollout["section_id"]?.stringValue)
            XCTAssertNotEqual(phase1RolloutID, phase2RolloutID)
            XCTAssertEqual(
                phase1Rollout["heading_path"]?.arrayValue?.compactMap(\.stringValue),
                ["Migration Plan", "Phase 1", "Rollout"]
            )
            XCTAssertEqual(
                phase2Rollout["heading_path"]?.arrayValue?.compactMap(\.stringValue),
                ["Migration Plan", "Phase 2", "Rollout"]
            )

            // 3. read_section targets the exact second Rollout section
            let readSec = try await client.callTool("read_section", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "section_id": .string(phase2RolloutID)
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
                "section_id": .string(phase2RolloutID),
                "content": .string(replacementSection)
            ])
            XCTAssertFalse(previewUpdate.isError)
            XCTAssertEqual(previewUpdate.payload["preview"]?.boolValue, true)
            XCTAssertEqual(previewUpdate.payload["applied"]?.boolValue, false)
            XCTAssertEqual(previewUpdate.payload["previous_revision"]?.stringValue, initialDiskRevision)
            XCTAssertTrue((previewUpdate.payload["diff"]?.stringValue ?? "").contains("+Second rollout updated"))
            XCTAssertEqual(try Data(contentsOf: migrationURL), initialDiskBytes, "Default preview must not mutate disk.")
            XCTAssertEqual(try workspace.reviewQueue.pendingRequests().count, 0, "Preview must not enqueue review.")

            // 5. Explicit preview: false commits atomically, preserves untouched sections verbatim,
            // and automatically enqueues exactly one pending review request for the committed revision.
            let commitUpdate = try await client.callTool("update_section", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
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

            let pendingAfterCommit = try workspace.reviewQueue.pendingRequests()
            XCTAssertEqual(pendingAfterCommit.count, 1)
            let committedAutoRequest = try XCTUnwrap(pendingAfterCommit.first)
            XCTAssertEqual(committedAutoRequest.libraryID, workspace.readWriteLibrary.id)
            XCTAssertEqual(committedAutoRequest.path, "plans/migration.md")
            XCTAssertEqual(committedAutoRequest.revision, committedRevision)
            XCTAssertTrue(committedAutoRequest.isAutomatic)

            // 6. External edit while service is running -> stale update returns conflict and preserves newer file
            let externalText = updatedDiskText + "\nHuman edited note.\n"
            try writeFile(at: migrationURL, contents: externalText)
            let externalDiskBytes = try Data(contentsOf: migrationURL)
            let externalRevision = DocumentRevisionHasher.sha256Hex(data: externalDiskBytes)
            XCTAssertNotEqual(externalRevision, committedRevision)

            let staleUpdate = try await client.callTool("update_section", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "section_id": .string(phase2RolloutID),
                "content": .string("### Rollout\n\nStale overwrite attempt.\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleUpdate.isError)
            XCTAssertEqual(staleUpdate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleUpdate.payload["error"]?.objectValue?["current_revision"]?.stringValue, externalRevision)
            XCTAssertEqual(try Data(contentsOf: migrationURL), externalDiskBytes)

            // Stale request_review also fails with conflict and neither adds nor advances the automatic request
            let staleReview = try await client.callTool("request_review", arguments: [
                "library_id": .string(rwID),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(committedRevision)
            ])
            XCTAssertTrue(staleReview.isError)
            XCTAssertEqual(staleReview.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")

            let outcomes = recorder.snapshot().compactMap { event -> MCPToolOutcome? in
                guard case .request(_, _, _, 200, let outcome, _) = event else { return nil }
                return outcome
            }
            XCTAssertEqual(outcomes, [.previewed, .saved, .failed, .failed])
            XCTAssertEqual(staleReview.payload["error"]?.objectValue?["current_revision"]?.stringValue, externalRevision)
            let pendingAfterConflicts = try workspace.reviewQueue.pendingRequests()
            XCTAssertEqual(pendingAfterConflicts, pendingAfterCommit)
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
            XCTAssertEqual(diskBytesV1, Data(htmlV1.utf8))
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
            let pendingRequest = try XCTUnwrap(pendingAfterV1.first)
            XCTAssertEqual(pendingRequest.path, reportPath)
            XCTAssertEqual(pendingRequest.revision, rev1)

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
                let entries = try FileManager.default.subpathsOfDirectory(atPath: root.path)
                    .map { ($0 as NSString).lastPathComponent }
                XCTAssertFalse(entries.contains("MCP"))
                XCTAssertFalse(entries.contains("Review"))
                XCTAssertFalse(entries.contains("state.json"))
                XCTAssertFalse(entries.contains(where: { $0.hasPrefix(".neonink-tmp-") || $0.hasSuffix(".lock") }))
            }
        }
    }

    // MARK: - Helpers

    private func writeFile(at url: URL, contents: String) throws {
        try writeUTF8(contents, to: url.lastPathComponent, in: url.deletingLastPathComponent())
    }
}
