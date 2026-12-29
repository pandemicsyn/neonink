import Foundation
import MCP
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import NeonInkMCP
import XCTest

extension MCPEmbeddedHTTPJourneyTests {
    func testMovePreviewsRepairsAndPreservesTheReadersState() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPMove")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }
        let (store, inbox, _, libraryID) = try await bootstrapBaselinedWorkspace(fixture: fixture)
        defer { store.shutdownMonitoring() }

        let before = try canonicalDirectorySnapshot(at: fixture.sharedRoot)
        let old = DocumentID(libraryID: libraryID, relativePath: "plans/migration.md")
        let new = DocumentID(libraryID: libraryID, relativePath: "notes/migration.md")
        let position = ReadingAnchor(snippet: "Rollout", characterOffset: 35)
        try await store.readingPositions.database.save([old: position])
        store.toggleFavorite(old)
        store.documentsCursor = old
        store.saveImmediately()
        let original = try await requireDocumentState(in: inbox, for: old)
        let authority = DocumentRevisionAuthority(reviewState: original)
        let revision = original.currentRevision
        let approvedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let review = try XCTUnwrap(store.revisionReviewStore)
        _ = try await review.approveByHuman(for: original, expected: authority, at: approvedAt)
        let anchor = TextQuoteAnchor(
            quote: "Migration Plan", prefix: "# ", suffix: "\n", anchoredRevision: revision, surface: .markdownSource,
            utf16Range: NSRange(location: 2, length: 14)
        )
        let privateNote = try await store.privateNoteStore.createNote(documentID: old, anchor: anchor, body: "Private marker")
        let thread = try await store.sharedCommentStore.startThread(documentID: old, anchor: anchor, body: "Shared marker")
        let edits = AgentEditStore(stateURL: fixture.stateURL)
        let previousIdentity = try XCTUnwrap(store.latestSnapshotsByLibrary[libraryID]?.documents[old]?.filesystemIdentity)

