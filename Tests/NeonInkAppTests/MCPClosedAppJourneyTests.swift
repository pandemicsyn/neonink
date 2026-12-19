import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

/// Deterministic end-to-end tests exercising the real compiled `neonink-mcp` binary alongside
/// `AppStore` across closed-app and live-open lifecycles to verify the full M3 "Ready when"
/// acceptance bar with isolated synthetic temp fixtures and exact canonical paths.
@MainActor
final class MCPClosedAppJourneyTests: XCTestCase {
    // MARK: - Interactive Subprocess Client Actor

    private struct ToolCallOutcome: Sendable {
        let isError: Bool
        let payload: [String: MCPJSONValue]
        let rawText: String
    }

    private struct SubprocessExitOutcome: Sendable {
        let exitCode: Int32
        let stderr: String
    }

    private enum HarnessError: Error, LocalizedError {
        case executableNotFound
        case unexpectedEOF(requestID: Int64)
        case malformedResponse(String)
        case protocolError(String)

        var errorDescription: String? {
            switch self {
            case .executableNotFound:
                return "Could not locate compiled neonink-mcp executable in SwiftPM build products."
            case .unexpectedEOF(let id):
                return "Unexpected EOF waiting for JSON-RPC response id \(id)."
            case .malformedResponse(let detail):
                return "Malformed JSON-RPC response: \(detail)"
            case .protocolError(let detail):
                return "Unexpected JSON-RPC protocol error: \(detail)"
            }
        }
    }

