import Foundation
@testable import NeonInk
import NeonInkCore
import Synchronization
import XCTest

/// Deterministic end-to-end acceptance tests exercising the embedded Streamable HTTP
/// `MCPHTTPService` (MCP 2026-07-28 stateless protocol only) owned by a live `AppStore`
/// across window-closed background running, live reader inspection, permission updates,
/// and app quit/relaunch lifecycles with isolated synthetic temp fixtures.
@MainActor
final class MCPEmbeddedHTTPJourneyTests: XCTestCase {
    // MARK: - Concise 2026-07-28 Loopback HTTP Harness

    private struct RawHTTPResponse: Sendable {
        let statusCode: Int
        let headers: [String: String]
        let body: Data

        var bodyText: String {
            String(decoding: body, as: UTF8.self)
        }
    }

    private struct ToolCallOutcome: Sendable {
        let isError: Bool
        let payload: [String: MCPJSONValue]
        let rawText: String
    }

    private final class LoopbackMCPClient: Sendable {
        static let protocolVersion = "2026-07-28"

        let endpoint: URL
        let token: String
        private let session: URLSession
        private let nextID = Mutex<Int64>(1)

        init(port: Int, token: String) {
            self.endpoint = URL(string: "http://127.0.0.1:\(port)/mcp")!
            self.token = token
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
                    "name": .string("neonink-app-journey-harness"),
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
                file: file,
                line: line
            )
            XCTAssertNil(response.headers["mcp-session-id"], file: file, line: line)
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: response.body)
            let rpc = try XCTUnwrap(decoded.objectValue, file: file, line: line)
            XCTAssertNil(rpc["error"], "Unexpected server/discover RPC error: \(rpc)", file: file, line: line)
            return try XCTUnwrap(rpc["result"]?.objectValue, file: file, line: line)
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
            XCTAssertNil(response.headers["mcp-session-id"], file: file, line: line)
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: response.body)
            let rpc = try XCTUnwrap(decoded.objectValue, file: file, line: line)
            XCTAssertNil(rpc["error"], "Unexpected JSON-RPC error for \(name): \(rpc)", file: file, line: line)
            let result = try XCTUnwrap(rpc["result"]?.objectValue, file: file, line: line)
            let text = try XCTUnwrap(
                result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue,
                "Missing content text for \(name): \(result)",
                file: file,
                line: line
            )
            let payloadDecoded = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
            let payload = try XCTUnwrap(payloadDecoded.objectValue, file: file, line: line)
            return ToolCallOutcome(
                isError: result["isError"]?.boolValue ?? false,
                payload: payload,
                rawText: text
            )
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

    private func startEmbeddedService(
        for store: AppStore
    ) async throws -> (service: MCPHTTPService, client: LoopbackMCPClient, token: String) {
        let token = Self.makeBearerToken()
        XCTAssertGreaterThanOrEqual(token.utf8.count, 32)
        let service = MCPHTTPService(handler: store.makeMCPToolHandler(), token: token)
        let port = try await service.start(port: 0)
        XCTAssertGreaterThan(port, 0)
        return (service, LoopbackMCPClient(port: port, token: token), token)
    }

    private func assertEndpointRefused(port: Int, token: String, file: StaticString = #filePath, line: UInt = #line) async {
        let probe = LoopbackMCPClient(port: port, token: token)
        defer { probe.invalidate() }
        do {
            _ = try await probe.postRaw(method: "server/discover")
            XCTFail("Expected stopped MCPHTTPService on port \(port) to refuse connections.", file: file, line: line)
        } catch is URLError {
            // Expected connection refused after service stop / app quit.
        } catch {
            XCTFail("Unexpected non-URLError probing stopped port \(port): \(error)", file: file, line: line)
        }
    }

    // MARK: - Canonical Workspace Fixture

    private struct CanonicalFixture {
        let baseDir: URL
        let appSupportDir: URL
        let stateURL: URL
        let privateRoot: URL
        let sharedRoot: URL
        let planURL: URL
        let reportURL: URL
        let initialPlanText: String
    }

    private func makeCanonicalFixture(prefix: String) throws -> CanonicalFixture {
        let rawBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rawBaseDir, withIntermediateDirectories: true)

        let baseDir = LibraryFileSystem.canonicalDirectoryURL(for: rawBaseDir)
        let appSupportDir = baseDir.appendingPathComponent("AppSupport", isDirectory: true)
        let privateRoot = baseDir.appendingPathComponent("PrivateVault", isDirectory: true)
        let sharedRoot = baseDir.appendingPathComponent("SharedWorkspace", isDirectory: true)

        let fm = FileManager.default
        for dir in [appSupportDir, privateRoot, sharedRoot] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let canonicalAppSupport = LibraryFileSystem.canonicalDirectoryURL(for: appSupportDir)
        let canonicalPrivateRoot = LibraryFileSystem.canonicalDirectoryURL(for: privateRoot)
        let canonicalSharedRoot = LibraryFileSystem.canonicalDirectoryURL(for: sharedRoot)
        let stateURL = canonicalAppSupport.appendingPathComponent("state.json", isDirectory: false)

        // Private library content (must never be discoverable via search, backlinks, traversal, or direct paths)
        _ = try writeUTF8(
            """
            # Private Vault Notes

            PRIVATE_VAULT_SECRET_TOKEN_42E4304

            Cross-folder link: [Migration Plan](../SharedWorkspace/plans/migration.md).

            """,
            to: "secret.md",
            in: canonicalPrivateRoot
        )

        // Shared library baseline notes, backlink source, multi-section plan, excluded files, and symlink escape
        _ = try writeUTF8(
            "# Archive Note\n\nExisting baseline document that must not flood the inbox.\n",
            to: "notes/archive.md",
            in: canonicalSharedRoot
        )
        _ = try writeUTF8(
            "# Workspace Index\n\nSee [Migration Plan](plans/migration.md) for deployment details.\n",
            to: "index.md",
            in: canonicalSharedRoot
        )

        let initialPlanText = """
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
        let planURL = try writeUTF8(initialPlanText, to: "plans/migration.md", in: canonicalSharedRoot)

        _ = try writeUTF8(
            "# Git Internal\n\nEXCLUDED_GIT_TOKEN_42E4304\n",
            to: ".git/internal.md",
            in: canonicalSharedRoot
        )
        _ = try writeUTF8(
            "# Excluded Draft\n\nEXCLUDED_DRAFT_TOKEN_42E4304\n",
            to: "private-drafts/scratch.md",
            in: canonicalSharedRoot
        )
        try fm.createSymbolicLink(
            at: canonicalSharedRoot.appendingPathComponent("escape-link.md", isDirectory: false),
            withDestinationURL: canonicalPrivateRoot.appendingPathComponent("secret.md", isDirectory: false)
        )

        let reportURL = canonicalSharedRoot.appendingPathComponent("reports/benchmark.html", isDirectory: false)
        return CanonicalFixture(
            baseDir: baseDir,
            appSupportDir: canonicalAppSupport,
            stateURL: stateURL,
            privateRoot: canonicalPrivateRoot,
            sharedRoot: canonicalSharedRoot,
            planURL: planURL,
            reportURL: reportURL,
            initialPlanText: initialPlanText
        )
    }

    // MARK: - Helpers

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func makeAppStore(stateURL: URL) throws -> (store: AppStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: stateURL)
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, reviewStore)
    }

    private func shutdownAppStore(_ store: AppStore) async {
        store.saveImmediately()
        store.shutdownMonitoring()
        await store.changeMonitor.shutdown()
    }

    private func flushDocumentWork(_ store: AppStore) async {
        for _ in 0..<6 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            let markRead = store.markReadTask
            await markRead?.value
            if store.loadTask == nil || (store.loadTask == load && store.renderTask == render && store.markReadTask == markRead) {
                break
            }
        }
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 5.0,
        pollIntervalMilliseconds: Int = 20,
        condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(pollIntervalMilliseconds))
        }
        return await condition()
    }

    private func directorySnapshot(at root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: []
        )
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isRegularFile == true && values.isSymbolicLink != true {
                let canonicalFile = LibraryFileSystem.canonicalDirectoryURL(for: url.deletingLastPathComponent())
                    .appendingPathComponent(url.lastPathComponent, isDirectory: false)
                let relative = canonicalFile.path.replacingOccurrences(of: prefix, with: "")
                result[relative] = try Data(contentsOf: canonicalFile)
            }
        }
        return result
    }

    private func assertNoMetadataLeaked(inside roots: [URL], file: StaticString = #filePath, line: UInt = #line) throws {
        for root in roots {
            let topEntries = try FileManager.default.contentsOfDirectory(atPath: root.path)
            XCTAssertFalse(topEntries.contains("MCP"), "MCP metadata leaked into \(root.path)", file: file, line: line)
            XCTAssertFalse(topEntries.contains("Review"), "Review metadata leaked into \(root.path)", file: file, line: line)
            XCTAssertFalse(topEntries.contains("state.json"), "state.json leaked into \(root.path)", file: file, line: line)
            XCTAssertFalse(topEntries.contains("search.sqlite"), "search.sqlite leaked into \(root.path)", file: file, line: line)

            let enumerator = FileManager.default.enumerator(atPath: root.path)
            while let relPath = enumerator?.nextObject() as? String {
                let last = (relPath as NSString).lastPathComponent
                XCTAssertFalse(
                    last.hasPrefix(".neonink-tmp-"),
                    "Temporary staging file leaked into \(root.path): \(relPath)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. Full Embedded HTTP Journey (Window Closed -> Live Reader Diff -> HTML Re-Review -> Quit & Relaunch)

    func testEmbeddedHTTPAppStoreReadyWhenJourney() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPEmbeddedHTTPJourney")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let privateSnapshotBefore = try directorySnapshot(at: fixture.privateRoot)
        let initialPlanBytes = try Data(contentsOf: fixture.planURL)
        let initialPlanRevision = DocumentRevisionHasher.sha256Hex(data: initialPlanBytes)

        let htmlV1 = "<!doctype html><html><head><title>Benchmark v1</title></head><body><h1>Latency</h1><p>p99: 14ms</p></body></html>\n"
        let htmlV2 = "<!doctype html><html><head><title>Benchmark v2</title></head><body><h1>Latency</h1><p>p99: 8ms</p></body></html>\n"

        // MARK: Phase 1 — Live AppStore setup, baseline, read R1, explicit grant, close reader window (app stays running)

        let (store1, reviewStore1) = try makeAppStore(stateURL: fixture.stateURL)
        store1.restoreOnLaunch()
        await store1.restoreOnLaunchTask?.value

        let privateLib = try XCTUnwrap(store1.addLibrary(url: fixture.privateRoot, customName: "Private Vault"))
        let sharedLib = try XCTUnwrap(store1.addLibrary(url: fixture.sharedRoot, customName: "Shared Workspace"))
        let privateLibraryID = privateLib.id
        let sharedLibraryID = sharedLib.id

        XCTAssertEqual(privateLib.rootPath, fixture.privateRoot.path)
        XCTAssertEqual(sharedLib.rootPath, fixture.sharedRoot.path)

        let initialBaselined = await waitUntil {
            guard store1.scanningLibraryIDs.isEmpty else { return false }
            let privState = await reviewStore1.libraryState(for: privateLibraryID)
            let sharedState = await reviewStore1.libraryState(for: sharedLibraryID)
            return privState?.isBaselined == true && sharedState?.isBaselined == true
        }
        XCTAssertTrue(initialBaselined, "Initial baselines must complete for both libraries.")

        // Configure custom exclusion on shared library and wait for rescan to exclude `private-drafts`.
        store1.updateLibraryExclusions(id: sharedLibraryID, exclusions: ["private-drafts"])
        await store1.lastMonitoringTask?.value
        let exclusionsApplied = await waitUntil {
            guard store1.scanningLibraryIDs.isEmpty else { return false }
            let docs = store1.documentsByLibrary[sharedLibraryID] ?? []
            return !docs.contains { $0.relativePath == "private-drafts/scratch.md" }
        }
        XCTAssertTrue(exclusionsApplied, "Custom library exclusions must settle before agent access.")

        // Both libraries start private (Off) and silent baseline does not flood inbox.
        XCTAssertEqual(store1.mcpAccessLevel(for: privateLibraryID), .off)
        XCTAssertEqual(store1.mcpAccessLevel(for: sharedLibraryID), .off)
        XCTAssertTrue(store1.reviewInboxEntries.isEmpty)

        // User reads `plans/migration.md` at R1 so last-read source is retained for diffing on next open.
        let planID = DocumentID(libraryID: sharedLibraryID, relativePath: "plans/migration.md")
        let reportID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/benchmark.html")
        let archiveID = DocumentID(libraryID: sharedLibraryID, relativePath: "notes/archive.md")
        let secretID = DocumentID(libraryID: privateLibraryID, relativePath: "secret.md")

        store1.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store1)
        XCTAssertEqual(store1.loadedDocument?.contentRevision, initialPlanRevision)
        let retainedR1 = await reviewStore1.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedR1?.revision, initialPlanRevision)
        XCTAssertEqual(retainedR1?.text, fixture.initialPlanText)

        // Grant explicit Read & Write access ONLY to Shared Workspace; keep Private Vault Off.
        XCTAssertTrue(store1.setMCPAccessLevel(.readWrite, for: sharedLibraryID))
        XCTAssertEqual(store1.mcpAccessLevel(for: privateLibraryID), .off)
        XCTAssertEqual(store1.mcpAccessLevel(for: sharedLibraryID), .readWrite)

        // Simulate user closing the reader window while Neon Ink stays running in the background.
        store1.clearActiveDocument()
        XCTAssertNil(store1.currentDocumentID)
        XCTAssertNil(store1.loadedDocument)

        // MARK: Phase 2 — Live embedded MCPHTTPService owned by AppStore while reader window is closed

        let (service1, client1, token1) = try await startEmbeddedService(for: store1)
        let service1Port = try XCTUnwrap(client1.endpoint.port)
        let sharedIDString = sharedLibraryID.uuidString
        let privateIDString = privateLibraryID.uuidString
        let htmlRev2: String

        do {
            // Bearer auth enforcement on embedded loopback endpoint.
            let unauth = try await client1.postRaw(method: "server/discover", includeDefaultAuth: false)
            XCTAssertEqual(unauth.statusCode, 401)
            let wrongAuth = try await client1.postRaw(
                method: "server/discover",
                authorization: "Bearer \(Self.makeBearerToken())"
            )
            XCTAssertEqual(wrongAuth.statusCode, 401)

            let discovery = try await client1.discover()
            let supportedVersions = try XCTUnwrap(discovery["supportedVersions"]?.arrayValue?.compactMap(\.stringValue))
            XCTAssertTrue(supportedVersions.contains(LoopbackMCPClient.protocolVersion))

            // 1. Private library and excluded paths isolation
            let libs = try await client1.callTool("list_libraries")
            XCTAssertFalse(libs.isError)
            XCTAssertFalse(libs.rawText.contains("Private Vault"))
            XCTAssertFalse(libs.rawText.contains(fixture.privateRoot.path))
            XCTAssertFalse(libs.rawText.contains(fixture.sharedRoot.path))
            let libArray = try XCTUnwrap(libs.payload["libraries"]?.arrayValue)
            XCTAssertEqual(libArray.count, 1)
            XCTAssertEqual(libArray[0].objectValue?["library_id"]?.stringValue, sharedIDString.lowercased())
            XCTAssertEqual(libArray[0].objectValue?["access_level"]?.stringValue, "read_write")

            for secretToken in [
                "PRIVATE_VAULT_SECRET_TOKEN_42E4304",
                "EXCLUDED_GIT_TOKEN_42E4304",
                "EXCLUDED_DRAFT_TOKEN_42E4304"
            ] {
                let searchResp = try await client1.callTool("search", arguments: [
                    "query": .string(secretToken)
                ])
                XCTAssertFalse(searchResp.isError)
                XCTAssertEqual(searchResp.payload["matches"]?.arrayValue, [], "Token \(secretToken) must never be searchable.")
            }

            let privateRead = try await client1.callTool("read_document", arguments: [
                "library_id": .string(privateIDString),
                "path": .string("secret.md")
            ])
            let unknownRead = try await client1.callTool("read_document", arguments: [
                "library_id": .string(UUID().uuidString),
                "path": .string("secret.md")
            ])
            XCTAssertTrue(privateRead.isError)
            XCTAssertTrue(unknownRead.isError)
            XCTAssertEqual(privateRead.payload, unknownRead.payload)
            XCTAssertEqual(privateRead.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
            XCTAssertFalse(privateRead.rawText.contains("PrivateVault"))

            for blockedPath in [
                "../PrivateVault/secret.md",
                "escape-link.md",
                ".git/internal.md",
                "private-drafts/scratch.md"
            ] {
                let blocked = try await client1.callTool("read_document", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string(blockedPath)
                ])
                XCTAssertTrue(blocked.isError, "Blocked path \(blockedPath) must fail.")
                XCTAssertEqual(blocked.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")
                XCTAssertFalse(blocked.rawText.contains("PRIVATE_VAULT_SECRET_TOKEN"))
                XCTAssertFalse(blocked.rawText.contains("EXCLUDED_"))
                XCTAssertFalse(blocked.rawText.contains("PrivateVault"))
            }

            // Writes to private libraries and excluded paths fail closed without touching disk.
            let privateWrite = try await client1.callTool("create_document", arguments: [
                "library_id": .string(privateIDString),
                "path": .string("denied.md"),
                "content": .string("# Denied\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(privateWrite.isError)
            XCTAssertEqual(privateWrite.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
            XCTAssertFalse(FileManager.default.fileExists(
                atPath: fixture.privateRoot.appendingPathComponent("denied.md").path
            ))

            for blockedWritePath in [".git/blocked.md", "private-drafts/blocked.md"] {
                let excludedWrite = try await client1.callTool("create_document", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string(blockedWritePath),
                    "content": .string("# Blocked\n"),
                    "preview": .bool(false)
                ])
                XCTAssertTrue(excludedWrite.isError, "Excluded write \(blockedWritePath) must fail.")
                XCTAssertEqual(excludedWrite.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: fixture.sharedRoot.appendingPathComponent(blockedWritePath).path
                ))
            }

            let listedDocs = try await client1.callTool("list_documents", arguments: [
                "library_id": .string(sharedIDString)
            ])
            XCTAssertFalse(listedDocs.isError)
            let listedPaths = Set(
                try XCTUnwrap(listedDocs.payload["documents"]?.arrayValue)
                    .compactMap { $0.objectValue?["path"]?.stringValue }
            )
            XCTAssertEqual(listedPaths, ["index.md", "notes/archive.md", "plans/migration.md"])

            let backlinks = try await client1.callTool("get_backlinks", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(backlinks.isError)
            let backlinkSources = try XCTUnwrap(backlinks.payload["backlinks"]?.arrayValue)
                .compactMap { $0.objectValue?["source_path"]?.stringValue }
            XCTAssertEqual(backlinkSources, ["index.md"])

            // 2. Find and revise one Markdown section (default preview -> commit -> stale conflict preservation)
            let planSearch = try await client1.callTool("search", arguments: [
                "library_id": .string(sharedIDString),
                "query": .string("Second rollout instructions")
            ])
            XCTAssertFalse(planSearch.isError)
            XCTAssertEqual(planSearch.payload["matches"]?.arrayValue?.first?.objectValue?["path"]?.stringValue, "plans/migration.md")

            let outline = try await client1.callTool("get_outline", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(outline.isError)
            XCTAssertEqual(outline.payload["revision"]?.stringValue, initialPlanRevision)

            let sections = try XCTUnwrap(outline.payload["sections"]?.arrayValue)
            let rolloutSections = sections.filter { $0.objectValue?["title"]?.stringValue == "Rollout" }
            XCTAssertEqual(rolloutSections.count, 2)
            let phase2RolloutID = try XCTUnwrap(rolloutSections[1].objectValue?["section_id"]?.stringValue)
            XCTAssertEqual(
                rolloutSections[1].objectValue?["heading_path"]?.arrayValue?.compactMap(\.stringValue),
                ["Migration Plan", "Phase 2", "Rollout"]
            )

            let readSec = try await client1.callTool("read_section", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md"),
                "section_id": .string(phase2RolloutID),
                "expected_revision": .string(initialPlanRevision)
            ])
            XCTAssertFalse(readSec.isError)
            XCTAssertTrue((readSec.payload["content"]?.stringValue ?? "").contains("Second rollout instructions for phase two."))

            let replacementSection = """
            ### Rollout

            Second rollout updated with automated rollback verification.

            """

            let previewUpdate = try await client1.callTool("update_section", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(initialPlanRevision),
                "section_id": .string(phase2RolloutID),
                "content": .string(replacementSection)
            ])
            XCTAssertFalse(previewUpdate.isError)
            XCTAssertEqual(previewUpdate.payload["preview"]?.boolValue, true)
            XCTAssertEqual(previewUpdate.payload["applied"]?.boolValue, false)
            XCTAssertTrue((previewUpdate.payload["diff"]?.stringValue ?? "").contains("+Second rollout updated"))
            XCTAssertEqual(try Data(contentsOf: fixture.planURL), initialPlanBytes)

            let commitUpdate = try await client1.callTool("update_section", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(initialPlanRevision),
                "section_id": .string(phase2RolloutID),
                "content": .string(replacementSection),
                "preview": .bool(false)
            ])
            XCTAssertFalse(commitUpdate.isError)
            XCTAssertEqual(commitUpdate.payload["preview"]?.boolValue, false)
            XCTAssertEqual(commitUpdate.payload["applied"]?.boolValue, true)
            let planRev2 = try XCTUnwrap(commitUpdate.payload["resulting_revision"]?.stringValue)
            let updatedPlanBytes = try Data(contentsOf: fixture.planURL)
            XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: updatedPlanBytes), planRev2)
            let updatedPlanText = try XCTUnwrap(String(data: updatedPlanBytes, encoding: .utf8))
            XCTAssertTrue(updatedPlanText.contains("First rollout instructions for phase one."))
            XCTAssertTrue(updatedPlanText.contains("Second rollout updated with automated rollback verification."))
            XCTAssertTrue(updatedPlanText.contains("Preserve these exact bytes verbatim!"))
            XCTAssertFalse(updatedPlanText.contains("Second rollout instructions for phase two."))

            let staleSectionUpdate = try await client1.callTool("update_section", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md"),
                "expected_revision": .string(initialPlanRevision),
                "section_id": .string(phase2RolloutID),
                "content": .string("### Rollout\n\nStale overwrite must be rejected.\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleSectionUpdate.isError)
            XCTAssertEqual(staleSectionUpdate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleSectionUpdate.payload["error"]?.objectValue?["current_revision"]?.stringValue, planRev2)
            XCTAssertEqual(try Data(contentsOf: fixture.planURL), updatedPlanBytes)

            // 3. Create & submit standalone HTML report (default preview -> commit -> duplicate conflict -> request_review)
            let htmlPreview = try await client1.callTool("create_document", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "content": .string(htmlV1)
            ])
            XCTAssertFalse(htmlPreview.isError)
            XCTAssertEqual(htmlPreview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(htmlPreview.payload["applied"]?.boolValue, false)
            XCTAssertEqual(htmlPreview.payload["format"]?.stringValue, "html")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.reportURL.path))

            let htmlCommit = try await client1.callTool("create_document", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "content": .string(htmlV1),
                "preview": .bool(false)
            ])
            XCTAssertFalse(htmlCommit.isError)
            XCTAssertEqual(htmlCommit.payload["preview"]?.boolValue, false)
            XCTAssertEqual(htmlCommit.payload["applied"]?.boolValue, true)
            let htmlRev1 = try XCTUnwrap(htmlCommit.payload["resulting_revision"]?.stringValue)
            XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: fixture.reportURL)), htmlRev1)

            let dupCreate = try await client1.callTool("create_document", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "content": .string(htmlV2),
                "preview": .bool(false)
            ])
            XCTAssertTrue(dupCreate.isError)
            XCTAssertEqual(dupCreate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(dupCreate.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev1)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV1.utf8))

            let staleHTMLReview = try await client1.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(initialPlanRevision)
            ])
            XCTAssertTrue(staleHTMLReview.isError)
            XCTAssertEqual(staleHTMLReview.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleHTMLReview.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev1)

            let reviewV1 = try await client1.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1)
            ])
            XCTAssertFalse(reviewV1.isError)
            XCTAssertEqual(reviewV1.payload["created"]?.boolValue, true)
            XCTAssertEqual(reviewV1.payload["status"]?.stringValue, "pending")
            XCTAssertEqual(reviewV1.payload["format"]?.stringValue, "html")

            let reviewV1Dup = try await client1.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1)
            ])
            XCTAssertFalse(reviewV1Dup.isError)
            XCTAssertEqual(reviewV1Dup.payload["created"]?.boolValue, false)

            // MARK: Phase 3 — Live AppStore reconciles edits while reader window was closed -> reopen & review

            let inboxSettled = await waitUntil {
                guard store1.reviewInboxEntries.count == 2,
                      let planRow = store1.reviewInboxEntries.first(where: { $0.documentID == planID }),
                      let reportRow = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                    return false
                }
                return planRow.isUnread && planRow.needsReview
                    && reportRow.isUnread && reportRow.needsReview && reportRow.isReviewRequested
            }
            XCTAssertTrue(inboxSettled, "Live AppStore must surface the Markdown edit and requested HTML report in the inbox.")

            XCTAssertFalse(store1.reviewInboxEntries.contains { $0.documentID == archiveID })
            XCTAssertFalse(store1.reviewInboxEntries.contains { $0.documentID == secretID })

            let planRow = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == planID })
            XCTAssertEqual(planRow.format, .markdown)
            XCTAssertEqual(planRow.changeKind, .modified)

            let reportRow = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == reportID })
            XCTAssertEqual(reportRow.format, .html)
            XCTAssertEqual(reportRow.changeKind, .added)
            XCTAssertTrue(reportRow.isReviewRequested)

            // User reopens `plans/migration.md` -> verifies reader diff against R1 & read/review separation.
            store1.openDocument(planID, userInitiated: true)
            await flushDocumentWork(store1)

            XCTAssertEqual(store1.loadedDocument?.fileURL.path, fixture.planURL.path)
            XCTAssertEqual(store1.loadedDocument?.contentRevision, planRev2)
            XCTAssertTrue(store1.canCompareCurrentDocumentChanges)

            let comparison = try XCTUnwrap(store1.currentDocumentComparison)
            XCTAssertEqual(comparison.priorRevision, initialPlanRevision)
            XCTAssertEqual(comparison.currentRevision, planRev2)
            XCTAssertEqual(comparison.priorText, fixture.initialPlanText)
            XCTAssertEqual(comparison.currentText, updatedPlanText)

            let readerDiff = DocumentDiffEngine.diff(
                prior: try XCTUnwrap(comparison.priorText),
                current: comparison.currentText,
                format: .markdown
            )
            XCTAssertFalse(readerDiff.hunks.isEmpty)
            let addedLines = readerDiff.hunks.flatMap(\.lines).filter { $0.kind == .added }.map(\.text)
            let removedLines = readerDiff.hunks.flatMap(\.lines).filter { $0.kind == .removed }.map(\.text)
            XCTAssertTrue(addedLines.contains("Second rollout updated with automated rollback verification."))
            XCTAssertTrue(removedLines.contains("Second rollout instructions for phase two."))
            XCTAssertFalse(removedLines.contains("First rollout instructions for phase one."))
            XCTAssertFalse(removedLines.contains("Preserve these exact bytes verbatim!"))

            let planStateAfterUserOpen = await reviewStore1.documentState(for: planID)
            XCTAssertEqual(planStateAfterUserOpen?.status, .readPendingReview)
            XCTAssertEqual(planStateAfterUserOpen?.isCurrentRevisionRead, true)
            XCTAssertEqual(planStateAfterUserOpen?.isCurrentRevisionReviewed, false)

            // Open standalone HTML report -> isolated preview, unread until navigation finishes, then readPendingReview.
            store1.openDocument(reportID, userInitiated: true)
            await flushDocumentWork(store1)
            XCTAssertEqual(store1.presentationMode, .isolatedHTML)
            XCTAssertEqual(store1.loadedDocument?.fileURL.path, fixture.reportURL.path)
            XCTAssertEqual(store1.loadedDocument?.contentRevision, htmlRev1)
            let reportStateBeforeNav = await reviewStore1.documentState(for: reportID)
            XCTAssertEqual(reportStateBeforeNav?.status, .unread)

            store1.handleIsolatedHTMLNavigationDidFinish(
                url: fixture.reportURL,
                contentRevision: htmlRev1,
                for: reportID
            )
            await flushDocumentWork(store1)

            let reportStateAfterRead = await reviewStore1.documentState(for: reportID)
            XCTAssertEqual(reportStateAfterRead?.status, .readPendingReview)
            XCTAssertEqual(reportStateAfterRead?.isCurrentRevisionRead, true)
            XCTAssertEqual(reportStateAfterRead?.isCurrentRevisionReviewed, false)

            // Mark HTML report reviewed via AppStore.
            store1.markCurrentDocumentReviewed()
            let reportMarkedReviewed = await waitUntil {
                guard let state = await reviewStore1.documentState(for: reportID),
                      let row = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                    return false
                }
                return state.status == .reviewed
                    && state.isCurrentRevisionReviewed
                    && !row.needsReview
                    && row.isReviewed
            }
            XCTAssertTrue(reportMarkedReviewed, "Marking HTML report reviewed must transition state and inbox row to reviewed.")

            // MARK: Phase 4 — Update reviewed HTML report over live embedded HTTP service -> returns to pending

            let replacePreview = try await client1.callTool("replace_report", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "content": .string(htmlV2)
            ])
            XCTAssertFalse(replacePreview.isError)
            XCTAssertEqual(replacePreview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(replacePreview.payload["applied"]?.boolValue, false)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV1.utf8))

            let replaceCommit = try await client1.callTool("replace_report", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "content": .string(htmlV2),
                "preview": .bool(false)
            ])
            XCTAssertFalse(replaceCommit.isError)
            XCTAssertEqual(replaceCommit.payload["preview"]?.boolValue, false)
            XCTAssertEqual(replaceCommit.payload["applied"]?.boolValue, true)
            htmlRev2 = try XCTUnwrap(replaceCommit.payload["resulting_revision"]?.stringValue)
            XCTAssertNotEqual(htmlRev2, htmlRev1)
            XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: fixture.reportURL)), htmlRev2)

            let staleReplace = try await client1.callTool("replace_report", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "content": .string("<!doctype html><html><body>stale</body></html>\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleReplace.isError)
            XCTAssertEqual(staleReplace.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleReplace.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev2)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV2.utf8))

            let reviewV2 = try await client1.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev2)
            ])
            XCTAssertFalse(reviewV2.isError)
            XCTAssertEqual(reviewV2.payload["created"]?.boolValue, true)
            XCTAssertEqual(reviewV2.payload["status"]?.stringValue, "pending")

            let returnedToPending = await waitUntil {
                guard let state = await reviewStore1.documentState(for: reportID),
                      let row = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                    return false
                }
                return state.currentRevision == htmlRev2
                    && state.status == .unread
                    && !state.isCurrentRevisionRead
                    && !state.isCurrentRevisionReviewed
                    && state.isCurrentRevisionReviewRequested
                    && row.isUnread
                    && row.needsReview
                    && row.isReviewRequested
            }
            XCTAssertTrue(returnedToPending, "Updating the reviewed HTML report via MCPHTTPService must return it to pending review.")
            await flushDocumentWork(store1)

            // Open HTML report reloaded to v2 without auto-marking read and preserves v1 -> v2 comparison.
            XCTAssertEqual(store1.loadedDocument?.contentRevision, htmlRev2)
            XCTAssertEqual(store1.currentDocumentComparison?.priorRevision, htmlRev1)
            XCTAssertEqual(store1.currentDocumentComparison?.currentRevision, htmlRev2)
            let reportStateBeforeQuit = await reviewStore1.documentState(for: reportID)
            XCTAssertEqual(reportStateBeforeQuit?.status, .unread)

            // MARK: Phase 5 — Quit stops embedded HTTP service; relaunch preserves inbox, unread state, and grants

            client1.invalidate()
            await service1.stop()
            await shutdownAppStore(store1)
        } catch {
            client1.invalidate()
            await service1.stop()
            await shutdownAppStore(store1)
            throw error
        }

        await assertEndpointRefused(port: service1Port, token: token1)

        let (store2, reviewStore2) = try makeAppStore(stateURL: fixture.stateURL)
        var store2ShutDown = false
        defer {
            if !store2ShutDown {
                store2.shutdownMonitoring()
            }
        }

        store2.restoreOnLaunch()
        await store2.restoreOnLaunchTask?.value

        let relaunchedSettled = await waitUntil {
            guard store2.scanningLibraryIDs.isEmpty,
                  let reportState = await reviewStore2.documentState(for: reportID),
                  let reportRow = store2.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                return false
            }
            return reportState.currentRevision == htmlRev2
                && reportState.status == .unread
                && reportState.isCurrentRevisionReviewRequested
                && reportRow.isUnread
                && reportRow.needsReview
                && reportRow.isReviewRequested
        }
        XCTAssertTrue(relaunchedSettled, "Relaunched AppStore must preserve pending HTML v2 review state without auto-reading.")
        await flushDocumentWork(store2)

        XCTAssertEqual(store2.mcpAccessLevel(for: privateLibraryID), .off)
        XCTAssertEqual(store2.mcpAccessLevel(for: sharedLibraryID), .readWrite)

        let planStateAfterRelaunch = await reviewStore2.documentState(for: planID)
        XCTAssertEqual(planStateAfterRelaunch?.status, .readPendingReview)

        let (service2, client2, _) = try await startEmbeddedService(for: store2)
        do {
            let relaunchedLibs = try await client2.callTool("list_libraries")
            XCTAssertFalse(relaunchedLibs.isError)
            let ids = try XCTUnwrap(relaunchedLibs.payload["libraries"]?.arrayValue)
                .compactMap { $0.objectValue?["library_id"]?.stringValue }
            XCTAssertEqual(ids, [sharedIDString.lowercased()])
            client2.invalidate()
            await service2.stop()
        } catch {
            client2.invalidate()
            await service2.stop()
            throw error
        }

        await shutdownAppStore(store2)
        store2ShutDown = true

        XCTAssertEqual(try directorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }

    // MARK: - 2. Live Permission Downgrade/Revoke & Relaunch HTML Re-Review After Mark Reviewed

    func testEmbeddedHTTPPermissionsRevokeAndRelaunchHTMLReReview() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPEmbeddedPermissionsAndRelaunch")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let privateSnapshotBefore = try directorySnapshot(at: fixture.privateRoot)
        let htmlV1 = "<!doctype html><html><head><title>Bench v1</title></head><body><p>p99: 15ms</p></body></html>\n"
        let htmlV2 = "<!doctype html><html><head><title>Bench v2</title></head><body><p>p99: 7ms</p></body></html>\n"

        // Session 1: Set up libraries, create & review HTML v1, test live downgrade/revoke via AppStore, then quit.
        let sharedLibraryID: UUID
        let htmlRev1: String
        let session1Port: Int
        let session1Token: String

        do {
            let (store1, reviewStore1) = try makeAppStore(stateURL: fixture.stateURL)
            store1.restoreOnLaunch()
            await store1.restoreOnLaunchTask?.value

            let privateLib = try XCTUnwrap(store1.addLibrary(url: fixture.privateRoot, customName: "Private Vault"))
            let sharedLib = try XCTUnwrap(store1.addLibrary(url: fixture.sharedRoot, customName: "Shared Workspace"))
            sharedLibraryID = sharedLib.id

            let baselined = await waitUntil {
                guard store1.scanningLibraryIDs.isEmpty else { return false }
                let privState = await reviewStore1.libraryState(for: privateLib.id)
                let sharedState = await reviewStore1.libraryState(for: sharedLibraryID)
                return privState?.isBaselined == true && sharedState?.isBaselined == true
            }
            XCTAssertTrue(baselined)
            XCTAssertTrue(store1.setMCPAccessLevel(.readWrite, for: sharedLibraryID))

            let (service1, client1, token1) = try await startEmbeddedService(for: store1)
            session1Port = try XCTUnwrap(client1.endpoint.port)
            session1Token = token1

            do {
                let reportID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/benchmark.html")

                let created = try await client1.callTool("create_document", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "content": .string(htmlV1),
                    "preview": .bool(false)
                ])
                XCTAssertFalse(created.isError)
                htmlRev1 = try XCTUnwrap(created.payload["resulting_revision"]?.stringValue)

                let requested = try await client1.callTool("request_review", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1)
                ])
                XCTAssertFalse(requested.isError)
                XCTAssertEqual(requested.payload["created"]?.boolValue, true)

                let v1Surfaced = await waitUntil {
                    guard let row = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                        return false
                    }
                    return row.isUnread && row.needsReview && row.isReviewRequested
                }
                XCTAssertTrue(v1Surfaced)

                let v1Row = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == reportID })
                store1.markInboxEntryReviewed(v1Row)
                let v1MarkedReviewed = await waitUntil {
                    let state = await reviewStore1.documentState(for: reportID)
                    return state?.status == .reviewed && state?.currentRevision == htmlRev1
                }
                XCTAssertTrue(v1MarkedReviewed)

                // Live downgrade (readWrite -> readOnly) blocks writes/reviews immediately while allowing reads.
                XCTAssertTrue(store1.setMCPAccessLevel(.readOnly, for: sharedLibraryID))
                await service1.notifyLibrariesChanged()

                let roRead = try await client1.callTool("read_document", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html")
                ])
                XCTAssertFalse(roRead.isError)

                let roReplace = try await client1.callTool("replace_report", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1),
                    "content": .string(htmlV2),
                    "preview": .bool(false)
                ])
                XCTAssertTrue(roReplace.isError)
                XCTAssertEqual(roReplace.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")
                XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV1.utf8))

                // Live revoke (readOnly -> off) hides the library immediately.
                XCTAssertTrue(store1.setMCPAccessLevel(.off, for: sharedLibraryID))
                await service1.notifyLibrariesChanged()

                let revokedLibs = try await client1.callTool("list_libraries")
                XCTAssertFalse(revokedLibs.isError)
                XCTAssertEqual(revokedLibs.payload["libraries"]?.arrayValue, [])

                let revokedRead = try await client1.callTool("read_document", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html")
                ])
                XCTAssertTrue(revokedRead.isError)
                XCTAssertEqual(revokedRead.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")

                // Re-grant readWrite before quitting so session 2 can revise the reviewed report.
                XCTAssertTrue(store1.setMCPAccessLevel(.readWrite, for: sharedLibraryID))
                await service1.notifyLibrariesChanged()

                client1.invalidate()
                await service1.stop()
                await shutdownAppStore(store1)
            } catch {
                client1.invalidate()
                await service1.stop()
                await shutdownAppStore(store1)
                throw error
            }
        }

        await assertEndpointRefused(port: session1Port, token: session1Token)

        let reportID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/benchmark.html")

        // Session 2: Relaunch AppStore (window closed), revise reviewed HTML report to v2 via embedded HTTP, verify pending.
        let htmlRev2: String
        do {
            let (store2, reviewStore2) = try makeAppStore(stateURL: fixture.stateURL)
            store2.restoreOnLaunch()
            await store2.restoreOnLaunchTask?.value
            store2.clearActiveDocument()

            let stillReviewed = await waitUntil {
                guard store2.scanningLibraryIDs.isEmpty else { return false }
                let state = await reviewStore2.documentState(for: reportID)
                return state?.status == .reviewed && state?.currentRevision == htmlRev1
            }
            XCTAssertTrue(stillReviewed)

            let (service2, client2, _) = try await startEmbeddedService(for: store2)
            do {
                let preview = try await client2.callTool("replace_report", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1),
                    "content": .string(htmlV2)
                ])
                XCTAssertFalse(preview.isError)
                XCTAssertEqual(preview.payload["preview"]?.boolValue, true)
                XCTAssertEqual(preview.payload["applied"]?.boolValue, false)
                XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV1.utf8))

                let commit = try await client2.callTool("replace_report", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1),
                    "content": .string(htmlV2),
                    "preview": .bool(false)
                ])
                XCTAssertFalse(commit.isError)
                htmlRev2 = try XCTUnwrap(commit.payload["resulting_revision"]?.stringValue)

                let staleWrite = try await client2.callTool("replace_report", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1),
                    "content": .string("<!doctype html><html><body>stale</body></html>\n"),
                    "preview": .bool(false)
                ])
                XCTAssertTrue(staleWrite.isError)
                XCTAssertEqual(staleWrite.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
                XCTAssertEqual(staleWrite.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev2)
                XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV2.utf8))

                let staleReview = try await client2.callTool("request_review", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1)
                ])
                XCTAssertTrue(staleReview.isError)
                XCTAssertEqual(staleReview.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
                XCTAssertEqual(staleReview.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev2)

                let req = try await client2.callTool("request_review", arguments: [
                    "library_id": .string(sharedLibraryID.uuidString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev2)
                ])
                XCTAssertFalse(req.isError)
                XCTAssertEqual(req.payload["created"]?.boolValue, true)

                let returnedToPending = await waitUntil {
                    guard let state = await reviewStore2.documentState(for: reportID),
                          let row = store2.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                        return false
                    }
                    return state.currentRevision == htmlRev2
                        && state.status == .unread
                        && !state.isCurrentRevisionReviewed
                        && state.isCurrentRevisionReviewRequested
                        && row.isUnread
                        && row.needsReview
                        && row.isReviewRequested
                }
                XCTAssertTrue(returnedToPending)

                client2.invalidate()
                await service2.stop()
                await shutdownAppStore(store2)
            } catch {
                client2.invalidate()
                await service2.stop()
                await shutdownAppStore(store2)
                throw error
            }
        }

        // Session 3: Relaunch AppStore once more and confirm v2 stays pending review.
        let (store3, reviewStore3) = try makeAppStore(stateURL: fixture.stateURL)
        defer { store3.shutdownMonitoring() }

        store3.restoreOnLaunch()
        await store3.restoreOnLaunchTask?.value

        let v2PersistedPending = await waitUntil {
            guard store3.scanningLibraryIDs.isEmpty,
                  let state = await reviewStore3.documentState(for: reportID),
                  let row = store3.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                return false
            }
            return state.currentRevision == htmlRev2
                && state.status == .unread
                && !state.isCurrentRevisionReviewed
                && state.isCurrentRevisionReviewRequested
                && row.isUnread
                && row.needsReview
                && row.isReviewRequested
        }
        XCTAssertTrue(v2PersistedPending, "Updated HTML v2 must remain pending review across quit and relaunch.")

        await shutdownAppStore(store3)
        XCTAssertEqual(try directorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }
}
