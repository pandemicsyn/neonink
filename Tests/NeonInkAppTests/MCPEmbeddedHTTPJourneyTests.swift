import Foundation
import MCP
@testable import NeonInk
import NeonInkCore
import NeonInkMCP
import XCTest

/// Deterministic end-to-end acceptance tests exercising the embedded Streamable HTTP
/// `MCPHTTPService` (MCP 2026-07-28 stateless protocol only) owned by a live `AppStore`
/// across window-closed background running, live reader inspection, permission updates,
/// and app quit/relaunch lifecycles with isolated synthetic temp fixtures.
@MainActor
final class MCPEmbeddedHTTPJourneyTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    // MARK: - Canonical Workspace Fixture

    struct CanonicalFixture {
        let baseDir: URL
        let stateURL: URL
        let privateRoot: URL
        let sharedRoot: URL
        let planURL: URL
        let reportURL: URL
        let initialPlanText: String
    }

    func makeCanonicalFixture(prefix: String) throws -> CanonicalFixture {
        let rawBaseDir = try makeTempDirectory(prefix: prefix)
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

            PRIVATE_VAULT_SECRET_TOKEN_42E4304 #history/private

            Cross-folder link: [Migration Plan](../SharedWorkspace/plans/migration.md).

            """,
            to: "secret.md",
            in: canonicalPrivateRoot
        )

        // Shared library baseline notes, backlink source, multi-section plan, excluded files, and symlink escape
        _ = try writeUTF8(
            "# Archive Note\n\nExisting baseline document that must not flood the inbox. #history/archive\n",
            to: "notes/archive.md",
            in: canonicalSharedRoot
        )
        _ = try writeUTF8(
            "# Workspace Index\n\nSee [Migration Plan](plans/migration.md) for deployment details.\n[[migration#Phase 1|Start]]\n",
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
            stateURL: stateURL,
            privateRoot: canonicalPrivateRoot,
            sharedRoot: canonicalSharedRoot,
            planURL: planURL,
            reportURL: reportURL,
            initialPlanText: initialPlanText
        )
    }

    // MARK: - Helpers

    private func makeAppStore(stateURL: URL) throws -> (store: AppStore, reviewStore: ReviewInboxStore) {
        let (store, _, reviewStore) = try makeStore(appSupportDir: stateURL.deletingLastPathComponent())
        return (store, reviewStore)
    }

    func canonicalDirectorySnapshot(at root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        var failure: (any Error)?
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: { _, error in
                failure = error
                return false
            }
        ))
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        while let url = enumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if values.isRegularFile == true && values.isSymbolicLink != true {
                let canonicalFile = LibraryFileSystem.canonicalDirectoryURL(for: url.deletingLastPathComponent())
                    .appendingPathComponent(url.lastPathComponent, isDirectory: false)
                let relative = canonicalFile.path.replacingOccurrences(of: prefix, with: "")
                result[relative] = try Data(contentsOf: canonicalFile)
            }
        }
        if let failure { throw failure }
        return result
    }

    /// Returns the private library’s bytes after proving the snapshot includes the seeded note.
    private func privateVaultSnapshot(_ fixture: CanonicalFixture) throws -> [String: Data] {
        let snapshot = try canonicalDirectorySnapshot(at: fixture.privateRoot)
        let secret = try XCTUnwrap(snapshot["secret.md"], "The snapshot missed the private note.")
        XCTAssertTrue(String(decoding: secret, as: UTF8.self).contains("PRIVATE_VAULT_SECRET_TOKEN_42E4304"))
        return snapshot
    }

    func bootstrapBaselinedWorkspace(
        fixture: CanonicalFixture
    ) async throws -> (
        store: AppStore,
        reviewStore: ReviewInboxStore,
        privateLibraryID: UUID,
        sharedLibraryID: UUID
    ) {
        let (store, reviewStore) = try makeAppStore(stateURL: fixture.stateURL)
        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value

        let privateLib = try XCTUnwrap(store.addLibrary(url: fixture.privateRoot, customName: "Private Vault"))
        let sharedLib = try XCTUnwrap(store.addLibrary(url: fixture.sharedRoot, customName: "Shared Workspace"))
        let privateLibraryID = privateLib.id
        let sharedLibraryID = sharedLib.id

        let baselined = await waitUntil {
            guard store.scanningLibraryIDs.isEmpty else { return false }
            let privState = await reviewStore.libraryState(for: privateLibraryID)
            let sharedState = await reviewStore.libraryState(for: sharedLibraryID)
            return privState?.isBaselined == true && sharedState?.isBaselined == true
        }
        XCTAssertTrue(baselined, "Initial baselines must complete for both libraries.")

        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: sharedLibraryID, automaticReview: true))
        XCTAssertEqual(store.mcpAccessLevel(for: privateLibraryID), .off)
        return (store, reviewStore, privateLibraryID, sharedLibraryID)
    }

    func bootstrapBaselinedWorkspace(
        prefix: String
    ) async throws -> (
        fixture: CanonicalFixture,
        store: AppStore,
        reviewStore: ReviewInboxStore,
        privateLibraryID: UUID,
        sharedLibraryID: UUID
    ) {
        let fixture = try makeCanonicalFixture(prefix: prefix)
        let (store, reviewStore, privateLibraryID, sharedLibraryID) = try await bootstrapBaselinedWorkspace(fixture: fixture)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        return (fixture, store, reviewStore, privateLibraryID, sharedLibraryID)
    }

    private func rescanAndWaitForRevision(
        store: AppStore,
        reviewStore: ReviewInboxStore,
        libraryID: UUID,
        documentID: DocumentID,
        expectedRevision: String,
        timeoutSeconds: TimeInterval = 5.0
    ) async -> Bool {
        _ = await store.changeMonitor.rescan(libraryID: libraryID, forceFullHash: true)
        let settled = await waitUntil(timeout: timeoutSeconds) {
            guard store.scanningLibraryIDs.isEmpty, !store.isRefreshingReviewInbox else {
                return false
            }
            let state = await reviewStore.documentState(for: documentID)
            return state?.currentRevision == expectedRevision
        }
        await store.drainMCPReviewQueue()
        await store.refreshReviewInboxFromStore()
        return settled
    }

    private func makeMetaPayload(
        title: String? = nil,
        agent: String? = nil,
        message: String? = nil,
        sessionProvider: String? = nil,
        sessionID: String? = nil
    ) -> MCP.Value {
        var meta: [String: MCP.Value] = [:]
        if let title { meta["title"] = .string(title) }
        if let agent { meta["agent"] = .string(agent) }
        if let message { meta["message"] = .string(message) }

        var session: [String: MCP.Value] = [:]
        if let sessionProvider { session["provider"] = .string(sessionProvider) }
        if let sessionID { session["id"] = .string(sessionID) }
        if !session.isEmpty {
            meta["session"] = .object(session)
        }
        return .object(meta)
    }

    func requireDocumentState(
        in reviewStore: ReviewInboxStore,
        for documentID: DocumentID,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> ReviewDocumentState {
        let state = await reviewStore.documentState(for: documentID)
        return try XCTUnwrap(state, "Missing ReviewDocumentState for \(documentID.relativePath).", file: file, line: line)
    }

    private func assertSubmissionMetadata(
        _ metadata: ReviewSubmissionMetadata?,
        title: String? = nil,
        agent: String? = nil,
        message: String? = nil,
        sessionProvider: String? = nil,
        sessionID: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let metadata else {
            XCTFail("Expected non-nil submissionMetadata.", file: file, line: line)
            return
        }
        XCTAssertEqual(metadata.title, title, file: file, line: line)
        XCTAssertEqual(metadata.agent, agent, file: file, line: line)
        XCTAssertEqual(metadata.message, message, file: file, line: line)
        if sessionProvider == nil && sessionID == nil {
            XCTAssertNil(metadata.session, file: file, line: line)
        } else {
            XCTAssertNotNil(metadata.session, file: file, line: line)
            XCTAssertEqual(metadata.session?.provider, sessionProvider, file: file, line: line)
            XCTAssertEqual(metadata.session?.id, sessionID, file: file, line: line)
        }
    }

    func testChangesCleanupAndExplicitInboxRequests() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "ChangesCleanup")
        let store = workspace.store
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: workspace.fixture.baseDir)
        }
        let id = workspace.sharedLibraryID
        let url = workspace.fixture.stateURL
        let handler = MCPLiveToolHandler(accessStore: MCPAccessStore(stateURL: url), reviewQueue: MCPReviewQueue(stateURL: url))
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: id, automaticReview: false))
        let meta = ReviewSubmissionMetadata(agent: "Tidy", session: .init(provider: "example", id: "cleanup"))
        var revisions: [String] = []
        for index in 0..<100 {
            let saved = try await handler.createDocument(.init(libraryID: id, path: "note-\(index).md", content: "# Note \(index)", preview: false, meta: meta))
            XCTAssertEqual(saved.reviewQueued, false)
            revisions.append(saved.resultingRevision)
        }
        let scanned = await rescanAndWaitForRevision(store: store, reviewStore: workspace.reviewStore, libraryID: id,
                                                     documentID: .init(libraryID: id, relativePath: "note-99.md"),
                                                     expectedRevision: revisions[99], timeoutSeconds: 15)
        XCTAssertTrue(scanned)
        XCTAssertFalse(store.showsInboxRow)
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 0)
        store.selectReviewInbox()
        XCTAssertTrue(store.showsInboxRow)
        store.selectRecentlyChanged(scope: .library(id))
        XCTAssertFalse(store.showsInboxRow)
        let grouped = await waitUntil {
            store.recentFeed.contains { $0.files.count == 100 && $0.files.allSatisfy(\.available) }
        }
        XCTAssertTrue(grouped)
        let groups = store.recentFeed.filter { !$0.files.isEmpty }
        XCTAssertEqual(groups.count, 1)
        XCTAssertFalse(store.recentFeed.contains { $0.files.isEmpty && $0.fileName.hasPrefix("note-") })
        let group = try XCTUnwrap(groups.first)
        XCTAssertEqual(group.agentName, "Tidy")
        store.openRecentlyChangedItem(group)
        XCTAssertEqual(store.recentFeed.filter { $0.files.isEmpty && $0.agentName != nil }.count, 100)
        store.openRecentlyChangedItem(group)
        XCTAssertFalse(store.recentFeed.contains { $0.files.isEmpty && $0.agentName != nil }, "Opening the session again collapses it")
        XCTAssertEqual(store.recentFeed.filter { !$0.files.isEmpty }.count, 1)

        for index in 0..<2 {
            _ = try await handler.requestReview(.init(libraryID: id, path: "note-\(index).md", expectedRevision: revisions[index]))
        }
        await store.drainMCPReviewQueue()
        let pending = await waitUntil {
            await store.refreshReviewInboxFromStore()
            return store.reviewInboxCounts.needsReview == 2
        }
        XCTAssertTrue(pending)
        XCTAssertTrue(store.showsInboxRow)
        XCTAssertEqual(Set(store.reviewInboxEntries.map(\.documentID.relativePath)), ["note-0.md", "note-1.md"])
        store.selectReviewInbox()
        store.markInboxEntriesReviewed(store.reviewInboxEntries)
        let cleared = await waitUntil { store.reviewInboxCounts.needsReview == 0 }
        XCTAssertTrue(cleared)
        XCTAssertTrue(store.showsInboxRow)
        store.selectRecentlyChanged()
        XCTAssertFalse(store.showsInboxRow)

        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: id, automaticReview: true))
        var revision = try await handler.createDocument(.init(libraryID: id, path: "auto.html", content: "First", preview: false, meta: meta)).resultingRevision
        for index in 1...3 {
            revision = try await handler.replaceReport(.init(libraryID: id, path: "auto.html", expectedRevision: revision,
                                                             content: "Edit \(index)", preview: false, meta: meta)).resultingRevision
        }
        let auto = DocumentID(libraryID: id, relativePath: "auto.html")
        let delivered = await rescanAndWaitForRevision(store: store, reviewStore: workspace.reviewStore, libraryID: id, documentID: auto, expectedRevision: revision)
        XCTAssertTrue(delivered)
        let automatic = await waitUntil {
            store.reviewInboxCounts.needsReview == 1 && store.recentFeed.first(where: { !$0.files.isEmpty })?.files.first?.editCount == 4
        }
        XCTAssertTrue(automatic)
        XCTAssertEqual(store.reviewInboxEntries.filter { !$0.isReviewed }.map(\.documentID), [auto])
    }

    func testChangesAfterDirectEditAndMove() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "ChangesMove")
        let store = workspace.store
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: workspace.fixture.baseDir)
        }
        let id = workspace.sharedLibraryID
        let url = workspace.fixture.stateURL
        let handler = MCPLiveToolHandler(accessStore: MCPAccessStore(stateURL: url), reviewQueue: MCPReviewQueue(stateURL: url))
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: id, automaticReview: false))
        let doc = DocumentID(libraryID: id, relativePath: "note.md")
        let saved = try await handler.createDocument(.init(libraryID: id, path: doc.relativePath, content: "First", preview: false, meta: .init(agent: "Tidy")))
        let scanned = await rescanAndWaitForRevision(store: store, reviewStore: workspace.reviewStore, libraryID: id,
                                                     documentID: doc, expectedRevision: saved.resultingRevision)
        XCTAssertTrue(scanned)
        store.selectRecentlyChanged()
        let ready = await waitUntil { store.recentFeed.contains { $0.documentID == doc && $0.agentName == "Tidy" && $0.available } }
        XCTAssertTrue(ready)
        let row = try XCTUnwrap(store.recentFeed.first { $0.documentID == doc })
        XCTAssertFalse(store.canCompareChange(row))
        _ = try await workspace.reviewStore.markRead(documentID: doc, expectedRevision: saved.resultingRevision, sourceText: "First")
        let file = workspace.fixture.sharedRoot.appendingPathComponent(doc.relativePath)
        try Data("Second".utf8).write(to: file)
        _ = await store.changeMonitor.rescan(libraryID: id, forceFullHash: true)
        let changed = await waitUntil { store.recentFeed.contains { $0.documentID == doc && $0.agentName == nil && store.canCompareChange($0) } }
        XCTAssertTrue(changed)
        // The earlier edit still leads to the file, but only its current row offers a comparison.
        let earlier = try XCTUnwrap(store.recentFeed.first { $0.documentID == doc && $0.agentName == "Tidy" })
        XCTAssertTrue(earlier.superseded)
        XCTAssertFalse(store.canCompareChange(earlier))
        XCTAssertTrue(store.canOpenChange(earlier))
        store.showOnlyChangesSinceReading = true
        XCTAssertEqual(store.recentFeed.map(\.documentID), [doc])
        let direct = try XCTUnwrap(store.recentFeed.first)
        XCTAssertNil(direct.agentName)
        store.compareChange(direct)
        let compared = await waitUntil { store.isDocumentChangesPresented }
        XCTAssertTrue(compared)
        XCTAssertEqual(store.currentDocumentComparison?.priorText, "First")
        XCTAssertTrue(store.readerComparisonMatches(direct))
        var stale = direct
        stale.revision = saved.resultingRevision
        XCTAssertFalse(store.canCompareChange(stale), "An agent row never offers a later save’s comparison")
        // The reader keeps an earlier version until it reloads. Never attach that comparison to a newer row.
        let comparison = try XCTUnwrap(store.currentDocumentComparison)
        store.currentDocumentComparison = DocumentChangeComparisonContext(
            documentID: doc, title: comparison.title, relativePath: comparison.relativePath, format: comparison.format,
            priorRevision: comparison.priorRevision, currentRevision: "earlier", priorText: "First", currentText: "Between",
            priorCapturedAt: nil, unavailableReason: nil, detectedWhileOpen: false
        )
        XCTAssertTrue(store.canCompareCurrentDocumentChanges)
        XCTAssertFalse(store.readerComparisonMatches(direct))
        store.currentDocumentComparison = comparison
        store.showOnlyChangesSinceReading = false
        store.openRecentlyChangedItem(earlier)
        let reopened = await waitUntil { !store.isDocumentChangesPresented && store.currentDocumentID == doc && store.currentDocumentRevision != nil }
        XCTAssertTrue(reopened)
        XCTAssertNotEqual(store.currentDocumentRevision, saved.resultingRevision)
        try FileManager.default.moveItem(at: file, to: workspace.fixture.sharedRoot.appendingPathComponent("moved.md"))
        _ = await store.changeMonitor.rescan(libraryID: id, forceFullHash: true)
        let moved = await waitUntil {
            store.recentFeed.contains { $0.fileName == "moved.md" && $0.agentName == nil } &&
                store.recentFeed.filter { $0.documentID == doc }.count == 1
        }
        XCTAssertTrue(moved)
        let missing = try XCTUnwrap(store.recentFeed.first { $0.documentID == doc })
        XCTAssertEqual(missing.availability, .missing)
        XCTAssertFalse(store.canOpenChange(missing))
        XCTAssertFalse(store.canOpenChange(earlier))
        XCTAssertFalse(store.canCompareChange(missing))
    }

    func testCommandLineParity() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "CLIJourney")
        defer {
            workspace.store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: workspace.fixture.baseDir)
        }
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("NeonInkCLI")
        try await withEmbeddedService(for: workspace.store) { _, client, token in
            let port = try XCTUnwrap(client.endpoint.port)
            func cli(_ args: [String], input: String = "", status: Int32 = 0) async throws -> [String: Any] {
                let (code, stdout, stderr) = try await Task.detached {
                    let process = Process()
                    process.executableURL = binary
                    process.arguments = args + ["--json"]
                    process.environment = ["NEON_INK_MCP_PORT": String(port), "NEON_INK_MCP_TOKEN": token]
                    let output = Pipe(), errors = Pipe(), stdin = Pipe()
                    process.standardOutput = output
                    process.standardError = errors
                    process.standardInput = stdin
                    // waitUntilExit can wait on the wrong run loop after an async pipe read.
                    let (exits, completion) = AsyncStream<Int32>.makeStream()
                    process.terminationHandler = { task in
                        completion.yield(task.terminationStatus)
                        completion.finish()
                    }
                    try process.run()
                    try stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8))
                    try stdin.fileHandleForWriting.close()
                    // Drain both streams together so neither can fill its pipe and block the command.
                    let errorReader = errors.fileHandleForReading
                    async let errorData = errorReader.readDataToEndOfFile()
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    let status = await exits.first { _ in true }
                    return try await (XCTUnwrap(status), data, errorData)
                }.value
                let (data, other) = status == 0 ? (stdout, stderr) : (stderr, stdout)
                XCTAssertEqual(code, status, "\(args): \(String(decoding: data.prefix(300), as: UTF8.self))")
                XCTAssertTrue(other.isEmpty, "\(args) used the wrong stream: \(String(decoding: other.prefix(300), as: UTF8.self))")
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }

            let guide = try await cli(["skill"])
            XCTAssertTrue((guide["skill"] as? String)?.hasPrefix("---\nname: neonink\n") == true)
            XCTAssertTrue((guide["skill"] as? String)?.contains("neonink move") == true)
            XCTAssertFalse((guide["skill"] as? String)?.contains("neonink research") == true)
            XCTAssertTrue((guide["skill"] as? String)?.contains("neonink markdown") == true)
            let offline = try await cli(["markdown"])
            let live = try await cli(["call", "get_markdown_guide"])
            let markdown = try XCTUnwrap(offline["markdown"] as? String)
            XCTAssertEqual(markdown, live["markdown"] as? String)
            XCTAssertTrue(markdown.contains("![[demo.mp4|480]]"))
            let doctor = try await cli(["doctor"])
            XCTAssertEqual(doctor["missing_tools"] as? [String], [])
            XCTAssertEqual(doctor["shared_libraries"] as? Int, 1)
            let tools = try await cli(["tools"])
            let catalog = try XCTUnwrap(tools["tools"] as? [[String: Any]])
            XCTAssertEqual(Set(catalog.compactMap { $0["name"] as? String }), Set(MCPToolName.allCases.map(\.rawValue)))
            let schema = try await cli(["schema", "search"])
            XCTAssertEqual(schema["name"] as? String, "search")
            let generic = try await cli(["call", "search", "--stdin"], input: #"{"query":"migration"}"#)
            let everywhere = try XCTUnwrap(generic["matches"] as? [[String: Any]]).compactMap { $0["path"] as? String }
            XCTAssertTrue(everywhere.contains("index.md"), "An unfiltered search also finds notes outside plans")
            let library = workspace.sharedLibraryID.uuidString
            let doc = library + ":plans/migration.md"
            let outline = try await cli(["outline", "shared workspace:plans/migration.md"])
            let revision = try XCTUnwrap(outline["revision"] as? String)
            let sections = try XCTUnwrap(outline["sections"] as? [[String: Any]])
            let id = try XCTUnwrap(sections.first?["section_id"] as? String)
            for args in [
                ["libraries"], ["tags", "--library", library], ["metadata", doc],
                ["section", doc, "--id", id], ["backlinks", doc],
                ["comments", doc, "--include-resolved", "false", "--max-messages-per-thread", "2"]
            ] { _ = try await cli(args) }
            let listed = try await cli(["list", "--library", library, "--limit", "1", "--offset", "0"])
            XCTAssertEqual((listed["documents"] as? [[String: Any]])?.count, 1)
            XCTAssertGreaterThan(try XCTUnwrap(listed["total_count"] as? Int), 1)
            let excerpt = try await cli(["read", doc, "--max-bytes", "128"])
            XCTAssertEqual(excerpt["truncated"] as? Bool, true)
            XCTAssertLessThanOrEqual(try XCTUnwrap(excerpt["content"] as? String).utf8.count, 128)
            let filtered = try await cli(["search", "migration", "--path-prefix", "plans/"])
            let filteredPaths = try XCTUnwrap(filtered["matches"] as? [[String: Any]]).compactMap { $0["path"] as? String }
            XCTAssertEqual(Set(filteredPaths), ["plans/migration.md"])
            _ = try await cli(["read", "Private Vault:secret.md"], status: 66)
            _ = try await cli(["read", doc, "--apply"], status: 64)
            _ = try await cli(["section", doc, "--id", id, "--revision", revision], status: 64)
            _ = try await cli(["update", doc, "--section", id, "--revision", revision, "--stdin"], input: "# Migration\n", status: 64)
            _ = try await cli(["update", doc, "--section", id, "--stdin"], input: "# Migration\n")
            XCTAssertEqual(try String(contentsOf: workspace.fixture.planURL, encoding: .utf8), workspace.fixture.initialPlanText)
            for flag in ["--session-provider", "--session-id", "--session-url"] {
                _ = try await cli(["review", doc, "--revision", revision, flag, "test"], status: 64)
            }
            let create = ["create", library + ":cli.md", "--stdin", "--agent", "codex", "--title", "CLI plan", "--session-provider", "codex", "--session-id", library]
            let file = workspace.fixture.sharedRoot.appendingPathComponent("cli.md")
            _ = try await cli(create, input: "# CLI\n")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            let saved = try await cli(create + ["--apply"], input: "# CLI\n")
            XCTAssertEqual(saved["review_queued"] as? Bool, true)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "# CLI\n")
            _ = try await cli(["review", library + ":cli.md", "--revision", revision], status: 75)
            let current = try XCTUnwrap(saved["resulting_revision"] as? String)
            let createdID = DocumentID(libraryID: workspace.sharedLibraryID, relativePath: "cli.md")
            // The file scan can publish the document before the queued review request is applied.
            let submitted = await waitUntil {
                guard let state = await workspace.reviewStore.documentState(for: createdID) else { return false }
                return state.currentRevision == current && state.isPendingInInbox && state.submissionMetadata != nil
            }
            XCTAssertTrue(submitted, "The created revision never reached the Inbox.")
            let state = try await requireDocumentState(in: workspace.reviewStore, for: createdID)
            XCTAssertEqual(state.submissionMetadata?.title, "CLI plan")
            XCTAssertEqual(state.submissionMetadata?.agent, "codex")
            XCTAssertEqual(state.submissionMetadata?.session?.id.lowercased(), library.lowercased())
            _ = try await cli(["review", library + ":cli.md", "--revision", current])
            XCTAssertTrue(workspace.store.setMCPAccessLevel(.readWrite, for: workspace.sharedLibraryID, automaticReview: false))
            let report = library + ":reports/benchmark.html"
            let quiet = try await cli(["create", report, "--stdin", "--apply"], input: "<html>Original</html>")
            XCTAssertEqual(quiet["review_queued"] as? Bool, false)
            XCTAssertNil(quiet["review_warning"])
            let records = try AgentEditStore(stateURL: workspace.fixture.stateURL).records()
            XCTAssertEqual(records.map(\.path), ["cli.md", "reports/benchmark.html"])
            XCTAssertEqual(records.first?.metadata?.session?.id.lowercased(), library.lowercased())
            XCTAssertNil(records.last?.metadata)
            let metadata = try await cli(["metadata", report])
            let reportRevision = try XCTUnwrap(metadata["revision"] as? String)
            _ = try await cli(["replace", report, "--revision", reportRevision, "--stdin"], input: "<html>Preview</html>")
            _ = try await cli(["reply", doc, "--revision", revision, "--thread", UUID().uuidString, "--message", "Hello"], status: 66)
            let anchor = try XCTUnwrap(TextQuoteAnchor.capture(in: workspace.fixture.initialPlanText, range: NSRange(location: 2, length: 9), surface: .markdownSource, revision: revision))
            let thread = try await workspace.store.sharedCommentStore.startThread(documentID: DocumentID(libraryID: workspace.sharedLibraryID, relativePath: "plans/migration.md"), anchor: anchor, body: "Check rollout")
            let reply = try await cli(["reply", doc, "--revision", revision, "--thread", thread.id.uuidString, "--message=--help"])
            XCTAssertEqual((reply["reply"] as? [String: Any])?["body"] as? String, "--help")
            XCTAssertEqual((reply["thread"] as? [String: Any])?["thread_id"] as? String, thread.id.uuidString.lowercased())
            let update = ["update", doc, "--section", id, "--stdin", "--apply"]
            let replace = ["replace", report, "--revision", reportRevision, "--stdin", "--apply"]
            _ = try await cli(update, status: 64)
            _ = try await cli(replace, input: "  ", status: 64)
            let updated = try await cli(update, input: "# Revised migration\n")
            XCTAssertEqual(updated["applied"] as? Bool, true)
            XCTAssertEqual(updated["preview"] as? Bool, false)
            let updatedBytes = try Data(contentsOf: workspace.fixture.planURL)
            XCTAssertTrue(String(decoding: updatedBytes, as: UTF8.self).contains("# Revised migration"))
            XCTAssertEqual(updated["resulting_revision"] as? String, DocumentRevisionHasher.sha256Hex(data: updatedBytes))
            _ = try await cli(replace, input: "<html>Revised</html>")
            XCTAssertEqual(try String(contentsOf: workspace.fixture.reportURL, encoding: .utf8), "<html>Revised</html>")
            let archive = library + ":notes/archive.md"
            let archiveMetadata = try await cli(["metadata", archive])
            let archiveRevision = try XCTUnwrap(archiveMetadata["revision"] as? String)
            let move = ["move", archive, "--to", "plans/Old notes.md", "--revision", archiveRevision]
            _ = try await cli(move + ["--apply"], status: 64)
            let proposal = try await cli(move)
            XCTAssertEqual(proposal["preview"] as? Bool, true)
            XCTAssertEqual(proposal["applied"] as? Bool, false)
            let previewID = try XCTUnwrap(proposal["preview_id"] as? String)
            let moveResult = try await cli(move + ["--apply", "--preview-id", previewID])
            XCTAssertEqual(moveResult["applied"] as? Bool, true)
            XCTAssertEqual(moveResult["destination_path"] as? String, "plans/Old notes.md")
            let new = try await cli(["metadata", library + ":plans/Old notes.md"])
            XCTAssertEqual(new["revision"] as? String, archiveRevision)
            _ = try await cli(["metadata", archive], status: 66)
            _ = try await cli(["research", "test", "--library", library, "--objective", "test"], status: 64)
        }
    }

    /// Run the command from the copied example, with only the variables it forwards.
    func testHelperServesClientsWithOlderHandshakes() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "HelperJourney")
        defer {
            workspace.store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: workspace.fixture.baseDir)
        }
        let app = workspace.fixture.baseDir.appendingPathComponent("QA Apps/Neon Ink.app")
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        try FileManager.default.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("NeonInkCLI"), to: helper
        )
        XCTAssertEqual(CLIInstallation.helper(app: app), helper)
        XCTAssertTrue(workspace.store.setMCPAccessLevel(.readOnly, for: workspace.sharedLibraryID))
        try await withEmbeddedService(for: workspace.store) { _, client, token in
            let port = try XCTUnwrap(client.endpoint.port)
            let example = MCPClientConfiguration.stdio.snippet(port: port, helper: helper.path)
            let root = try JSONSerialization.jsonObject(with: Data(example.utf8)) as? [String: Any]
            let server = try XCTUnwrap((root?["mcpServers"] as? [String: Any])?["neonink"] as? [String: Any])
            let command = try XCTUnwrap(server["command"] as? String)
            let arguments = try XCTUnwrap(server["args"] as? [String])
            let library = workspace.sharedLibraryID.uuidString
            let requests = [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"older","version":"1"}}}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{"_meta":{"progressToken":0}}}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_libraries","arguments":{}}}"#,
                #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"create_document","arguments":{"library_id":"\#(library)","path":"blocked.md","content":"Blocked","preview":false}}}"#
            ]
            func send(_ requests: [String], command: String, arguments: [String], environment: [String: String]) async throws -> [[String: Any]] {
                let replies = try await Task.detached {
                    let process = Process(), input = Pipe(), output = Pipe()
                    process.executableURL = URL(fileURLWithPath: command)
                    process.arguments = arguments
                    process.environment = environment
                    process.standardInput = input
                    process.standardOutput = output
                    try process.run()
                    let watchdog = Task {
                        try await Task.sleep(for: .seconds(30))
                        process.terminate()
                    }
                    defer { watchdog.cancel() }
                    var replies: [String] = []
                    for request in requests {
                        try input.fileHandleForWriting.write(contentsOf: Data((request + "\n").utf8))
                        var line = Data()
                        while line.last != 10 {
                            let bytes = output.fileHandleForReading.availableData
                            if bytes.isEmpty { break }
                            line.append(bytes)
                        }
                        replies.append(String(decoding: line, as: UTF8.self))
                    }
                    try input.fileHandleForWriting.close()
                    process.waitUntilExit()
                    XCTAssertEqual(process.terminationStatus, 0)
                    return replies
                }.value
                return try replies.enumerated().map { index, line in
                    let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], line)
                    XCTAssertEqual(reply["id"] as? Int, index + 1, line)
                    XCTAssertNil(reply["error"], line)
                    return try XCTUnwrap(reply["result"] as? [String: Any], line)
                }
            }

            func payload(_ result: [String: Any]) throws -> [String: Any] {
                let text = try XCTUnwrap((result["content"] as? [[String: Any]])?.first?["text"] as? String)
                return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            }

            func checkConnector(command: String, arguments: [String], environment: [String: String]) async throws {
                let results = try await send(requests, command: command, arguments: arguments, environment: environment)
                guard results.count == 4 else { return XCTFail("Expected one reply for each request.") }
                XCTAssertEqual(results[0]["protocolVersion"] as? String, "2025-06-18")
                XCTAssertTrue((results[0]["instructions"] as? String)?.contains("get_markdown_guide") == true)
                let names = try XCTUnwrap(results[1]["tools"] as? [[String: Any]]).compactMap { $0["name"] as? String }
                XCTAssertEqual(names.count, LoopbackMCPClient.expectedToolNames.count)
                XCTAssertEqual(Set(names), LoopbackMCPClient.expectedToolNames)
                XCTAssertNotEqual(results[2]["isError"] as? Bool, true)
                let libraries = try XCTUnwrap(payload(results[2])["libraries"] as? [[String: Any]])
                XCTAssertEqual(libraries.map { $0["library_id"] as? String }, [library.lowercased()])
                XCTAssertEqual(libraries.map { $0["display_name"] as? String }, ["Shared Workspace"])
                XCTAssertTrue(names.contains("move_document"))
                XCTAssertFalse(names.contains("research_web"))
                XCTAssertEqual(results[3]["isError"] as? Bool, true)
                XCTAssertEqual(try (payload(results[3])["error"] as? [String: Any])?["code"] as? String, "write_access_required")
                XCTAssertFalse(FileManager.default.fileExists(atPath: workspace.fixture.sharedRoot.appendingPathComponent("blocked.md").path))
            }

            try await checkConnector(
                command: command, arguments: arguments,
                environment: ["NEON_INK_MCP_PORT": String(port), "NEON_INK_MCP_TOKEN": token]
            )
            // Grok Bot has separate Command and Arguments fields. Inject only a synthetic
            // credential so the test uses the same port as the form without touching Keychain.
            try await checkConnector(
                command: AgentSetupMethod.customConnector.payload(for: .grokBot, port: port, helper: helper.path),
                arguments: GrokBotConnector(port: port).arguments, environment: ["NEON_INK_MCP_TOKEN": token]
            )

            XCTAssertTrue(workspace.store.setMCPAccessLevel(.readWrite, for: workspace.sharedLibraryID))
            let source = workspace.fixture.sharedRoot.appendingPathComponent("notes/archive.md")
            let target = workspace.fixture.sharedRoot.appendingPathComponent("notes/renamed.md")
            let bytes = try Data(contentsOf: source)
            let revision = DocumentRevisionHasher.sha256Hex(data: bytes)
            func moveViaHelper(committing previewID: String? = nil) async throws -> [String: Any] {
                var args: [String: Any] = [
                    "library_id": library, "path": "notes/archive.md",
                    "destination_path": "notes/renamed.md", "expected_revision": revision
                ]
                if let previewID {
                    args["preview"] = false
                    args["preview_id"] = previewID
                }
                let rpc: [String: Any] = [
                    "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                    "params": ["name": "move_document", "arguments": args]
                ]
                let data = try JSONSerialization.data(withJSONObject: rpc)
                let reply = try await send(
                    [requests[0], String(decoding: data, as: UTF8.self)], command: command, arguments: arguments,
                    environment: ["NEON_INK_MCP_PORT": String(port), "NEON_INK_MCP_TOKEN": token]
                )
                let result = try XCTUnwrap(reply.last)
                XCTAssertNotEqual(result["isError"] as? Bool, true, String(describing: result))
                return try payload(result)
            }
            let preview = try await moveViaHelper()
            XCTAssertEqual(preview["applied"] as? Bool, false)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            let previewID = try XCTUnwrap(preview["preview_id"] as? String)
            let saved = try await moveViaHelper(committing: previewID)
            XCTAssertEqual(saved["applied"] as? Bool, true)
            XCTAssertEqual(try Data(contentsOf: target), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))

            if let codex = ProcessInfo.processInfo.environment["NEONINK_QA_CODEX"], !codex.isEmpty {
                let home = workspace.fixture.baseDir.appendingPathComponent("Codex Home")
                try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
                let config = MCPClientConfiguration.codex.snippet(port: port, helper: helper.path)
                try config.write(to: home.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)
                try await self.checkCodexTools(codex, home: home, token: token)
                try await self.checkCodexPlugin(codex, helper: helper, port: port, token: token, in: workspace.fixture.baseDir)
                // Reinstall the same version into both profiles while the old listener
                // is still bound. A stale plugin will send the new credential to the
                // first test server, which will reject it.
                try await self.withEmbeddedService(for: workspace.store) { _, next, replacement in
                    let newPort = try XCTUnwrap(next.endpoint.port)
                    XCTAssertNotEqual(newPort, port)
                    XCTAssertNotEqual(replacement, token)
                    try await self.checkCodexPlugin(codex, helper: helper, port: newPort, token: replacement, in: workspace.fixture.baseDir)
                }
            }
        }
    }

    /// Test both handoffs in isolated profiles. A test-only relay supplies the synthetic
    /// server credential without touching Keychain or putting it inside the package.
    private func checkCodexPlugin(_ codex: String, helper: URL, port: Int, token: String, in root: URL) async throws {
        let files = FileManager.default
        let relay = root.appendingPathComponent("relay")
        let credential = root.appendingPathComponent("test-credential")
        guard files.createFile(atPath: credential.path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else {
            return XCTFail("Couldn’t create the synthetic credential.")
        }
        defer { try? files.removeItem(at: credential) }
        func quote(_ url: URL) -> String { "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = """
        #!/bin/sh
        set -eu
        NEON_INK_MCP_TOKEN="$(/bin/cat \(quote(credential)))"
        test -n "$NEON_INK_MCP_TOKEN"
        export NEON_INK_MCP_TOKEN
        exec \(quote(helper)) "$@"
        """
        try script.write(to: relay, atomically: true, encoding: .utf8)
        let plugin = CodexPlugin(helper: relay, port: port)
        let project = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let icon = try XCTUnwrap(AgentHelper.pngIcon(project.appendingPathComponent("Sources/NeonInk/AppIcons/Neon.icns")))
        for desktop in [false, true] {
            let home = root.appendingPathComponent(desktop ? "Plugin App" : "Plugin CLI")
            let location = home.appendingPathComponent("Library/Application Support/NeonInk/Codex")
            try files.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
            let link = try plugin.prepare(in: location, version: "1.0.0", icon: icon) { _ in true }
            if desktop {
                let query = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
                let params = ["marketplacePath": query, "pluginName": link.lastPathComponent]
                let read = try await codexRequest(codex, home: home, method: "plugin/read", params: params)
                let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(read.utf8)) as? [String: Any])
                let details = try XCTUnwrap(reply["result"] as? [String: Any])
                let entry = try XCTUnwrap(details["plugin"] as? [String: Any])
                let summary = try XCTUnwrap(entry["summary"] as? [String: Any])
                let appearance = try XCTUnwrap(summary["interface"] as? [String: Any])
                XCTAssertEqual(appearance["displayName"] as? String, "Neon Ink")
                XCTAssertEqual(appearance["shortDescription"] as? String, AgentPluginCopy.codex.introduction)
                XCTAssertEqual(appearance["longDescription"] as? String, AgentPluginCopy.codex.description)
                XCTAssertEqual(appearance["defaultPrompt"] as? [String], CodexPlugin.starterPrompts)
                let result = try await codexRequest(codex, home: home, method: "plugin/install", params: params)
                XCTAssertTrue(result.contains("\"result\""), String(result.prefix(250)))
            } else {
                let bin = home.appendingPathComponent("bin")
                try files.createDirectory(at: bin, withIntermediateDirectories: true)
                let executable = bin.appendingPathComponent("codex")
                if !files.fileExists(atPath: executable.path) {
                    try files.createSymbolicLink(at: executable, withDestinationURL: URL(filePath: codex))
                }
                let install = Process()
                install.executableURL = URL(filePath: "/bin/sh")
                install.arguments = ["-c", CodexPlugin.command]
                install.currentDirectoryURL = home
                install.environment = ["HOME": home.path, "CODEX_HOME": home.path, "PATH": bin.path + ":/usr/bin:/bin"]
                try install.run()
                install.waitUntilExit()
                XCTAssertEqual(install.terminationStatus, 0)
            }
            try await checkCodexTools(codex, home: home)
        }
    }

    private func checkCodexTools(_ codex: String, home: URL, token: String? = nil) async throws {
        let status = try await codexRequest(codex, home: home, method: "mcpServerStatus/list", token: token)
        XCTAssertTrue(status.contains("\"toolsError\":null"), String(status.prefix(600)))
        for tool in MCPToolName.allCases { XCTAssertTrue(status.contains("\"\(tool.rawValue)\""), tool.rawValue) }
    }

    /// Opt-in local requests only. No login or model call.
    private func codexRequest(_ codex: String, home: URL, method: String, params: [String: String] = [:], token: String? = nil) async throws -> String {
        let request = try JSONSerialization.data(withJSONObject: ["id": 2, "method": method, "params": params])
        return try await Task.detached {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = URL(fileURLWithPath: codex)
            process.arguments = ["app-server"]
            process.currentDirectoryURL = home
            process.environment = ["HOME": home.path, "CODEX_HOME": home.path, "PATH": "/usr/bin:/bin"]
            if let token { process.environment?["NEON_INK_MCP_TOKEN"] = token }
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            let watchdog = Task {
                try await Task.sleep(for: .seconds(45))
                process.terminate()
            }
            defer {
                try? input.fileHandleForWriting.close()
                process.terminate()
                process.waitUntilExit()
                watchdog.cancel()
            }
            func send(_ text: String) throws { try input.fileHandleForWriting.write(contentsOf: Data((text + "\n").utf8)) }
            try send(#"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"qa","version":"1"},"capabilities":{"experimentalApi":true}}}"#)
            var buffer = Data()
            while true {
                let bytes = output.fileHandleForReading.availableData
                if bytes.isEmpty { return "" }
                buffer.append(bytes)
                while let end = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<end])
                    buffer = Data(buffer[buffer.index(after: end)...])
                    let id = (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["id"] as? Int
                    if id == 1 {
                        try send(#"{"method":"initialized"}"#)
                        try send(String(decoding: request, as: UTF8.self))
                    } else if id == 2 {
                        return String(decoding: line, as: UTF8.self)
                    }
                }
            }
        }.value
    }

    // MARK: - 1. Full Embedded HTTP Journey (Window Closed -> Live Reader Diff -> HTML Re-Review -> Quit & Relaunch)

    func testEmbeddedHTTPAppStoreReadyWhenJourney() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPEmbeddedHTTPJourney")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let privateSnapshotBefore = try privateVaultSnapshot(fixture)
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

        let documentsBeforeExclusion = try XCTUnwrap(store1.documentsByLibrary[sharedLibraryID])
        XCTAssertTrue(documentsBeforeExclusion.contains { $0.relativePath == "private-drafts/scratch.md" })

        // Configure custom exclusion on shared library and wait for rescan to exclude `private-drafts`.
        store1.updateLibraryExclusions(id: sharedLibraryID, exclusions: ["private-drafts"])
        await store1.lastMonitoringTask?.value
        let exclusionsApplied = await waitUntil {
            guard store1.scanningLibraryIDs.isEmpty else { return false }
            guard let documents = store1.documentsByLibrary[sharedLibraryID] else { return false }
            let paths = Set(documents.map(\.relativePath))
            return paths.isSuperset(of: ["plans/migration.md", "notes/archive.md"]) && !paths.contains("private-drafts/scratch.md")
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

        store1.toggleFavorite(archiveID)
        XCTAssertTrue(store1.isFavorite(archiveID))
        store1.saveImmediately()
        store1.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store1)
        XCTAssertEqual(store1.loadedDocument?.contentRevision, initialPlanRevision)
        let retainedR1 = await reviewStore1.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedR1?.revision, initialPlanRevision)
        XCTAssertEqual(retainedR1?.text, fixture.initialPlanText)

        // Grant explicit Read & Write access ONLY to Shared Workspace; keep Private Vault Off.
        XCTAssertTrue(store1.setMCPAccessLevel(.readWrite, for: sharedLibraryID, automaticReview: true))
        XCTAssertEqual(store1.mcpAccessLevel(for: privateLibraryID), .off)
        XCTAssertEqual(store1.mcpAccessLevel(for: sharedLibraryID), .readWrite)

        // Simulate user closing the reader window while Neon Ink stays running in the background.
        store1.clearActiveDocument()
        XCTAssertNil(store1.currentDocumentID)
        XCTAssertNil(store1.loadedDocument)

        // MARK: Phase 2 — Live embedded MCPHTTPService owned by AppStore while reader window is closed

        let (service1, client1, _) = try await startEmbeddedService(for: store1)
        let service1Port = try XCTUnwrap(client1.endpoint.port)
        let sharedIDString = sharedLibraryID.uuidString
        let privateIDString = privateLibraryID.uuidString
        let codexThreadID = "0195f2c0-7a4b-7c8d-9e0f-112233445566"
        let claudeSessionID = "9b1deb4d-3b7d-4bad-9bdd-2b0d7b3dcb6d"
        let htmlRev2: String

        do {
            // Bearer auth enforcement on embedded loopback endpoint.
            let unauth = try await client1.postRaw(method: "server/discover", includeDefaultAuth: false)
            XCTAssertEqual(unauth.statusCode, 401)
            let wrongAuth = try await client1.postRaw(
                method: "server/discover",
                authorization: "Bearer \(LoopbackMCPClient.makeBearerToken())"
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
            let localEntries = try XCTUnwrap(listedDocs.payload["documents"]?.arrayValue)
            XCTAssertTrue(localEntries.allSatisfy { $0.objectValue?["availability"]?.stringValue == "local" })
            XCTAssertFalse(listedDocs.rawText.lowercased().contains("favorite"))

            let tags = try await client1.callTool("list_tags", arguments: ["prefix": .string("History/")])
            XCTAssertFalse(tags.isError)
            XCTAssertEqual(tags.payload["tags"]?.arrayValue?.first?.objectValue?["path"]?.stringValue, "history/archive")
            XCTAssertFalse(tags.rawText.contains("history/private"))
            let deniedTags = try await client1.callTool("list_tags", arguments: ["library_id": .string(privateIDString)])
            XCTAssertEqual(deniedTags.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
            XCTAssertFalse(deniedTags.rawText.contains(fixture.privateRoot.path))
            for folder in ["notes", "plans"] {
                let filtered = try await client1.callTool("search", arguments: [
                    "query": .string("tag:history baseline"), "path_prefix": .string(folder)
                ])
                XCTAssertFalse(filtered.isError)
                XCTAssertEqual(filtered.payload["matches"]?.arrayValue?.count, folder == "notes" ? 1 : 0)
                if folder == "notes" {
                    let match = try XCTUnwrap(filtered.payload["matches"]?.arrayValue?.first?.objectValue)
                    let metadata = try await client1.callTool("get_metadata", arguments: [
                        "library_id": try XCTUnwrap(match["library_id"]),
                        "path": try XCTUnwrap(match["path"])
                    ])
                    XCTAssertFalse(metadata.isError)
                    XCTAssertEqual(metadata.payload["tags"]?.arrayValue, [.string("history/archive")])
                    XCTAssertEqual(metadata.payload["revision"], match["revision"])
                    XCTAssertEqual(metadata.payload["availability"]?.stringValue, "local")
                    XCTAssertEqual(metadata.payload["title"]?.stringValue, "Archive Note")
                    XCTAssertFalse(metadata.rawText.contains("Existing baseline document"))
                    XCTAssertFalse(metadata.rawText.contains(fixture.sharedRoot.path))
                    XCTAssertFalse(metadata.rawText.lowercased().contains("favorite"))
                    store1.toggleFavorite(archiveID)
                    XCTAssertFalse(store1.isFavorite(archiveID))
                    store1.saveImmediately()
                    let unstarred = try await client1.callTool("get_metadata", arguments: [
                        "library_id": .string(sharedIDString), "path": .string(archiveID.relativePath)
                    ])
                    XCTAssertEqual(metadata.payload, unstarred.payload)
                    let relisted = try await client1.callTool("list_documents", arguments: ["library_id": .string(sharedIDString)])
                    XCTAssertEqual(listedDocs.payload, relisted.payload)
                    let sameTags = try await client1.callTool("list_tags", arguments: ["prefix": .string("History/")])
                    XCTAssertEqual(tags.payload, sameTags.payload)
                    let sameSearch = try await client1.callTool("search", arguments: [
                        "query": .string("tag:history baseline"), "path_prefix": .string(folder)
                    ])
                    XCTAssertEqual(filtered.payload, sameSearch.payload)
                }
            }

            // Collections stay on this Mac, even when their notes are shared.
            let collection = SavedSearch(name: "Quiet Harbor", query: "tag:lanternfish")
            try store1.saveCollection(collection)
            let hits = try await client1.callTool("search", arguments: ["query": .string("tag:history baseline")])
            XCTAssertFalse(hits.isError)
            XCTAssertEqual(hits.payload["matches"]?.arrayValue?.compactMap { $0.objectValue?["path"]?.stringValue }, ["notes/archive.md"])
            let shared = try await client1.callTool("list_libraries")
            XCTAssertFalse(shared.isError)
            XCTAssertEqual(shared.payload["libraries"]?.arrayValue?.count, 1)
            for response in [hits, shared] {
                XCTAssertFalse(response.rawText.localizedCaseInsensitiveContains(collection.name))
                XCTAssertFalse(response.rawText.contains("lanternfish"))
            }
            try store1.removeCollection(collection.id)

            let backlinks = try await client1.callTool("get_backlinks", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md")
            ])
            XCTAssertFalse(backlinks.isError)
            let backlinkSources = try XCTUnwrap(backlinks.payload["backlinks"]?.arrayValue)
                .compactMap { $0.objectValue?["source_path"]?.stringValue }
            XCTAssertEqual(backlinkSources, ["index.md"])
            XCTAssertEqual(backlinks.payload["target_revision"]?.stringValue, DocumentRevisionHasher.sha256Hex(data: Data(fixture.initialPlanText.utf8)))
            XCTAssertEqual(backlinks.payload["incomplete"]?.boolValue, false)
            let entry = try XCTUnwrap(backlinks.payload["backlinks"]?.arrayValue?.first?.objectValue)
            let sourceBytes = try Data(contentsOf: fixture.sharedRoot.appendingPathComponent("index.md"))
            XCTAssertEqual(entry["source_revision"]?.stringValue, DocumentRevisionHasher.sha256Hex(data: sourceBytes))
            XCTAssertEqual(entry["link_text"]?.stringValue, "plans/migration.md")
            let references = try XCTUnwrap(entry["references"]?.arrayValue)
            XCTAssertEqual(references.count, 2)
            XCTAssertEqual(references.last?.objectValue?["line"]?.intValue, 4)
            XCTAssertEqual(references.last?.objectValue?["fragment"]?.stringValue, "Phase 1")
            XCTAssertEqual(references.last?.objectValue?["raw_href"]?.stringValue, "[[migration#Phase 1|Start]]")

            let indexID = DocumentID(libraryID: sharedLibraryID, relativePath: "index.md")
            store1.toggleFavorite(indexID)
            XCTAssertTrue(store1.isFavorite(indexID))
            store1.saveImmediately()
            let starredSource = try await client1.callTool("get_backlinks", arguments: [
                "library_id": .string(sharedIDString), "path": .string(planID.relativePath)
            ])
            XCTAssertEqual(backlinks.payload, starredSource.payload)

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
                "section_id": .string(phase2RolloutID)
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
                "section_id": .string(phase2RolloutID),
                "content": .string(replacementSection),
                "meta": makeMetaPayload(title: "Preview only", agent: "Codex")
            ])
            XCTAssertFalse(previewUpdate.isError)
            XCTAssertEqual(previewUpdate.payload["preview"]?.boolValue, true)
            XCTAssertEqual(previewUpdate.payload["applied"]?.boolValue, false)
            XCTAssertTrue((previewUpdate.payload["diff"]?.stringValue ?? "").contains("+Second rollout updated"))
            XCTAssertEqual(try Data(contentsOf: fixture.planURL), initialPlanBytes)
            XCTAssertTrue(store1.reviewInboxEntries.isEmpty)

            let commitUpdate = try await client1.callTool("update_section", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/migration.md"),
                "section_id": .string(phase2RolloutID),
                "content": .string(replacementSection),
                "preview": .bool(false),
                "meta": makeMetaPayload(
                    title: "Phase 2 rollback verification",
                    agent: "Codex",
                    message: "Added automated rollback verification steps to Phase 2.",
                    sessionProvider: "codex",
                    sessionID: codexThreadID
                )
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
                "section_id": .string(phase2RolloutID),
                "content": .string("### Rollout\n\nStale overwrite must be rejected.\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(staleSectionUpdate.isError)
            XCTAssertEqual(staleSectionUpdate.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
            XCTAssertEqual(staleSectionUpdate.payload["error"]?.objectValue?["current_revision"]?.stringValue, planRev2)
            XCTAssertEqual(try Data(contentsOf: fixture.planURL), updatedPlanBytes)

            // 3. Create & submit standalone HTML report (default preview -> commit -> duplicate conflict -> explicit request_review enrichment)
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

            let reportV1Meta = makeMetaPayload(
                title: "Benchmark v1 report",
                agent: "Claude Code",
                message: "Initial latency benchmark before query tuning.",
                sessionProvider: "claude-code",
                sessionID: claudeSessionID
            )
            let reviewV1 = try await client1.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "meta": reportV1Meta
            ])
            XCTAssertFalse(reviewV1.isError)
            XCTAssertEqual(reviewV1.payload["status"]?.stringValue, "pending")
            XCTAssertEqual(reviewV1.payload["format"]?.stringValue, "html")

            let reviewV1Dup = try await client1.callTool("request_review", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev1),
                "meta": reportV1Meta
            ])
            XCTAssertFalse(reviewV1Dup.isError)
            XCTAssertEqual(reviewV1Dup.payload["created"]?.boolValue, false)

            // MARK: Phase 3 — Live AppStore reconciles edits while reader window was closed -> reopen & review

            let inboxSettled = await waitUntil {
                guard store1.reviewInboxEntries.count == 2,
                      let planRow = store1.reviewInboxEntries.first(where: { $0.documentID == planID }),
                      let reportRow = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }),
                      let planState = await reviewStore1.documentState(for: planID),
                      let reportState = await reviewStore1.documentState(for: reportID) else {
                    return false
                }
                return planRow.isUnread && planRow.needsReview && !planRow.isReviewRequested
                    && planState.isAutomaticSubmission && !planState.isCurrentRevisionReviewRequested
                    && reportRow.isUnread && reportRow.needsReview && reportRow.isReviewRequested
                    && reportState.isCurrentRevisionReviewRequested && !reportState.isAutomaticSubmission
                    && reportState.submissionMetadata?.title == "Benchmark v1 report"
            }
            XCTAssertTrue(inboxSettled, "Live AppStore must surface the auto-submitted Markdown edit and explicitly enriched HTML report in the inbox.")

            XCTAssertFalse(store1.reviewInboxEntries.contains { $0.documentID == archiveID })
            XCTAssertFalse(store1.reviewInboxEntries.contains { $0.documentID == secretID })

            let planRow = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == planID })
            XCTAssertEqual(planRow.format, .markdown)
            XCTAssertFalse(planRow.isReviewRequested)

            let planStateBeforeOpen = try await requireDocumentState(in: reviewStore1, for: planID)
            XCTAssertTrue(planStateBeforeOpen.isAutomaticSubmission)
            XCTAssertFalse(planStateBeforeOpen.isCurrentRevisionReviewRequested)
            XCTAssertFalse(planStateBeforeOpen.isModifiedSinceSubmission)
            assertSubmissionMetadata(
                planStateBeforeOpen.submissionMetadata,
                title: "Phase 2 rollback verification",
                agent: "Codex",
                message: "Added automated rollback verification steps to Phase 2.",
                sessionProvider: "codex",
                sessionID: codexThreadID
            )

            let reportRow = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == reportID })
            XCTAssertEqual(reportRow.format, .html)
            XCTAssertTrue(reportRow.isReviewRequested)

            let reportStateBeforeOpen = try await requireDocumentState(in: reviewStore1, for: reportID)
            XCTAssertTrue(reportStateBeforeOpen.isCurrentRevisionReviewRequested)
            XCTAssertFalse(reportStateBeforeOpen.isAutomaticSubmission)
            XCTAssertFalse(reportStateBeforeOpen.isModifiedSinceSubmission)
            assertSubmissionMetadata(
                reportStateBeforeOpen.submissionMetadata,
                title: "Benchmark v1 report",
                agent: "Claude Code",
                message: "Initial latency benchmark before query tuning.",
                sessionProvider: "claude-code",
                sessionID: claudeSessionID
            )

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
            XCTAssertEqual(planStateAfterUserOpen?.isAutomaticSubmission, true)
            XCTAssertEqual(planStateAfterUserOpen?.isCurrentRevisionReviewRequested, false)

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

            // MARK: Phase 4 — Update reviewed HTML report over live embedded HTTP service -> auto-submits fresh without old attribution, then enriches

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

            // Wait for automatic submission of v2 and verify it does NOT inherit v1's Claude Code attribution.
            let v2AutoSubmitted = await waitUntil {
                guard let state = await reviewStore1.documentState(for: reportID),
                      let row = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                    return false
                }
                return state.currentRevision == htmlRev2
                    && state.status == .unread
                    && !state.isCurrentRevisionReviewed
                    && state.isAutomaticSubmission
                    && !state.isCurrentRevisionReviewRequested
                    && row.isUnread
                    && row.needsReview
                    && !row.isReviewRequested
            }
            XCTAssertTrue(v2AutoSubmitted, "Committed replace_report must automatically return the reviewed HTML report to pending.")
            let reportStateAfterAutoV2 = try await requireDocumentState(in: reviewStore1, for: reportID)
            XCTAssertNil(reportStateAfterAutoV2.submissionMetadata, "Newer committed revision must not inherit prior revision attribution.")
            XCTAssertFalse(reportStateAfterAutoV2.isModifiedSinceSubmission)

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
                "expected_revision": .string(htmlRev2),
                "meta": makeMetaPayload(
                    title: "Benchmark v2 report",
                    agent: "Codex",
                    message: "p99 reduced from 14ms to 8ms.",
                    sessionProvider: "codex",
                    sessionID: codexThreadID
                )
            ])
            XCTAssertFalse(reviewV2.isError)
            XCTAssertEqual(reviewV2.payload["status"]?.stringValue, "pending")

            let returnedToPending = await waitUntil {
                guard store1.reviewInboxEntries.count == 2,
                      let state = await reviewStore1.documentState(for: reportID),
                      let row = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                    return false
                }
                return state.currentRevision == htmlRev2
                    && state.status == .unread
                    && !state.isCurrentRevisionRead
                    && !state.isCurrentRevisionReviewed
                    && state.isCurrentRevisionReviewRequested
                    && !state.isAutomaticSubmission
                    && state.submissionMetadata?.title == "Benchmark v2 report"
                    && row.isUnread
                    && row.needsReview
                    && row.isReviewRequested
            }
            XCTAssertTrue(returnedToPending, "Explicit request_review must enrich auto-submitted HTML v2 without duplicating its inbox entry.")

            let reloadedV2 = await waitUntil {
                store1.loadedDocument?.contentRevision == htmlRev2
            }
            XCTAssertTrue(reloadedV2)
            await flushDocumentWork(store1)

            // Open HTML report reloaded to v2 without auto-marking read and preserves v1 -> v2 comparison.
            XCTAssertEqual(store1.loadedDocument?.contentRevision, htmlRev2)
            XCTAssertEqual(store1.currentDocumentComparison?.priorRevision, htmlRev1)
            XCTAssertEqual(store1.currentDocumentComparison?.currentRevision, htmlRev2)
            let reportStateBeforeQuit = try await requireDocumentState(in: reviewStore1, for: reportID)
            XCTAssertEqual(reportStateBeforeQuit.status, .unread)
            assertSubmissionMetadata(
                reportStateBeforeQuit.submissionMetadata,
                title: "Benchmark v2 report",
                agent: "Codex",
                message: "p99 reduced from 14ms to 8ms.",
                sessionProvider: "codex",
                sessionID: codexThreadID
            )

            // MARK: Phase 5 — Quit stops embedded HTTP service; relaunch preserves inbox, metadata, unread state, and grants

            client1.invalidate()
            await service1.stop()
            await shutdownAppStore(store1)
        } catch {
            client1.invalidate()
            await service1.stop()
            await shutdownAppStore(store1)
            throw error
        }

        XCTAssertEqual(loopbackConnectionError(port: service1Port), .ECONNREFUSED)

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
                && !reportState.isAutomaticSubmission
                && reportRow.isUnread
                && reportRow.needsReview
                && reportRow.isReviewRequested
        }
        XCTAssertTrue(relaunchedSettled, "Relaunched AppStore must preserve pending HTML v2 review state without auto-reading.")
        await flushDocumentWork(store2)

        XCTAssertEqual(store2.mcpAccessLevel(for: privateLibraryID), .off)
        XCTAssertEqual(store2.mcpAccessLevel(for: sharedLibraryID), .readWrite)

        let reportStateAfterRelaunch = try await requireDocumentState(in: reviewStore2, for: reportID)
        assertSubmissionMetadata(
            reportStateAfterRelaunch.submissionMetadata,
            title: "Benchmark v2 report",
            agent: "Codex",
            message: "p99 reduced from 14ms to 8ms.",
            sessionProvider: "codex",
            sessionID: codexThreadID
        )

        let planStateAfterRelaunch = try await requireDocumentState(in: reviewStore2, for: planID)
        XCTAssertEqual(planStateAfterRelaunch.status, .readPendingReview)
        XCTAssertTrue(planStateAfterRelaunch.isAutomaticSubmission)
        XCTAssertFalse(planStateAfterRelaunch.isCurrentRevisionReviewRequested)
        assertSubmissionMetadata(
            planStateAfterRelaunch.submissionMetadata,
            title: "Phase 2 rollback verification",
            agent: "Codex",
            message: "Added automated rollback verification steps to Phase 2.",
            sessionProvider: "codex",
            sessionID: codexThreadID
        )

        try await withEmbeddedService(for: store2) { _, client2, _ in
            let relaunchedLibs = try await client2.callTool("list_libraries")
            XCTAssertFalse(relaunchedLibs.isError)
            let ids = try XCTUnwrap(relaunchedLibs.payload["libraries"]?.arrayValue)
                .compactMap { $0.objectValue?["library_id"]?.stringValue }
            XCTAssertEqual(ids, [sharedIDString.lowercased()])
        }

        await shutdownAppStore(store2)
        store2ShutDown = true

        XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }

    // MARK: - 2. Live Permission Downgrade/Revoke & Relaunch HTML Re-Review After Mark Reviewed

    func testEmbeddedHTTPPermissionsRevokeAndRelaunchHTMLReReview() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPEmbeddedPermissionsAndRelaunch")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let privateSnapshotBefore = try privateVaultSnapshot(fixture)
        let htmlV1 = "<!doctype html><html><head><title>Bench v1</title></head><body><p>p99: 15ms</p></body></html>\n"
        let htmlV2 = "<!doctype html><html><head><title>Bench v2</title></head><body><p>p99: 7ms</p></body></html>\n"

        // Session 1: Set up libraries, create & review HTML v1, test live downgrade/revoke via AppStore, then quit.
        let sharedLibraryID: UUID
        let htmlRev1: String
        let session1Port: Int

        do {
            let (store1, reviewStore1, _, bootstrappedSharedID) = try await bootstrapBaselinedWorkspace(fixture: fixture)
            sharedLibraryID = bootstrappedSharedID

            let (service1, client1, _) = try await startEmbeddedService(for: store1)
            session1Port = try XCTUnwrap(client1.endpoint.port)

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
                XCTAssertEqual(requested.payload["status"]?.stringValue, "pending")

                let v1Surfaced = await waitUntil {
                    guard store1.reviewInboxEntries.count == 1,
                          let state = await reviewStore1.documentState(for: reportID),
                          let row = store1.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                        return false
                    }
                    return state.isCurrentRevisionReviewRequested
                        && !state.isAutomaticSubmission
                        && row.isUnread
                        && row.needsReview
                        && row.isReviewRequested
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
                XCTAssertTrue(store1.setMCPAccessLevel(.readWrite, for: sharedLibraryID, automaticReview: true))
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

        XCTAssertEqual(loopbackConnectionError(port: session1Port), .ECONNREFUSED)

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
                XCTAssertEqual(req.payload["status"]?.stringValue, "pending")

                let returnedToPending = await waitUntil {
                    guard store2.reviewInboxEntries.count == 1,
                          let state = await reviewStore2.documentState(for: reportID),
                          let row = store2.reviewInboxEntries.first(where: { $0.documentID == reportID }) else {
                        return false
                    }
                    return state.currentRevision == htmlRev2
                        && state.status == .unread
                        && !state.isCurrentRevisionReviewed
                        && state.isCurrentRevisionReviewRequested
                        && !state.isAutomaticSubmission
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
        XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }

    // MARK: - 3. Filesystem-Only Changes & Non-Mutating MCP Writes Stay Out of Inbox (Including Restart)

    func testFilesystemOnlyChangesAndNonMutatingMCPWritesStayOutOfInboxAcrossRestart() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPFilesystemAndNonMutating")
        let fixture = workspace.fixture
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let store1 = workspace.store
        let reviewStore1 = workspace.reviewStore
        let sharedLibraryID = workspace.sharedLibraryID
        let sharedIDString = sharedLibraryID.uuidString
        let privateSnapshotBefore = try privateVaultSnapshot(fixture)

        let archiveID = DocumentID(libraryID: sharedLibraryID, relativePath: "notes/archive.md")
        let personalNewMDID = DocumentID(libraryID: sharedLibraryID, relativePath: "notes/personal-new.md")
        let personalHTMLID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/personal-report.html")
        let planID = DocumentID(libraryID: sharedLibraryID, relativePath: "plans/migration.md")

        let personalNewMDText = "# Personal Note\n\nCreated directly on disk outside MCP.\n"
        let personalHTMLText = "<!doctype html><html><head><title>Personal</title></head><body><p>Local export</p></body></html>\n"
        let editedArchiveText = "# Archive Note\n\nEdited personally on disk after baseline.\n"

        let personalNewMDRev = DocumentRevisionHasher.sha256Hex(data: Data(personalNewMDText.utf8))
        let personalHTMLRev = DocumentRevisionHasher.sha256Hex(data: Data(personalHTMLText.utf8))
        let editedArchiveRev = DocumentRevisionHasher.sha256Hex(data: Data(editedArchiveText.utf8))
        let personalEditedPlanRev: String

        do {
            // 1. Direct filesystem creations (Markdown + HTML) and baseline edit never enter Inbox.
            _ = try writeUTF8(personalNewMDText, to: "notes/personal-new.md", in: fixture.sharedRoot)
            _ = try writeUTF8(personalHTMLText, to: "reports/personal-report.html", in: fixture.sharedRoot)
            _ = try writeUTF8(editedArchiveText, to: "notes/archive.md", in: fixture.sharedRoot)

            let personalMDReconciled = await rescanAndWaitForRevision(
                store: store1,
                reviewStore: reviewStore1,
                libraryID: sharedLibraryID,
                documentID: personalNewMDID,
                expectedRevision: personalNewMDRev
            )
            XCTAssertTrue(personalMDReconciled)

            let personalHTMLReconciled = await rescanAndWaitForRevision(
                store: store1,
                reviewStore: reviewStore1,
                libraryID: sharedLibraryID,
                documentID: personalHTMLID,
                expectedRevision: personalHTMLRev
            )
            XCTAssertTrue(personalHTMLReconciled)

            let archiveReconciled = await rescanAndWaitForRevision(
                store: store1,
                reviewStore: reviewStore1,
                libraryID: sharedLibraryID,
                documentID: archiveID,
                expectedRevision: editedArchiveRev
            )
            XCTAssertTrue(archiveReconciled)

            for docID in [personalNewMDID, personalHTMLID, archiveID] {
                let state = try await requireDocumentState(in: reviewStore1, for: docID)
                XCTAssertFalse(state.isPendingInInbox, "Filesystem-only change for \(docID.relativePath) must not enter Inbox.")
                XCTAssertFalse(state.isAutomaticSubmission)
                XCTAssertFalse(state.isCurrentRevisionReviewRequested)
                XCTAssertNil(state.submissionMetadata)
                XCTAssertFalse(store1.reviewInboxEntries.contains { $0.documentID == docID })
            }

            // 2. Submit a plan change via MCP, mark it reviewed, then edit it personally on disk -> must not re-enter Inbox.
            let initialPlanRev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: fixture.planURL))
            personalEditedPlanRev = try await withEmbeddedService(for: store1) { _, client, _ in
                let outline = try await client.callTool("get_outline", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/migration.md")
                ])
                XCTAssertFalse(outline.isError)
                let sections = try XCTUnwrap(outline.payload["sections"]?.arrayValue)
                let appendixSection = try XCTUnwrap(sections.first { $0.objectValue?["title"]?.stringValue == "Appendix" })
                let appendixID = try XCTUnwrap(appendixSection.objectValue?["section_id"]?.stringValue)

                let commit = try await client.callTool("update_section", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/migration.md"),
                    "section_id": .string(appendixID),
                    "content": .string("## Appendix\n\nAgent-revised appendix for review.\n"),
                    "preview": .bool(false)
                ])
                XCTAssertFalse(commit.isError)
                let agentPlanRev = try XCTUnwrap(commit.payload["resulting_revision"]?.stringValue)

                let surfaced = await waitUntil {
                    guard let state = await reviewStore1.documentState(for: planID),
                          let row = store1.reviewInboxEntries.first(where: { $0.documentID == planID }) else {
                        return false
                    }
                    return state.currentRevision == agentPlanRev
                        && state.isAutomaticSubmission
                        && !state.isCurrentRevisionReviewRequested
                        && row.needsReview
                }
                XCTAssertTrue(surfaced)

                let planRow = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == planID })
                store1.markInboxEntryReviewed(planRow)
                let markedReviewed = await waitUntil {
                    let state = await reviewStore1.documentState(for: planID)
                    return state?.status == .reviewed && state?.currentRevision == agentPlanRev
                }
                XCTAssertTrue(markedReviewed)

                // Personal filesystem edit on the reviewed file must NOT reopen or re-enter Inbox.
                let personalEditedPlanText = try String(contentsOf: fixture.planURL, encoding: .utf8)
                    + "\nPersonal follow-up note written directly on disk.\n"
                _ = try writeUTF8(personalEditedPlanText, to: "plans/migration.md", in: fixture.sharedRoot)
                let nextPersonalPlanRev = DocumentRevisionHasher.sha256Hex(data: Data(personalEditedPlanText.utf8))

                let personalEditSettled = await rescanAndWaitForRevision(
                    store: store1,
                    reviewStore: reviewStore1,
                    libraryID: sharedLibraryID,
                    documentID: planID,
                    expectedRevision: nextPersonalPlanRev
                )
                XCTAssertTrue(personalEditSettled)

                let stateAfterPersonalEdit = try await requireDocumentState(in: reviewStore1, for: planID)
                XCTAssertEqual(stateAfterPersonalEdit.currentRevision, nextPersonalPlanRev)
                XCTAssertFalse(stateAfterPersonalEdit.isPendingInInbox)
                XCTAssertFalse(stateAfterPersonalEdit.isUnreadInInbox)
                XCTAssertFalse(
                    store1.reviewInboxEntries.contains { $0.documentID == planID && $0.needsReview }
                )

                // 3. Preview, no-op, and conflict MCP writes (even with `meta`) must NOT enter Inbox.
                let previewCreate = try await client.callTool("create_document", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/preview-only.md"),
                    "content": .string("# Preview Only\n"),
                    "meta": makeMetaPayload(title: "Preview create", agent: "Codex")
                ])
                XCTAssertFalse(previewCreate.isError)
                XCTAssertEqual(previewCreate.payload["preview"]?.boolValue, true)
                XCTAssertEqual(previewCreate.payload["applied"]?.boolValue, false)
                XCTAssertFalse(FileManager.default.fileExists(
                    atPath: fixture.sharedRoot.appendingPathComponent("plans/preview-only.md").path
                ))

                let outlineAfterPersonal = try await client.callTool("get_outline", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/migration.md")
                ])
                XCTAssertFalse(outlineAfterPersonal.isError)
                XCTAssertEqual(outlineAfterPersonal.payload["revision"]?.stringValue, nextPersonalPlanRev)
                let freshSections = try XCTUnwrap(outlineAfterPersonal.payload["sections"]?.arrayValue)
                let freshAppendix = try XCTUnwrap(freshSections.first { $0.objectValue?["title"]?.stringValue == "Appendix" })
                let freshAppendixID = try XCTUnwrap(freshAppendix.objectValue?["section_id"]?.stringValue)

                let readAppendix = try await client.callTool("read_section", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/migration.md"),
                    "section_id": .string(freshAppendixID)
                ])
                XCTAssertFalse(readAppendix.isError)
                let exactAppendixContent = try XCTUnwrap(readAppendix.payload["content"]?.stringValue)

                let previewSection = try await client.callTool("update_section", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/migration.md"),
                    "section_id": .string(freshAppendixID),
                    "content": .string("## Appendix\n\nPreview edit only.\n"),
                    "meta": makeMetaPayload(title: "Preview section", agent: "Codex")
                ])
                XCTAssertFalse(previewSection.isError)
                XCTAssertEqual(previewSection.payload["preview"]?.boolValue, true)

                let noopSection = try await client.callTool("update_section", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/migration.md"),
                    "section_id": .string(freshAppendixID),
                    "content": .string(exactAppendixContent),
                    "preview": .bool(false),
                    "meta": makeMetaPayload(title: "No-op section", agent: "Codex")
                ])
                XCTAssertFalse(noopSection.isError)
                XCTAssertEqual(noopSection.payload["applied"]?.boolValue, true)
                XCTAssertEqual(noopSection.payload["resulting_revision"]?.stringValue, nextPersonalPlanRev)

                let conflictSection = try await client.callTool("update_section", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/migration.md"),
                    "section_id": .string(appendixID),
                    "content": .string("## Appendix\n\nStale conflict.\n"),
                    "preview": .bool(false),
                    "meta": makeMetaPayload(title: "Conflict section", agent: "Codex")
                ])
                XCTAssertTrue(conflictSection.isError)
                XCTAssertEqual(conflictSection.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")

                let previewReport = try await client.callTool("replace_report", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("reports/personal-report.html"),
                    "expected_revision": .string(personalHTMLRev),
                    "content": .string("<!doctype html><html><body>Preview</body></html>\n"),
                    "meta": makeMetaPayload(title: "Preview report", agent: "Claude Code")
                ])
                XCTAssertFalse(previewReport.isError)
                XCTAssertEqual(previewReport.payload["preview"]?.boolValue, true)

                let noopReport = try await client.callTool("replace_report", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("reports/personal-report.html"),
                    "expected_revision": .string(personalHTMLRev),
                    "content": .string(personalHTMLText),
                    "preview": .bool(false),
                    "meta": makeMetaPayload(title: "No-op report", agent: "Claude Code")
                ])
                XCTAssertFalse(noopReport.isError)
                XCTAssertEqual(noopReport.payload["applied"]?.boolValue, true)
                XCTAssertEqual(noopReport.payload["resulting_revision"]?.stringValue, personalHTMLRev)

                let conflictReport = try await client.callTool("replace_report", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("reports/personal-report.html"),
                    "expected_revision": .string(initialPlanRev),
                    "content": .string("<!doctype html><html><body>Conflict</body></html>\n"),
                    "preview": .bool(false),
                    "meta": makeMetaPayload(title: "Conflict report", agent: "Claude Code")
                ])
                XCTAssertTrue(conflictReport.isError)
                XCTAssertEqual(conflictReport.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")

                await store1.drainMCPReviewQueue()
                _ = await store1.changeMonitor.rescan(libraryID: sharedLibraryID, forceFullHash: true)
                await store1.refreshReviewInboxFromStore()
                XCTAssertTrue(try store1.mcpReviewQueue.pendingRequests(forLibraryID: sharedLibraryID).isEmpty)

                for docID in [personalNewMDID, personalHTMLID, archiveID, planID] {
                    let state = try await requireDocumentState(in: reviewStore1, for: docID)
                    XCTAssertFalse(state.isPendingInInbox, "Non-mutating MCP call must not surface \(docID.relativePath).")
                    XCTAssertFalse(state.isUnreadInInbox)
                    XCTAssertNotEqual(state.submissionMetadata?.title, "No-op section")
                    XCTAssertNotEqual(state.submissionMetadata?.title, "No-op report")
                    XCTAssertNotEqual(state.submissionMetadata?.title, "Conflict section")
                    XCTAssertNotEqual(state.submissionMetadata?.title, "Conflict report")
                    if docID != planID {
                        XCTAssertFalse(state.isAutomaticSubmission)
                        XCTAssertFalse(state.isCurrentRevisionReviewRequested)
                        XCTAssertNil(state.submissionMetadata)
                        XCTAssertFalse(store1.reviewInboxEntries.contains { $0.documentID == docID })
                    } else {
                        XCTAssertFalse(
                            store1.reviewInboxEntries.contains { $0.documentID == docID && $0.needsReview }
                        )
                    }
                }

                return nextPersonalPlanRev
            }

            await shutdownAppStore(store1)
        } catch {
            await shutdownAppStore(store1)
            throw error
        }

        // 4. Relaunch AppStore and confirm none of the filesystem or non-mutating changes appear in Inbox.
        let (store2, reviewStore2) = try makeAppStore(stateURL: fixture.stateURL)
        defer { store2.shutdownMonitoring() }

        store2.restoreOnLaunch()
        await store2.restoreOnLaunchTask?.value

        let relaunched = await waitUntil {
            guard store2.scanningLibraryIDs.isEmpty, !store2.isRefreshingReviewInbox else { return false }
            let planState = await reviewStore2.documentState(for: planID)
            let mdState = await reviewStore2.documentState(for: personalNewMDID)
            let htmlState = await reviewStore2.documentState(for: personalHTMLID)
            return planState?.currentRevision == personalEditedPlanRev
                && mdState?.currentRevision == personalNewMDRev
                && htmlState?.currentRevision == personalHTMLRev
        }
        XCTAssertTrue(relaunched)

        for docID in [personalNewMDID, personalHTMLID, archiveID, planID] {
            let state = try await requireDocumentState(in: reviewStore2, for: docID)
            XCTAssertFalse(state.isPendingInInbox, "Restart must not place \(docID.relativePath) into Inbox.")
            XCTAssertFalse(state.isUnreadInInbox)
            if docID != planID {
                XCTAssertFalse(state.isAutomaticSubmission)
                XCTAssertFalse(state.isCurrentRevisionReviewRequested)
                XCTAssertNil(state.submissionMetadata)
                XCTAssertFalse(store2.reviewInboxEntries.contains { $0.documentID == docID })
            } else {
                XCTAssertFalse(
                    store2.reviewInboxEntries.contains { $0.documentID == docID && $0.needsReview }
                )
            }
        }

        await shutdownAppStore(store2)
        XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }

    // MARK: - 4. Explicit request_review After On-Disk Edits, Dedup, Absent Metadata & Reviewed Guard

    func testExplicitRequestReviewAfterOnDiskEditsDedupAndReviewedGuard() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPExplicitOnDiskReview")
        let fixture = workspace.fixture
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let store1 = workspace.store
        let reviewStore1 = workspace.reviewStore
        let sharedLibraryID = workspace.sharedLibraryID
        let sharedIDString = sharedLibraryID.uuidString
        let privateSnapshotBefore = try privateVaultSnapshot(fixture)

        let diskDocID = DocumentID(libraryID: sharedLibraryID, relativePath: "plans/on-disk-draft.md")
        let diskHTMLID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/on-disk-report.html")
        let codexThreadID = "0195f2c0-7a4b-7c8d-9e0f-abcdef012345"

        let diskDocText = "# On-Disk Draft\n\nWritten directly to disk before explicit request_review.\n"
        let diskHTMLText = "<!doctype html><html><head><title>On-Disk HTML</title></head><body><p>Generated locally</p></body></html>\n"
        let diskDocRev = DocumentRevisionHasher.sha256Hex(data: Data(diskDocText.utf8))
        let diskHTMLRev = DocumentRevisionHasher.sha256Hex(data: Data(diskHTMLText.utf8))

        do {
            _ = try writeUTF8(diskDocText, to: "plans/on-disk-draft.md", in: fixture.sharedRoot)
            _ = try writeUTF8(diskHTMLText, to: "reports/on-disk-report.html", in: fixture.sharedRoot)

            // Wait for disk scan and verify neither enters Inbox before explicit request_review.
            let diskDocReconciled = await rescanAndWaitForRevision(
                store: store1,
                reviewStore: reviewStore1,
                libraryID: sharedLibraryID,
                documentID: diskDocID,
                expectedRevision: diskDocRev
            )
            XCTAssertTrue(diskDocReconciled)
            let diskHTMLReconciled = await rescanAndWaitForRevision(
                store: store1,
                reviewStore: reviewStore1,
                libraryID: sharedLibraryID,
                documentID: diskHTMLID,
                expectedRevision: diskHTMLRev
            )
            XCTAssertTrue(diskHTMLReconciled)
            XCTAssertTrue(store1.reviewInboxEntries.isEmpty)

            try await withEmbeddedService(for: store1) { _, client, _ in
                // 1. Explicit request_review with full Codex metadata on direct on-disk Markdown file.
                let firstReq = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/on-disk-draft.md"),
                    "expected_revision": .string(diskDocRev),
                    "meta": makeMetaPayload(
                        title: "Review on-disk draft",
                        agent: "Codex",
                        message: "Generated via local CLI tool and ready for inspection.",
                        sessionProvider: "codex",
                        sessionID: codexThreadID
                    )
                ])
                XCTAssertFalse(firstReq.isError)
                XCTAssertEqual(firstReq.payload["created"]?.boolValue, true)
                XCTAssertEqual(firstReq.payload["status"]?.stringValue, "pending")

                // Explicit-alone deduplication on identical revision returns created: false.
                let dupReq = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/on-disk-draft.md"),
                    "expected_revision": .string(diskDocRev)
                ])
                XCTAssertFalse(dupReq.isError)
                XCTAssertEqual(dupReq.payload["created"]?.boolValue, false)

                // 2. Explicit request_review with metadata completely absent on direct on-disk HTML report.
                let htmlReq = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("reports/on-disk-report.html"),
                    "expected_revision": .string(diskHTMLRev)
                ])
                XCTAssertFalse(htmlReq.isError)
                XCTAssertEqual(htmlReq.payload["created"]?.boolValue, true)
                XCTAssertEqual(htmlReq.payload["status"]?.stringValue, "pending")

                let htmlDupReq = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("reports/on-disk-report.html"),
                    "expected_revision": .string(diskHTMLRev)
                ])
                XCTAssertFalse(htmlDupReq.isError)
                XCTAssertEqual(htmlDupReq.payload["created"]?.boolValue, false)

                let surfaced = await waitUntil {
                    guard store1.reviewInboxEntries.count == 2,
                          let mdState = await reviewStore1.documentState(for: diskDocID),
                          let htmlState = await reviewStore1.documentState(for: diskHTMLID) else {
                        return false
                    }
                    return mdState.isCurrentRevisionReviewRequested && !mdState.isAutomaticSubmission
                        && htmlState.isCurrentRevisionReviewRequested && !htmlState.isAutomaticSubmission
                }
                XCTAssertTrue(surfaced)

                let mdState = try await requireDocumentState(in: reviewStore1, for: diskDocID)
                XCTAssertFalse(mdState.isModifiedSinceSubmission)
                assertSubmissionMetadata(
                    mdState.submissionMetadata,
                    title: "Review on-disk draft",
                    agent: "Codex",
                    message: "Generated via local CLI tool and ready for inspection.",
                    sessionProvider: "codex",
                    sessionID: codexThreadID
                )

                let htmlState = try await requireDocumentState(in: reviewStore1, for: diskHTMLID)
                XCTAssertNil(htmlState.submissionMetadata, "Absent metadata must remain nil.")
                XCTAssertFalse(htmlState.isModifiedSinceSubmission)

                // 3. Mark Markdown doc reviewed; duplicate or stale request_review must NOT reopen it.
                let mdRow = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == diskDocID })
                store1.markInboxEntryReviewed(mdRow)
                let mdReviewed = await waitUntil {
                    let state = await reviewStore1.documentState(for: diskDocID)
                    return state?.status == .reviewed && state?.isCurrentRevisionReviewed == true
                }
                XCTAssertTrue(mdReviewed)

                await store1.drainMCPReviewQueue()
                // A duplicate must not disclose whether the person marked this revision reviewed.
                let unchanged = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/on-disk-draft.md"),
                    "expected_revision": .string(diskDocRev)
                ])
                XCTAssertFalse(unchanged.isError)
                XCTAssertEqual(unchanged.payload, dupReq.payload)
                XCTAssertTrue(try store1.mcpReviewQueue.pendingRequests(forLibraryID: sharedLibraryID).isEmpty)

                let dupAfterReviewed = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/on-disk-draft.md"),
                    "expected_revision": .string(diskDocRev),
                    "meta": makeMetaPayload(title: "Attempted reopen", agent: "Codex")
                ])
                XCTAssertFalse(dupAfterReviewed.isError)

                let staleRev = String(repeating: "0", count: 64)
                let staleAfterReviewed = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/on-disk-draft.md"),
                    "expected_revision": .string(staleRev)
                ])
                XCTAssertTrue(staleAfterReviewed.isError)
                XCTAssertEqual(staleAfterReviewed.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
                XCTAssertEqual(staleAfterReviewed.payload["error"]?.objectValue?["current_revision"]?.stringValue, diskDocRev)

                await store1.drainMCPReviewQueue()
                await store1.refreshReviewInboxFromStore()
                XCTAssertTrue(try store1.mcpReviewQueue.pendingRequests(forLibraryID: sharedLibraryID).isEmpty)

                let mdStateAfterReopenAttempt = try await requireDocumentState(in: reviewStore1, for: diskDocID)
                XCTAssertEqual(mdStateAfterReopenAttempt.status, .reviewed)
                XCTAssertTrue(mdStateAfterReopenAttempt.isCurrentRevisionReviewed)
                XCTAssertFalse(mdStateAfterReopenAttempt.isPendingInInbox)
                let mdRowAfter = try XCTUnwrap(store1.reviewInboxEntries.first { $0.documentID == diskDocID })
                XCTAssertTrue(mdRowAfter.isReviewed)
                XCTAssertFalse(mdRowAfter.needsReview)
            }

            await shutdownAppStore(store1)
        } catch {
            await shutdownAppStore(store1)
            throw error
        }

        // 4. Relaunch confirms reviewed item stays reviewed and absent-metadata item stays pending.
        let (store2, reviewStore2) = try makeAppStore(stateURL: fixture.stateURL)
        defer { store2.shutdownMonitoring() }

        store2.restoreOnLaunch()
        await store2.restoreOnLaunchTask?.value

        let relaunched = await waitUntil {
            guard store2.scanningLibraryIDs.isEmpty,
                  let mdState = await reviewStore2.documentState(for: diskDocID),
                  let htmlState = await reviewStore2.documentState(for: diskHTMLID) else {
                return false
            }
            return mdState.status == .reviewed
                && !mdState.isPendingInInbox
                && htmlState.status == .unread
                && htmlState.isCurrentRevisionReviewRequested
                && !htmlState.isAutomaticSubmission
        }
        XCTAssertTrue(relaunched)

        let htmlStateAfterRelaunch = try await requireDocumentState(in: reviewStore2, for: diskHTMLID)
        XCTAssertNil(htmlStateAfterRelaunch.submissionMetadata)

        await shutdownAppStore(store2)
        XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }

    // MARK: - 5. Enrichment of Delivered Auto Entry, Personal Edit of Pending Entry, Restart & Attribution Reset

    func testSubmissionMetadataEnrichmentAttributionResetAndPersonalEditOfPendingEntry() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMetadataLifecycle")
        let fixture = workspace.fixture
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }

        let store1 = workspace.store
        let reviewStore1 = workspace.reviewStore
        let sharedLibraryID = workspace.sharedLibraryID
        let sharedIDString = sharedLibraryID.uuidString
        let privateSnapshotBefore = try privateVaultSnapshot(fixture)

        let rolloutID = DocumentID(libraryID: sharedLibraryID, relativePath: "plans/rollout-meta.md")
        let benchID = DocumentID(libraryID: sharedLibraryID, relativePath: "reports/claude-bench.html")
        let codexThreadID = "0195f2c0-7a4b-7c8d-9e0f-998877665544"
        let claudeSessionID = "550e8400-e29b-41d4-a716-446655440000"

        let rolloutInitialText = """
        # Rollout Checklist

        ## Canary

        Verify error budget before promoting traffic.

        """
        let claudeBenchV1 = "<!doctype html><html><head><title>Claude Bench v1</title></head><body><p>p95: 19ms</p></body></html>\n"
        let claudeBenchV2 = "<!doctype html><html><head><title>Claude Bench v2</title></head><body><p>p95: 11ms</p></body></html>\n"

        let personalRolloutRev: String
        let benchRev1: String

        do {
            (personalRolloutRev, benchRev1) = try await withEmbeddedService(for: store1) { _, client, _ in
                // 1. Auto-submit via create_document with partial Codex metadata and wait for DELIVERY first.
                let createdRollout = try await client.callTool("create_document", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/rollout-meta.md"),
                    "content": .string(rolloutInitialText),
                    "preview": .bool(false),
                    "meta": makeMetaPayload(
                        agent: "Codex",
                        sessionProvider: "codex",
                        sessionID: codexThreadID
                    )
                ])
                XCTAssertFalse(createdRollout.isError)
                let rolloutRev1 = try XCTUnwrap(createdRollout.payload["resulting_revision"]?.stringValue)

                let autoDelivered = await waitUntil {
                    guard store1.reviewInboxEntries.count == 1,
                          let state = await reviewStore1.documentState(for: rolloutID),
                          let row = store1.reviewInboxEntries.first(where: { $0.documentID == rolloutID }) else {
                        return false
                    }
                    return state.currentRevision == rolloutRev1
                        && state.isAutomaticSubmission
                        && !state.isCurrentRevisionReviewRequested
                        && !state.isModifiedSinceSubmission
                        && state.submissionMetadata?.agent == "Codex"
                        && row.needsReview
                        && !row.isReviewRequested
                }
                XCTAssertTrue(autoDelivered, "Committed create_document must auto-deliver to Inbox before explicit enrichment.")

                let deliveredAutoState = try await requireDocumentState(in: reviewStore1, for: rolloutID)
                assertSubmissionMetadata(
                    deliveredAutoState.submissionMetadata,
                    title: nil,
                    agent: "Codex",
                    message: nil,
                    sessionProvider: "codex",
                    sessionID: codexThreadID
                )

                // 2. Explicit request_review enriches the ALREADY DELIVERED auto entry for the same revision (no duplicate).
                let enrichReq = try await client.callTool("request_review", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("plans/rollout-meta.md"),
                    "expected_revision": .string(rolloutRev1),
                    "meta": makeMetaPayload(
                        title: "Rollout safety checks",
                        agent: "Codex",
                        message: "Added canary rollback gate and health checks.",
                        sessionProvider: "codex",
                        sessionID: codexThreadID
                    )
                ])
                XCTAssertFalse(enrichReq.isError)
                XCTAssertEqual(enrichReq.payload["status"]?.stringValue, "pending")

                let enriched = await waitUntil {
                    guard store1.reviewInboxEntries.count == 1,
                          let state = await reviewStore1.documentState(for: rolloutID),
                          let row = store1.reviewInboxEntries.first(where: { $0.documentID == rolloutID }) else {
                        return false
                    }
                    return state.currentRevision == rolloutRev1
                        && state.isCurrentRevisionReviewRequested
                        && !state.isAutomaticSubmission
                        && state.submissionMetadata?.title == "Rollout safety checks"
                        && row.isReviewRequested
                        && row.needsReview
                }
                XCTAssertTrue(enriched, "Explicit request_review must enrich the already-delivered auto entry without duplicating it.")

                let enrichedState = try await requireDocumentState(in: reviewStore1, for: rolloutID)
                XCTAssertFalse(enrichedState.isModifiedSinceSubmission)
                assertSubmissionMetadata(
                    enrichedState.submissionMetadata,
                    title: "Rollout safety checks",
                    agent: "Codex",
                    message: "Added canary rollback gate and health checks.",
                    sessionProvider: "codex",
                    sessionID: codexThreadID
                )

                // 3. Personal on-disk edit of the pending entry preserves original context and marks Modified since submission.
                let personalRolloutText = rolloutInitialText + "\nPersonal note: confirm paging escalation.\n"
                _ = try writeUTF8(personalRolloutText, to: "plans/rollout-meta.md", in: fixture.sharedRoot)
                let editedRolloutRev = DocumentRevisionHasher.sha256Hex(data: Data(personalRolloutText.utf8))

                let personalEditReconciled = await rescanAndWaitForRevision(
                    store: store1,
                    reviewStore: reviewStore1,
                    libraryID: sharedLibraryID,
                    documentID: rolloutID,
                    expectedRevision: editedRolloutRev
                )
                XCTAssertTrue(personalEditReconciled)

                let modifiedPendingState = try await requireDocumentState(in: reviewStore1, for: rolloutID)
                XCTAssertEqual(modifiedPendingState.currentRevision, editedRolloutRev)
                XCTAssertTrue(modifiedPendingState.isPendingInInbox)
                XCTAssertTrue(modifiedPendingState.isModifiedSinceSubmission)
                assertSubmissionMetadata(
                    modifiedPendingState.submissionMetadata,
                    title: "Rollout safety checks",
                    agent: "Codex",
                    message: "Added canary rollback gate and health checks.",
                    sessionProvider: "codex",
                    sessionID: codexThreadID
                )
                XCTAssertEqual(store1.reviewInboxEntries.filter { $0.documentID == rolloutID }.count, 1)
                XCTAssertEqual(store1.reviewInboxEntries.first { $0.documentID == rolloutID }?.needsReview, true)

                // 4. Auto-submit a Claude Code HTML report (UUID session id, no url) to test persistence & partial reset.
                let createdBench = try await client.callTool("create_document", arguments: [
                    "library_id": .string(sharedIDString),
                    "path": .string("reports/claude-bench.html"),
                    "content": .string(claudeBenchV1),
                    "preview": .bool(false),
                    "meta": makeMetaPayload(
                        title: "Claude bench v1",
                        agent: "Claude Code",
                        message: "Baseline throughput run.",
                        sessionProvider: "claude-code",
                        sessionID: claudeSessionID
                    )
                ])
                XCTAssertFalse(createdBench.isError)
                let revBench1 = try XCTUnwrap(createdBench.payload["resulting_revision"]?.stringValue)

                let benchSurfaced = await waitUntil {
                    guard store1.reviewInboxEntries.count == 2,
                          let state = await reviewStore1.documentState(for: benchID) else {
                        return false
                    }
                    return state.currentRevision == revBench1
                        && state.isAutomaticSubmission
                        && !state.isCurrentRevisionReviewRequested
                        && !state.isModifiedSinceSubmission
                        && state.submissionMetadata?.session?.id == claudeSessionID
                }
                XCTAssertTrue(benchSurfaced)

                return (editedRolloutRev, revBench1)
            }

            await shutdownAppStore(store1)
        } catch {
            await shutdownAppStore(store1)
            throw error
        }

        // 5. Relaunch AppStore -> verify metadata and Modified-since-submission persist across restart.
        let (store2, reviewStore2) = try makeAppStore(stateURL: fixture.stateURL)
        var store2ShutDown = false
        defer {
            if !store2ShutDown {
                store2.shutdownMonitoring()
            }
        }

        store2.restoreOnLaunch()
        await store2.restoreOnLaunchTask?.value

        let persisted = await waitUntil {
            guard store2.scanningLibraryIDs.isEmpty,
                  store2.reviewInboxEntries.count == 2,
                  let rolloutState = await reviewStore2.documentState(for: rolloutID),
                  let benchState = await reviewStore2.documentState(for: benchID) else {
                return false
            }
            return rolloutState.currentRevision == personalRolloutRev
                && rolloutState.isPendingInInbox
                && rolloutState.isModifiedSinceSubmission
                && benchState.currentRevision == benchRev1
                && benchState.isPendingInInbox
                && benchState.isAutomaticSubmission
                && !benchState.isModifiedSinceSubmission
        }
        XCTAssertTrue(persisted, "Persisted metadata and Modified-since-submission state must survive restart.")

        let persistedRollout = try await requireDocumentState(in: reviewStore2, for: rolloutID)
        assertSubmissionMetadata(
            persistedRollout.submissionMetadata,
            title: "Rollout safety checks",
            agent: "Codex",
            message: "Added canary rollback gate and health checks.",
            sessionProvider: "codex",
            sessionID: codexThreadID
        )

        let persistedBench = try await requireDocumentState(in: reviewStore2, for: benchID)
        XCTAssertTrue(persistedBench.isAutomaticSubmission)
        XCTAssertFalse(persistedBench.isCurrentRevisionReviewRequested)
        assertSubmissionMetadata(
            persistedBench.submissionMetadata,
            title: "Claude bench v1",
            agent: "Claude Code",
            message: "Baseline throughput run.",
            sessionProvider: "claude-code",
            sessionID: claudeSessionID
        )

        // 6. Newer committed revisions do NOT inherit previous attribution (neither when meta omitted nor when partial).
        try await withEmbeddedService(for: store2) { _, client, _ in
            let outline = try await client.callTool("get_outline", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/rollout-meta.md")
            ])
            XCTAssertFalse(outline.isError)
            let sections = try XCTUnwrap(outline.payload["sections"]?.arrayValue)
            let canarySection = try XCTUnwrap(sections.first { $0.objectValue?["title"]?.stringValue == "Canary" })
            let canaryID = try XCTUnwrap(canarySection.objectValue?["section_id"]?.stringValue)

            // Commit newer revision WITHOUT meta -> clears prior Codex attribution and clears isModifiedSinceSubmission.
            let commitNoMeta = try await client.callTool("update_section", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("plans/rollout-meta.md"),
                "section_id": .string(canaryID),
                "content": .string("## Canary\n\nVerify error budget and automated alert thresholds.\n"),
                "preview": .bool(false)
            ])
            XCTAssertFalse(commitNoMeta.isError)
            let rolloutRevNoMeta = try XCTUnwrap(commitNoMeta.payload["resulting_revision"]?.stringValue)

            let rolloutResetSettled = await waitUntil {
                guard let state = await reviewStore2.documentState(for: rolloutID) else { return false }
                return state.currentRevision == rolloutRevNoMeta
                    && state.isAutomaticSubmission
                    && !state.isCurrentRevisionReviewRequested
                    && !state.isModifiedSinceSubmission
            }
            XCTAssertTrue(rolloutResetSettled)

            let rolloutAfterNoMeta = try await requireDocumentState(in: reviewStore2, for: rolloutID)
            XCTAssertNil(
                rolloutAfterNoMeta.submissionMetadata,
                "Newer committed revision without meta must not inherit prior revision attribution."
            )

            // Commit newer HTML revision WITH partial meta (title only) -> omitted fields must be nil, not inherited.
            let commitPartialMeta = try await client.callTool("replace_report", arguments: [
                "library_id": .string(sharedIDString),
                "path": .string("reports/claude-bench.html"),
                "expected_revision": .string(benchRev1),
                "content": .string(claudeBenchV2),
                "preview": .bool(false),
                "meta": makeMetaPayload(title: "Bench v2 refresh")
            ])
            XCTAssertFalse(commitPartialMeta.isError)
            let benchRev2 = try XCTUnwrap(commitPartialMeta.payload["resulting_revision"]?.stringValue)

            let benchResetSettled = await waitUntil {
                guard let state = await reviewStore2.documentState(for: benchID) else { return false }
                return state.currentRevision == benchRev2
                    && state.isAutomaticSubmission
                    && !state.isCurrentRevisionReviewRequested
                    && !state.isModifiedSinceSubmission
                    && state.submissionMetadata?.title == "Bench v2 refresh"
            }
            XCTAssertTrue(benchResetSettled)

            let benchAfterPartialMeta = try await requireDocumentState(in: reviewStore2, for: benchID)
            assertSubmissionMetadata(
                benchAfterPartialMeta.submissionMetadata,
                title: "Bench v2 refresh",
                agent: nil,
                message: nil,
                sessionProvider: nil,
                sessionID: nil
            )
        }

        await shutdownAppStore(store2)
        store2ShutDown = true

        XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.privateRoot), privateSnapshotBefore)
        try assertNoMetadataLeaked(inside: [fixture.privateRoot, fixture.sharedRoot])
    }
}
