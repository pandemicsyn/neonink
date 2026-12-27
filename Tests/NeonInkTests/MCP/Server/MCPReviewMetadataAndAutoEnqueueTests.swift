import Foundation
import MCP
@testable import NeonInkCore
@testable import NeonInkMCP
import XCTest

final class MCPReviewMetadataAndAutoEnqueueTests: XCTestCase {
    private static let testPort = 49154
    private static let validToken = "nk_test_meta_auto_enqueue_token_0123456789"

    private struct WorkspaceFixture {
        let rootDir: URL
        let readWriteRoot: URL
        let stateURL: URL
        let readWriteLibrary: LibraryRecord
        let readOnlyLibrary: LibraryRecord
        let privateLibrary: LibraryRecord
        let accessStore: MCPAccessStore
        let reviewQueue: MCPReviewQueue
        let handler: MCPLiveToolHandler

        func cleanup() {
            try? FileManager.default.removeItem(at: rootDir)
        }
    }

    // MARK: - Helpers

    private func makeFixture(prefix: String = "MCPMetaAutoEnqueue", automaticReview: Bool? = true) throws -> WorkspaceFixture {
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let readWriteRoot = rootDir.appendingPathComponent("ReadWriteLib", isDirectory: true)
        let readOnlyRoot = rootDir.appendingPathComponent("ReadOnlyLib", isDirectory: true)
        let privateRoot = rootDir.appendingPathComponent("PrivateLib", isDirectory: true)
        let appSupport = rootDir.appendingPathComponent("AppSupport", isDirectory: true)

        for dir in [readWriteRoot, readOnlyRoot, privateRoot, appSupport] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let rwLibrary = LibraryRecord(displayName: "Project Docs", rootPath: readWriteRoot.path)
        let roLibrary = LibraryRecord(displayName: "Reference Notes", rootPath: readOnlyRoot.path)
        let privLibrary = LibraryRecord(displayName: "Private Diary", rootPath: privateRoot.path)

        let stateURL = appSupport.appendingPathComponent("state.json", isDirectory: false)
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(
            AppStateSnapshot(
                libraries: [rwLibrary, roLibrary, privLibrary],
                selectedSidebar: .library(rwLibrary.id),
                currentDocument: nil,
                appearance: .default,
                libraryBaselines: [:]
            )
        )

        let accessStore = MCPAccessStore(stateURL: stateURL)
        try accessStore.setAccessLevel(.readWrite, for: rwLibrary.id, automaticReview: automaticReview)
        try accessStore.setAccessLevel(.readOnly, for: roLibrary.id)

        let reviewQueue = MCPReviewQueue(stateURL: stateURL)
        let handler = MCPLiveToolHandler(accessStore: accessStore, reviewQueue: reviewQueue)

        return WorkspaceFixture(
            rootDir: rootDir,
            readWriteRoot: readWriteRoot,
            stateURL: stateURL,
            readWriteLibrary: rwLibrary,
            readOnlyLibrary: roLibrary,
            privateLibrary: privLibrary,
            accessStore: accessStore,
            reviewQueue: reviewQueue,
            handler: handler
        )
    }