        try await withEmbeddedService(for: store) { _, client, _ in
            let tools = try await client.listTools()
            XCTAssertTrue(tools.contains("move_document"))
            XCTAssertFalse(tools.contains("research_web"))
            var args: [String: MCP.Value] = [
                "library_id": .string(libraryID.uuidString), "path": .string(old.relativePath),
                "destination_path": .string(new.relativePath), "expected_revision": .string(revision),
                "meta": .object(["agent": .string("Librarian")])
            ]
            let preview = try await client.callTool("move_document", arguments: args)
            XCTAssertFalse(preview.isError, preview.rawText)
            let proposal = try JSONDecoder().decode(MCPMoveDocumentResponse.self, from: Data(preview.rawText.utf8))
            XCTAssertTrue(proposal.preview)
            XCTAssertFalse(proposal.applied)
            XCTAssertEqual(proposal.resultingRevision, revision)
            XCTAssertEqual(proposal.path, old.relativePath)
            XCTAssertEqual(proposal.destinationPath, new.relativePath)
            XCTAssertFalse(proposal.requiresLinkConsent)
            XCTAssertEqual(proposal.linkChanges, [
                .init(path: "index.md", link: "plans/migration.md", effect: .broken, replacement: "notes/migration.md")
            ])
            XCTAssertTrue(proposal.repairs.isEmpty)
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), before)
            XCTAssertEqual(try edits.records(), [])
            XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)
            XCTAssertTrue(store.reviewInboxEntries.isEmpty)
            XCTAssertTrue(store.isFavorite(old))
            XCTAssertEqual(store.documentsCursor, old)
            let previewState = try await requireDocumentState(in: inbox, for: old)
            XCTAssertEqual(previewState, original)
            let pendingNotes = try await store.privateNoteStore.notes(for: old)
            XCTAssertEqual(pendingNotes, [privateNote])
            let pendingThreads = try await store.sharedCommentStore.threads(for: old)
            XCTAssertEqual(pendingThreads, [thread])

            args["preview_id"] = .string(proposal.previewID)
            args["preview"] = .bool(false)
            let commit = try await client.callTool("move_document", arguments: args)
            XCTAssertFalse(commit.isError, commit.rawText)
            for result in [preview, commit] {
                for secret in ["Private marker", "Shared marker", fixture.baseDir.path, "PrivateVault", "EXCLUDED_GIT_TOKEN"] {
                    XCTAssertFalse(result.rawText.contains(secret), result.rawText)
                }
            }
            let move = try JSONDecoder().decode(MCPMoveDocumentResponse.self, from: Data(commit.rawText.utf8))
            XCTAssertTrue(move.applied)
            XCTAssertFalse(move.preview)
            XCTAssertEqual(move.previewID, proposal.previewID)
            XCTAssertEqual(move.linkChanges, proposal.linkChanges)
            XCTAssertEqual(move.repairs.map(\.path), ["index.md"])
            XCTAssertEqual(move.repairs.first?.reviewQueued, true)
            XCTAssertTrue(move.remainingRepairs.isEmpty)
            var expected = before
            expected[new.relativePath] = expected.removeValue(forKey: old.relativePath)
            let index = try XCTUnwrap(before["index.md"])
            expected["index.md"] = Data(String(decoding: index, as: UTF8.self)
                .replacingOccurrences(of: old.relativePath, with: new.relativePath).utf8)
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), expected)
            XCTAssertEqual(store.latestSnapshotsByLibrary[libraryID]?.documents[new]?.filesystemIdentity, previousIdentity)
            XCTAssertNil(store.latestSnapshotsByLibrary[libraryID]?.documents[old])
            XCTAssertEqual(store.documentsCursor, new)
            XCTAssertTrue(store.isFavorite(new))
            XCTAssertFalse(store.isFavorite(old))
            let movedAnchor = try await store.readingPositions.database.anchor(for: new)
            XCTAssertEqual(movedAnchor, position)
            let notes = try await store.privateNoteStore.notes(for: new)
            XCTAssertEqual(notes.map(\.id), [privateNote.id])
            let comments = try await client.callTool("get_comments", arguments: [
                "library_id": .string(libraryID.uuidString), "path": .string(new.relativePath)
            ])
            XCTAssertTrue(comments.rawText.contains("Shared marker"), comments.rawText)
            XCTAssertFalse(comments.rawText.contains("Private marker"))
            let movedState = try await requireDocumentState(in: inbox, for: new)
            let approval = await review.currentApprovalStatus(for: movedState)
            XCTAssertEqual(approval, .approved(.init(documentID: new, authority: authority, approvedAt: approvedAt)))
            let activity = try edits.records()
            XCTAssertEqual(activity.map(\.operation), [.move, .update])
            XCTAssertEqual(activity.map(\.path), [new.relativePath, "index.md"])
            XCTAssertEqual(activity.first?.previousPath, old.relativePath)
            XCTAssertEqual(activity.compactMap(\.metadata?.agent), ["Librarian", "Librarian"])
            await store.drainMCPReviewQueue()
            await store.refreshReviewInboxFromStore()
            XCTAssertEqual(store.reviewInboxEntries.map(\.documentID.relativePath), ["index.md"])
        }
    }
}

extension MCPEmbeddedHTTPJourneyTests {
    private func moveArguments(_ library: UUID, fixture: CanonicalFixture, to destination: String = "notes/migration.md") -> [String: MCP.Value] {
        [
            "library_id": .string(library.uuidString), "path": .string("plans/migration.md"),
            "destination_path": .string(destination),
            "expected_revision": .string(DocumentRevisionHasher.sha256Hex(data: Data(fixture.initialPlanText.utf8)))
        ]
    }

    private func expectRefusal(
        _ client: LoopbackMCPClient, _ args: [String: MCP.Value], _ code: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let result = try await client.callTool("move_document", arguments: args)
        XCTAssertTrue(result.isError, result.rawText, file: file, line: line)
        XCTAssertEqual(result.payload["error"]?.objectValue?["code"]?.stringValue, code, result.rawText, file: file, line: line)
        for secret in ["PRIVATE_VAULT_SECRET", "EXCLUDED_DRAFT_TOKEN", "Private marker", "PrivateVault", "editor-drafts", "AppSupport"] {
            XCTAssertFalse(result.rawText.contains(secret), result.rawText, file: file, line: line)
        }
    }