    private actor InteractiveMCPSubprocess {
        private let process: Process
        private let stdinPipe: Pipe
        private let stdoutPipe: Pipe
        private let stderrPipe: Pipe
        private var reader: MCPBoundedLineReader
        private var nextID: Int64 = 1
        private var isClosed = false

        init(executableURL: URL, stateURL: URL) throws {
            let process = Process()
            process.executableURL = executableURL
            process.arguments = ["--state-url", stateURL.path]

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            try process.run()

            self.process = process
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
            self.reader = MCPBoundedLineReader(
                fileDescriptor: stdoutPipe.fileHandleForReading.fileDescriptor,
                maxLineBytes: MCPInputLimits.default.maxMessageBytes
            )
        }

        func initialize() throws {
            let initResp = try sendRequest(
                method: "initialize",
                params: [
                    "protocolVersion": .string(MCPProtocolVersion.latestVersion),
                    "capabilities": .object([:]),
                    "clientInfo": .object([
                        "name": .string("closed-app-journey-harness"),
                        "version": .string("1.0.0")
                    ])
                ]
            )
            if let error = initResp["error"] {
                throw HarnessError.protocolError("initialize failed: \(error)")
            }
            guard initResp["result"]?.objectValue?["protocolVersion"]?.stringValue == MCPProtocolVersion.latestVersion else {
                throw HarnessError.malformedResponse("Unexpected protocolVersion in initialize response: \(initResp)")
            }
            try sendNotification(method: "notifications/initialized")
        }

        func callTool(
            _ name: String,
            arguments: [String: MCPJSONValue] = [:]
        ) throws -> ToolCallOutcome {
            let response = try sendRequest(
                method: "tools/call",
                params: [
                    "name": .string(name),
                    "arguments": .object(arguments)
                ]
            )
            if let error = response["error"] {
                throw HarnessError.protocolError("tools/call(\(name)) returned protocol error: \(error)")
            }
            guard let result = response["result"]?.objectValue,
                  let text = result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue else {
                throw HarnessError.malformedResponse("Missing content text for \(name): \(response)")
            }
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
            guard let payload = decoded.objectValue else {
                throw HarnessError.malformedResponse("Tool payload for \(name) was not a JSON object: \(text)")
            }
            return ToolCallOutcome(
                isError: result["isError"]?.boolValue ?? false,
                payload: payload,
                rawText: text
            )
        }

        func close(forceTerminate: Bool = false) -> SubprocessExitOutcome {
            if isClosed {
                return SubprocessExitOutcome(exitCode: process.terminationStatus, stderr: "")
            }
            isClosed = true
            try? stdinPipe.fileHandleForWriting.close()
            if forceTerminate && process.isRunning {
                process.terminate()
            }
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return SubprocessExitOutcome(
                exitCode: process.terminationStatus,
                stderr: String(data: stderrData, encoding: .utf8) ?? ""
            )
        }

        private func sendNotification(method: String, params: [String: MCPJSONValue]? = nil) throws {
            var payload: [String: MCPJSONValue] = [
                "jsonrpc": .string("2.0"),
                "method": .string(method)
            ]
            if let params {
                payload["params"] = .object(params)
            }
            let writer = MCPFramedLineWriter(
                fileDescriptor: stdinPipe.fileHandleForWriting.fileDescriptor
            )
            let encoded = try MCPJSONCodec.encodeCompact(MCPJSONValue.object(payload))
            try writer.writeFrame(encoded)
        }

        private func sendRequest(
            method: String,
            params: [String: MCPJSONValue]? = nil
        ) throws -> [String: MCPJSONValue] {
            let id = nextID
            nextID += 1
            var payload: [String: MCPJSONValue] = [
                "jsonrpc": .string("2.0"),
                "id": .int(id),
                "method": .string(method)
            ]
            if let params {
                payload["params"] = .object(params)
            }
            let writer = MCPFramedLineWriter(
                fileDescriptor: stdinPipe.fileHandleForWriting.fileDescriptor
            )
            let encoded = try MCPJSONCodec.encodeCompact(MCPJSONValue.object(payload))
            try writer.writeFrame(encoded)

            let event = try reader.nextLine()
            guard case .line(let lineData) = event else {
                throw HarnessError.unexpectedEOF(requestID: id)
            }
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: lineData)
            guard let object = decoded.objectValue else {
                throw HarnessError.malformedResponse("Expected JSON object for id \(id)")
            }
            guard object["id"] == .int(id) else {
                throw HarnessError.malformedResponse("Expected id \(id), got \(String(describing: object["id"]))")
            }
            return object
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

    private func withMCPSubprocess<T>(
        stateURL: URL,
        body: @MainActor (InteractiveMCPSubprocess) async throws -> T
    ) async throws -> T {
        let client = try InteractiveMCPSubprocess(
            executableURL: try locateMCPExecutableURL(),
            stateURL: stateURL
        )
        do {
            try await client.initialize()
            let value = try await body(client)
            let closed = await client.close()
            XCTAssertEqual(closed.exitCode, 0, "neonink-mcp exited with status \(closed.exitCode). stderr: \(closed.stderr)")
            return value
        } catch {
            _ = await client.close(forceTerminate: true)
            throw error
        }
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

    private func locateMCPExecutableURL() throws -> URL {
        for bundle in Bundle.allBundles where bundle.bundleURL.pathExtension == "xctest" {
            let candidate = bundle.bundleURL
                .deletingLastPathComponent()
                .appendingPathComponent("neonink-mcp", isDirectory: false)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }

        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidates = [
                dir.appendingPathComponent(".build/debug/neonink-mcp"),
                dir.appendingPathComponent(".build/arm64-apple-macosx/debug/neonink-mcp"),
                dir.appendingPathComponent(".build/x86_64-apple-macosx/debug/neonink-mcp")
            ]
            for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }

        throw HarnessError.executableNotFound
    }

    // MARK: - 1. Full M3 "Ready when" End-to-End Journey (Closed App -> AppStore -> Live Re-Review)

    func testClosedAppMCPBinaryToAppStoreReadyWhenJourney() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPReadyWhenJourney")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let privateSnapshotBefore = try directorySnapshot(at: fixture.privateRoot)
        let initialPlanBytes = try Data(contentsOf: fixture.planURL)
        let initialPlanRevision = DocumentRevisionHasher.sha256Hex(data: initialPlanBytes)

        let privateLibraryID: UUID
        let sharedLibraryID: UUID

        // MARK: Phase 1 — Initial AppStore setup, baseline, read R1, explicit grant, and close AppStore

        do {
            let (store1, reviewStore1) = try makeAppStore(stateURL: fixture.stateURL)

            let privateLib = try XCTUnwrap(store1.addLibrary(url: fixture.privateRoot, customName: "Private Vault"))
            let sharedLib = try XCTUnwrap(store1.addLibrary(url: fixture.sharedRoot, customName: "Shared Workspace"))
            privateLibraryID = privateLib.id
            sharedLibraryID = sharedLib.id

            // Exact canonical paths are stored by AppStore.
            XCTAssertEqual(privateLib.rootPath, fixture.privateRoot.path)
            XCTAssertEqual(sharedLib.rootPath, fixture.sharedRoot.path)

            // Wait for initial baseline scan across both libraries.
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
            XCTAssertTrue(exclusionsApplied, "Custom library exclusions must settle before closing AppStore.")

            // Both libraries start private (Off) and silent baseline does not flood inbox.
            XCTAssertEqual(store1.mcpAccessLevel(for: privateLibraryID), .off)
            XCTAssertEqual(store1.mcpAccessLevel(for: sharedLibraryID), .off)
            XCTAssertTrue(store1.reviewInboxEntries.isEmpty)

            // User reads `plans/migration.md` at R1 so last-read source is retained for diffing on next open.
            let planID = DocumentID(libraryID: sharedLibraryID, relativePath: "plans/migration.md")
            store1.openDocument(planID, userInitiated: true)
            await flushDocumentWork(store1)

            XCTAssertEqual(store1.loadedDocument?.fileURL.path, fixture.planURL.path)
            XCTAssertEqual(store1.loadedDocument?.contentRevision, initialPlanRevision)
            let baselinePlanState = await reviewStore1.documentState(for: planID)
            XCTAssertEqual(baselinePlanState?.status, .baseline)
            XCTAssertEqual(baselinePlanState?.isCurrentRevisionRead, true)
            let retainedR1 = await reviewStore1.retainedLastReadSource(for: planID)
            XCTAssertEqual(retainedR1?.revision, initialPlanRevision)
            XCTAssertEqual(retainedR1?.text, fixture.initialPlanText)

            // Grant explicit Read & Write access ONLY to Shared Workspace; keep Private Vault Off.
            XCTAssertTrue(store1.setMCPAccessLevel(.readWrite, for: sharedLibraryID))
            XCTAssertEqual(store1.mcpAccessLevel(for: privateLibraryID), .off)
            XCTAssertEqual(store1.mcpAccessLevel(for: sharedLibraryID), .readWrite)

            // Persist baselines/state and shut down AppStore completely.
            await shutdownAppStore(store1)
        }

        let persistedBeforeMCP = PersistenceStore(fileURL: fixture.stateURL).load()
        XCTAssertNotNil(persistedBeforeMCP.libraryBaselines[sharedLibraryID])
        XCTAssertEqual(
            persistedBeforeMCP.libraries.first(where: { $0.id == sharedLibraryID })?.rootPath,
            fixture.sharedRoot.path
        )
        XCTAssertEqual(
            persistedBeforeMCP.libraries.first(where: { $0.id == privateLibraryID })?.rootPath,
            fixture.privateRoot.path
        )

        // MARK: Phase 2 — Real `neonink-mcp` binary while AppStore is CLOSED

        let planID = DocumentID(libraryID: sharedLibraryID, relativePath: "plans/migration.md")
        let reportID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/benchmark.html")
        let archiveID = DocumentID(libraryID: sharedLibraryID, relativePath: "notes/archive.md")
        let secretID = DocumentID(libraryID: privateLibraryID, relativePath: "secret.md")

        let htmlV1 = "<!doctype html><html><head><title>Benchmark v1</title></head><body><h1>Latency</h1><p>p99: 14ms</p></body></html>\n"
        let htmlV2 = "<!doctype html><html><head><title>Benchmark v2</title></head><body><h1>Latency</h1><p>p99: 8ms</p></body></html>\n"

        let closedAppOutputs: (planRev2: String, updatedPlanText: String, htmlRev1: String) = try await withMCPSubprocess(
            stateURL: fixture.stateURL
        ) { client in
            let sharedIDString = sharedLibraryID.uuidString
            let privateIDString = privateLibraryID.uuidString

            // 1. Private library and excluded paths isolation
            let libs = try await client.callTool("list_libraries")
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
                let searchResp = try await client.callTool("search", arguments: [
                    "query": .string(secretToken)
                ])
                XCTAssertFalse(searchResp.isError)
                XCTAssertEqual(searchResp.payload["matches"]?.arrayValue, [], "Token \(secretToken) must never be searchable.")
            }

            let privateRead = try await client.callTool("read_document", arguments: [
                "library_id": .string(privateIDString),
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
            XCTAssertFalse(privateRead.rawText.contains("PrivateVault"))

            for blockedPath in [
                "../PrivateVault/secret.md",
                "escape-link.md",
                ".git/internal.md",
                "private-drafts/scratch.md"
            ] {
                let blocked = try await client.callTool("read_document", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string(blockedPath)
                ])
                XCTAssertTrue(blocked.isError, "Blocked path \(blockedPath) must fail.")
                XCTAssertEqual(blocked.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")
                XCTAssertFalse(blocked.rawText.contains("PRIVATE_VAULT_SECRET_TOKEN"))
                XCTAssertFalse(blocked.rawText.contains("EXCLUDED_"))
                XCTAssertFalse(blocked.rawText.contains("PrivateVault"))
            }

            // Writes to private libraries and excluded paths must fail closed without touching disk.
            let privateWrite = try await client.callTool("create_document", arguments: [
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
                let excludedWrite = try await client.callTool("create_document", arguments: [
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

            let listedDocs = try await client.callTool("list_documents", arguments: [
                "library_id": .string(sharedIDString)
            ])
            XCTAssertFalse(listedDocs.isError)
            let listedPaths = Set(
                try XCTUnwrap(listedDocs.payload["documents"]?.arrayValue)
                    .compactMap { $0.objectValue?["path"]?.stringValue }
            )
            XCTAssertEqual(listedPaths, ["index.md", "notes/archive.md", "plans/migration.md"])

            // Backlinks must stay strictly scoped to the shared library (never include PrivateVault/secret.md).
            let backlinks = try await client.callTool("get_backlinks", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(backlinks.isError)
            let backlinkSources = try XCTUnwrap(backlinks.payload["backlinks"]?.arrayValue)
                .compactMap { $0.objectValue?["source_path"]?.stringValue }
            XCTAssertEqual(backlinkSources, ["index.md"])

            // 2. Find and revise one Markdown section (default preview -> commit -> stale conflict preservation)
            let planSearch = try await client.callTool("search", arguments: [
                "library_id": .string(sharedIDString),
                "query": .string("Second rollout instructions")
            ])
            XCTAssertFalse(planSearch.isError)
            let searchMatches = try XCTUnwrap(planSearch.payload["matches"]?.arrayValue)
            XCTAssertEqual(searchMatches.first?.objectValue?["path"]?.stringValue, "plans/migration.md")

            let outline = try await client.callTool("get_outline", arguments: [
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

            let readSec = try await client.callTool("read_section", arguments: [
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

            // Default preview (`preview` omitted) returns diff and leaves disk untouched.
            let previewUpdate = try await client.callTool("update_section", arguments: [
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

            // Commit with explicit `preview: false`.
            let commitUpdate = try await client.callTool("update_section", arguments: [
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

            // Stale write returns conflict carrying current revision and preserves newer file bytes on disk.
            let staleSectionUpdate = try await client.callTool("update_section", arguments: [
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
            let htmlPreview = try await client.callTool("create_document", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "content": .string(htmlV1)
            ])
            XCTAssertFalse(htmlPreview.isError)
            XCTAssertEqual(htmlPreview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(htmlPreview.payload["applied"]?.boolValue, false)
            XCTAssertEqual(htmlPreview.payload["format"]?.stringValue, "html")
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.reportURL.path))

            let htmlCommit = try await client.callTool("create_document", arguments: [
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

            // Duplicate create conflicts and preserves the created file.
            let dupCreate = try await client.callTool("create_document", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "content": .string(htmlV2),
                "preview": .bool(false)
            ])
            XCTAssertTrue(dupCreate.isError)
            XCTAssertEqual(dupCreate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(dupCreate.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev1)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV1.utf8))

            // Stale review request conflicts and does not enqueue.
            let staleHTMLReview = try await client.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(initialPlanRevision)
            ])
            XCTAssertTrue(staleHTMLReview.isError)
            XCTAssertEqual(staleHTMLReview.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleHTMLReview.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev1)

            // Submit valid review request for v1 and verify deduplication.
            let reviewV1 = try await client.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1)
            ])
            XCTAssertFalse(reviewV1.isError)
            XCTAssertEqual(reviewV1.payload["created"]?.boolValue, true)
            XCTAssertEqual(reviewV1.payload["status"]?.stringValue, "pending")
            XCTAssertEqual(reviewV1.payload["format"]?.stringValue, "html")

            let reviewV1Dup = try await client.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1)
            ])
            XCTAssertFalse(reviewV1Dup.isError)
            XCTAssertEqual(reviewV1Dup.payload["created"]?.boolValue, false)

            return (planRev2, updatedPlanText, htmlRev1)
        }

        // Verify durable queue captured the HTML review request before AppStore relaunches.
        let externalQueue = MCPReviewQueue(stateURL: fixture.stateURL)
        let pendingBeforeLaunch = try externalQueue.pendingRequests(forLibraryID: sharedLibraryID)
        XCTAssertEqual(pendingBeforeLaunch.count, 1)
        XCTAssertEqual(pendingBeforeLaunch[0].path, "reports/benchmark.html")
        XCTAssertEqual(pendingBeforeLaunch[0].revision, closedAppOutputs.htmlRev1)

        // MARK: Phase 3 — Launch AppStore to verify inbox state, reader diff, isolated HTML, and mark reviewed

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
                  store2.reviewBaselineEstablished,
                  store2.reviewInboxEntries.count == 2 else {
                return false
            }
            let pending = (try? externalQueue.pendingRequests(forLibraryID: sharedLibraryID)) ?? []
            return pending.isEmpty
        }
        XCTAssertTrue(relaunchedSettled, "Relaunched AppStore must reconcile closed-app Markdown edit and drain MCP HTML review request.")
        await flushDocumentWork(store2)

        // Existing baseline notes and private library docs must not appear in inbox.
        XCTAssertFalse(store2.reviewInboxEntries.contains { $0.documentID == archiveID })
        XCTAssertFalse(store2.reviewInboxEntries.contains { $0.documentID == secretID })

        let planRow = try XCTUnwrap(store2.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertEqual(planRow.format, .markdown)
        XCTAssertEqual(planRow.changeKind, .modified)
        XCTAssertTrue(planRow.isUnread)
        XCTAssertTrue(planRow.needsReview)

        let reportRow = try XCTUnwrap(store2.reviewInboxEntries.first { $0.documentID == reportID })
        XCTAssertEqual(reportRow.format, .html)
        XCTAssertEqual(reportRow.changeKind, .added)
        XCTAssertTrue(reportRow.isUnread)
        XCTAssertTrue(reportRow.needsReview)
        XCTAssertTrue(reportRow.isReviewRequested)

        // Launch restore of the previously open Markdown plan must NEVER auto-mark R2 read,
        // and must already expose the comparison against prior last-read R1.
        XCTAssertEqual(store2.currentDocumentID, planID)
        XCTAssertEqual(store2.loadedDocument?.fileURL.path, fixture.planURL.path)
        XCTAssertEqual(store2.loadedDocument?.contentRevision, closedAppOutputs.planRev2)
        let planStateBeforeUserOpen = await reviewStore2.documentState(for: planID)
        XCTAssertEqual(planStateBeforeUserOpen?.status, .unread)
        XCTAssertTrue(store2.canCompareCurrentDocumentChanges)

        // Explicitly open `plans/migration.md` as the user -> verifies reader diff & read/review separation.
        store2.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store2)

        XCTAssertEqual(store2.loadedDocument?.fileURL.path, fixture.planURL.path)
        XCTAssertEqual(store2.loadedDocument?.contentRevision, closedAppOutputs.planRev2)
        XCTAssertTrue(store2.canCompareCurrentDocumentChanges)

        let comparison = try XCTUnwrap(store2.currentDocumentComparison)
        XCTAssertEqual(comparison.priorRevision, initialPlanRevision)
        XCTAssertEqual(comparison.currentRevision, closedAppOutputs.planRev2)
        XCTAssertEqual(comparison.priorText, fixture.initialPlanText)
        XCTAssertEqual(comparison.currentText, closedAppOutputs.updatedPlanText)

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

        let planStateAfterUserOpen = await reviewStore2.documentState(for: planID)
        XCTAssertEqual(planStateAfterUserOpen?.status, .readPendingReview)
        XCTAssertEqual(planStateAfterUserOpen?.isCurrentRevisionRead, true)
        XCTAssertEqual(planStateAfterUserOpen?.isCurrentRevisionReviewed, false)

        // Open standalone HTML report -> isolated preview, unread until navigation finishes, then readPendingReview.
        store2.openDocument(reportID, userInitiated: true)
        await flushDocumentWork(store2)
        XCTAssertEqual(store2.presentationMode, .isolatedHTML)
        XCTAssertEqual(store2.loadedDocument?.fileURL.path, fixture.reportURL.path)
        XCTAssertEqual(store2.loadedDocument?.contentRevision, closedAppOutputs.htmlRev1)
        let reportStateBeforeNav = await reviewStore2.documentState(for: reportID)
        XCTAssertEqual(reportStateBeforeNav?.status, .unread)

        store2.handleIsolatedHTMLNavigationDidFinish(
            url: fixture.reportURL,
            contentRevision: closedAppOutputs.htmlRev1,
            for: reportID
        )
        await flushDocumentWork(store2)

        let reportStateAfterRead = await reviewStore2.documentState(for: reportID)
        XCTAssertEqual(reportStateAfterRead?.status, .readPendingReview)
        XCTAssertEqual(reportStateAfterRead?.isCurrentRevisionRead, true)
        XCTAssertEqual(reportStateAfterRead?.isCurrentRevisionReviewed, false)

        // Mark HTML report reviewed via AppStore.
        store2.markCurrentDocumentReviewed()
        let reportMarkedReviewed = await waitUntil {
            guard let state = await reviewStore2.documentState(for: reportID),
                  let row = store2.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                return false
            }
            return state.status == .reviewed
                && state.isCurrentRevisionReviewed
                && !row.needsReview
                && row.isReviewed
        }
        XCTAssertTrue(reportMarkedReviewed, "Marking HTML report reviewed must transition state and inbox row to reviewed.")

        // MARK: Phase 4 — Update HTML report via real `neonink-mcp` binary and confirm it returns to pending

        let htmlRev2: String = try await withMCPSubprocess(stateURL: fixture.stateURL) { client in
            let sharedIDString = sharedLibraryID.uuidString

            // Default preview (`preview` omitted) leaves disk and reviewed state untouched.
            let replacePreview = try await client.callTool("replace_report", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(closedAppOutputs.htmlRev1),
                "content": .string(htmlV2)
            ])
            XCTAssertFalse(replacePreview.isError)
            XCTAssertEqual(replacePreview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(replacePreview.payload["applied"]?.boolValue, false)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV1.utf8))

            // Commit HTML replacement (`preview: false`).
            let replaceCommit = try await client.callTool("replace_report", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(closedAppOutputs.htmlRev1),
                "content": .string(htmlV2),
                "preview": .bool(false)
            ])
            XCTAssertFalse(replaceCommit.isError)
            XCTAssertEqual(replaceCommit.payload["preview"]?.boolValue, false)
            XCTAssertEqual(replaceCommit.payload["applied"]?.boolValue, true)
            let newRev = try XCTUnwrap(replaceCommit.payload["resulting_revision"]?.stringValue)
            XCTAssertNotEqual(newRev, closedAppOutputs.htmlRev1)
            XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: fixture.reportURL)), newRev)