    func testQuietSaveIgnoresUnavailableQueueAndPreservesLegacyPendingRequest() async throws {
        let fixture = try makeFixture(automaticReview: nil)
        defer { fixture.cleanup() }
        let id = fixture.readWriteLibrary.id
        let path = "report.html"
        let blocker = fixture.reviewQueue.queueDirectoryURL
        try Data("unavailable".utf8).write(to: blocker)
        let saved = try await fixture.handler.createDocument(.init(libraryID: id, path: path, content: "First", preview: false))
        XCTAssertEqual(saved.reviewQueued, false)
        XCTAssertNil(saved.reviewWarning)
        XCTAssertTrue(saved.applied)
        try FileManager.default.removeItem(at: blocker)

        _ = try await fixture.handler.requestReview(.init(libraryID: id, path: path, expectedRevision: saved.resultingRevision))
        let request = try XCTUnwrap(fixture.reviewQueue.pendingRequests().first)
        let url = fixture.reviewQueue.pendingDirectoryURL.appendingPathComponent("\(request.id).json")
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        for key in ["attempt_id", "file_generation", "is_automatic"] { legacy.removeValue(forKey: key) }
        let bytes = try JSONSerialization.data(withJSONObject: legacy)
        try bytes.write(to: url)
        let edited = try await fixture.handler.replaceReport(.init(libraryID: id, path: path, expectedRevision: saved.resultingRevision, content: "Second", preview: false))
        XCTAssertEqual(edited.reviewQueued, false)
        XCTAssertNil(edited.reviewWarning)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try MCPReviewQueue(stateURL: fixture.stateURL).pendingRequests().map(\.revision), [saved.resultingRevision])
    }

    func testActivityFailureDoesNotAffectEitherSaveOutcome() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let activity = AgentEditStore(stateURL: fixture.stateURL)
        try FileManager.default.createDirectory(at: activity.fileURL, withIntermediateDirectories: true)
        for automatic in [false, true] {
            let id = fixture.readWriteLibrary.id
            try fixture.accessStore.setAccessLevel(.readWrite, for: id, automaticReview: automatic)
            let response = try await fixture.handler.createDocument(.init(libraryID: id, path: "\(automatic).md", content: "Saved", preview: false))
            XCTAssertEqual(response.reviewQueued, automatic)
            XCTAssertTrue(response.applied)
            XCTAssertNil(response.reviewWarning)
            XCTAssertEqual(try String(contentsOf: fixture.readWriteRoot.appendingPathComponent(response.path), encoding: .utf8), "Saved")
        }
        XCTAssertEqual(try fixture.reviewQueue.pendingRequests().map(\.path), ["true.md"])
    }

    func testActivityRetainsLastThousandAndNotifiesAfterCommit() async throws {
        let fixture = try makeFixture(automaticReview: nil)
        defer { fixture.cleanup() }
        let id = fixture.readWriteLibrary.id
        let activity = AgentEditStore(stateURL: fixture.stateURL)
        let seeded = (0..<1000).map { index in
            AgentEdit(id: UUID(), libraryID: id, path: "\(index).md", operation: .create, previousRevision: nil,
                      resultingRevision: sha256("Saved"), timestamp: Date(), metadata: nil)
        }
        try JSONEncoder().encode(seeded).write(to: activity.fileURL)
        let notified = expectation(description: "Saved activity is readable")
        let observer = NotificationCenter.default.addObserver(forName: AgentEditStore.didChange, object: nil, queue: nil) { notice in
            guard notice.object as? URL == activity.fileURL else { return }
            XCTAssertEqual(try? activity.records().last?.path, "Plans/Latest.md")
            notified.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        try FileManager.default.createDirectory(at: fixture.readWriteRoot.appendingPathComponent("Plans"), withIntermediateDirectories: true)
        let path = try isCaseSensitiveVolume(for: fixture.readWriteLibrary) ? "Plans/Latest.md" : "plans/Latest.md"
        _ = try await fixture.handler.createDocument(.init(libraryID: id, path: path, content: "Saved", preview: false))
        await fulfillment(of: [notified], timeout: 2)
        let retained = try activity.records()
        XCTAssertEqual(retained.count, 1000)
        XCTAssertEqual(retained.first?.id, seeded[1].id)
        XCTAssertEqual(retained.last?.path, "Plans/Latest.md")
    }

    func testRemovingLibraryWithoutAgentAccessCreatesNoFiles() throws {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("state.json")
        let edits = AgentEditStore(stateURL: state)
        try edits.removeLibrary(UUID())
        XCTAssertFalse(FileManager.default.fileExists(atPath: edits.fileURL.deletingLastPathComponent().path))
    }

    func testDelayedWriterCannotRecordAfterFolderReplacementOrRemoval() throws {
        // Older registrations have no saved folder identity.
        for savesIdentity in [true, false] {
            let fixture = try makeFixture(automaticReview: nil)
            defer { fixture.cleanup() }
            let edits = AgentEditStore(stateURL: fixture.stateURL)
            func register(_ libraries: [LibraryRecord]) throws {
                try PersistenceStore(fileURL: fixture.stateURL).save(AppStateSnapshot(
                    libraries: libraries, selectedSidebar: .library(fixture.readWriteLibrary.id), currentDocument: nil,
                    appearance: .default, libraryBaselines: [:]
                ))
            }
            func write(_ path: String) throws -> (LibraryRecord, DocumentWriteResult) {
                let library = try fixture.accessStore.authorizeWrite(libraryID: fixture.readWriteLibrary.id)
                let result = try MCPWriteService.apply(
                    library: library, path: path, expectedRevision: nil, content: "Saved", sectionID: nil, preview: false,
                    stateURL: fixture.stateURL, limits: .default, beforeAtomicRename: {},
                    resolveSection: MCPReadService.sectionRange, reauthorize: { library }
                )
                return (library, result)
            }
            func registration() -> LibraryRecord {
                var library = fixture.readWriteLibrary
                library.rootIdentity = savesIdentity ? LibraryRootIdentity.capture(at: fixture.readWriteRoot) : nil
                return library
            }

            try register([registration()])
            let (oldFolder, first) = try write("old.md")
            try edits.append(first, in: oldFolder, metadata: nil)
            XCTAssertEqual(try edits.records().map(\.path), ["old.md"])
            let (_, delayed) = try write("delayed.md")

            // The delayed write is saved in the old folder. Its record arrives after the reset.
            try FileManager.default.moveItem(at: fixture.readWriteRoot, to: fixture.rootDir.appendingPathComponent("Old"))
            try FileManager.default.createDirectory(at: fixture.readWriteRoot, withIntermediateDirectories: true)
            try register([registration()])
            try edits.removeLibrary(fixture.readWriteLibrary.id)
            try edits.append(delayed, in: oldFolder, metadata: nil)
            XCTAssertTrue(try edits.records().isEmpty, "saved identity: \(savesIdentity)")

            try fixture.accessStore.setAccessLevel(.readWrite, for: fixture.readWriteLibrary.id)
            let (newFolder, current) = try write("new.md")
            try edits.append(current, in: newFolder, metadata: nil)
            XCTAssertEqual(try edits.records().map(\.path), ["new.md"])

            try register([])
            try edits.removeLibrary(fixture.readWriteLibrary.id)
            try edits.append(current, in: newFolder, metadata: nil)
            XCTAssertTrue(try edits.records().isEmpty)
        }
    }

    func testNextSaveWaitsUntilThePreviousSaveIsRecorded() async throws {
        let fixture = try makeFixture(automaticReview: nil)
        defer { fixture.cleanup() }
        let handler = fixture.handler
        let id = fixture.readWriteLibrary.id
        let file = fixture.readWriteRoot.appendingPathComponent("report.html")
        try Data("Start".utf8).write(to: file)
        let activity = AgentEditStore(stateURL: fixture.stateURL)
        let revisions = ["Start", "First", "Second"].map { sha256($0) }

        // Another process is writing activity, so the first save commits before it can be recorded.
        let lockPath = activity.fileURL.deletingLastPathComponent().appendingPathComponent("activity.lock").path
        let lock = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC | O_EXLOCK, 0o600)
        XCTAssertGreaterThanOrEqual(lock, 0)
        var locked = true
        defer { if locked { close(lock) } }
        let first = Task.detached {
            try await handler.replaceReport(.init(libraryID: id, path: "report.html", expectedRevision: revisions[0], content: "First", preview: false))
        }
        func contents(become text: String, within limit: Duration) async throws -> Bool {
            let deadline = ContinuousClock.now + limit
            while ContinuousClock.now < deadline {
                if try Data(contentsOf: file) == Data(text.utf8) { return true }
                try await Task.sleep(for: .milliseconds(2))
            }
            return false
        }
        let firstSaved = try await contents(become: "First", within: .seconds(5))
        let second = Task.detached {
            try await handler.replaceReport(.init(libraryID: id, path: "report.html", expectedRevision: revisions[1], content: "Second", preview: false))
        }
        // A second save that commits here could be recorded before the first.
        let overtook = try await contents(become: "Second", within: .milliseconds(500))
        close(lock)
        locked = false
        XCTAssertTrue(firstSaved)
        XCTAssertFalse(overtook)
        _ = try await first.value
        _ = try await second.value
        XCTAssertEqual(try activity.records().map(\.previousRevision), [revisions[0], revisions[1]])
        XCTAssertEqual(try activity.records().map(\.resultingRevision), [revisions[1], revisions[2]])
        let saved = try XCTUnwrap(activity.records().last?.savedFile)
        XCTAssertEqual(saved.version, DocumentFileStat.verifiable(at: file)?.version)
    }

    func testConcurrentActivityWritersRecoverFromCorruptSnapshot() async throws {
        let fixture = try makeFixture(automaticReview: nil)
        defer { fixture.cleanup() }
        let activity = AgentEditStore(stateURL: fixture.stateURL)
        try Data("broken".utf8).write(to: activity.fileURL)
        XCTAssertTrue(try activity.records().isEmpty)
        let handler = fixture.handler
        let id = fixture.readWriteLibrary.id
        try await withThrowingTaskGroup(of: Void.self) { group in
            for i in 0..<20 {
                group.addTask {
                    _ = try await handler.createDocument(.init(libraryID: id, path: "\(i).md", content: "Saved", preview: false))
                }
            }
            try await group.waitForAll()
        }
        let records = try activity.records()
        XCTAssertEqual(records.count, 20)
        XCTAssertEqual(Set(records.map(\.path)), Set((0..<20).map { "\($0).md" }))
    }

    // MARK: - Committed Writes Automatically Enqueue

    func testCommittedWritesAutomaticallyEnqueueCanonicalPathAndMetadata() async throws {
        let fixture = try makeFixture(prefix: "MCPAutoEnqueueCommits")
        defer { fixture.cleanup() }

        let (server, client) = try await connectClient(handler: fixture.handler)
        defer { Task { await client.disconnect(); await server.stop() } }

        let libID = fixture.readWriteLibrary.id.uuidString
        let codexUUID = "550e8400-e29b-41d4-a716-446655440010"
        let codexURL = "codex://threads/\(codexUUID)"

        // 1. Committed create_document (Markdown) with meta enqueues automatically.
        let planV1 = "# Migration Plan\n\n## Rollout\n\nPhase 1 steps.\n"
        let createPlan = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(libID),
            "path": .string("Plans/Migration.md"),
            "content": .string(planV1),
            "preview": .bool(false),
            "meta": .object([
                "title": .string("Draft migration plan"),
                "message": .string("Initial draft ready for review."),
                "agent": .string("Codex"),
                "session": .object([
                    "provider": .string("codex"),
                    "id": .string(codexUUID)
                ])
            ])
        ])
        XCTAssertFalse(createPlan.isError)
        let createPlanPayload = try decodeToolPayloadText(createPlan)
        XCTAssertEqual(createPlanPayload["applied"]?.boolValue, true)
        XCTAssertEqual(createPlanPayload["preview"]?.boolValue, false)
        XCTAssertEqual(createPlanPayload["review_queued"]?.boolValue, true)
        XCTAssertNil(createPlanPayload["review_warning"])
        let planRev1 = try XCTUnwrap(createPlanPayload["resulting_revision"]?.stringValue)
        XCTAssertEqual(planRev1, sha256(planV1))

        let pendingAfterCreate = try fixture.reviewQueue.pendingRequests(forLibraryID: fixture.readWriteLibrary.id)
        XCTAssertEqual(pendingAfterCreate.count, 1)
        XCTAssertEqual(pendingAfterCreate[0].path, "Plans/Migration.md")
        XCTAssertEqual(pendingAfterCreate[0].revision, planRev1)
        XCTAssertTrue(pendingAfterCreate[0].isAutomatic)
        XCTAssertEqual(pendingAfterCreate[0].metadata?.title, "Draft migration plan")
        XCTAssertEqual(pendingAfterCreate[0].metadata?.message, "Initial draft ready for review.")
        XCTAssertEqual(pendingAfterCreate[0].metadata?.agent, "Codex")
        XCTAssertEqual(pendingAfterCreate[0].metadata?.session?.provider, "codex")
        XCTAssertEqual(pendingAfterCreate[0].metadata?.session?.id, codexUUID)
        XCTAssertEqual(pendingAfterCreate[0].metadata?.session?.codexURL?.absoluteString, codexURL)

        // 2. Committed create_document for an empty file also enqueues (created bytes on disk).
        let createEmpty = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(libID),
            "path": .string("Notes/Empty.md"),
            "content": .string(""),
            "preview": .bool(false)
        ])
        XCTAssertFalse(createEmpty.isError)
        let emptyPayload = try decodeToolPayloadText(createEmpty)
        XCTAssertEqual(emptyPayload["applied"]?.boolValue, true)
        XCTAssertEqual(emptyPayload["review_queued"]?.boolValue, true)
        let emptyRev = try XCTUnwrap(emptyPayload["resulting_revision"]?.stringValue)
        XCTAssertEqual(emptyRev, sha256(""))

        // 3. Committed update_section that changes bytes enqueues new revision with canonical path.
        let outlineRes = try await client.callTool(name: "get_outline", arguments: [
            "library_id": .string(libID),
            "path": .string("Plans/Migration.md")
        ])
        let outlinePayload = try decodeToolPayloadText(outlineRes)
        let sections = try XCTUnwrap(outlinePayload["sections"]?.arrayValue)
        let rolloutID = try XCTUnwrap(
            sections.first { $0.objectValue?["title"]?.stringValue == "Rollout" }?.objectValue?["section_id"]?.stringValue
        )

        let caseSensitive = try isCaseSensitiveVolume(for: fixture.readWriteLibrary)
        let editPath = caseSensitive ? "Plans/Migration.md" : "plans/migration.md"

        let updateRes = try await client.callTool(name: "update_section", arguments: [
            "library_id": .string(libID),
            "path": .string(editPath),
            "section_id": .string(rolloutID),
            "content": .string("## Rollout\n\nPhase 1 steps with rollback verification.\n"),
            "preview": .bool(false),
            "meta": .object([
                "title": .string("Add rollback verification"),
                "agent": .string("Claude Code"),
                "session": .object([
                    "provider": .string("claude-code"),
                    "id": .string("660e8400-e29b-41d4-a716-446655440011")
                ])
            ])
        ])
        XCTAssertFalse(updateRes.isError)
        let updatePayload = try decodeToolPayloadText(updateRes)
        XCTAssertEqual(updatePayload["applied"]?.boolValue, true)
        XCTAssertEqual(updatePayload["path"]?.stringValue, "Plans/Migration.md")
        XCTAssertEqual(updatePayload["review_queued"]?.boolValue, true)
        XCTAssertNil(updatePayload["review_warning"])
        let planRev2 = try XCTUnwrap(updatePayload["resulting_revision"]?.stringValue)
        XCTAssertNotEqual(planRev2, planRev1)

        let plansEntries = try FileManager.default.contentsOfDirectory(
            atPath: fixture.readWriteRoot.appendingPathComponent("Plans", isDirectory: true).path
        )
        XCTAssertEqual(plansEntries, ["Migration.md"])
        XCTAssertEqual(
            try MCPReadService.canonicalPath(library: fixture.readWriteLibrary, path: editPath),
            "Plans/Migration.md"
        )

        // 4. Committed create_document + replace_report for HTML enqueues both revisions
        // and preserves the canonical on-disk spelling when edited through a case alias.
        let htmlV1 = "<!doctype html><html><body><h1>Bench v1</h1></body></html>\n"
        let htmlV2 = "<!doctype html><html><body><h1>Bench v2</h1></body></html>\n"
        let createHTML = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(libID),
            "path": .string("Reports/Benchmark.html"),
            "content": .string(htmlV1),
            "preview": .bool(false)
        ])
        XCTAssertFalse(createHTML.isError)
        let htmlRev1 = try XCTUnwrap(try decodeToolPayloadText(createHTML)["resulting_revision"]?.stringValue)

        let reportEditPath = caseSensitive ? "Reports/Benchmark.html" : "reports/benchmark.html"
        let replaceHTML = try await client.callTool(name: "replace_report", arguments: [
            "library_id": .string(libID),
            "path": .string(reportEditPath),
            "expected_revision": .string(htmlRev1),
            "content": .string(htmlV2),
            "preview": .bool(false),
            "meta": .object([
                "title": .string("Updated HTML benchmark"),
                "message": .string("Added latency percentiles.")
            ])
        ])
        XCTAssertFalse(replaceHTML.isError)
        let replacePayload = try decodeToolPayloadText(replaceHTML)
        XCTAssertEqual(replacePayload["applied"]?.boolValue, true)
        XCTAssertEqual(replacePayload["path"]?.stringValue, "Reports/Benchmark.html")
        XCTAssertEqual(replacePayload["review_queued"]?.boolValue, true)
        XCTAssertNil(replacePayload["review_warning"])
        let htmlRev2 = try XCTUnwrap(replacePayload["resulting_revision"]?.stringValue)

        let reportsEntries = try FileManager.default.contentsOfDirectory(
            atPath: fixture.readWriteRoot.appendingPathComponent("Reports", isDirectory: true).path
        )
        XCTAssertEqual(reportsEntries, ["Benchmark.html"])
        XCTAssertEqual(
            try MCPReadService.canonicalPath(library: fixture.readWriteLibrary, path: reportEditPath),
            "Reports/Benchmark.html"
        )

        let rootEntries = try FileManager.default.contentsOfDirectory(atPath: fixture.readWriteRoot.path).sorted()
        XCTAssertEqual(rootEntries, ["Notes", "Plans", "Reports"])

        if caseSensitive {
            let wrongCaseSection = try await client.callTool(name: "update_section", arguments: [
                "library_id": .string(libID),
                "path": .string("plans/migration.md"),
                "section_id": .string(rolloutID),
                "content": .string("## Rollout\n\nShould not apply.\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(wrongCaseSection.isError)
            XCTAssertEqual(
                try decodeToolPayloadText(wrongCaseSection)["error"]?.objectValue?["code"]?.stringValue,
                "not_found"
            )

            let wrongCaseReport = try await client.callTool(name: "replace_report", arguments: [
                "library_id": .string(libID),
                "path": .string("reports/benchmark.html"),
                "expected_revision": .string(htmlRev2),
                "content": .string("<!doctype html><html><body>Should not apply</body></html>\n"),
                "preview": .bool(false)
            ])
            XCTAssertTrue(wrongCaseReport.isError)
            XCTAssertEqual(
                try decodeToolPayloadText(wrongCaseReport)["error"]?.objectValue?["code"]?.stringValue,
                "not_found"
            )
        }

        let allPending = try fixture.reviewQueue.pendingRequests(forLibraryID: fixture.readWriteLibrary.id)
        let queuedPairs = Set(allPending.map { "\($0.path)@\($0.revision)" })
        XCTAssertTrue(queuedPairs.contains("Plans/Migration.md@\(planRev1)"))
        XCTAssertTrue(queuedPairs.contains("Plans/Migration.md@\(planRev2)"))
        XCTAssertTrue(queuedPairs.contains("Notes/Empty.md@\(emptyRev)"))
        XCTAssertTrue(queuedPairs.contains("Reports/Benchmark.html@\(htmlRev1)"))
        XCTAssertTrue(queuedPairs.contains("Reports/Benchmark.html@\(htmlRev2)"))
        XCTAssertEqual(allPending.count, 5)
        let activity = try AgentEditStore(stateURL: fixture.stateURL).records()
        XCTAssertEqual(activity.count, 5)
        XCTAssertEqual(Set(activity.map { "\($0.path)@\($0.resultingRevision)" }), queuedPairs)
        XCTAssertEqual(activity.first?.metadata, pendingAfterCreate.first?.metadata)

        let htmlV2Pending = try XCTUnwrap(allPending.first { $0.revision == htmlRev2 })
        XCTAssertTrue(htmlV2Pending.isAutomatic)
        XCTAssertEqual(htmlV2Pending.metadata?.title, "Updated HTML benchmark")
        XCTAssertEqual(htmlV2Pending.metadata?.message, "Added latency percentiles.")
    }

    // MARK: - Previews, No-Ops, Conflicts & Unauthorized Writes Never Enqueue

    func testPreviewsNoOpReplacementsConflictsAndUnauthorizedWritesNeverEnqueue() async throws {
        let fixture = try makeFixture(prefix: "MCPAutoEnqueueNoTriggers")
        defer { fixture.cleanup() }

        // Seed existing files directly on disk so the queue starts completely empty.
        let planText = "# Plan\n\n## Section\n\nUnchanged body.\n"
        let htmlText = "<!doctype html><html><body>Same</body></html>\n"
        try Data(planText.utf8).write(to: fixture.readWriteRoot.appendingPathComponent("plan.md"))
        try Data(htmlText.utf8).write(to: fixture.readWriteRoot.appendingPathComponent("report.html"))
        let planRev = sha256(planText)
        let htmlRev = sha256(htmlText)

        let (server, client) = try await connectClient(handler: fixture.handler)
        defer { Task { await client.disconnect(); await server.stop() } }

        let rwID = fixture.readWriteLibrary.id.uuidString
        let roID = fixture.readOnlyLibrary.id.uuidString
        let privID = fixture.privateLibrary.id.uuidString

        let outlineRes = try await client.callTool(name: "get_outline", arguments: [
            "library_id": .string(rwID),
            "path": .string("plan.md")
        ])
        let sections = try XCTUnwrap(try decodeToolPayloadText(outlineRes)["sections"]?.arrayValue)
        let sectionID = try XCTUnwrap(
            sections.first { $0.objectValue?["title"]?.stringValue == "Section" }?.objectValue?["section_id"]?.stringValue
        )

        // 1. Previews (default omitted, explicit true, explicit null) on all 3 write tools never enqueue.
        let previewArgs: [MCP.Value?] = [.none, .some(.bool(true)), .some(.null)]
        for previewArg in previewArgs {
            var createArgs: [String: MCP.Value] = [
                "library_id": .string(rwID),
                "path": .string("draft.md"),
                "content": .string("# Draft\n"),
                "meta": .object(["title": .string("Preview only")])
            ]
            if let previewArg { createArgs["preview"] = previewArg }
            let createPreview = try await client.callTool(name: "create_document", arguments: createArgs)
            XCTAssertFalse(createPreview.isError)
            let createPayload = try decodeToolPayloadText(createPreview)
            XCTAssertEqual(createPayload["preview"]?.boolValue, true)
            XCTAssertEqual(createPayload["applied"]?.boolValue, false)
            XCTAssertNil(createPayload["review_queued"])
            XCTAssertNil(createPayload["review_warning"])

            var updateArgs: [String: MCP.Value] = [
                "library_id": .string(rwID),
                "path": .string("plan.md"),
                "section_id": .string(sectionID),
                "content": .string("## Section\n\nPreview body.\n"),
                "meta": .object(["title": .string("Preview edit")])
            ]
            if let previewArg { updateArgs["preview"] = previewArg }
            let updatePreview = try await client.callTool(name: "update_section", arguments: updateArgs)
            XCTAssertFalse(updatePreview.isError)
            XCTAssertNil(try decodeToolPayloadText(updatePreview)["review_queued"])

            var replaceArgs: [String: MCP.Value] = [
                "library_id": .string(rwID),
                "path": .string("report.html"),
                "expected_revision": .string(htmlRev),
                "content": .string("<!doctype html><html><body>Preview</body></html>\n"),
                "meta": .object(["title": .string("Preview report")])
            ]
            if let previewArg { replaceArgs["preview"] = previewArg }
            let replacePreview = try await client.callTool(name: "replace_report", arguments: replaceArgs)
            XCTAssertFalse(replacePreview.isError)
            XCTAssertNil(try decodeToolPayloadText(replacePreview)["review_queued"])
        }
        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)

        // 2. Committed no-op replacements (identical bytes) must NEVER trigger enqueue.
        let noOpSection = try await client.callTool(name: "update_section", arguments: [
            "library_id": .string(rwID),
            "path": .string("plan.md"),
            "section_id": .string(sectionID),
            "content": .string("## Section\n\nUnchanged body.\n"),
            "preview": .bool(false),
            "meta": .object(["title": .string("Should not enqueue")])
        ])
        XCTAssertFalse(noOpSection.isError)
        let noOpSectionPayload = try decodeToolPayloadText(noOpSection)
        XCTAssertEqual(noOpSectionPayload["applied"]?.boolValue, true)
        XCTAssertEqual(noOpSectionPayload["resulting_revision"]?.stringValue, planRev)
        XCTAssertEqual(noOpSectionPayload["review_queued"]?.boolValue, false)
        XCTAssertNil(noOpSectionPayload["review_warning"])

        let noOpHTML = try await client.callTool(name: "replace_report", arguments: [
            "library_id": .string(rwID),
            "path": .string("report.html"),
            "expected_revision": .string(htmlRev),
            "content": .string(htmlText),
            "preview": .bool(false),
            "meta": .object(["title": .string("Should not enqueue")])
        ])
        XCTAssertFalse(noOpHTML.isError)
        let noOpHTMLPayload = try decodeToolPayloadText(noOpHTML)
        XCTAssertEqual(noOpHTMLPayload["applied"]?.boolValue, true)
        XCTAssertEqual(noOpHTMLPayload["resulting_revision"]?.stringValue, htmlRev)
        XCTAssertEqual(noOpHTMLPayload["review_queued"]?.boolValue, false)
        XCTAssertNil(noOpHTMLPayload["review_warning"])
        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)

        // 3. Conflicts and unauthorized/invalid writes must NEVER trigger enqueue.
        let staleSection = try sampleSectionID()
        let staleRev = String(repeating: "0", count: 64)
        let failingCalls: [(String, [String: MCP.Value], String)] = [
            ("create_document", [
                "library_id": .string(rwID),
                "path": .string("plan.md"),
                "content": .string("# Conflict\n"),
                "preview": .bool(false)
            ], "conflict"),
            ("update_section", [
                "library_id": .string(rwID),
                "path": .string("plan.md"),
                "section_id": .string(staleSection),
                "content": .string("## Section\n\nStale.\n"),
                "preview": .bool(false)
            ], "conflict"),
            ("replace_report", [
                "library_id": .string(rwID),
                "path": .string("report.html"),
                "expected_revision": .string(staleRev),
                "content": .string("<!doctype html><html><body>Stale</body></html>\n"),
                "preview": .bool(false)
            ], "conflict"),
            ("create_document", [
                "library_id": .string(roID),
                "path": .string("readonly.md"),
                "content": .string("# Denied\n"),
                "preview": .bool(false)
            ], "write_access_required"),
            ("create_document", [
                "library_id": .string(privID),
                "path": .string("private.md"),
                "content": .string("# Denied\n"),
                "preview": .bool(false)
            ], "access_denied"),
            ("create_document", [
                "library_id": .string(rwID),
                "path": .string(".hidden.md"),
                "content": .string("# Hidden\n"),
                "preview": .bool(false)
            ], "invalid_path")
        ]

        for (tool, args, expectedCode) in failingCalls {
            let res = try await client.callTool(name: tool, arguments: args)
            XCTAssertTrue(res.isError, "Expected failure for \(tool)")
            let errCode = try decodeToolPayloadText(res)["error"]?.objectValue?["code"]?.stringValue
            XCTAssertEqual(errCode, expectedCode, "Unexpected error code for \(tool)")
        }

        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)
        XCTAssertTrue(try AgentEditStore(stateURL: fixture.stateURL).records().isEmpty)
    }

    // MARK: - Duplicate Automatic Followed by Explicit Enrichment

    func testAutomaticEnqueueFollowedByExplicitRequestReviewEnrichesSameRevisionWithoutDuplicate() async throws {
        let fixture = try makeFixture(prefix: "MCPAutoThenExplicitEnrich")
        defer { fixture.cleanup() }

        let (server, client) = try await connectClient(handler: fixture.handler)
        defer { Task { await client.disconnect(); await server.stop() } }

        let rwID = fixture.readWriteLibrary.id.uuidString
        let codexUUID = "770e8400-e29b-41d4-a716-446655440022"
        let codexURL = "codex://threads/\(codexUUID)"

        // 1. Committed create_document without meta automatically queues revision R1.
        let docText = "# Rollout Plan\n\n## Steps\n\nInitial steps.\n"
        let createRes = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(rwID),
            "path": .string("Plans/Rollout.md"),
            "content": .string(docText),
            "preview": .bool(false)
        ])
        XCTAssertFalse(createRes.isError)
        let rev1 = try XCTUnwrap(try decodeToolPayloadText(createRes)["resulting_revision"]?.stringValue)

        let pendingBeforeExplicit = try fixture.reviewQueue.pendingRequests(forLibraryID: fixture.readWriteLibrary.id)
        XCTAssertEqual(pendingBeforeExplicit.count, 1)
        XCTAssertEqual(pendingBeforeExplicit[0].path, "Plans/Rollout.md")
        XCTAssertEqual(pendingBeforeExplicit[0].revision, rev1)
        XCTAssertTrue(pendingBeforeExplicit[0].isAutomatic)
        XCTAssertNil(pendingBeforeExplicit[0].metadata)

        // 2. Explicit request_review on the same revision (with case variant on case-insensitive APFS)
        // enriches metadata and promotes automatic -> explicit without creating a duplicate pending request.
        let caseSensitive = try isCaseSensitiveVolume(for: fixture.readWriteLibrary)
        let reviewPath = caseSensitive ? "Plans/Rollout.md" : "plans/rollout.md"

        let explicitArgs: [String: MCP.Value] = [
            "library_id": .string(rwID),
            "path": .string(reviewPath),
            "expected_revision": .string(rev1),
            "meta": .object([
                "title": .string("Explicit Rollout Review"),
                "message": .string("Please confirm rollback timing window."),
                "agent": .string("Codex"),
                "session": .object([
                    "provider": .string("codex"),
                    "id": .string(codexUUID)
                ])
            ])
        ]
        let explicitReview = try await client.callTool(name: "request_review", arguments: explicitArgs)
        XCTAssertFalse(explicitReview.isError)
        let explicitPayload = try decodeToolPayloadText(explicitReview)
        XCTAssertEqual(explicitPayload["path"]?.stringValue, "Plans/Rollout.md")
        XCTAssertEqual(explicitPayload["revision"]?.stringValue, rev1)
        XCTAssertEqual(explicitPayload["created"]?.boolValue, true)
        XCTAssertEqual(explicitPayload["status"]?.stringValue, "pending")

        let pendingAfterExplicit = try fixture.reviewQueue.pendingRequests(forLibraryID: fixture.readWriteLibrary.id)
        XCTAssertEqual(pendingAfterExplicit.count, 1, "Explicit review on same revision must not duplicate pending queue entry.")
        XCTAssertEqual(pendingAfterExplicit[0].path, "Plans/Rollout.md")
        XCTAssertEqual(pendingAfterExplicit[0].revision, rev1)
        XCTAssertFalse(pendingAfterExplicit[0].isAutomatic)
        XCTAssertEqual(pendingAfterExplicit[0].metadata?.title, "Explicit Rollout Review")
        XCTAssertEqual(pendingAfterExplicit[0].metadata?.message, "Please confirm rollback timing window.")
        XCTAssertEqual(pendingAfterExplicit[0].metadata?.agent, "Codex")
        XCTAssertEqual(pendingAfterExplicit[0].metadata?.session?.codexURL?.absoluteString, codexURL)

        // Repeated identical explicit request_review deduplicates with created: false.
        let duplicateExplicit = try await client.callTool(name: "request_review", arguments: explicitArgs)
        XCTAssertFalse(duplicateExplicit.isError)
        XCTAssertEqual(try decodeToolPayloadText(duplicateExplicit)["created"]?.boolValue, false)

        // 3. Stale expected_revision on request_review still returns conflict with current_revision.
        let staleReview = try await client.callTool(name: "request_review", arguments: [
            "library_id": .string(rwID),
            "path": .string("Plans/Rollout.md"),
            "expected_revision": .string(String(repeating: "c", count: 64)),
            "meta": .object(["title": .string("Stale Title")])
        ])
        XCTAssertTrue(staleReview.isError)
        let staleErr = try XCTUnwrap(try decodeToolPayloadText(staleReview)["error"]?.objectValue)
        XCTAssertEqual(staleErr["code"]?.stringValue, "conflict")
        XCTAssertEqual(staleErr["current_revision"]?.stringValue, rev1)
    }

    func testWriteRejectsRootReplacedBetweenAuthorizationAndPinning() throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let library = try fixture.accessStore.authorizeWrite(libraryID: fixture.readWriteLibrary.id)
        let root = fixture.readWriteRoot
        try FileManager.default.moveItem(at: root, to: fixture.rootDir.appendingPathComponent("old"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        XCTAssertThrowsError(try MCPWriteService.apply(
            library: library, path: "plan.md", expectedRevision: nil, content: "New", sectionID: nil,
            preview: false, stateURL: fixture.stateURL, resolveSection: MCPReadService.sectionRange,
            reauthorize: { library }
        )) { error in
            guard case DocumentWriteError.rootIdentityChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testSectionUpdateUsesExplicitTargetAndValidatesBoundsBeforeSaving() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let handler = fixture.handler
        let id = fixture.readWriteLibrary.id
        let source = fixture.readOnlyLibrary.rootURL.appendingPathComponent("plan.md")
        let target = fixture.readWriteRoot.appendingPathComponent("copy.md")
        let original = Data("# Original".utf8)
        try original.write(to: source)
        try original.write(to: target)
        let outline = try await handler.getOutline(.init(libraryID: fixture.readOnlyLibrary.id, path: "plan.md"))
        let section = try XCTUnwrap(outline.sections.first?.sectionID)
        let wrongBounds = "sec_" + Data("v1:\(outline.revision):0:0:1".utf8)
            .base64EncodedString().replacingOccurrences(of: "=", with: "")
        let failures: [(String, String, MCPToolErrorCode)] = [
            ("missing.md", section, .notFound),
            ("copy.md", "malformed", .invalidArguments),
            ("copy.md", wrongBounds, .invalidArguments)
        ]
        for (path, token, code) in failures {
            do {
                _ = try await handler.updateSection(.init(
                    libraryID: id, path: path, sectionID: token, content: "# Changed", preview: false
                ))
                XCTFail("Unexpected section update")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, code)
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.readWriteRoot.appendingPathComponent("missing.md").path))
        XCTAssertEqual(try Data(contentsOf: target), original)
        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)
        _ = try await handler.updateSection(.init(
            libraryID: id, path: "copy.md", sectionID: section, content: "# Changed", preview: false
        ))
        XCTAssertEqual(try Data(contentsOf: target), Data("# Changed".utf8))
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testStaleSectionConflictRechecksWriteScope() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let id = fixture.readWriteLibrary.id
        let path = "plan.md"
        let file = fixture.readWriteRoot.appendingPathComponent(path)
        try Data("# Old".utf8).write(to: file)
        var handler = fixture.handler
        let outline = try await handler.getOutline(.init(libraryID: id, path: path))
        let section = try XCTUnwrap(outline.sections.first?.sectionID)
        let preview = try await handler.updateSection(.init(
            libraryID: id, path: path, sectionID: section, content: "# Replacement"
        ))
        XCTAssertEqual(preview.previousRevision, outline.revision)
        XCTAssertEqual(try Data(contentsOf: file), Data("# Old".utf8))
        let current = Data("# New".utf8)
        try current.write(to: file)
        let request = MCPUpdateSectionRequest(
            libraryID: id, path: path,
            sectionID: section, content: "# Replacement", preview: false
        )
        for revoke in [false, true] {
            handler.beforeWriteDisclosureForTesting = { [store = fixture.accessStore] in
                if revoke { try store.setAccessLevel(.off, for: id) }
            }
            do {
                _ = try await handler.updateSection(request)
                XCTFail("Expected stale section")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, revoke ? .accessDenied : .conflict)
                XCTAssertEqual(error.currentRevision, revoke ? nil : DocumentRevisionHasher.sha256Hex(data: current))
            }
        }
        XCTAssertEqual(try Data(contentsOf: file), current)
        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)
    }

    func testWriteDisclosureRequiresOriginalScope() async throws {
        enum Change: CaseIterable { case exclude, revoke, replaceRoot }
        enum Operation: CaseIterable { case preview, unchanged, stale, alreadyExists, saved, queueFailed }

        for automatic in [false, true] {
            for change in Change.allCases {
                for operation in Operation.allCases {
                    let fixture = try makeFixture(automaticReview: automatic)
                    defer { fixture.cleanup() }
                    let id = fixture.readWriteLibrary.id
                    let path = "report.html"
                    let saved = operation == .saved || operation == .queueFailed
                    let blocker = fixture.reviewQueue.queueDirectoryURL
                    if operation == .queueFailed {
                        try FileManager.default.createDirectory(at: blocker.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try Data("blocker".utf8).write(to: blocker)
                    }
                    let original = "Private report"
                    let revision = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))
                    let root = fixture.readWriteRoot
                    let moved = fixture.rootDir.appendingPathComponent("old")
                    try Data(original.utf8).write(to: root.appendingPathComponent(path))
                    var handler = fixture.handler
                    handler.beforeWriteDisclosureForTesting = { [store = fixture.accessStore] in
                        switch change {
                        case .exclude:
                            let persistence = PersistenceStore(fileURL: store.stateURL)
                            var state = persistence.load()
                            let index = try XCTUnwrap(state.libraries.firstIndex { $0.id == id })
                            state.libraries[index].exclusions = [path]
                            try persistence.save(state)
                        case .revoke:
                            try store.setAccessLevel(.off, for: id)
                        case .replaceRoot:
                            try FileManager.default.moveItem(at: root, to: moved)
                            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
                            try store.setAccessLevel(.readWrite, for: id)
                        }
                    }
                    do {
                        if operation == .alreadyExists {
                            _ = try await handler.createDocument(.init(libraryID: id, path: path, content: "New", preview: false))
                        } else {
                            _ = try await handler.replaceReport(.init(
                                libraryID: id, path: path,
                                expectedRevision: operation == .stale ? String(repeating: "0", count: 64) : revision,
                                content: operation == .unchanged ? original : "New", preview: operation == .preview
                            ))
                        }
                        XCTFail("Disclosed \(operation) after \(change)")
                    } catch let error as MCPToolExecutionError {
                        XCTAssertEqual(error.code, .accessDenied)
                        XCTAssertNil(error.currentRevision)
                        XCTAssertFalse(error.message.contains(revision))
                        XCTAssertFalse(error.message.contains(path))
                        XCTAssertEqual(error.message.contains("were saved"), saved)
                    }
                    let originalRoot = change == .replaceRoot ? moved : root
                    XCTAssertEqual(try Data(contentsOf: originalRoot.appendingPathComponent(path)),
                                   Data((saved ? "New" : original).utf8))
                    if operation == .queueFailed { try FileManager.default.removeItem(at: blocker) }
                    XCTAssertEqual(try fixture.reviewQueue.pendingRequests().count, automatic && operation == .saved ? 1 : 0)
                    XCTAssertEqual(try AgentEditStore(stateURL: fixture.stateURL).records().count, saved ? 1 : 0)
                }
            }
        }
    }

    // MARK: - Post-Commit Enqueue Failure Recovery Without False Write Failure

    func testAutomaticPreferenceIsReloadedAfterCommit() async throws {
        let fixture = try makeFixture(automaticReview: nil)
        defer { fixture.cleanup() }
        let id = fixture.readWriteLibrary.id
        for enable in [true, false] {
            var handler = fixture.handler
            handler.beforeAutoReviewSubmitForTesting = { [store = fixture.accessStore] in
                do {
                    try store.setAccessLevel(.readWrite, for: id, automaticReview: enable)
                } catch {
                    XCTFail("Could not change preference: \(error)")
                }
            }
            let response = try await handler.createDocument(.init(libraryID: id, path: "\(enable).md", content: "Saved", preview: false))
            XCTAssertEqual(response.reviewQueued, enable)
            XCTAssertNil(response.reviewWarning)
        }
        XCTAssertEqual(try fixture.reviewQueue.pendingRequests().map(\.path), ["true.md"])
    }

    func testWriteGrantDowngradeAfterCommitDeniesResponseAndSkipsReview() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let id = fixture.readWriteLibrary.id
        var handler = fixture.handler
        handler.beforeAutoReviewSubmitForTesting = { [store = fixture.accessStore] in
            do {
                try store.setAccessLevel(.readOnly, for: id)
            } catch {
                XCTFail("Could not downgrade grant: \(error)")
            }
        }
        do {
            _ = try await handler.createDocument(.init(libraryID: id, path: "plan.md", content: "Saved", preview: false))
            XCTFail("A grant failure must not become a successful write with a warning")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .writeAccessRequired)
            XCTAssertNil(error.currentRevision)
        }
        XCTAssertEqual(try Data(contentsOf: fixture.readWriteRoot.appendingPathComponent("plan.md")), Data("Saved".utf8))
        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)
    }

    func testChangedExclusionsBlockAutomaticReviewButAllowFreshExplicitRequest() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let id = fixture.readWriteLibrary.id
        let persistence = PersistenceStore(fileURL: fixture.stateURL)
        var handler = fixture.handler
        handler.beforeAutoReviewSubmitForTesting = {
            do {
                var state = persistence.load()
                let index = try XCTUnwrap(state.libraries.firstIndex { $0.id == id })
                state.libraries[index].exclusions = ["unrelated"]
                try persistence.save(state)
            } catch {
                XCTFail("Could not change exclusions: \(error)")
            }
        }
        do {
            _ = try await handler.createDocument(.init(libraryID: id, path: "plan.md", content: "Saved", preview: false))
            XCTFail("Automatic review must retain the verified write scope")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
            XCTAssertNil(error.currentRevision)
        }
        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)

        let document = try await handler.readDocument(.init(libraryID: id, path: "plan.md"))
        let review = try await handler.requestReview(.init(libraryID: id, path: "plan.md", expectedRevision: document.revision))
        XCTAssertTrue(review.created)
        XCTAssertEqual(try fixture.reviewQueue.pendingRequests().map(\.isAutomatic), [false])
    }

    func testServiceRetiredAfterCommitCancelsBeforeEnqueue() async throws {
        let fixture = try makeFixture()
        defer { fixture.cleanup() }
        let lifetime = MCPServiceLifetime()
        var handler = fixture.handler
        handler.lifetime = lifetime
        handler.beforeAutoReviewSubmitForTesting = { lifetime.invalidate() }
        do {
            _ = try await handler.createDocument(.init(
                libraryID: fixture.readWriteLibrary.id, path: "plan.md", content: "Saved", preview: false
            ))
            XCTFail("A retired service must not return a write response")
        } catch is CancellationError {}
        XCTAssertEqual(try Data(contentsOf: fixture.readWriteRoot.appendingPathComponent("plan.md")), Data("Saved".utf8))
        XCTAssertTrue(try fixture.reviewQueue.pendingRequests().isEmpty)
    }

    func testPostCommitQueueStorageFailureDoesNotClaimWriteFailedAndGuidesRecovery() async throws {
        let fixture = try makeFixture(prefix: "MCPPostCommitQueueFailure")
        defer { fixture.cleanup() }

        // Block `<stateDir>/MCP/ReviewQueue` with a regular file so durable file commits succeed
        // while the separate post-commit review queue directory setup fails.
        let queueBlockerURL = fixture.reviewQueue.queueDirectoryURL
        try FileManager.default.createDirectory(
            at: queueBlockerURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("blocker".utf8).write(to: queueBlockerURL, options: .atomic)

        let (server, client) = try await connectClient(handler: fixture.handler)
        defer { Task { await client.disconnect(); await server.stop() } }

        let rwID = fixture.readWriteLibrary.id.uuidString
        let secretBodyMarker = "SYNTHETIC_DOC_SECRET_CONTENT_9911"
        let secretMetaMarker = "SYNTHETIC_META_SECRET_NOTE_9922"
        let content = "# Confidential Draft\n\n\(secretBodyMarker)\n"

        let createRes = try await client.callTool(name: "create_document", arguments: [
            "library_id": .string(rwID),
            "path": .string("Plans/Recovery.md"),
            "content": .string(content),
            "preview": .bool(false),
            "meta": .object([
                "title": .string("Recovery test"),
                "message": .string(secretMetaMarker)
            ])
        ])

        // Durable write succeeded: must NOT report isError: true or falsely claim write failed.
        XCTAssertFalse(createRes.isError)
        let payload = try decodeToolPayloadText(createRes)
        XCTAssertEqual(payload["applied"]?.boolValue, true)
        XCTAssertEqual(payload["preview"]?.boolValue, false)
        XCTAssertEqual(payload["path"]?.stringValue, "Plans/Recovery.md")
        XCTAssertEqual(payload["review_queued"]?.boolValue, false)

        let resultingRevision = try XCTUnwrap(payload["resulting_revision"]?.stringValue)
        let diskBytes = try Data(contentsOf: fixture.readWriteRoot.appendingPathComponent("Plans/Recovery.md"))
        XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: diskBytes), resultingRevision)

        let warning = try XCTUnwrap(payload["review_warning"]?.stringValue)
        XCTAssertTrue(warning.contains("request_review"), "Warning must guide recovery via request_review: \(warning)")
        XCTAssertFalse(warning.contains("out of date"), "A queue failure must not claim the revision is stale: \(warning)")
        XCTAssertTrue(warning.contains("resulting_revision"), "Warning must guide passing resulting_revision: \(warning)")
        XCTAssertFalse(warning.contains(fixture.rootDir.path), "Warning must never leak host paths.")
        XCTAssertFalse(warning.contains(secretBodyMarker), "Warning must never leak document contents.")
        XCTAssertFalse(warning.contains(secretMetaMarker), "Warning must never leak metadata contents.")

        // Remove the blocker and follow the recovery instruction via request_review.
        try FileManager.default.removeItem(at: queueBlockerURL)
        let recoveryReview = try await client.callTool(name: "request_review", arguments: [
            "library_id": .string(rwID),
            "path": .string("Plans/Recovery.md"),
            "expected_revision": .string(resultingRevision),
            "meta": .object(["title": .string("Recovered review submission")])
        ])
        XCTAssertFalse(recoveryReview.isError)
        let recoveryPayload = try decodeToolPayloadText(recoveryReview)
        XCTAssertEqual(recoveryPayload["created"]?.boolValue, true)
        XCTAssertEqual(recoveryPayload["status"]?.stringValue, "pending")

        let pending = try fixture.reviewQueue.pendingRequests(forLibraryID: fixture.readWriteLibrary.id)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending[0].path, "Plans/Recovery.md")
        XCTAssertEqual(pending[0].revision, resultingRevision)
    }

    // MARK: - HTTP Router Event Hygiene

    func testHTTPRouterNeverLogsMetaContentsSessionURLsOrSecretsInEvents() async throws {
        let fixture = try makeFixture(prefix: "MCPHTTPRouterMetaHygiene")
        defer { fixture.cleanup() }

        let recorder = MCPEventRecorder()
        let router = MCPHTTPRouter(
            handler: fixture.handler,
            token: Self.validToken,
            onEvent: recorder.observer
        )
        defer { Task { await router.stop() } }

        let rwID = fixture.readWriteLibrary.id.uuidString
        let secretMetaTitle = "SECRET_TITLE_DO_NOT_LOG"
        let secretMetaMessage = "SECRET_MESSAGE_TOKEN_\(Self.validToken)"
        let secretDocContent = "# Plan\n\nSECRET_DOCUMENT_BODY\n"
        let codexUUID = "880e8400-e29b-41d4-a716-446655440033"
        let codexURL = "codex://threads/\(codexUUID)"

        let createBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 1,
            "method": CallTool.name,
            "params": [
                "name": "create_document",
                "arguments": [
                    "library_id": rwID,
                    "path": "plans/http-plan.md",
                    "content": secretDocContent,
                    "preview": false,
                    "meta": [
                        "title": secretMetaTitle,
                        "message": secretMetaMessage,
                        "agent": "Codex",
                        "session": [
                            "provider": "codex",
                            "id": codexUUID
                        ]
                    ]
                ],
                "_meta": [
                    MetaKey.protocolVersion: Version.v2026_07_28,
                    MetaKey.clientCapabilities: [:],
                    MetaKey.clientInfo: ["name": "codex", "version": "1.0.0"]
                ]
            ]
        ])

        let createRequest = MCP.HTTPRequest(
            method: "POST",
            headerFields: [
                (HTTPHeaderName.host, "127.0.0.1:\(Self.testPort)"),
                (HTTPHeaderName.authorization, "Bearer \(Self.validToken)"),
                (HTTPHeaderName.accept, "application/json, text/event-stream"),
                (HTTPHeaderName.contentType, "application/json"),
                (HTTPHeaderName.protocolVersion, Version.v2026_07_28),
                (HTTPHeaderName.mcpMethod, CallTool.name),
                (HTTPHeaderName.mcpName, "create_document")
            ],
            body: createBody,
            path: "/mcp"
        )

        struct ToolCallJSONRPCEnvelope: Decodable {
            let result: MCP.CallTool.Result?
            let error: MCP.Value?
        }

        let createResponse = await router.handle(createRequest, port: Self.testPort)
        XCTAssertEqual(createResponse.statusCode, 200)
        let createBodyData = try XCTUnwrap(createResponse.bodyData)
        let createEnvelope = try JSONDecoder().decode(ToolCallJSONRPCEnvelope.self, from: createBodyData)
        XCTAssertNil(createEnvelope.error)
        let createResult = try XCTUnwrap(createEnvelope.result)
        XCTAssertFalse(createResult.isError)
        let createStructured = try XCTUnwrap(createResult.structuredContent?.objectValue)
        XCTAssertEqual(createStructured["applied"]?.boolValue, true)
        XCTAssertEqual(createStructured["preview"]?.boolValue, false)
        XCTAssertEqual(createStructured["path"]?.stringValue, "plans/http-plan.md")
        XCTAssertEqual(createStructured["review_queued"]?.boolValue, true)
        XCTAssertNil(createStructured["review_warning"])
        let rev = try XCTUnwrap(createStructured["resulting_revision"]?.stringValue)
        XCTAssertEqual(rev, sha256(secretDocContent))

        let reviewBody = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0",
            "id": 2,
            "method": CallTool.name,
            "params": [
                "name": "request_review",
                "arguments": [
                    "library_id": rwID,
                    "path": "plans/http-plan.md",
                    "expected_revision": rev,
                    "meta": [
                        "title": secretMetaTitle,
                        "message": secretMetaMessage
                    ]
                ],
                "_meta": [
                    MetaKey.protocolVersion: Version.v2026_07_28,
                    MetaKey.clientCapabilities: [:],
                    MetaKey.clientInfo: ["name": "codex", "version": "1.0.0"]
                ]
            ]
        ])

        let reviewRequest = MCP.HTTPRequest(
            method: "POST",
            headerFields: [
                (HTTPHeaderName.host, "127.0.0.1:\(Self.testPort)"),
                (HTTPHeaderName.authorization, "Bearer \(Self.validToken)"),
                (HTTPHeaderName.accept, "application/json, text/event-stream"),
                (HTTPHeaderName.contentType, "application/json"),
                (HTTPHeaderName.protocolVersion, Version.v2026_07_28),
                (HTTPHeaderName.mcpMethod, CallTool.name),
                (HTTPHeaderName.mcpName, "request_review")
            ],
            body: reviewBody,
            path: "/mcp"
        )

        let reviewResponse = await router.handle(reviewRequest, port: Self.testPort)
        XCTAssertEqual(reviewResponse.statusCode, 200)
        let reviewBodyData = try XCTUnwrap(reviewResponse.bodyData)
        let reviewEnvelope = try JSONDecoder().decode(ToolCallJSONRPCEnvelope.self, from: reviewBodyData)
        XCTAssertNil(reviewEnvelope.error)
        let reviewResult = try XCTUnwrap(reviewEnvelope.result)
        XCTAssertFalse(reviewResult.isError)
        let reviewStructured = try XCTUnwrap(reviewResult.structuredContent?.objectValue)
        XCTAssertEqual(reviewStructured["path"]?.stringValue, "plans/http-plan.md")
        XCTAssertEqual(reviewStructured["revision"]?.stringValue, rev)
        XCTAssertEqual(reviewStructured["created"]?.boolValue, true)
        XCTAssertEqual(reviewStructured["status"]?.stringValue, "pending")

        let writtenBytes = try Data(contentsOf: fixture.readWriteRoot.appendingPathComponent("plans/http-plan.md"))
        XCTAssertEqual(DocumentRevisionHasher.sha256Hex(data: writtenBytes), rev)

        let deliveredPending = try fixture.reviewQueue.pendingRequests(forLibraryID: fixture.readWriteLibrary.id)
        XCTAssertEqual(deliveredPending.count, 1)
        XCTAssertEqual(deliveredPending[0].path, "plans/http-plan.md")
        XCTAssertEqual(deliveredPending[0].revision, rev)
        XCTAssertFalse(deliveredPending[0].isAutomatic)
        XCTAssertEqual(deliveredPending[0].metadata?.title, secretMetaTitle)
        XCTAssertEqual(deliveredPending[0].metadata?.message, secretMetaMessage)
        XCTAssertEqual(deliveredPending[0].metadata?.agent, "Codex")
        XCTAssertEqual(deliveredPending[0].metadata?.session?.codexURL?.absoluteString, codexURL)

        XCTAssertEqual(recorder.recorded.count, 2)
        XCTAssertEqual(
            recorder.recorded[0],
            .request(method: CallTool.name, tool: "create_document", client: "codex", status: 200, outcome: .saved)
        )
        XCTAssertEqual(
            recorder.recorded[1],
            .request(method: CallTool.name, tool: "request_review", client: "codex", status: 200, outcome: .requested)
        )
    }
}