    func testMoveValidatesBothPathsAndGrantWithoutExposingOrChangingExcludedFiles() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPMoveAccess")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }
        let fm = FileManager.default
        func url(_ path: String) -> URL { fixture.sharedRoot.appendingPathComponent(path) }
        try fm.createSymbolicLink(at: url("other"), withDestinationURL: fixture.privateRoot)
        try fm.createDirectory(at: url("folder.md"), withIntermediateDirectories: false)
        try fm.createDirectory(at: url("hidden"), withIntermediateDirectories: false)
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: url("folder.md").path)
        defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url("folder.md").path) }
        var hidden = url("hidden")
        var flags = URLResourceValues()
        flags.isHidden = true
        try hidden.setResourceValues(flags)
        let exclude = "private-drafts/scratch.md"
        let excluded = "EXCLUDED_DRAFT_TOKEN [Migration](../plans/migration.md)"
        try Data(excluded.utf8).write(to: url(exclude))
        let (store, _, privateID, library) = try await bootstrapBaselinedWorkspace(fixture: fixture)
        defer { store.shutdownMonitoring() }
        XCTAssertTrue(store.updateLibraryExclusions(id: library, exclusions: ["private-drafts"]))
        await store.lastMonitoringTask?.value
        let settled = await waitUntil {
            store.scanningLibraryIDs.isEmpty && store.documentsByLibrary[library]?.contains { $0.relativePath == exclude } == false
        }
        XCTAssertTrue(settled)
        let before = try canonicalDirectorySnapshot(at: fixture.sharedRoot)
        let privateBefore = try canonicalDirectorySnapshot(at: fixture.privateRoot)
        try await withEmbeddedService(for: store) { _, client, _ in
            let args = self.moveArguments(library, fixture: fixture)
            func changing(_ key: String, _ value: MCP.Value) -> [String: MCP.Value] {
                args.merging([key: value]) { _, new in new }
            }
            for (path, code) in [
                ("/tmp/b.md", "invalid_path"), ("../b.md", "invalid_path"), ("plans//b.md", "invalid_path"),
                ("plans/./b.md", "invalid_path"), ("plans/migration.md", "invalid_path"), ("foo.md/", "invalid_path"),
                ("Private Vault:outside.md", "invalid_path"), ("hidden/b.md", "invalid_path"),
                ("other/b.md", "invalid_path"), ("notes/archive.md", "conflict"), ("missing/b.md", "not_found"),
                ("folder.md/b.md", "access_denied"), ("plans/other.markdown", "invalid_path"), ("b.html", "unsupported_format"),
                ("file.txt", "unsupported_format"), (".hidden.md", "invalid_path"), ("a.app/b.md", "invalid_path"),
                ("private-drafts/b.md", "invalid_path"), (".git/b.md", "invalid_path"), ("escape-link.md", "conflict")
            ] {
                try await self.expectRefusal(client, changing("destination_path", .string(path)), code)
            }
            for path in [exclude, ".git/internal.md", "escape-link.md", "other/secret.md", "folder.md", "../outside.md"] {
                try await self.expectRefusal(client, changing("path", .string(path)), "invalid_path")
            }
            try await self.expectRefusal(client, changing("library_id", .string(privateID.uuidString)), "access_denied")
            try await self.expectRefusal(client, changing("destination_library_id", .string(privateID.uuidString)), "invalid_arguments")
            try await self.expectRefusal(client, changing("expected_revision", .string("bad")), "invalid_arguments")
            try await self.expectRefusal(client, changing("preview", .bool(false)), "invalid_arguments")
            try await self.expectRefusal(client, changing("allow_unrepaired_links", .string("yes")), "invalid_arguments")
            var optional = changing("preview", .null)
            optional["preview_id"] = .null
            let preview = try await client.callTool("move_document", arguments: optional)
            optional["preview"] = .bool(false)
            try await self.expectRefusal(client, optional, "invalid_arguments")
            XCTAssertFalse(preview.isError, preview.rawText)
            XCTAssertEqual(preview.payload["preview"]?.boolValue, true)
            XCTAssertFalse(preview.rawText.contains("private-drafts"))
            XCTAssertFalse(preview.rawText.contains("EXCLUDED_DRAFT_TOKEN"))
            XCTAssertEqual(preview.payload["skipped_count"]?.intValue, 0)
            let token = try XCTUnwrap(preview.payload["preview_id"])
            var commit = changing("preview", .bool(false))
            commit["preview_id"] = token
            XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: library))
            try await self.expectRefusal(client, args, "write_access_required")
            try await self.expectRefusal(client, commit, "write_access_required")
            XCTAssertTrue(store.setMCPAccessLevel(.off, for: library))
            try await self.expectRefusal(client, commit, "access_denied")
            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library))
            try await self.expectRefusal(client, commit, "conflict")
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), before)
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.privateRoot), privateBefore)
            XCTAssertFalse(fm.fileExists(atPath: url("missing").path))
            XCTAssertTrue(try AgentEditStore(stateURL: fixture.stateURL).records().isEmpty)
        }
    }

    func testMoveRefusesStaleRevisionsChangedLinkPlansAndNewDestinations() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveStale")
        let (fixture, store) = (workspace.fixture, workspace.store)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        try await withEmbeddedService(for: store) { _, client, _ in
            var args = self.moveArguments(workspace.sharedLibraryID, fixture: fixture)
            let proposal = try await client.callTool("move_document", arguments: args)
            let token = try XCTUnwrap(proposal.payload["preview_id"], proposal.rawText)
            args["preview"] = .bool(false)
            args["preview_id"] = .string(String(repeating: "0", count: 64))
            try await self.expectRefusal(client, args, "conflict")
            args["preview_id"] = token
            args["destination_path"] = .string("notes/elsewhere.md")
            try await self.expectRefusal(client, args, "conflict")
            args["destination_path"] = .string("notes/migration.md")
            let destination = fixture.sharedRoot.appendingPathComponent("notes/migration.md")
            let occupant = Data("Concurrent save".utf8)
            try occupant.write(to: destination)
            try await self.expectRefusal(client, args, "conflict")
            XCTAssertEqual(try Data(contentsOf: destination), occupant)
            try FileManager.default.removeItem(at: destination)

            let referrer = fixture.sharedRoot.appendingPathComponent("index.md")
            let linkedBytes = try Data(contentsOf: referrer)
            try linkedBytes.write(to: referrer, options: .atomic)
            try await self.expectRefusal(client, args, "conflict")
            try Data("[New link](plans/migration.md)".utf8).write(to: referrer)
            try await self.expectRefusal(client, args, "conflict")
            try occupant.write(to: fixture.planURL)
            let stale = try await client.callTool("move_document", arguments: args)
            let error = try XCTUnwrap(stale.payload["error"]?.objectValue, stale.rawText)
            XCTAssertEqual(error["code"]?.stringValue, "conflict")
            XCTAssertEqual(error["current_revision"]?.stringValue, DocumentRevisionHasher.sha256Hex(data: occupant))
            XCTAssertEqual(try Data(contentsOf: fixture.planURL), occupant)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
            XCTAssertTrue(try AgentEditStore(stateURL: fixture.stateURL).records().isEmpty)
        }
    }
}