            // Stale replace_report using v1 returns conflict carrying v2 and preserves v2 on disk.
            let staleReplace = try await client.callTool("replace_report", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(closedAppOutputs.htmlRev1),
                "content": .string("<!doctype html><html><body>stale</body></html>\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleReplace.isError)
            XCTAssertEqual(staleReplace.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleReplace.payload["error"]?.objectValue?["current_revision"]?.stringValue, newRev)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV2.utf8))

            // Submit review request for updated HTML revision v2.
            let reviewV2 = try await client.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(newRev)
            ])
            XCTAssertFalse(reviewV2.isError)
            XCTAssertEqual(reviewV2.payload["created"]?.boolValue, true)
            XCTAssertEqual(reviewV2.payload["status"]?.stringValue, "pending")

            return newRev
        }

        // Open AppStore reconciles the updated HTML revision and returns it to pending review (never auto-read or reviewed).
        let returnedToPending = await waitUntil {
            guard let state = await reviewStore2.documentState(for: reportID),
                  let row = store2.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                return false
            }
            let pending = (try? externalQueue.pendingRequests(forLibraryID: sharedLibraryID)) ?? []
            return state.currentRevision == htmlRev2
                && state.status == .unread
                && !state.isCurrentRevisionRead
                && !state.isCurrentRevisionReviewed
                && state.isCurrentRevisionReviewRequested
                && row.isUnread
                && row.needsReview
                && row.isReviewRequested
                && pending.isEmpty
        }
        XCTAssertTrue(returnedToPending, "Updating the reviewed HTML report via neonink-mcp must return it to pending review.")
        await flushDocumentWork(store2)

        // Currently open HTML report reloaded to v2 without auto-marking read and keeps v1 -> v2 comparison.
        XCTAssertEqual(store2.loadedDocument?.contentRevision, htmlRev2)
        XCTAssertEqual(store2.currentDocumentComparison?.priorRevision, closedAppOutputs.htmlRev1)
        XCTAssertEqual(store2.currentDocumentComparison?.currentRevision, htmlRev2)
        let finalReportState = await reviewStore2.documentState(for: reportID)
        XCTAssertEqual(finalReportState?.status, .unread)

        await shutdownAppStore(store2)
        store2ShutDown = true

        // Private library remains byte-for-byte untouched and no app/MCP metadata leaked into any user library.
        XCTAssertEqual(try directorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }

    // MARK: - 2. Closed-App HTML Re-Review After Mark Reviewed (Relaunch Cold-Start Path)

    func testClosedAppHTMLUpdateAfterMarkReviewedReturnsToPendingOnRelaunch() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPClosedHTMLReReview")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let privateSnapshotBefore = try directorySnapshot(at: fixture.privateRoot)
        let sharedLibraryID: UUID
        let htmlV1 = "<!doctype html><html><head><title>Bench v1</title></head><body><p>p99: 15ms</p></body></html>\n"
        let htmlV2 = "<!doctype html><html><head><title>Bench v2</title></head><body><p>p99: 7ms</p></body></html>\n"

        // Session 1: Add libraries, establish baseline, grant Read & Write only to Shared Workspace, close AppStore.
        do {
            let (store1, reviewStore1) = try makeAppStore(stateURL: fixture.stateURL)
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
            await shutdownAppStore(store1)
        }

        let reportID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/benchmark.html")

        // Closed App #1: Create and submit HTML v1 via real `neonink-mcp`.
        let htmlRev1: String = try await withMCPSubprocess(stateURL: fixture.stateURL) { client in
            let created = try await client.callTool("create_document", arguments: [
                "library_id": .string(sharedLibraryID.uuidString),
                "path": .string("reports/benchmark.html"),
                "content": .string(htmlV1),
                "preview": .bool(false)
            ])
            XCTAssertFalse(created.isError)
            let rev1 = try XCTUnwrap(created.payload["resulting_revision"]?.stringValue)

            let reviewed = try await client.callTool("request_review", arguments: [
                "library_id": .string(sharedLibraryID.uuidString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(rev1)
            ])
            XCTAssertFalse(reviewed.isError)
            XCTAssertEqual(reviewed.payload["created"]?.boolValue, true)
            return rev1
        }

        // Session 2: Relaunch AppStore, verify HTML v1 pending, mark reviewed, and close AppStore again.
        do {
            let (store2, reviewStore2) = try makeAppStore(stateURL: fixture.stateURL)
            store2.restoreOnLaunch()
            await store2.restoreOnLaunchTask?.value

            let v1Surfaced = await waitUntil {
                guard store2.scanningLibraryIDs.isEmpty,
                      let row = store2.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                    return false
                }
                return row.isUnread && row.needsReview && row.isReviewRequested
            }
            XCTAssertTrue(v1Surfaced)

            let v1Row = try XCTUnwrap(store2.reviewInboxEntries.first { $0.documentID == reportID })
            store2.markInboxEntryReviewed(v1Row)
            let v1MarkedReviewed = await waitUntil {
                let state = await reviewStore2.documentState(for: reportID)
                return state?.status == .reviewed && state?.currentRevision == htmlRev1
            }
            XCTAssertTrue(v1MarkedReviewed)
            await shutdownAppStore(store2)
        }

        // Closed App #2: Update HTML report to v2 via real `neonink-mcp` (with preview + stale preservation).
        let htmlRev2: String = try await withMCPSubprocess(stateURL: fixture.stateURL) { client in
            let preview = try await client.callTool("replace_report", arguments: [
                "library_id": .string(sharedLibraryID.uuidString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "content": .string(htmlV2)
            ])
            XCTAssertFalse(preview.isError)
            XCTAssertEqual(preview.payload["preview"]?.boolValue, true)
            XCTAssertEqual(preview.payload["applied"]?.boolValue, false)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV1.utf8))

            let commit = try await client.callTool("replace_report", arguments: [
                "library_id": .string(sharedLibraryID.uuidString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "content": .string(htmlV2),
                "preview": .bool(false)
            ])
            XCTAssertFalse(commit.isError)
            let rev2 = try XCTUnwrap(commit.payload["resulting_revision"]?.stringValue)

            let staleWrite = try await client.callTool("replace_report", arguments: [
                "library_id": .string(sharedLibraryID.uuidString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "content": .string("<!doctype html><html><body>stale</body></html>\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleWrite.isError)
            XCTAssertEqual(staleWrite.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleWrite.payload["error"]?.objectValue?["current_revision"]?.stringValue, rev2)
            XCTAssertEqual(try Data(contentsOf: fixture.reportURL), Data(htmlV2.utf8))

            let staleReview = try await client.callTool("request_review", arguments: [
                "library_id": .string(sharedLibraryID.uuidString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1)
            ])
            XCTAssertTrue(staleReview.isError)
            XCTAssertEqual(staleReview.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleReview.payload["error"]?.objectValue?["current_revision"]?.stringValue, rev2)

            let req = try await client.callTool("request_review", arguments: [
                "library_id": .string(sharedLibraryID.uuidString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(rev2)
            ])
            XCTAssertFalse(req.isError)
            XCTAssertEqual(req.payload["created"]?.boolValue, true)
            return rev2
        }

        // Session 3: Relaunch AppStore and confirm updated HTML v2 returns to pending review.
        let (store3, reviewStore3) = try makeAppStore(stateURL: fixture.stateURL)
        defer { store3.shutdownMonitoring() }

        store3.restoreOnLaunch()
        await store3.restoreOnLaunchTask?.value

        let externalQueue = MCPReviewQueue(stateURL: fixture.stateURL)
        let v2Pending = await waitUntil {
            guard store3.scanningLibraryIDs.isEmpty,
                  let state = await reviewStore3.documentState(for: reportID),
                  let row = store3.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                return false
            }
            let pending = (try? externalQueue.pendingRequests(forLibraryID: sharedLibraryID)) ?? []
            return state.currentRevision == htmlRev2
                && state.status == .unread
                && !state.isCurrentRevisionReviewed
                && state.isCurrentRevisionReviewRequested
                && row.isUnread
                && row.needsReview
                && row.isReviewRequested
                && pending.isEmpty
        }
        XCTAssertTrue(v2Pending, "Closed-app HTML update after markReviewed must return to pending on AppStore relaunch.")

        await shutdownAppStore(store3)
        XCTAssertEqual(try directorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }
}
