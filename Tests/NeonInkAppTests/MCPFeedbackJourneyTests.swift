import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkMCP
import XCTest

/// Deterministic end-to-end acceptance tests for M4 MCP shared feedback tools
/// (`get_comments` and `reply_to_comment`) over the real embedded loopback HTTP
/// server wired to `AppStore.makeMCPToolHandler()`, `SharedCommentStore(stateURL:)`,
/// and `PrivateNoteStore(stateURL:)`.
@MainActor
final class MCPFeedbackJourneyTests: XCTestCase {
    private static let expectedToolNames: Set<String> = [
        "list_libraries",
        "list_documents",
        "list_tags",
        "search",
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
    ]

    private struct WorkspaceFixture {
        let baseDir: URL
        let stateURL: URL
        let privateRoot: URL
        let readOnlyRoot: URL
        let readWriteRoot: URL
        let mdPlanURL: URL
        let htmlReportURL: URL
        let mdOtherURL: URL
        let roGuideURL: URL
        let roStatusURL: URL
        let privateSecretURL: URL
        let mdPlanText: String
        let htmlReportText: String
        let htmlReportVisibleText: String
        let mdOtherText: String
        let roGuideText: String
        let roStatusText: String
        let roStatusVisibleText: String
        let privateSecretText: String
    }

    // MARK: - Helpers

    private func makeFixture(prefix: String) throws -> WorkspaceFixture {
        let rawBaseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: rawBaseDir, withIntermediateDirectories: true)

        let baseDir = LibraryFileSystem.canonicalDirectoryURL(for: rawBaseDir)
        let appSupportDir = baseDir.appendingPathComponent("AppSupport", isDirectory: true)
        let privateRoot = baseDir.appendingPathComponent("PrivateVault", isDirectory: true)
        let readOnlyRoot = baseDir.appendingPathComponent("ReferenceDocs", isDirectory: true)
        let readWriteRoot = baseDir.appendingPathComponent("ProjectWorkspace", isDirectory: true)

        for dir in [appSupportDir, privateRoot, readOnlyRoot, readWriteRoot] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let canonicalAppSupport = LibraryFileSystem.canonicalDirectoryURL(for: appSupportDir)
        let canonicalPrivateRoot = LibraryFileSystem.canonicalDirectoryURL(for: privateRoot)
        let canonicalReadOnlyRoot = LibraryFileSystem.canonicalDirectoryURL(for: readOnlyRoot)
        let canonicalReadWriteRoot = LibraryFileSystem.canonicalDirectoryURL(for: readWriteRoot)
        let stateURL = canonicalAppSupport.appendingPathComponent("state.json", isDirectory: false)

        let privateSecretText = """
        # Private Vault

        PRIVATE_VAULT_PREFIX_701 Keep these personal thoughts off MCP. PRIVATE_VAULT_SUFFIX_702

        """
        let privateSecretURL = try writeUTF8(privateSecretText, to: "secret.md", in: canonicalPrivateRoot)

        let roGuideText = """
        # Operations Handbook

        RO_PREFIX_601 Verify staging checksums before cutover. RO_SUFFIX_602

        PRIVATE_RO_QUOTE_603 internal personal checklist.

        """
        let roGuideURL = try writeUTF8(roGuideText, to: "guide.md", in: canonicalReadOnlyRoot)

        let roStatusVisibleText = "RO_HTML_PREFIX_611 Service health nominal across all regions. RO_HTML_SUFFIX_612 PRIVATE_RO_HTML_QUOTE_613"
        let roStatusText = """
        <!doctype html>
        <html><head><title>Status</title></head><body><p>\(roStatusVisibleText)</p></body></html>

        """
        let roStatusURL = try writeUTF8(roStatusText, to: "status.html", in: canonicalReadOnlyRoot)

        let mdPlanText = """
        # Migration Plan

        ## Rollout

        PREFIX_MD_SECRET_901 Rollout uses staged blue-green cutover. SUFFIX_MD_SECRET_902

        PREFIX_MD_TIMEOUT_906 Confirm timeout budget before failover. SUFFIX_MD_TIMEOUT_907

        PRIVATE_MD_QUOTE_903 Personal scratch reminder about on-call rotation.

        PRIVATE_MD_HIGHLIGHT_905 Unshared highlight passage.

        """
        let mdPlanURL = try writeUTF8(mdPlanText, to: "plans/migration.md", in: canonicalReadWriteRoot)

        let htmlReportVisibleText = "PREFIX_HTML_SECRET_801 p99 latency rose to 18ms under write bursts. SUFFIX_HTML_SECRET_802 PRIVATE_HTML_QUOTE_803"
        let htmlReportText = """
        <!doctype html>
        <html><head><title>Benchmark Report</title></head><body><h1>Latency</h1><p>\(htmlReportVisibleText)</p></body></html>

        """
        let htmlReportURL = try writeUTF8(htmlReportText, to: "reports/benchmark.html", in: canonicalReadWriteRoot)

        let mdOtherText = """
        # Other Notes

        OTHER_DOC_PREFIX_501 Separate document comment target. OTHER_DOC_SUFFIX_502

        """
        let mdOtherURL = try writeUTF8(mdOtherText, to: "notes/other.md", in: canonicalReadWriteRoot)

        try fm.createSymbolicLink(
            at: canonicalReadWriteRoot.appendingPathComponent("escape-link.md", isDirectory: false),
            withDestinationURL: privateSecretURL
        )