extension MCPEmbeddedHTTPJourneyTests {
    func testMoveChecksDraftsQueuedReviewsAndDestinationHistoryAgainAtCommit() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveDrafts")
        let (fixture, store, id) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        let before = try canonicalDirectorySnapshot(at: fixture.sharedRoot)
        let source = DocumentID(libraryID: id, relativePath: "plans/migration.md")
        let target = DocumentID(libraryID: id, relativePath: "notes/migration.md")
        let index = DocumentID(libraryID: id, relativePath: "index.md")
        let library = try XCTUnwrap(store.library(for: id))
        let revision = DocumentRevisionHasher.sha256Hex(data: Data(fixture.initialPlanText.utf8))
        let anchor = try XCTUnwrap(TextQuoteAnchor.capture(
            in: fixture.initialPlanText, range: NSRange(location: 2, length: 9), surface: .markdownSource, revision: revision
        ))
        try await withEmbeddedService(for: store) { _, client, _ in
            let args = self.moveArguments(id, fixture: fixture)
            let preview = try await client.callTool("move_document", arguments: args)
            var commit = args
            commit["preview"] = .bool(false)
            commit["preview_id"] = try XCTUnwrap(preview.payload["preview_id"], preview.rawText)

            for affected in [source, target, index] {
                let draft = EditorDraft(documentID: affected, baseRawData: before[affected.relativePath] ?? Data(), editedText: "Private marker")
                _ = try await store.editorDraftStore.save(draft)
                try await self.expectRefusal(client, args, "conflict")
                try await self.expectRefusal(client, commit, "conflict")
                let drafts = await store.editorDraftStore.listDrafts(forLibraryID: id)
                XCTAssertEqual(drafts.map(\.documentID), [affected])
                _ = try await store.editorDraftStore.discard(for: affected)
            }

            store.organizingItem = true
            try await self.expectRefusal(client, commit, "conflict")
            store.organizingItem = false
            let question = DocumentReviewFormatting.documentKey(for: index)
            let selection = ReviewSelectionContext(
                selectionID: "sample", documentID: question, revision: .init(revision: revision, revisionGeneration: 1), quote: "Migration"
            )
            store.reviewDraftSession.draftStore.openComposer(for: question, selection: selection)
            store.reviewDraftSession.draftStore.updateComposerBody("Private marker", for: question)
            try await self.expectRefusal(client, commit, "conflict")
            XCTAssertEqual(store.reviewDraftSession.draftStore.bucket(for: question).composer.body, "Private marker")
            store.reviewDraftSession.draftStore = .init()

            store.stopMCPReviewQueueMonitoring()
            XCTAssertTrue(try store.mcpReviewQueue.submit(library: library, path: source.relativePath, revision: revision))
            try await self.expectRefusal(client, commit, "conflict")
            XCTAssertEqual(try store.mcpReviewQueue.pendingRequests().map(\.path), [source.relativePath])
            try store.mcpReviewQueue.removeLibrary(id)

            let note = try await store.privateNoteStore.createNote(documentID: target, anchor: anchor, body: "Private marker")
            let conflict = try await client.callTool("move_document", arguments: commit)
            let occupied = try await client.callTool("move_document", arguments: self.moveArguments(id, fixture: fixture, to: "index.md"))
            XCTAssertTrue(conflict.isError, conflict.rawText)
            XCTAssertEqual(conflict.rawText, occupied.rawText)
            let retained = try await store.privateNoteStore.notes(for: target)
            XCTAssertEqual(retained, [note])
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), before)
            XCTAssertTrue(try AgentEditStore(stateURL: fixture.stateURL).records().isEmpty)
        }
    }

    func testMoveDoesNotExposeOrSaveLiveEditorText() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveEditor")
        let (fixture, store, library) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        let editor = AppEditorController(store: store, session: MarkdownEditorSession(
            stateURL: fixture.stateURL, draftStore: store.editorDraftStore, draftDebounceNanoseconds: 10_000_000_000
        ))
        store.sourceEditor = editor
        let source = DocumentID(libraryID: library, relativePath: "plans/migration.md")
        try await withEmbeddedService(for: store) { _, client, _ in
            let args = self.moveArguments(library, fixture: fixture)
            let preview = try await client.callTool("move_document", arguments: args)
            var commit = args
            commit["preview"] = .bool(false)
            commit["preview_id"] = try XCTUnwrap(preview.payload["preview_id"], preview.rawText)
            store.openDocument(source)
            await store.loadTask?.value
            editor.beginEditing()
            let opened = await self.waitUntil { editor.isEditing }
            XCTAssertTrue(opened)
            editor.text = "Private marker"
            try await self.expectRefusal(client, args, "conflict")
            try await self.expectRefusal(client, commit, "conflict")
            XCTAssertEqual(editor.text, "Private marker")
            XCTAssertEqual(store.currentDocumentID, source)
            XCTAssertEqual(try String(contentsOf: fixture.planURL, encoding: .utf8), fixture.initialPlanText)
        }
    }

    func testMoveRequiresAcknowledgementForManualLinksAndNeverRewritesTheMovedNote() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveManual")
        let (fixture, store, id) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: id, automaticReview: false))
        try await withEmbeddedService(for: store) { _, client, _ in
            let newPath = "plans/Release day.md"
            var args = self.moveArguments(id, fixture: fixture, to: newPath)
            let preview = try await client.callTool("move_document", arguments: args)
            let proposal = try JSONDecoder().decode(MCPMoveDocumentResponse.self, from: Data(preview.rawText.utf8))
            XCTAssertTrue(proposal.requiresLinkConsent)
            XCTAssertEqual(proposal.skippedCount, 0)
            XCTAssertEqual(proposal.linkChanges.count, 2)
            XCTAssertEqual(proposal.linkChanges.compactMap(\.replacement), ["plans/Release%20day.md"])
            XCTAssertTrue(proposal.linkChanges.contains { $0.replacement == nil && $0.link.contains("migration") })
            args["preview"] = .bool(false)
            args["preview_id"] = .string(proposal.previewID)
            try await self.expectRefusal(client, args, "conflict")
            XCTAssertEqual(try String(contentsOf: fixture.planURL, encoding: .utf8), fixture.initialPlanText)
            args["allow_unrepaired_links"] = .bool(true)
            let commit = try await client.callTool("move_document", arguments: args)
            XCTAssertFalse(commit.isError, commit.rawText)
            let result = try JSONDecoder().decode(MCPMoveDocumentResponse.self, from: Data(commit.rawText.utf8))
            XCTAssertTrue(result.applied)
            XCTAssertEqual(result.repairs.first?.reviewQueued, false)
            let target = fixture.sharedRoot.appendingPathComponent(newPath)
            XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), fixture.initialPlanText)
            let index = try String(contentsOf: fixture.sharedRoot.appendingPathComponent("index.md"), encoding: .utf8)
            XCTAssertTrue(index.contains("](plans/Release%20day.md)"))
            XCTAssertTrue(index.contains("[[migration#Phase 1|Start]]"))
            XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        }
    }

    func testMoveReportsIncompleteScanWithoutNamingSkippedItems() async throws {
        let fixture = try makeCanonicalFixture(prefix: "MCPMoveIncomplete")
        defer { try? FileManager.default.removeItem(at: fixture.baseDir) }
        let skipped = fixture.sharedRoot.appendingPathComponent("Oversized.md")
        try Data(repeating: 65, count: MCPInputLimits.default.maxContentBytes + 1).write(to: skipped)
        let (store, _, _, id) = try await bootstrapBaselinedWorkspace(fixture: fixture)
        defer { store.shutdownMonitoring() }
        try await withEmbeddedService(for: store) { _, client, _ in
            var args = self.moveArguments(id, fixture: fixture)
            let preview = try await client.callTool("move_document", arguments: args)
            XCTAssertFalse(preview.isError, preview.rawText)
            XCTAssertFalse(preview.rawText.contains("Oversized.md"))
            XCTAssertEqual(preview.payload["skipped_count"]?.intValue, 1)
            XCTAssertEqual(preview.payload["requires_link_consent"]?.boolValue, true)
            let changes = try XCTUnwrap(preview.payload["link_changes"]?.arrayValue)
            XCTAssertEqual(changes.count, 1)
            XCTAssertNil(changes.first?.objectValue?["replacement"])
            args["preview"] = .bool(false)
            args["preview_id"] = try XCTUnwrap(preview.payload["preview_id"])
            try await self.expectRefusal(client, args, "conflict")
            XCTAssertEqual(try String(contentsOf: fixture.planURL, encoding: .utf8), fixture.initialPlanText)
        }
    }
}

