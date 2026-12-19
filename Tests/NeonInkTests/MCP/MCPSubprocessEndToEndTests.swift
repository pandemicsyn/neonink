import Darwin
import Foundation
import NeonInkCore
import XCTest

/// Deterministic end-to-end tests driving the real compiled `neonink-mcp` stdio executable
/// against isolated temporary libraries and an outside-library `state.json`, with the Mac app closed.
final class MCPSubprocessEndToEndTests: XCTestCase {
    // MARK: - Interactive Subprocess Client Harness

    private final class InteractiveMCPSubprocess {
        let process: Process
        let stdinPipe: Pipe
        let stdoutPipe: Pipe
        let stderrPipe: Pipe
        private var reader: MCPBoundedLineReader
        private var nextID: Int64 = 1
        private var isClosed = false

        init(executableURL: URL, stateURL: URL) throws {
            self.process = Process()
            self.process.executableURL = executableURL
            self.process.arguments = ["--state-url", stateURL.path]

            self.stdinPipe = Pipe()
            self.stdoutPipe = Pipe()
            self.stderrPipe = Pipe()
            self.process.standardInput = stdinPipe
            self.process.standardOutput = stdoutPipe
            self.process.standardError = stderrPipe

            try self.process.run()
            self.reader = MCPBoundedLineReader(
                fileDescriptor: stdoutPipe.fileHandleForReading.fileDescriptor,
                maxLineBytes: MCPInputLimits.default.maxMessageBytes
            )
        }

        deinit {
            if !isClosed {
                _ = try? close()
            }
        }

        func initialize() throws {
            let initResp = try sendRequest(
                method: "initialize",
                params: [
                    "protocolVersion": .string(MCPProtocolVersion.latestVersion),
                    "capabilities": .object([:]),
                    "clientInfo": .object([
                        "name": .string("e2e-subprocess-harness"),
                        "version": .string("1.0.0")
                    ])
                ]
            )
            XCTAssertNil(initResp["error"], "initialize failed: \(initResp)")
            XCTAssertEqual(
                initResp["result"]?.objectValue?["protocolVersion"]?.stringValue,
                MCPProtocolVersion.latestVersion
            )
            try sendNotification(method: "notifications/initialized")
        }

        func sendNotification(method: String, params: [String: MCPJSONValue]? = nil) throws {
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

        func sendRequest(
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
                XCTFail("Expected JSON-RPC response line for id \(id), got \(event)")
                throw NSError(domain: "InteractiveMCPSubprocess", code: 1)
            }
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: lineData)
            let object = try XCTUnwrap(decoded.objectValue)
            XCTAssertEqual(object["id"], .int(id))
            return object
        }

        struct ToolCallOutcome {
            let rawResponse: [String: MCPJSONValue]
            let isError: Bool
            let payload: [String: MCPJSONValue]
            let rawText: String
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
            XCTAssertNil(response["error"], "Unexpected protocol error for \(name): \(response)")
            let result = try XCTUnwrap(response["result"]?.objectValue)
            let isError = result["isError"]?.boolValue ?? false
            let text = try XCTUnwrap(
                result["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
            )
            let decoded = try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
            let payload = try XCTUnwrap(decoded.objectValue)
            return ToolCallOutcome(
                rawResponse: response,
                isError: isError,
                payload: payload,
                rawText: text
            )
        }