        return WorkspaceFixture(
            baseDir: baseDir,
            stateURL: stateURL,
            privateRoot: canonicalPrivateRoot,
            readOnlyRoot: canonicalReadOnlyRoot,
            readWriteRoot: canonicalReadWriteRoot,
            mdPlanURL: mdPlanURL,
            htmlReportURL: htmlReportURL,
            mdOtherURL: mdOtherURL,
            roGuideURL: roGuideURL,
            roStatusURL: roStatusURL,
            privateSecretURL: privateSecretURL,
            mdPlanText: mdPlanText,
            htmlReportText: htmlReportText,
            htmlReportVisibleText: htmlReportVisibleText,
            mdOtherText: mdOtherText,
            roGuideText: roGuideText,
            roStatusText: roStatusText,
            roStatusVisibleText: roStatusVisibleText,
            privateSecretText: privateSecretText
        )
    }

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

    private func revisionHex(at url: URL) throws -> String {
        DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: url))
    }

    private func captureAnchor(
        in text: String,
        quote: String,
        surface: AnchorSurfaceKind,
        revision: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> TextQuoteAnchor {
        let nsRange = (text as NSString).range(of: quote)
        XCTAssertNotEqual(nsRange.location, NSNotFound, "Quote not found: \(quote)", file: file, line: line)
        return try XCTUnwrap(
            TextQuoteAnchor.capture(in: text, range: nsRange, surface: surface, revision: revision),
            "Failed to capture TextQuoteAnchor for quote: \(quote)",
            file: file,
            line: line
        )
    }

    private func bootstrapWorkspace(
        prefix: String
    ) async throws -> (
        fixture: WorkspaceFixture,
        store: AppStore,
        reviewStore: ReviewInboxStore,
        commentStore: SharedCommentStore,
        privateNoteStore: PrivateNoteStore,
        privateLibraryID: UUID,
        readOnlyLibraryID: UUID,
        readWriteLibraryID: UUID
    ) {
        let fixture = try makeFixture(prefix: prefix)
        let persistence = PersistenceStore(fileURL: fixture.stateURL)
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value

        let privateLib = try XCTUnwrap(store.addLibrary(url: fixture.privateRoot, customName: "Private Vault"))
        let readOnlyLib = try XCTUnwrap(store.addLibrary(url: fixture.readOnlyRoot, customName: "Reference Docs"))
        let readWriteLib = try XCTUnwrap(store.addLibrary(url: fixture.readWriteRoot, customName: "Project Workspace"))

        let baselined = await waitUntil {
            guard store.scanningLibraryIDs.isEmpty else { return false }
            let pState = await reviewStore.libraryState(for: privateLib.id)
            let roState = await reviewStore.libraryState(for: readOnlyLib.id)
            let rwState = await reviewStore.libraryState(for: readWriteLib.id)
            return pState?.isBaselined == true
                && roState?.isBaselined == true
                && rwState?.isBaselined == true
        }
        XCTAssertTrue(baselined, "Initial baselines must complete for all libraries.")

        XCTAssertEqual(store.mcpAccessLevel(for: privateLib.id), .off)
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: readOnlyLib.id))
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: readWriteLib.id))
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        return (
            fixture,
            store,
            reviewStore,
            SharedCommentStore(stateURL: fixture.stateURL),
            PrivateNoteStore(stateURL: fixture.stateURL),
            privateLib.id,
            readOnlyLib.id,
            readWriteLib.id
        )
    }

    private func shutdownAppStore(_ store: AppStore) async {
        store.saveImmediately()
        store.shutdownMonitoring()
        await store.changeMonitor.shutdown()
    }

    private func withEmbeddedService<T>(
        for store: AppStore,
        body: @MainActor (MCPHTTPService, LoopbackMCPClient) async throws -> T
    ) async throws -> T {
        let token = LoopbackMCPClient.makeBearerToken()
        let service = MCPHTTPService(handler: store.makeMCPToolHandler(), token: token)
        let port = try await service.start(port: 0)
        XCTAssertGreaterThan(port, 0)
        let client = LoopbackMCPClient(port: port, token: token)
        do {
            let result = try await body(service, client)
            client.invalidate()
            await service.stop()
            return result
        } catch {
            client.invalidate()
            await service.stop()
            throw error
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

    private func assertStrictAnchorKeys(
        _ anchorObject: [String: MCPJSONValue],
        expectedQuote: String,
        expectedRevision: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            Set(anchorObject.keys),
            ["quote", "anchored_revision"],
            "Wire anchor must expose only quote and anchored_revision (never prefix, suffix, surface, or range).",
            file: file,
            line: line
        )
        XCTAssertEqual(anchorObject["quote"]?.stringValue, expectedQuote, file: file, line: line)
        XCTAssertEqual(anchorObject["anchored_revision"]?.stringValue, expectedRevision, file: file, line: line)
    }

    private func assertNoForbiddenTokens(
        in rawText: String,
        forbidden: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for token in forbidden {
            XCTAssertFalse(
                rawText.contains(token),
                "Response leaked forbidden content '\(token)': \(rawText)",
                file: file,
                line: line
            )
        }
    }

    private func assertNoMetadataLeaked(
        inside roots: [URL],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let forbiddenTopLevel = ["MCP", "Review", "Annotations", "RevisionReview", "state.json", "search.sqlite"]
        for root in roots {
            let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
            for name in forbiddenTopLevel {
                XCTAssertFalse(entries.contains(name), "Metadata '\(name)' leaked into \(root.path)", file: file, line: line)
            }
            let enumerator = FileManager.default.enumerator(atPath: root.path)
            while let relPath = enumerator?.nextObject() as? String {
                let leaf = (relPath as NSString).lastPathComponent
                XCTAssertFalse(
                    leaf.hasPrefix(".neonink-tmp-"),
                    "Temporary file leaked into \(root.path): \(relPath)",
                    file: file,
                    line: line
                )
            }
        }
    }

    // MARK: - 1. Markdown & HTML Workflow, Privacy Boundaries, Attribution & No Inbox/Resolution/Approval

    func testEmbeddedHTTPFeedbackMarkdownAndHTMLWorkflowAndPrivacyBoundaries() async throws {
        let env = try await bootstrapWorkspace(prefix: "MCPFeedbackWorkflow")
        defer { try? FileManager.default.removeItem(at: env.fixture.baseDir) }

        do {
            let mdRev = try revisionHex(at: env.fixture.mdPlanURL)
            let htmlRev = try revisionHex(at: env.fixture.htmlReportURL)
            let otherRev = try revisionHex(at: env.fixture.mdOtherURL)
            let roGuideRev = try revisionHex(at: env.fixture.roGuideURL)
            let roStatusRev = try revisionHex(at: env.fixture.roStatusURL)
            let privateRev = try revisionHex(at: env.fixture.privateSecretURL)
            let privateBytesBefore = try Data(contentsOf: env.fixture.privateSecretURL)

            let planDocID = DocumentID(libraryID: env.readWriteLibraryID, relativePath: "plans/migration.md")
            let htmlDocID = DocumentID(libraryID: env.readWriteLibraryID, relativePath: "reports/benchmark.html")
            let otherDocID = DocumentID(libraryID: env.readWriteLibraryID, relativePath: "notes/other.md")
            let roGuideDocID = DocumentID(libraryID: env.readOnlyLibraryID, relativePath: "guide.md")
            let roStatusDocID = DocumentID(libraryID: env.readOnlyLibraryID, relativePath: "status.html")
            let privateDocID = DocumentID(libraryID: env.privateLibraryID, relativePath: "secret.md")

            let baseTime = Date(timeIntervalSince1970: 1_760_000_000)

            // Seed Markdown shared threads (one open, one resolved) + same-document private note & highlight.
            let mdOpenAnchor = try captureAnchor(
                in: env.fixture.mdPlanText,
                quote: "Rollout uses staged blue-green cutover.",
                surface: .renderedMarkdown,
                revision: mdRev
            )
            XCTAssertTrue(mdOpenAnchor.prefix.contains("PREFIX_MD_SECRET_901"))
            XCTAssertTrue(mdOpenAnchor.suffix.contains("SUFFIX_MD_SECRET_902"))

            let mdOpenThread = try await env.commentStore.startThread(
                documentID: planDocID,
                anchor: mdOpenAnchor,
                body: "How do we roll back if cutover stalls?",
                createdAt: baseTime
            )

            let mdResolvedAnchor = try captureAnchor(
                in: env.fixture.mdPlanText,
                quote: "Confirm timeout budget before failover.",
                surface: .renderedMarkdown,
                revision: mdRev
            )
            XCTAssertTrue(mdResolvedAnchor.prefix.contains("PREFIX_MD_TIMEOUT_906"))
            XCTAssertTrue(mdResolvedAnchor.suffix.contains("SUFFIX_MD_TIMEOUT_907"))

            let resolvedAt = baseTime.addingTimeInterval(60)
            let mdResolvedStarted = try await env.commentStore.startThread(
                documentID: planDocID,
                anchor: mdResolvedAnchor,
                body: "Confirm timeout budget is capped at 30s.",
                createdAt: baseTime.addingTimeInterval(10)
            )
            let mdResolvedThread = try await env.commentStore.resolveThread(
                documentID: planDocID,
                threadID: mdResolvedStarted.id,
                resolvedAt: resolvedAt
            )

            let mdPrivateNoteAnchor = try captureAnchor(
                in: env.fixture.mdPlanText,
                quote: "PRIVATE_MD_QUOTE_903",
                surface: .renderedMarkdown,
                revision: mdRev
            )
            let mdPrivateNote = try await env.privateNoteStore.createNote(
                documentID: planDocID,
                anchor: mdPrivateNoteAnchor,
                body: "PRIVATE_MD_NOTE_BODY_904",
                createdAt: baseTime
            )
            let mdPrivateHighlightAnchor = try captureAnchor(
                in: env.fixture.mdPlanText,
                quote: "PRIVATE_MD_HIGHLIGHT_905",
                surface: .renderedMarkdown,
                revision: mdRev
            )
            let mdPrivateHighlight = try await env.privateNoteStore.createNote(
                documentID: planDocID,
                anchor: mdPrivateHighlightAnchor,
                body: "",
                createdAt: baseTime
            )

            // Seed HTML shared thread + same-document private note.
            let htmlAnchor = try captureAnchor(
                in: env.fixture.htmlReportVisibleText,
                quote: "p99 latency rose to 18ms under write bursts.",
                surface: .htmlVisibleText,
                revision: htmlRev
            )
            XCTAssertTrue(htmlAnchor.prefix.contains("PREFIX_HTML_SECRET_801"))
            XCTAssertTrue(htmlAnchor.suffix.contains("SUFFIX_HTML_SECRET_802"))

            let htmlThread = try await env.commentStore.startThread(
                documentID: htmlDocID,
                anchor: htmlAnchor,
                body: "Compare against the pooled baseline.",
                createdAt: baseTime
            )
            let htmlPrivateNote = try await env.privateNoteStore.createNote(
                documentID: htmlDocID,
                anchor: try captureAnchor(
                    in: env.fixture.htmlReportVisibleText,
                    quote: "PRIVATE_HTML_QUOTE_803",
                    surface: .htmlVisibleText,
                    revision: htmlRev
                ),
                body: "PRIVATE_HTML_NOTE_BODY_804",
                createdAt: baseTime
            )

            // Seed unrelated document, read-only library (MD + HTML), and private library annotations.
            let otherThread = try await env.commentStore.startThread(
                documentID: otherDocID,
                anchor: try captureAnchor(
                    in: env.fixture.mdOtherText,
                    quote: "Separate document comment target.",
                    surface: .renderedMarkdown,
                    revision: otherRev
                ),
                body: "OTHER_DOC_THREAD_BODY_503",
                createdAt: baseTime
            )

            let roGuideThread = try await env.commentStore.startThread(
                documentID: roGuideDocID,
                anchor: try captureAnchor(
                    in: env.fixture.roGuideText,
                    quote: "Verify staging checksums before cutover.",
                    surface: .renderedMarkdown,
                    revision: roGuideRev
                ),
                body: "Please include the checksum verification command.",
                createdAt: baseTime
            )
            let roGuidePrivateNote = try await env.privateNoteStore.createNote(
                documentID: roGuideDocID,
                anchor: try captureAnchor(
                    in: env.fixture.roGuideText,
                    quote: "PRIVATE_RO_QUOTE_603",
                    surface: .renderedMarkdown,
                    revision: roGuideRev
                ),
                body: "PRIVATE_RO_NOTE_BODY_604",
                createdAt: baseTime
            )

            let roStatusThread = try await env.commentStore.startThread(
                documentID: roStatusDocID,
                anchor: try captureAnchor(
                    in: env.fixture.roStatusVisibleText,
                    quote: "Service health nominal across all regions.",
                    surface: .htmlVisibleText,
                    revision: roStatusRev
                ),
                body: "Break out latency per region.",
                createdAt: baseTime
            )
            let roStatusPrivateNote = try await env.privateNoteStore.createNote(
                documentID: roStatusDocID,
                anchor: try captureAnchor(
                    in: env.fixture.roStatusVisibleText,
                    quote: "PRIVATE_RO_HTML_QUOTE_613",
                    surface: .htmlVisibleText,
                    revision: roStatusRev
                ),
                body: "PRIVATE_RO_HTML_NOTE_BODY_614",
                createdAt: baseTime
            )

            let privateThread = try await env.commentStore.startThread(
                documentID: privateDocID,
                anchor: try captureAnchor(
                    in: env.fixture.privateSecretText,
                    quote: "Keep these personal thoughts off MCP.",
                    surface: .renderedMarkdown,
                    revision: privateRev
                ),
                body: "PRIVATE_VAULT_THREAD_BODY_703",
                createdAt: baseTime
            )

            let forbiddenForMarkdown = [
                "PREFIX_MD_SECRET_901",
                "SUFFIX_MD_SECRET_902",
                "PREFIX_MD_TIMEOUT_906",
                "SUFFIX_MD_TIMEOUT_907",
                "PRIVATE_MD_QUOTE_903",
                "PRIVATE_MD_NOTE_BODY_904",
                "PRIVATE_MD_HIGHLIGHT_905",
                mdPrivateNote.id.uuidString.lowercased(),
                mdPrivateHighlight.id.uuidString.lowercased(),
                "OTHER_DOC_THREAD_BODY_503",
                otherThread.id.uuidString.lowercased(),
                "PRIVATE_VAULT_THREAD_BODY_703",
                privateThread.id.uuidString.lowercased()
            ]
            let forbiddenForHTML = [
                "PREFIX_HTML_SECRET_801",
                "SUFFIX_HTML_SECRET_802",
                "PRIVATE_HTML_QUOTE_803",
                "PRIVATE_HTML_NOTE_BODY_804",
                htmlPrivateNote.id.uuidString.lowercased(),
                "PRIVATE_MD_NOTE_BODY_904",
                "PRIVATE_VAULT_THREAD_BODY_703"
            ]

            let rwIDString = env.readWriteLibraryID.uuidString
            let roIDString = env.readOnlyLibraryID.uuidString

            try await withEmbeddedService(for: env.store) { _, client in
                // 1. Discovery through AppStore's live handler exposes the expected tools (no resolve/approve tools).
                _ = try await client.discover()
                let listedTools = try await Set(client.listTools())
                XCTAssertEqual(listedTools, Self.expectedToolNames)
                XCTAssertEqual(listedTools.count, 14)

                // 2. Markdown get_comments on read_write returns only explicitly shared feedback (no prefix/suffix/private data).
                let mdComments = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md")
                ])
                XCTAssertFalse(mdComments.isError)
                XCTAssertEqual(mdComments.payload["library_id"]?.stringValue, rwIDString.lowercased())
                XCTAssertEqual(mdComments.payload["path"]?.stringValue, "plans/migration.md")
                XCTAssertEqual(mdComments.payload["format"]?.stringValue, "markdown")
                XCTAssertEqual(mdComments.payload["revision"]?.stringValue, mdRev)
                XCTAssertEqual(mdComments.payload["total_count"]?.intValue, 2)
                XCTAssertEqual(mdComments.payload["has_more"]?.boolValue, false)
                XCTAssertEqual(mdComments.payload["truncated"]?.boolValue, false)
                assertNoForbiddenTokens(in: mdComments.rawText, forbidden: forbiddenForMarkdown)

                let mdThreads = try XCTUnwrap(mdComments.payload["threads"]?.arrayValue)
                XCTAssertEqual(mdThreads.count, 2)
                let wireOpenThread = try XCTUnwrap(mdThreads[0].objectValue)
                XCTAssertEqual(wireOpenThread["thread_id"]?.stringValue, mdOpenThread.id.uuidString.lowercased())
                XCTAssertEqual(wireOpenThread["is_resolved"]?.boolValue, false)
                XCTAssertEqual(wireOpenThread["message_count"]?.intValue, 1)
                let openAnchorObj = try XCTUnwrap(wireOpenThread["anchor"]?.objectValue)
                assertStrictAnchorKeys(
                    openAnchorObj,
                    expectedQuote: "Rollout uses staged blue-green cutover.",
                    expectedRevision: mdRev
                )
                let openFirstMessage = try XCTUnwrap(wireOpenThread["messages"]?.arrayValue?.first?.objectValue)
                XCTAssertEqual(openFirstMessage["author"]?.stringValue, "human")
                XCTAssertEqual(openFirstMessage["body"]?.stringValue, "How do we roll back if cutover stalls?")

                let wireResolvedThread = try XCTUnwrap(mdThreads[1].objectValue)
                XCTAssertEqual(wireResolvedThread["thread_id"]?.stringValue, mdResolvedThread.id.uuidString.lowercased())
                XCTAssertEqual(wireResolvedThread["is_resolved"]?.boolValue, true)
                let resolvedAnchorObj = try XCTUnwrap(wireResolvedThread["anchor"]?.objectValue)
                assertStrictAnchorKeys(
                    resolvedAnchorObj,
                    expectedQuote: "Confirm timeout budget before failover.",
                    expectedRevision: mdRev
                )

                // include_resolved: false omits resolved threads.
                let mdUnresolvedOnly = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md"),
                    "include_resolved": .bool(false)
                ])
                XCTAssertFalse(mdUnresolvedOnly.isError)
                XCTAssertEqual(mdUnresolvedOnly.payload["total_count"]?.intValue, 1)
                let unresolvedIDs = try XCTUnwrap(mdUnresolvedOnly.payload["threads"]?.arrayValue)
                    .compactMap { $0.objectValue?["thread_id"]?.stringValue }
                XCTAssertEqual(unresolvedIDs, [mdOpenThread.id.uuidString.lowercased()])

                // 3. HTML get_comments on read_write returns only explicitly shared HTML feedback.
                let htmlComments = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("reports/benchmark.html")
                ])
                XCTAssertFalse(htmlComments.isError)
                XCTAssertEqual(htmlComments.payload["format"]?.stringValue, "html")
                XCTAssertEqual(htmlComments.payload["revision"]?.stringValue, htmlRev)
                XCTAssertEqual(htmlComments.payload["total_count"]?.intValue, 1)
                assertNoForbiddenTokens(in: htmlComments.rawText, forbidden: forbiddenForHTML)
                let wireHTMLThread = try XCTUnwrap(htmlComments.payload["threads"]?.arrayValue?.first?.objectValue)
                XCTAssertEqual(wireHTMLThread["thread_id"]?.stringValue, htmlThread.id.uuidString.lowercased())
                let wireHTMLAnchor = try XCTUnwrap(wireHTMLThread["anchor"]?.objectValue)
                assertStrictAnchorKeys(
                    wireHTMLAnchor,
                    expectedQuote: "p99 latency rose to 18ms under write bursts.",
                    expectedRevision: htmlRev
                )

                // 4. Read-only library can read shared feedback (Markdown + HTML) and cannot reply.
                let roMDComments = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(roIDString),
                    "path": .string("guide.md")
                ])
                XCTAssertFalse(roMDComments.isError)
                XCTAssertEqual(roMDComments.payload["total_count"]?.intValue, 1)
                assertNoForbiddenTokens(in: roMDComments.rawText, forbidden: [
                    "RO_PREFIX_601",
                    "RO_SUFFIX_602",
                    "PRIVATE_RO_QUOTE_603",
                    "PRIVATE_RO_NOTE_BODY_604",
                    roGuidePrivateNote.id.uuidString.lowercased()
                ])

                let roHTMLComments = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(roIDString),
                    "path": .string("status.html")
                ])
                XCTAssertFalse(roHTMLComments.isError)
                XCTAssertEqual(roHTMLComments.payload["format"]?.stringValue, "html")
                XCTAssertEqual(roHTMLComments.payload["total_count"]?.intValue, 1)
                assertNoForbiddenTokens(in: roHTMLComments.rawText, forbidden: [
                    "RO_HTML_PREFIX_611",
                    "RO_HTML_SUFFIX_612",
                    "PRIVATE_RO_HTML_QUOTE_613",
                    "PRIVATE_RO_HTML_NOTE_BODY_614",
                    roStatusPrivateNote.id.uuidString.lowercased()
                ])

                let roMDReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(roIDString),
                    "path": .string("guide.md"),
                    "expected_revision": .string(roGuideRev),
                    "thread_id": .string(roGuideThread.id.uuidString),
                    "body": .string("Read-only library must reject replies.")
                ])
                XCTAssertTrue(roMDReply.isError)
                XCTAssertEqual(roMDReply.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")

                let roHTMLReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(roIDString),
                    "path": .string("status.html"),
                    "expected_revision": .string(roStatusRev),
                    "thread_id": .string(roStatusThread.id.uuidString),
                    "body": .string("Read-only HTML report must reject replies.")
                ])
                XCTAssertTrue(roHTMLReply.isError)
                XCTAssertEqual(roHTMLReply.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")

                let storedROGuide = try await env.commentStore.thread(documentID: roGuideDocID, threadID: roGuideThread.id)
                let storedROStatus = try await env.commentStore.thread(documentID: roStatusDocID, threadID: roStatusThread.id)
                XCTAssertEqual(storedROGuide?.messages.count, 1)
                XCTAssertEqual(storedROStatus?.messages.count, 1)

                // 5. Write access replies on exact revision (Markdown + HTML) with agent attribution.
                let mdReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md"),
                    "expected_revision": .string(mdRev),
                    "thread_id": .string(mdOpenThread.id.uuidString),
                    "body": .string("Added a health-gated drain and automatic traffic revert step.")
                ])
                XCTAssertFalse(mdReply.isError)
                XCTAssertEqual(mdReply.payload["format"]?.stringValue, "markdown")
                XCTAssertEqual(mdReply.payload["revision"]?.stringValue, mdRev)
                XCTAssertEqual(mdReply.payload["reply"]?.objectValue?["author"]?.stringValue, "agent")
                XCTAssertEqual(
                    mdReply.payload["reply"]?.objectValue?["body"]?.stringValue,
                    "Added a health-gated drain and automatic traffic revert step."
                )
                XCTAssertEqual(mdReply.payload["thread"]?.objectValue?["is_resolved"]?.boolValue, false)
                XCTAssertEqual(mdReply.payload["thread"]?.objectValue?["message_count"]?.intValue, 2)
                assertNoForbiddenTokens(in: mdReply.rawText, forbidden: forbiddenForMarkdown)
                let mdReplyAnchor = try XCTUnwrap(mdReply.payload["thread"]?.objectValue?["anchor"]?.objectValue)
                assertStrictAnchorKeys(
                    mdReplyAnchor,
                    expectedQuote: "Rollout uses staged blue-green cutover.",
                    expectedRevision: mdRev
                )

                // Replying to a resolved thread preserves human resolution state (cannot reopen).
                let resolvedReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md"),
                    "expected_revision": .string(mdRev),
                    "thread_id": .string(mdResolvedThread.id.uuidString),
                    "body": .string("Verified timeout budget stays at 30s.")
                ])
                XCTAssertFalse(resolvedReply.isError)
                XCTAssertEqual(resolvedReply.payload["reply"]?.objectValue?["author"]?.stringValue, "agent")
                XCTAssertEqual(resolvedReply.payload["thread"]?.objectValue?["is_resolved"]?.boolValue, true)

                let htmlReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev),
                    "thread_id": .string(htmlThread.id.uuidString),
                    "body": .string("Pooled baseline p99 was 11ms; write bursts saturated connection checkout.")
                ])
                XCTAssertFalse(htmlReply.isError)
                XCTAssertEqual(htmlReply.payload["format"]?.stringValue, "html")
                XCTAssertEqual(htmlReply.payload["revision"]?.stringValue, htmlRev)
                XCTAssertEqual(htmlReply.payload["reply"]?.objectValue?["author"]?.stringValue, "agent")
                XCTAssertEqual(htmlReply.payload["thread"]?.objectValue?["is_resolved"]?.boolValue, false)
                XCTAssertEqual(htmlReply.payload["thread"]?.objectValue?["message_count"]?.intValue, 2)
                assertNoForbiddenTokens(in: htmlReply.rawText, forbidden: forbiddenForHTML)

                // 6. Attempted resolution, approval, or author spoofing arguments are rejected.
                let disallowedExtras: [(String, MCPJSONValue)] = [
                    ("is_resolved", .bool(true)),
                    ("resolve", .bool(true)),
                    ("approve", .bool(true)),
                    ("author", .string("human"))
                ]
                for (extraKey, extraValue) in disallowedExtras {
                    let rejected = try await client.callTool("reply_to_comment", arguments: [
                        "library_id": .string(rwIDString),
                        "path": .string("plans/migration.md"),
                        "expected_revision": .string(mdRev),
                        "thread_id": .string(mdOpenThread.id.uuidString),
                        "body": .string("Disallowed extra field attempt."),
                        extraKey: extraValue
                    ])
                    XCTAssertTrue(rejected.isError, "Extra key '\(extraKey)' must be rejected.")
                    XCTAssertEqual(rejected.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_arguments")
                }
            }

            // Verify persisted thread state, attribution, and human-only resolution preservation.
            let loadedOpen = try await env.commentStore.thread(documentID: planDocID, threadID: mdOpenThread.id)
            let persistedOpen = try XCTUnwrap(loadedOpen)
            XCTAssertEqual(persistedOpen.messages.map(\.author), [.human, .agent])
            XCTAssertFalse(persistedOpen.isResolved)
            XCTAssertNil(persistedOpen.resolvedAt)

            let loadedResolved = try await env.commentStore.thread(
                documentID: planDocID,
                threadID: mdResolvedThread.id
            )
            let persistedResolved = try XCTUnwrap(loadedResolved)
            XCTAssertEqual(persistedResolved.messages.map(\.author), [.human, .agent])
            XCTAssertTrue(persistedResolved.isResolved)
            XCTAssertEqual(persistedResolved.resolvedAt, resolvedAt)

            let loadedHTML = try await env.commentStore.thread(documentID: htmlDocID, threadID: htmlThread.id)
            let persistedHTML = try XCTUnwrap(loadedHTML)
            XCTAssertEqual(persistedHTML.messages.map(\.author), [.human, .agent])
            XCTAssertFalse(persistedHTML.isResolved)

            // 7. Replying never creates automatic Inbox submissions and never grants approval.
            await env.store.drainMCPReviewQueue()
            await env.store.refreshReviewInboxFromStore()
            XCTAssertTrue(try env.store.mcpReviewQueue.pendingRequests().isEmpty)
            XCTAssertTrue(env.store.reviewInboxEntries.isEmpty)

            let revisionReviewStore = try RevisionReviewStore(stateURL: env.fixture.stateURL)
            let loadedPlanState = await env.reviewStore.documentState(for: planDocID)
            let loadedHTMLState = await env.reviewStore.documentState(for: htmlDocID)
            let planReviewState = try XCTUnwrap(loadedPlanState)
            let htmlReviewState = try XCTUnwrap(loadedHTMLState)
            let planApproved = await revisionReviewStore.isRevisionApproved(for: planReviewState)
            let htmlApproved = await revisionReviewStore.isRevisionApproved(for: htmlReviewState)
            XCTAssertFalse(planApproved)
            XCTAssertFalse(htmlApproved)

            XCTAssertEqual(try Data(contentsOf: env.fixture.privateSecretURL), privateBytesBefore)
            try assertNoMetadataLeaked(inside: [
                env.fixture.privateRoot,
                env.fixture.readOnlyRoot,
                env.fixture.readWriteRoot
            ])

            await shutdownAppStore(env.store)
        } catch {
            await shutdownAppStore(env.store)
            throw error
        }
    }

    // MARK: - 2. Stale Revision, Wrong Document, Private Note ID, Path Escape & Live Revocation Denials

    func testEmbeddedHTTPFeedbackDeniesStaleWrongDocumentPrivateAndRevoked() async throws {
        let env = try await bootstrapWorkspace(prefix: "MCPFeedbackDenials")
        defer { try? FileManager.default.removeItem(at: env.fixture.baseDir) }

        do {
            let mdRev1 = try revisionHex(at: env.fixture.mdPlanURL)
            let htmlRev1 = try revisionHex(at: env.fixture.htmlReportURL)
            let otherRev = try revisionHex(at: env.fixture.mdOtherURL)
            let privateRev = try revisionHex(at: env.fixture.privateSecretURL)

            let planDocID = DocumentID(libraryID: env.readWriteLibraryID, relativePath: "plans/migration.md")
            let htmlDocID = DocumentID(libraryID: env.readWriteLibraryID, relativePath: "reports/benchmark.html")
            let otherDocID = DocumentID(libraryID: env.readWriteLibraryID, relativePath: "notes/other.md")
            let privateDocID = DocumentID(libraryID: env.privateLibraryID, relativePath: "secret.md")

            let baseTime = Date(timeIntervalSince1970: 1_760_001_000)

            let mdThread = try await env.commentStore.startThread(
                documentID: planDocID,
                anchor: try captureAnchor(
                    in: env.fixture.mdPlanText,
                    quote: "Rollout uses staged blue-green cutover.",
                    surface: .renderedMarkdown,
                    revision: mdRev1
                ),
                body: "Clarify cutover rollback trigger.",
                createdAt: baseTime
            )
            let htmlThread = try await env.commentStore.startThread(
                documentID: htmlDocID,
                anchor: try captureAnchor(
                    in: env.fixture.htmlReportVisibleText,
                    quote: "p99 latency rose to 18ms under write bursts.",
                    surface: .htmlVisibleText,
                    revision: htmlRev1
                ),
                body: "Include sample count for the burst run.",
                createdAt: baseTime
            )
            let otherThread = try await env.commentStore.startThread(
                documentID: otherDocID,
                anchor: try captureAnchor(
                    in: env.fixture.mdOtherText,
                    quote: "Separate document comment target.",
                    surface: .renderedMarkdown,
                    revision: otherRev
                ),
                body: "Thread belonging to notes/other.md only.",
                createdAt: baseTime
            )
            let privateThread = try await env.commentStore.startThread(
                documentID: privateDocID,
                anchor: try captureAnchor(
                    in: env.fixture.privateSecretText,
                    quote: "Keep these personal thoughts off MCP.",
                    surface: .renderedMarkdown,
                    revision: privateRev
                ),
                body: "PRIVATE_VAULT_SECRET_THREAD",
                createdAt: baseTime
            )
            let sameDocPrivateNote = try await env.privateNoteStore.createNote(
                documentID: planDocID,
                anchor: try captureAnchor(
                    in: env.fixture.mdPlanText,
                    quote: "PRIVATE_MD_QUOTE_903",
                    surface: .renderedMarkdown,
                    revision: mdRev1
                ),
                body: "PRIVATE_NOTE_NOT_A_THREAD",
                createdAt: baseTime
            )

            let rwIDString = env.readWriteLibraryID.uuidString
            let privateIDString = env.privateLibraryID.uuidString

            try await withEmbeddedService(for: env.store) { service, client in
                // 1. Private library (Off) matches unknown library error identically.
                let privateGet = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(privateIDString),
                    "path": .string("secret.md")
                ])
                let unknownGet = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(UUID().uuidString),
                    "path": .string("secret.md")
                ])
                XCTAssertTrue(privateGet.isError)
                XCTAssertEqual(privateGet.payload, unknownGet.payload)
                XCTAssertEqual(privateGet.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
                XCTAssertFalse(privateGet.rawText.contains("PrivateVault"))

                let privateReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(privateIDString),
                    "path": .string("secret.md"),
                    "expected_revision": .string(privateRev),
                    "thread_id": .string(privateThread.id.uuidString),
                    "body": .string("Private library reply must be denied.")
                ])
                XCTAssertTrue(privateReply.isError)
                XCTAssertEqual(privateReply.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")

                // 2. Path traversal and symlink escape are blocked.
                for blockedPath in ["../PrivateVault/secret.md", "escape-link.md"] {
                    let blocked = try await client.callTool("get_comments", arguments: [
                        "library_id": .string(rwIDString),
                        "path": .string(blockedPath)
                    ])
                    XCTAssertTrue(blocked.isError, "Blocked path '\(blockedPath)' must fail.")
                    XCTAssertEqual(blocked.payload["error"]?.objectValue?["code"]?.stringValue, "invalid_path")
                    XCTAssertFalse(blocked.rawText.contains("PRIVATE_VAULT"))
                }

                // 3. Wrong document thread_id and same-document private note ID are denied as not_found.
                let wrongDocReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md"),
                    "expected_revision": .string(mdRev1),
                    "thread_id": .string(otherThread.id.uuidString),
                    "body": .string("Cross-document reply must fail.")
                ])
                XCTAssertTrue(wrongDocReply.isError)
                XCTAssertEqual(wrongDocReply.payload["error"]?.objectValue?["code"]?.stringValue, "not_found")

                let privateNoteIDReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md"),
                    "expected_revision": .string(mdRev1),
                    "thread_id": .string(sameDocPrivateNote.id.uuidString),
                    "body": .string("Replying to a private note ID must fail.")
                ])
                XCTAssertTrue(privateNoteIDReply.isError)
                XCTAssertEqual(privateNoteIDReply.payload["error"]?.objectValue?["code"]?.stringValue, "not_found")

                let storedOther = try await env.commentStore.thread(documentID: otherDocID, threadID: otherThread.id)
                XCTAssertEqual(storedOther?.messages.count, 1)
                let storedPrivateNotes = try await env.privateNoteStore.notes(for: planDocID)
                XCTAssertEqual(storedPrivateNotes.count, 1)
                XCTAssertEqual(storedPrivateNotes.first?.body, "PRIVATE_NOTE_NOT_A_THREAD")

                // 4. Stale revision is denied with conflict + current_revision on both Markdown and HTML.
                let updatedMDText = env.fixture.mdPlanText + "\nHuman edit after comment.\n"
                _ = try writeUTF8(updatedMDText, to: "plans/migration.md", in: env.fixture.readWriteRoot)
                let mdRev2 = try revisionHex(at: env.fixture.mdPlanURL)
                XCTAssertNotEqual(mdRev1, mdRev2)

                let staleMDReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md"),
                    "expected_revision": .string(mdRev1),
                    "thread_id": .string(mdThread.id.uuidString),
                    "body": .string("Stale Markdown reply must fail.")
                ])
                XCTAssertTrue(staleMDReply.isError)
                XCTAssertEqual(staleMDReply.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
                XCTAssertEqual(staleMDReply.payload["error"]?.objectValue?["current_revision"]?.stringValue, mdRev2)

                let updatedHTMLText = env.fixture.htmlReportText.replacingOccurrences(of: "18ms", with: "12ms")
                _ = try writeUTF8(updatedHTMLText, to: "reports/benchmark.html", in: env.fixture.readWriteRoot)
                let htmlRev2 = try revisionHex(at: env.fixture.htmlReportURL)
                XCTAssertNotEqual(htmlRev1, htmlRev2)

                let staleHTMLReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1),
                    "thread_id": .string(htmlThread.id.uuidString),
                    "body": .string("Stale HTML reply must fail.")
                ])
                XCTAssertTrue(staleHTMLReply.isError)
                XCTAssertEqual(staleHTMLReply.payload["error"]?.objectValue?["code"]?.stringValue, "conflict")
                XCTAssertEqual(staleHTMLReply.payload["error"]?.objectValue?["current_revision"]?.stringValue, htmlRev2)

                // Rereading returns the fresh revision, after which reply_to_comment succeeds.
                let refreshedMD = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md")
                ])
                XCTAssertFalse(refreshedMD.isError)
                XCTAssertEqual(refreshedMD.payload["revision"]?.stringValue, mdRev2)

                let freshMDReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md"),
                    "expected_revision": .string(mdRev2),
                    "thread_id": .string(mdThread.id.uuidString),
                    "body": .string("Replied after rereading current revision.")
                ])
                XCTAssertFalse(freshMDReply.isError)
                XCTAssertEqual(freshMDReply.payload["reply"]?.objectValue?["author"]?.stringValue, "agent")

                // 5. Live downgrade (read_write -> read_only) and live revocation (read_only -> off).
                XCTAssertTrue(env.store.setMCPAccessLevel(.readOnly, for: env.readWriteLibraryID))
                await service.notifyLibrariesChanged()

                let downgradedRead = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("reports/benchmark.html")
                ])
                XCTAssertFalse(downgradedRead.isError)

                let downgradedReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev2),
                    "thread_id": .string(htmlThread.id.uuidString),
                    "body": .string("Reply after downgrade must fail.")
                ])
                XCTAssertTrue(downgradedReply.isError)
                XCTAssertEqual(downgradedReply.payload["error"]?.objectValue?["code"]?.stringValue, "write_access_required")

                XCTAssertTrue(env.store.setMCPAccessLevel(.off, for: env.readWriteLibraryID))
                await service.notifyLibrariesChanged()

                let revokedRead = try await client.callTool("get_comments", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("plans/migration.md")
                ])
                XCTAssertTrue(revokedRead.isError)
                XCTAssertEqual(revokedRead.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")

                // Even with a stale revision, revoked access returns access_denied without leaking current_revision.
                let revokedReply = try await client.callTool("reply_to_comment", arguments: [
                    "library_id": .string(rwIDString),
                    "path": .string("reports/benchmark.html"),
                    "expected_revision": .string(htmlRev1),
                    "thread_id": .string(htmlThread.id.uuidString),
                    "body": .string("Reply after revocation must fail.")
                ])
                XCTAssertTrue(revokedReply.isError)
                XCTAssertEqual(revokedReply.payload["error"]?.objectValue?["code"]?.stringValue, "access_denied")
                XCTAssertNil(revokedReply.payload["error"]?.objectValue?["current_revision"])
            }

            let storedHTML = try await env.commentStore.thread(documentID: htmlDocID, threadID: htmlThread.id)
            XCTAssertEqual(storedHTML?.messages.count, 1)

            await env.store.drainMCPReviewQueue()
            await env.store.refreshReviewInboxFromStore()
            XCTAssertTrue(try env.store.mcpReviewQueue.pendingRequests().isEmpty)
            XCTAssertTrue(env.store.reviewInboxEntries.isEmpty)
            try assertNoMetadataLeaked(inside: [
                env.fixture.privateRoot,
                env.fixture.readOnlyRoot,
                env.fixture.readWriteRoot
            ])

            await shutdownAppStore(env.store)
        } catch {
            await shutdownAppStore(env.store)
            throw error
        }
    }
}