extension MCPEmbeddedHTTPJourneyTests {
    func testMoveRechecksAccessBeforeRenameAndBeforeDisclosingACommittedMove() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveRevocation")
        let (fixture, store, library) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        let old = "notes/archive.md"
        let new = "notes/Archive.md"
        let bytes = try Data(contentsOf: fixture.sharedRoot.appendingPathComponent(old))
        func request(_ id: String? = nil) -> MCPMoveDocumentRequest {
            MCPMoveDocumentRequest(
                libraryID: library, path: old, destinationPath: new,
                expectedRevision: DocumentRevisionHasher.sha256Hex(data: bytes), preview: id == nil, previewID: id
            )
        }
        let before = try canonicalDirectorySnapshot(at: fixture.sharedRoot)
        for revokeBeforeMove in [true, false] {
            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library, automaticReview: false))
            var handler = store.makeMCPToolHandler()
            let proposal = try await handler.moveDocument(request())
            let coordinate = try XCTUnwrap(handler.coordinateMove)
            handler.coordinateMove = { plan in
                if revokeBeforeMove { XCTAssertTrue(store.setMCPAccessLevel(.off, for: library)) }
                let result = try await coordinate(plan)
                if !revokeBeforeMove { XCTAssertTrue(store.setMCPAccessLevel(.off, for: library)) }
                return result
            }
            do {
                _ = try await handler.moveDocument(request(proposal.previewID))
                XCTFail("A revoked grant cannot return move details.")
            } catch let error as MCPToolExecutionError {
                XCTAssertEqual(error.code, .accessDenied)
                XCTAssertFalse(error.message.contains(fixture.baseDir.path))
                XCTAssertFalse(error.message.contains(old))
                XCTAssertFalse(error.message.contains(new))
                XCTAssertEqual(error.message.contains("Don’t repeat"), !revokeBeforeMove)
            }
            var expected = before
            if !revokeBeforeMove { expected[new] = expected.removeValue(forKey: old) }
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), expected)
        }
    }
}