        func close() throws -> (exitCode: Int32, stderr: String) {
            isClosed = true
            try? stdinPipe.fileHandleForWriting.close()
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (
                exitCode: process.terminationStatus,
                stderr: String(data: stderrData, encoding: .utf8) ?? ""
            )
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
            .appendingPathComponent("neonink-mcp-e2e-\(UUID().uuidString)", isDirectory: true)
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

        // Persist libraries in state.json (app stays closed throughout)
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(
            AppStateSnapshot(libraries: [privateLib, readOnlyLib, readWriteLib])
        )

        // Grant only readOnlyLib (.readOnly) and readWriteLib (.readWrite); privateLib stays .off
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

    // MARK: - End-to-End Subprocess Tests

    func testSubprocessPrivateIsolationReadOnlySymlinkEscapeAndLiveRevoke() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        let client = try InteractiveMCPSubprocess(
            executableURL: try locateMCPExecutableURL(),
            stateURL: workspace.stateURL
        )
        try client.initialize()

        // 1. list_libraries exposes only shared libraries with safe metadata (no root paths, no private library)
        let libs = try client.callTool("list_libraries")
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

        // 2. Private library is invisible to unscoped search, direct reads, and writes (same error as unknown UUID)
        let privateSearch = try client.callTool("search", arguments: [
            "query": .string("ULTRA_PRIVATE_SECRET_TOKEN_991")
        ])
        XCTAssertFalse(privateSearch.isError)
        XCTAssertEqual(privateSearch.payload["matches"]?.arrayValue, [])

        let hiddenSearch = try client.callTool("search", arguments: [
            "query": .string("SHOULD_NEVER_APPEAR_IN_SEARCH")
        ])
        XCTAssertFalse(hiddenSearch.isError)
        XCTAssertEqual(hiddenSearch.payload["matches"]?.arrayValue, [])

        let privateRead = try client.callTool("read_document", arguments: [
            "library_id": .string(workspace.privateLibrary.id.uuidString),
            "path": .string("secret.md")
        ])
        let unknownRead = try client.callTool("read_document", arguments: [
            "library_id": .string(UUID().uuidString),
            "path": .string("secret.md")
        ])
        XCTAssertTrue(privateRead.isError)
        XCTAssertTrue(unknownRead.isError)
        XCTAssertEqual(privateRead.payload, unknownRead.payload)
        XCTAssertEqual(privateRead.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
        XCTAssertFalse(privateRead.rawText.contains("PrivateVaultFolder"))

        // 3. Traversal, symlink escape, and excluded paths are blocked with recoverable invalid_path tool errors
        let traversalRead = try client.callTool("read_document", arguments: [
            "library_id": .string(workspace.readWriteLibrary.id.uuidString),
            "path": .string("../PrivateVaultFolder/secret.md")
        ])
        XCTAssertTrue(traversalRead.isError)
        XCTAssertEqual(traversalRead.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")
        XCTAssertFalse(traversalRead.rawText.contains("ULTRA_PRIVATE_SECRET_TOKEN"))
        XCTAssertFalse(traversalRead.rawText.contains("PrivateVaultFolder"))

        let symlinkRead = try client.callTool("read_document", arguments: [
            "library_id": .string(workspace.readWriteLibrary.id.uuidString),
            "path": .string("escape-link.md")
        ])
        XCTAssertTrue(symlinkRead.isError)
        XCTAssertEqual(symlinkRead.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")
        XCTAssertFalse(symlinkRead.rawText.contains("ULTRA_PRIVATE_SECRET_TOKEN"))
        XCTAssertFalse(symlinkRead.rawText.contains("PrivateVaultFolder"))

        let excludedRead = try client.callTool("read_document", arguments: [
            "library_id": .string(workspace.readWriteLibrary.id.uuidString),
            "path": .string(".git/internal.md")
        ])
        XCTAssertTrue(excludedRead.isError)
        XCTAssertEqual(excludedRead.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")

        // 4. Read-only library allows reads/search/outline, blocks all writes and request_review
        let roRead = try client.callTool("read_document", arguments: [
            "library_id": .string(workspace.readOnlyLibrary.id.uuidString),
            "path": .string("guide.md")
        ])
        XCTAssertFalse(roRead.isError)
        let roRevision = try XCTUnwrap(roRead.payload["revision"]?.stringValue)

        let roCreate = try client.callTool("create_document", arguments: [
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

        let roReview = try client.callTool("request_review", arguments: [
            "library_id": .string(workspace.readOnlyLibrary.id.uuidString),
            "path": .string("guide.md"),
            "expected_revision": .string(roRevision)
        ])
        XCTAssertTrue(roReview.isError)
        XCTAssertEqual(roReview.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")

        // 5. Live downgrade (readWrite -> readOnly) and live revoke (readOnly -> off) take effect immediately
        try workspace.accessStore.setAccessLevel(.readOnly, for: workspace.readWriteLibrary.id)

        let downgradedRead = try client.callTool("read_document", arguments: [
            "library_id": .string(workspace.readWriteLibrary.id.uuidString),
            "path": .string("index.md")
        ])
        XCTAssertFalse(downgradedRead.isError)

        let downgradedWrite = try client.callTool("create_document", arguments: [
            "library_id": .string(workspace.readWriteLibrary.id.uuidString),
            "path": .string("after-downgrade.md"),
            "content": .string("# Nope\n"),
            "preview": .bool(false)
        ])
        XCTAssertTrue(downgradedWrite.isError)
        XCTAssertEqual(downgradedWrite.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")

        try workspace.accessStore.setAccessLevel(.off, for: workspace.readWriteLibrary.id)

        let afterRevokeLibs = try client.callTool("list_libraries")
        let remainingIDs = try XCTUnwrap(afterRevokeLibs.payload["libraries"]?.arrayValue)
            .compactMap { $0.objectValue?["library_id"]?.stringValue }
        XCTAssertEqual(remainingIDs, [workspace.readOnlyLibrary.id.uuidString.lowercased()])

        let revokedRead = try client.callTool("read_document", arguments: [
            "library_id": .string(workspace.readWriteLibrary.id.uuidString),
            "path": .string("index.md")
        ])
        XCTAssertTrue(revokedRead.isError)
        XCTAssertEqual(revokedRead.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")

        let revokedSearch = try client.callTool("search", arguments: [
            "query": .string("Phase 2")
        ])
        XCTAssertFalse(revokedSearch.isError)
        XCTAssertEqual(revokedSearch.payload["matches"]?.arrayValue, [])

        let closed = try client.close()
        XCTAssertEqual(closed.exitCode, 0, "stderr: \(closed.stderr)")
    }

    func testSubprocessAmbiguousHeadingsReadWritePreviewCommitAndStaleConflict() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        let client = try InteractiveMCPSubprocess(
            executableURL: try locateMCPExecutableURL(),
            stateURL: workspace.stateURL
        )
        try client.initialize()

        let rwID = workspace.readWriteLibrary.id.uuidString
        let migrationURL = workspace.readWriteRoot.appendingPathComponent("plans/migration.md")
        let initialDiskBytes = try Data(contentsOf: migrationURL)
        let initialDiskRevision = DocumentRevisionHasher.sha256Hex(data: initialDiskBytes)

        // 1. Backlinks stay strictly scoped to the shared library (index.md only, not private secret.md)
        let backlinks = try client.callTool("get_backlinks", arguments: [
            "library_id": .string(rwID),
            "path": .string("plans/migration.md")
        ])
        XCTAssertFalse(backlinks.isError)
        let backlinkEntries = try XCTUnwrap(backlinks.payload["backlinks"]?.arrayValue)
        XCTAssertEqual(backlinkEntries.count, 1)
        XCTAssertEqual(backlinkEntries[0].objectValue?["source_path"]?.stringValue, "index.md")

        // 2. Outline disambiguates repeated "### Rollout" headings under Phase 1 and Phase 2
        let outline = try client.callTool("get_outline", arguments: [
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
        let readSec = try client.callTool("read_section", arguments: [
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
        let previewUpdate = try client.callTool("update_section", arguments: [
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
        let commitUpdate = try client.callTool("update_section", arguments: [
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

        // 6. External edit while server is running -> stale update returns conflict and preserves newer file
        let externalText = updatedDiskText + "\nHuman edited note.\n"
        try writeFile(at: migrationURL, contents: externalText)
        let externalDiskBytes = try Data(contentsOf: migrationURL)
        let externalRevision = DocumentRevisionHasher.sha256Hex(data: externalDiskBytes)

        let staleUpdate = try client.callTool("update_section", arguments: [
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
        let staleReview = try client.callTool("request_review", arguments: [
            "library_id": .string(rwID),
            "path": .string("plans/migration.md"),
            "expected_revision": .string(committedRevision)
        ])
        XCTAssertTrue(staleReview.isError)
        XCTAssertEqual(staleReview.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
        XCTAssertEqual(staleReview.payload["error"]?.objectValue?["current_revision"]?.stringValue, externalRevision)
        XCTAssertEqual(try workspace.reviewQueue.pendingRequests().count, 0)

        let closed = try client.close()
        XCTAssertEqual(closed.exitCode, 0, "stderr: \(closed.stderr)")
    }

    func testSubprocessCompleteHTMLReportCreateReplaceConflictAndReviewDeduplication() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace.baseDir) }

        let client = try InteractiveMCPSubprocess(
            executableURL: try locateMCPExecutableURL(),
            stateURL: workspace.stateURL
        )
        try client.initialize()

        let rwID = workspace.readWriteLibrary.id.uuidString
        let reportPath = "reports/generated-bench.html"
        let reportURL = workspace.readWriteRoot.appendingPathComponent(reportPath)
        let htmlV1 = "<!doctype html><html><head><title>Bench v1</title></head><body><p>p99: 14ms</p></body></html>\n"
        let htmlV2 = "<!doctype html><html><head><title>Bench v2</title></head><body><p>p99: 9ms</p></body></html>\n"

        // 1. create_document defaults to preview: true (and explicit preview: null also never commits)
        let createPreview = try client.callTool("create_document", arguments: [
            "library_id": .string(rwID),
            "path": .string(reportPath),
            "content": .string(htmlV1)
        ])
        XCTAssertFalse(createPreview.isError)
        XCTAssertEqual(createPreview.payload["preview"]?.boolValue, true)
        XCTAssertEqual(createPreview.payload["applied"]?.boolValue, false)
        XCTAssertEqual(createPreview.payload["format"]?.stringValue, "html")
        XCTAssertFalse(FileManager.default.fileExists(atPath: reportURL.path))

        let createNullPreview = try client.callTool("create_document", arguments: [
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
        let createCommit = try client.callTool("create_document", arguments: [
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
        let duplicateCreate = try client.callTool("create_document", arguments: [
            "library_id": .string(rwID),
            "path": .string(reportPath),
            "content": .string(htmlV2),
            "preview": .bool(false)
        ])
        XCTAssertTrue(duplicateCreate.isError)
        XCTAssertEqual(duplicateCreate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
        XCTAssertEqual(duplicateCreate.payload["error"]?.objectValue?["current_revision"]?.stringValue, rev1)

        // 3. request_review on v1 enqueues once and deduplicates on repeat
        let review1 = try client.callTool("request_review", arguments: [
            "library_id": .string(rwID),
            "path": .string(reportPath),
            "expected_revision": .string(rev1)
        ])
        XCTAssertFalse(review1.isError)
        XCTAssertEqual(review1.payload["created"]?.boolValue, true)
        XCTAssertEqual(review1.payload["status"]?.stringValue, "pending")
        XCTAssertEqual(review1.payload["format"]?.stringValue, "html")

        let review1Dup = try client.callTool("request_review", arguments: [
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
        let replacePreview = try client.callTool("replace_report", arguments: [
            "library_id": .string(rwID),
            "path": .string(reportPath),
            "expected_revision": .string(rev1),
            "content": .string(htmlV2)
        ])
        XCTAssertFalse(replacePreview.isError)
        XCTAssertEqual(replacePreview.payload["preview"]?.boolValue, true)
        XCTAssertEqual(replacePreview.payload["applied"]?.boolValue, false)
        XCTAssertEqual(try Data(contentsOf: reportURL), diskBytesV1)

        let replaceCommit = try client.callTool("replace_report", arguments: [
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
        let staleReplace = try client.callTool("replace_report", arguments: [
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
        let review2 = try client.callTool("request_review", arguments: [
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

        let closed = try client.close()
        XCTAssertEqual(closed.exitCode, 0, "stderr: \(closed.stderr)")
    }

    // MARK: - Helpers

    private func writeFile(at url: URL, contents: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(contents.utf8).write(to: url, options: .atomic)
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

        throw NSError(
            domain: "MCPSubprocessEndToEndTests",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Could not locate compiled neonink-mcp executable in SwiftPM build products."
            ]
        )
    }
}