extension MCPEmbeddedHTTPJourneyTests {
    func testMoveRefusesOpenFinderNoteAndItsRecoveryDraftAfterClosing() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveStandalone")
        let (fixture, store, id) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        let windows = MarkdownWindows()
        windows.store = store
        windows.present = { _ in }
        defer {
            windows.windows.removeAll()
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        let before = try canonicalDirectorySnapshot(at: fixture.sharedRoot)
        try await withEmbeddedService(for: store) { _, client, _ in
            let args = self.moveArguments(id, fixture: fixture)
            let preview = try await client.callTool("move_document", arguments: args)
            var commit = args
            commit["preview"] = .bool(false)
            commit["preview_id"] = try XCTUnwrap(preview.payload["preview_id"], preview.rawText)

            // A referring note was open before its parent became a library.
            let url = fixture.sharedRoot.appendingPathComponent("index.md").resolvingSymlinksInPath()
            let file = try MarkdownTarget.standalone(url)
            let opened = try await windows.openIfStandalone(file, heading: nil)
            XCTAssertTrue(opened)
            let window = try XCTUnwrap(windows.windows[url])
            try await self.expectRefusal(client, commit, "conflict")
            await window.edit()
            window.session.updateText("Private marker")
            _ = await window.session.close()
            windows.windows.removeAll()
            try await self.expectRefusal(client, args, "conflict")
            try await self.expectRefusal(client, commit, "conflict")
            let drafts = await store.looseDrafts.listDrafts(forLibraryID: file.id.libraryID)
            XCTAssertEqual(drafts.map(\.documentID), [file.id])
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), before)
        }
    }

    func testMoveLeavesPendingFolderRecoveryAndHeldPositionsUntouched() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveHeld")
        let (fixture, store, id) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        let before = try canonicalDirectorySnapshot(at: fixture.sharedRoot)
        let held = DocumentID(libraryID: id, relativePath: "notes/migration.md")
        let old = DocumentID(libraryID: id, relativePath: "former.md")
        try await withEmbeddedService(for: store) { _, client, _ in
            let args = self.moveArguments(id, fixture: fixture)
            let proposal = try await client.callTool("move_document", arguments: args)
            var commit = args
            commit["preview_id"] = try XCTUnwrap(proposal.payload["preview_id"], proposal.rawText)
            commit["preview"] = .bool(false)
            store.recoveringMoves.insert(id)
            try await self.expectRefusal(client, commit, "conflict")
            store.recoveringMoves.remove(id)
            var receipt = WorkspaceMoveReceipt(generation: nil)
            receipt.protectReviewPaths(in: [.init(
                libraryID: id, wasInitialBaseline: false, reconnectedFromDisconnected: false,
                baselinedDocuments: [], addedDocuments: [held], changedDocuments: [], renamedDocuments: [],
                deletedDocuments: [], excludedDocuments: [], restoredDocuments: [], unchangedCount: 0, reconciledAt: Date()
            )])
            store.workspaceMoves[id] = receipt
            try await self.expectRefusal(client, commit, "conflict")
            XCTAssertEqual(store.workspaceMoves[id], receipt)
            store.workspaceMoves[id] = nil

            let positions = store.readingPositions.database
            let rename = ReadingPositionStore.Rename([old: held], in: id, operationID: UUID(), stagedAt: Date())
            let marker = ReadingAnchor(snippet: "Private marker")
            positions.enqueueHeld([held: ((marker, Date()), rename)], retrying: []) { XCTFail($0.localizedDescription) }
            positions.waitForWrites()
            try await self.expectRefusal(client, args, "conflict")
            try await self.expectRefusal(client, commit, "conflict")
            let retained = try await positions.heldAnchor(for: held, after: rename)
            XCTAssertEqual(retained, marker)
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), before)
        }
    }

    func testMoveChecksOtherSpellingsOfTheDestinationOnCaseInsensitiveVolumes() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveAliases")
        let (fixture, store, id) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        let volume = try fixture.sharedRoot.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        try XCTSkipIf(volume.volumeSupportsCaseSensitiveNames == true, "Requires a case-insensitive volume.")
        let before = try canonicalDirectorySnapshot(at: fixture.sharedRoot)
        let library = try XCTUnwrap(store.library(for: id))
        let alias = DocumentID(libraryID: id, relativePath: "notes/Migration.md")
        let revision = DocumentRevisionHasher.sha256Hex(data: Data(fixture.initialPlanText.utf8))
        try await withEmbeddedService(for: store) { _, client, _ in
            var args = self.moveArguments(id, fixture: fixture)
            let preview = try await client.callTool("move_document", arguments: args)
            args["preview_id"] = try XCTUnwrap(preview.payload["preview_id"], preview.rawText)
            args["preview"] = .bool(false)
            let draft = EditorDraft(documentID: alias, baseRawData: Data(), editedText: "Private marker")
            _ = try await store.editorDraftStore.save(draft)
            try await self.expectRefusal(client, args, "conflict")
            _ = try await store.editorDraftStore.discard(for: alias)
            store.stopMCPReviewQueueMonitoring()
            XCTAssertTrue(try store.mcpReviewQueue.submit(library: library, path: alias.relativePath, revision: revision))
            try await self.expectRefusal(client, args, "conflict")
            try store.mcpReviewQueue.removeLibrary(id)
            let anchor = try XCTUnwrap(TextQuoteAnchor.capture(
                in: fixture.initialPlanText, range: NSRange(location: 2, length: 9), surface: .markdownSource, revision: revision
            ))
            let record = try await store.privateNoteStore.createNote(documentID: alias, anchor: anchor, body: "Private marker")
            try await self.expectRefusal(client, args, "conflict")
            let retained = try await store.privateNoteStore.notes(for: alias)
            XCTAssertEqual(retained, [record])
            XCTAssertEqual(try canonicalDirectorySnapshot(at: fixture.sharedRoot), before)
        }
    }
}

extension MCPEmbeddedHTTPJourneyTests {
    func testMoveWhileWaitingForDiskAllowsReadingButStopsForNewReviewWork() async throws {
        let workspace = try await bootstrapBaselinedWorkspace(prefix: "MCPMoveWhileReading")
        let (fixture, store, id) = (workspace.fixture, workspace.store, workspace.sharedLibraryID)
        defer {
            store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: fixture.baseDir)
        }
        let handler = store.makeMCPToolHandler()
        let identity = try XCTUnwrap(store.latestSnapshotsByLibrary[id]?.scannedRootIdentity)
        let old = DocumentID(libraryID: id, relativePath: "plans/migration.md")
        let reading = DocumentID(libraryID: id, relativePath: "notes/archive.md")
        let revision = DocumentRevisionHasher.sha256Hex(data: Data(fixture.initialPlanText.utf8))
        func request(_ previewID: String? = nil) -> MCPMoveDocumentRequest {
            MCPMoveDocumentRequest(
                libraryID: id, path: old.relativePath, destinationPath: "notes/migration.md", expectedRevision: revision,
                preview: previewID == nil, previewID: previewID
            )
        }
        let preview = try await handler.moveDocument(request())
        for startDraft in [true, false] {
            let fd = try LibraryMutationLock.acquire(root: identity, stateURL: fixture.stateURL, exclusive: true, timeout: 1)
            let pending = Task { try await handler.moveDocument(request(preview.previewID)) }
            let waiting = await waitUntil(timeout: 1) { store.pendingMove != nil }
            XCTAssertTrue(waiting)
            if startDraft {
                let key = DocumentReviewFormatting.documentKey(for: old)
                let selection = ReviewSelectionContext(
                    selectionID: "sample", documentID: key, revision: .init(revision: revision, revisionGeneration: 1), quote: "Migration"
                )
                store.reviewDraftSession.draftStore.openComposer(for: key, selection: selection)
                store.reviewDraftSession.draftStore.updateComposerBody("Private marker", for: key)
            } else {
                store.openDocument(reading)
                await store.loadTask?.value
            }
            await Task.yield()
            close(fd)
            if startDraft {
                do {
                    _ = try await pending.value
                    XCTFail("A draft started while waiting for the file lock.")
                } catch let error as MCPToolExecutionError {
                    XCTAssertEqual(error.code, .conflict)
                }
                XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.planURL.path))
                store.reviewDraftSession.draftStore = .init()
            } else {
                let result = try await pending.value
                XCTAssertTrue(result.applied)
                XCTAssertTrue(result.remainingRepairs.isEmpty)
                XCTAssertEqual(result.repairs.map(\.path), ["index.md"])
                XCTAssertEqual(store.currentDocumentID, reading)
            }
        }
    }
}
