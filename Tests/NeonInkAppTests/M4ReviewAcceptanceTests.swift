import Foundation
@testable import NeonInkCore
import NeonInkKit
@testable import NeonInkMCP
@testable import NeonInkRendering
import Synchronization
import XCTest

/// Lean, deterministic end-to-end M4 acceptance tests spanning real core stores and
/// live `MCPLiveToolHandler` directly (without HTTP/MCP clients).
final class M4ReviewAcceptanceTests: XCTestCase {
    // MARK: - Integrated Core Harness

    private struct M4Harness {
        let workspaceDir: URL
        let libraryRoot: URL
        let stateURL: URL
        let library: LibraryRecord
        let reviewQueue: MCPReviewQueue
        let reviewInboxStore: ReviewInboxStore
        let revisionReviewStore: RevisionReviewStore
        let commentStore: SharedCommentStore
        let privateNoteStore: PrivateNoteStore
        let handler: MCPLiveToolHandler
        let scanner: LibrarySnapshotScanner
        var lastSnapshot: LibrarySnapshot

        static func make(prefix: String, automaticReview: Bool? = true) async throws -> M4Harness {
            let rawDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
            let fm = FileManager.default
            try fm.createDirectory(at: rawDir, withIntermediateDirectories: true)
            var ready = false
            defer {
                if !ready { try? fm.removeItem(at: rawDir) }
            }

            let workspaceDir = LibraryFileSystem.canonicalDirectoryURL(for: rawDir)
            let appSupportDir = workspaceDir.appendingPathComponent("AppSupport", isDirectory: true)
            let libraryRoot = workspaceDir.appendingPathComponent("ProjectWorkspace", isDirectory: true)
            try fm.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: libraryRoot, withIntermediateDirectories: true)

            let canonicalAppSupport = LibraryFileSystem.canonicalDirectoryURL(for: appSupportDir)
            let canonicalLibraryRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraryRoot)

            // Pre-existing personal note verifies initial baseline stays silent and out of Inbox.
            let personalNoteURL = canonicalLibraryRoot.appendingPathComponent("notes/personal.md", isDirectory: false)
            try fm.createDirectory(
                at: personalNoteURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("# Personal Journal\n\nQuiet existing note.\n".utf8).write(to: personalNoteURL, options: .atomic)

            let library = LibraryRecord(displayName: "Project Workspace", rootPath: canonicalLibraryRoot.path)
            let stateURL = canonicalAppSupport.appendingPathComponent("state.json", isDirectory: false)
            let persistence = PersistenceStore(fileURL: stateURL)
            try persistence.save(
                AppStateSnapshot(
                    libraries: [library],
                    selectedSidebar: .library(library.id)
                )
            )

            let accessStore = MCPAccessStore(stateURL: stateURL)
            try accessStore.setAccessLevel(.readWrite, for: library.id, matching: library, automaticReview: automaticReview)

            let reviewQueue = MCPReviewQueue(stateURL: stateURL)
            let reviewInboxStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
            let revisionReviewStore = try RevisionReviewStore(stateURL: stateURL)
            let commentStore = SharedCommentStore(stateURL: stateURL)
            let privateNoteStore = PrivateNoteStore(stateURL: stateURL)
            let handler = MCPLiveToolHandler(
                accessStore: accessStore,
                reviewQueue: reviewQueue,
                commentStore: commentStore
            )

            let scanner = LibrarySnapshotScanner()
            let initialSnapshot = try await scanner.scanSnapshot(for: library).get()
            _ = try await reviewInboxStore.reconcile(
                ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                    from: initialSnapshot,
                    reconciliation: nil,
                    activeExclusions: library.exclusions
                )
            )

            ready = true
            return M4Harness(
                workspaceDir: workspaceDir,
                libraryRoot: canonicalLibraryRoot,
                stateURL: stateURL,
                library: library,
                reviewQueue: reviewQueue,
                reviewInboxStore: reviewInboxStore,
                revisionReviewStore: revisionReviewStore,
                commentStore: commentStore,
                privateNoteStore: privateNoteStore,
                handler: handler,
                scanner: scanner,
                lastSnapshot: initialSnapshot
            )
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: workspaceDir)
        }

        func documentID(_ relativePath: String) -> DocumentID {
            DocumentID(libraryID: library.id, relativePath: relativePath)
        }

        /// Reconciles disk changes into `ReviewInboxStore`, observes changed authorities in
        /// `RevisionReviewStore`, and drains validated `MCPReviewQueue` submissions.
        @discardableResult
        mutating func reconcileAndDeliver(
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> ReviewReconcileSummary {
            let currentSnapshot = try await scanner.scanSnapshot(for: library).get()
            let reconciliation = LibraryReconciler.reconcile(previous: lastSnapshot, current: currentSnapshot)
            lastSnapshot = currentSnapshot

            let summary = try await reviewInboxStore.reconcile(
                ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                    from: currentSnapshot,
                    reconciliation: reconciliation,
                    activeExclusions: library.exclusions
                )
            )

            let presentDocs = await reviewInboxStore.documents(in: library.id, filter: .allPresent)
            for docState in presentDocs {
                _ = try await revisionReviewStore.observeDocumentState(docState)
            }

            for request in try reviewQueue.pendingRequests(forLibraryID: library.id) {
                switch MCPReviewQueue.validateOnDisk(request, in: library) {
                case .matchesCurrentDisk:
                    let outcome = try await reviewInboxStore.applyReviewRequest(
                        documentID: request.documentID,
                        expectedRevision: request.revision,
                        at: request.requestedAt,
                        metadata: request.metadata,
                        isAutomatic: request.isAutomatic
                    )
                    switch outcome {
                    case .requested, .alreadyRequested:
                        try reviewQueue.complete(request, resolution: .applied)
                    case .alreadyReviewed:
                        try reviewQueue.complete(request, resolution: .alreadyReviewed)
                    case .rejected(let rejection):
                        XCTFail("Unexpected inbox rejection for \(request.path): \(rejection)", file: file, line: line)
                    }
                case .stale:
                    try reviewQueue.complete(request, resolution: .stale)
                case .libraryUnavailable:
                    XCTFail("Library unexpectedly unavailable during delivery.", file: file, line: line)
                }
            }

            return summary
        }

        func reviewState(
            for relativePath: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> ReviewDocumentState {
            let state = await reviewInboxStore.documentState(for: documentID(relativePath))
            return try XCTUnwrap(state, "Missing ReviewDocumentState for \(relativePath)", file: file, line: line)
        }

        func inboxRows() async -> [ReviewInboxRowItem] {
            let present = await reviewInboxStore.documents(in: library.id, filter: .allPresent)
            return ReviewInboxPresentationAdapter.makeRowItems(
                from: present,
                libraryNamesByID: [library.id: library.displayName]
            )
        }

        func loadRenderedMarkdown(
            at relativePath: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws -> (sourceText: String, revision: String, visibleText: String) {
            let loaded = try DocumentLoader.load(documentID: documentID(relativePath), in: library)
            let parsed = try XCTUnwrap(loaded.parsedDocument, "Expected parsed Markdown for \(relativePath)", file: file, line: line)
            let rendered = await MarkdownDocumentRenderer.render(
                document: parsed,
                outline: loaded.outline,
                snapshot: AppearancePreferences.default.snapshot(for: .light),
                contentWidth: 680
            )
            return (loaded.sourceText, loaded.contentRevision, rendered.attributedString.string)
        }

        func loadExtractedHTML(at relativePath: String) throws -> (sourceText: String, revision: String, visibleText: String) {
            let loaded = try DocumentLoader.load(documentID: documentID(relativePath), in: library)
            let extracted = MCPHTMLTextExtractor.extract(
                from: loaded.sourceText,
                fallbackTitle: loaded.id.fileName
            )
            let visibleText = extracted.visibleLines.map(\.text).joined(separator: "\n")
            return (loaded.sourceText, loaded.contentRevision, visibleText)
        }

        func assertCommentsPrivacy(
            _ response: MCPGetCommentsResponse,
            expectedThreadID: UUID,
            expectedQuote: String,
            expectedRevision: String,
            forbiddenTokens: [String],
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws {
            XCTAssertEqual(response.totalCount, 1, file: file, line: line)
            XCTAssertEqual(response.threads.count, 1, file: file, line: line)
            let thread = try XCTUnwrap(response.threads.first, file: file, line: line)
            XCTAssertEqual(thread.threadID, expectedThreadID, file: file, line: line)
            XCTAssertEqual(thread.anchor.quote, expectedQuote, file: file, line: line)
            XCTAssertEqual(thread.anchor.anchoredRevision, expectedRevision, file: file, line: line)

            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let wireJSON = String(decoding: try encoder.encode(response), as: UTF8.self)
            for token in forbiddenTokens {
                XCTAssertFalse(
                    wireJSON.contains(token),
                    "getComments response leaked forbidden token '\(token)': \(wireJSON)",
                    file: file,
                    line: line
                )
            }
        }
    }

    private struct LifecycleSpec {
        let prefix: String
        let path: String
        let format: DocumentFormat
        let surface: AnchorSurfaceKind
        let initialTitle: String
        let initialContent: String
        let sharedQuote: String
        let expectedPrefixToken: String
        let expectedSuffixToken: String
        let privateQuote: String
        let privateNoteBody: String
        let expectedDiffSubstring: String
    }

    private func runFullReviewLifecycle(
        _ spec: LifecycleSpec,
        loadSurface: (M4Harness, String) async throws -> (sourceText: String, revision: String, visibleText: String),
        commitRevisionV2: (M4Harness, String, String) async throws -> MCPWriteResponse,
        applyPersonalEditV3: (M4Harness, String, String, String) throws -> String,
        commitReentryV4: (M4Harness, String, String) async throws -> MCPWriteResponse,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        var harness = try await M4Harness.make(prefix: spec.prefix)
        defer { harness.cleanup() }

        let docID = harness.documentID(spec.path)
        let baseTime = Date(timeIntervalSince1970: 1_765_000_000)

        // 1. Initial agent submission via live create_document -> delivered into Inbox.
        let created = try await harness.handler.createDocument(
            MCPCreateDocumentRequest(
                libraryID: harness.library.id,
                path: spec.path,
                content: spec.initialContent,
                preview: false,
                meta: ReviewSubmissionMetadata(title: spec.initialTitle, agent: "Codex")
            )
        )
        XCTAssertTrue(created.applied, file: file, line: line)
        XCTAssertFalse(created.preview, file: file, line: line)
        XCTAssertEqual(created.format, spec.format, file: file, line: line)
        XCTAssertEqual(created.reviewQueued, true, file: file, line: line)
        let rev1 = created.resultingRevision

        _ = try await harness.reconcileAndDeliver(file: file, line: line)
        XCTAssertTrue(try harness.reviewQueue.pendingRequests(forLibraryID: harness.library.id).isEmpty, file: file, line: line)

        let personalBaseline = try await harness.reviewState(for: "notes/personal.md", file: file, line: line)
        XCTAssertEqual(personalBaseline.status, .baseline, file: file, line: line)
        XCTAssertFalse(personalBaseline.isPendingInInbox, file: file, line: line)

        let stateV1 = try await harness.reviewState(for: spec.path, file: file, line: line)
        let authV1 = DocumentRevisionAuthority(reviewState: stateV1)
        XCTAssertEqual(stateV1.format, spec.format, file: file, line: line)
        XCTAssertEqual(stateV1.currentRevision, rev1, file: file, line: line)
        XCTAssertEqual(stateV1.status, .unread, file: file, line: line)
        XCTAssertTrue(stateV1.isPendingInInbox, file: file, line: line)
        XCTAssertTrue(stateV1.isAutomaticSubmission, file: file, line: line)
        XCTAssertEqual(stateV1.submissionMetadata?.title, spec.initialTitle, file: file, line: line)

        let initialRows = await harness.inboxRows()
        XCTAssertEqual(initialRows.map(\.documentID), [docID], file: file, line: line)

        // 2. Quoted shared question + captureBaselineIfNeeded + private note using real TextQuoteAnchor.
        let loadedV1 = try await loadSurface(harness, spec.path)
        XCTAssertEqual(loadedV1.revision, rev1, file: file, line: line)

        let sharedAnchor = try captureAnchor(
            in: loadedV1.visibleText,
            quote: spec.sharedQuote,
            surface: spec.surface,
            revision: rev1,
            file: file,
            line: line
        )
        XCTAssertTrue(sharedAnchor.prefix.contains(spec.expectedPrefixToken), file: file, line: line)
        XCTAssertTrue(sharedAnchor.suffix.contains(spec.expectedSuffixToken), file: file, line: line)

        let sharedThread = try await harness.commentStore.startThread(
            documentID: docID,
            anchor: sharedAnchor,
            body: "Please address this passage and update the revision.",
            createdAt: baseTime
        )
        let baselineCapture = try await harness.revisionReviewStore.captureBaselineIfNeeded(
            for: stateV1,
            expected: authV1,
            sourceText: loadedV1.sourceText,
            trigger: .commentCreated,
            at: baseTime
        )
        guard case .captured(let pinnedMeta) = baselineCapture else {
            return XCTFail("Expected review baseline capture on comment creation, got \(baselineCapture)", file: file, line: line)
        }
        XCTAssertEqual(pinnedMeta.authority, authV1, file: file, line: line)
        XCTAssertTrue(pinnedMeta.hasRetainedSnapshot, file: file, line: line)

        let privateNoteAnchor = try captureAnchor(
            in: loadedV1.visibleText,
            quote: spec.privateQuote,
            surface: spec.surface,
            revision: rev1,
            file: file,
            line: line
        )
        let privateNote = try await harness.privateNoteStore.createNote(
            documentID: docID,
            anchor: privateNoteAnchor,
            body: spec.privateNoteBody,
            createdAt: baseTime
        )

        // 3. getComments privacy: shared thread only; no private note or anchor context leaked.
        let commentsV1 = try await harness.handler.getComments(
            MCPGetCommentsRequest(libraryID: harness.library.id, path: spec.path)
        )
        XCTAssertEqual(commentsV1.format, spec.format, file: file, line: line)
        XCTAssertEqual(commentsV1.revision, rev1, file: file, line: line)
        try harness.assertCommentsPrivacy(
            commentsV1,
            expectedThreadID: sharedThread.id,
            expectedQuote: spec.sharedQuote,
            expectedRevision: rev1,
            forbiddenTokens: [
                spec.expectedPrefixToken,
                spec.expectedSuffixToken,
                spec.privateQuote,
                spec.privateNoteBody,
                privateNote.id.uuidString.lowercased()
            ],
            file: file,
            line: line
        )

        // 4. Live agent reply on exact revision (preserves unresolved state, no approval, no Inbox entry).
        let agentReply = try await harness.handler.replyToComment(
            MCPReplyToCommentRequest(
                libraryID: harness.library.id,
                path: spec.path,
                expectedRevision: rev1,
                threadID: sharedThread.id,
                body: "Updating the document now to address your feedback."
            )
        )
        XCTAssertEqual(agentReply.format, spec.format, file: file, line: line)
        XCTAssertEqual(agentReply.reply.author, .agent, file: file, line: line)
        XCTAssertFalse(agentReply.thread.isResolved, file: file, line: line)
        XCTAssertEqual(agentReply.thread.messageCount, 2, file: file, line: line)
        XCTAssertTrue(try harness.reviewQueue.pendingRequests(forLibraryID: harness.library.id).isEmpty, file: file, line: line)

        // 5. Real MCP commit (update_section / replace_report) + Inbox delivery/reconcile.
        let committedV2 = try await commitRevisionV2(harness, spec.path, rev1)
        XCTAssertTrue(committedV2.applied, file: file, line: line)
        XCTAssertFalse(committedV2.preview, file: file, line: line)
        XCTAssertEqual(committedV2.format, spec.format, file: file, line: line)
        XCTAssertEqual(committedV2.reviewQueued, true, file: file, line: line)
        let rev2 = committedV2.resultingRevision
        XCTAssertNotEqual(rev2, rev1, file: file, line: line)

        _ = try await harness.reconcileAndDeliver(file: file, line: line)
        let stateV2 = try await harness.reviewState(for: spec.path, file: file, line: line)
        let authV2 = DocumentRevisionAuthority(reviewState: stateV2)
        XCTAssertEqual(stateV2.currentRevision, rev2, file: file, line: line)
        XCTAssertGreaterThan(stateV2.revisionGeneration, stateV1.revisionGeneration, file: file, line: line)
        XCTAssertEqual(stateV2.status, .unread, file: file, line: line)
        XCTAssertTrue(stateV2.isPendingInInbox, file: file, line: line)
        // V1 is still waiting, so pending alone can’t show that the V2 submission arrived.
        XCTAssertEqual(stateV2.lastReviewRequestedRevision, rev2, file: file, line: line)
        XCTAssertEqual(stateV2.submittedGeneration, stateV2.revisionGeneration, file: file, line: line)
        XCTAssertFalse(stateV2.isModifiedSinceSubmission, file: file, line: line)

        // 6. markRead advances read state without moving the pinned review baseline or approving.
        let loadedV2 = try await loadSurface(harness, spec.path)
        XCTAssertEqual(loadedV2.revision, rev2, file: file, line: line)
        let readV2 = try await harness.reviewInboxStore.markRead(
            documentID: docID,
            expectedRevision: rev2,
            sourceText: loadedV2.sourceText,
            at: baseTime.addingTimeInterval(120)
        )
        XCTAssertTrue(readV2.isApplied, file: file, line: line)
        let stateV2AfterRead = try await harness.reviewState(for: spec.path, file: file, line: line)
        XCTAssertEqual(stateV2AfterRead.status, .readPendingReview, file: file, line: line)
        XCTAssertTrue(stateV2AfterRead.isCurrentRevisionRead, file: file, line: line)
        XCTAssertFalse(stateV2AfterRead.isCurrentRevisionReviewed, file: file, line: line)

        let baselineAfterRead = await harness.revisionReviewStore.baseline(for: docID)
        XCTAssertEqual(baselineAfterRead?.authority, authV1, "markRead must never move the pinned review baseline.", file: file, line: line)
        let approvedAfterRead = await harness.revisionReviewStore.isRevisionApproved(for: stateV2AfterRead)
        XCTAssertFalse(approvedAfterRead, file: file, line: line)

        // 7. Compare current v2 against pinned v1 baseline & confirm quotes remain attached.
        let comparison = await harness.revisionReviewStore.compareAgainstBaseline(
            for: stateV2AfterRead,
            currentSourceText: loadedV2.sourceText
        )
        XCTAssertTrue(comparison.canDisplayDiff, file: file, line: line)
        XCTAssertTrue(comparison.hasChangesSinceBaseline, file: file, line: line)
        XCTAssertEqual(comparison.format, spec.format, file: file, line: line)
        XCTAssertEqual(comparison.baseline?.authority, authV1, file: file, line: line)
        XCTAssertEqual(comparison.baselineText, loadedV1.sourceText, file: file, line: line)
        let diff = try XCTUnwrap(comparison.diff, file: file, line: line)
        XCTAssertEqual(diff.format, spec.format, file: file, line: line)
        XCTAssertTrue(diff.summary.hasChanges, file: file, line: line)
        let addedLines = diff.hunks.flatMap(\.lines).filter { $0.kind == .added }.map(\.text).joined(separator: "\n")
        XCTAssertTrue(addedLines.contains(spec.expectedDiffSubstring), file: file, line: line)

        if case .attached(let resolvedRange) = sharedAnchor.resolve(in: loadedV2.visibleText, revision: rev2) {
            XCTAssertEqual((loadedV2.visibleText as NSString).substring(with: resolvedRange), spec.sharedQuote, file: file, line: line)
        } else {
            XCTFail("Expected shared quote to remain attached on v2.", file: file, line: line)
        }
        if case .attached = privateNoteAnchor.resolve(in: loadedV2.visibleText, revision: rev2) {
            // Expected.
        } else {
            XCTFail("Expected private note quote to remain attached on v2.", file: file, line: line)
        }

        // 8. Resolve thread (distinct from human approval and Inbox reviewed state).
        let resolvedThread = try await harness.commentStore.resolveThread(
            documentID: docID,
            threadID: sharedThread.id,
            resolvedAt: baseTime.addingTimeInterval(180)
        )
        XCTAssertTrue(resolvedThread.isResolved, file: file, line: line)
        XCTAssertEqual(resolvedThread.messages.map(\.author), [.human, .agent], file: file, line: line)
        let approvedAfterResolve = await harness.revisionReviewStore.isRevisionApproved(for: stateV2AfterRead)
        XCTAssertFalse(approvedAfterResolve, file: file, line: line)
        let stateAfterResolve = try await harness.reviewState(for: spec.path, file: file, line: line)
        XCTAssertTrue(stateAfterResolve.isPendingInInbox, file: file, line: line)

        // 9. Human approval of exact current v2 (stale v1 rejected) + Inbox reviewed.
        let staleApprove = try await harness.revisionReviewStore.approveByHuman(
            for: stateV2AfterRead,
            expected: authV1,
            at: baseTime.addingTimeInterval(240)
        )
        XCTAssertEqual(
            staleApprove,
            .rejected(.staleRevision(documentID: docID, expected: authV1, current: authV2)),
            file: file,
            line: line
        )

        let approvalResult = try await harness.revisionReviewStore.approveByHuman(
            for: stateV2AfterRead,
            expected: authV2,
            at: baseTime.addingTimeInterval(250)
        )
        guard case .approved(let approvalRecord) = approvalResult else {
            return XCTFail("Expected human approval of exact current v2, got \(approvalResult)", file: file, line: line)
        }
        XCTAssertEqual(approvalRecord.approvedBy, .human, file: file, line: line)
        XCTAssertEqual(approvalRecord.authority, authV2, file: file, line: line)
        let statusAtV2 = await harness.revisionReviewStore.currentApprovalStatus(for: stateV2AfterRead)
        XCTAssertEqual(statusAtV2, .approved(approvalRecord), file: file, line: line)

        let inboxReviewed = try await harness.reviewInboxStore.markReviewed(
            documentID: docID,
            expected: stateV2AfterRead.inboxTarget,
            at: baseTime.addingTimeInterval(260)
        )
        XCTAssertTrue(inboxReviewed.isApplied, file: file, line: line)
        let stateV2Reviewed = try await harness.reviewState(for: spec.path, file: file, line: line)
        XCTAssertEqual(stateV2Reviewed.status, .reviewed, file: file, line: line)
        XCTAssertFalse(stateV2Reviewed.isPendingInInbox, file: file, line: line)
        XCTAssertTrue(stateV2Reviewed.isCurrentRevisionReviewed, file: file, line: line)
        XCTAssertEqual(stateV2Reviewed.lastReviewedRevision, rev2, file: file, line: line)

        // 10. Later personal edit invalidates approval without entering Inbox.
        let rev3 = try applyPersonalEditV3(harness, spec.path, rev2, loadedV2.sourceText)
        XCTAssertNotEqual(rev3, rev2, file: file, line: line)
        XCTAssertTrue(
            try harness.reviewQueue.pendingRequests(forLibraryID: harness.library.id).isEmpty,
            "Personal edit must never enqueue an Inbox submission.",
            file: file,
            line: line
        )

        _ = try await harness.reconcileAndDeliver(file: file, line: line)
        let stateV3 = try await harness.reviewState(for: spec.path, file: file, line: line)
        let authV3 = DocumentRevisionAuthority(reviewState: stateV3)
        XCTAssertEqual(stateV3.currentRevision, rev3, file: file, line: line)
        XCTAssertEqual(stateV3.status, .reviewed, file: file, line: line)
        XCTAssertFalse(stateV3.isPendingInInbox, file: file, line: line)
        XCTAssertTrue(stateV3.isModifiedSinceSubmission, file: file, line: line)
        XCTAssertFalse(stateV3.isCurrentRevisionReviewed, file: file, line: line)

        let statusAtV3 = await harness.revisionReviewStore.currentApprovalStatus(for: stateV3)
        XCTAssertEqual(statusAtV3, .invalidatedByChange(previousApproval: approvalRecord, current: authV3), file: file, line: line)
        XCTAssertFalse(statusAtV3.isApproved, file: file, line: line)

        // 11. New agent submission re-enters Inbox while approval stays invalidated.
        let committedV4 = try await commitReentryV4(harness, spec.path, rev3)
        XCTAssertTrue(committedV4.applied, file: file, line: line)
        XCTAssertEqual(committedV4.reviewQueued, true, file: file, line: line)
        let rev4 = committedV4.resultingRevision
        XCTAssertNotEqual(rev4, rev3, file: file, line: line)

        _ = try await harness.reconcileAndDeliver(file: file, line: line)
        let stateV4 = try await harness.reviewState(for: spec.path, file: file, line: line)
        let authV4 = DocumentRevisionAuthority(reviewState: stateV4)
        XCTAssertEqual(stateV4.currentRevision, rev4, file: file, line: line)
        XCTAssertEqual(stateV4.status, .unread, file: file, line: line)
        XCTAssertTrue(stateV4.isPendingInInbox, file: file, line: line)
        XCTAssertFalse(stateV4.isCurrentRevisionReviewed, file: file, line: line)

        let rowsAfterReentry = await harness.inboxRows()
        XCTAssertEqual(rowsAfterReentry.map(\.documentID), [docID], file: file, line: line)
        let reenteredRow = try XCTUnwrap(rowsAfterReentry.first, file: file, line: line)
        XCTAssertTrue(reenteredRow.isUnread, file: file, line: line)
        XCTAssertTrue(reenteredRow.needsReview, file: file, line: line)

        let statusAtV4 = await harness.revisionReviewStore.currentApprovalStatus(for: stateV4)
        XCTAssertEqual(statusAtV4, .invalidatedByChange(previousApproval: approvalRecord, current: authV4), file: file, line: line)

        try assertNoMetadataLeaked(inside: [harness.libraryRoot], file: file, line: line)
    }

    func testQuietBatchAndTwoExplicitRequests() async throws {
        var harness = try await M4Harness.make(prefix: "QuietBatch", automaticReview: nil)
        defer { harness.cleanup() }
        let id = harness.library.id
        let activity = AgentEditStore(stateURL: harness.stateURL)
        XCTAssertTrue(try activity.records().isEmpty)
        let metadata = ReviewSubmissionMetadata(message: "  Cleanup  ", agent: "  Helper  ",
                                                session: ReviewSessionReference(provider: "test", id: "session-1"))
        for index in 0..<100 {
            let response = try await harness.handler.createDocument(.init(
                libraryID: id, path: "notes/Note-\(index).md", content: "# Note \(index)", preview: false,
                meta: index == 0 ? metadata : nil
            ))
            XCTAssertTrue(response.applied)
            XCTAssertEqual(response.reviewQueued, false)
            XCTAssertNil(response.reviewWarning)
        }
        try await harness.reconcileAndDeliver()
        let empty = await harness.inboxRows()
        XCTAssertTrue(empty.isEmpty)
        let records = try activity.records()
        XCTAssertEqual(records.count, 100)
        XCTAssertEqual(Set(records.map(\.id)).count, 100)
        XCTAssertTrue(records.allSatisfy { $0.operation == .create && $0.previousRevision == nil && $0.libraryID == id })
        XCTAssertEqual(records.first?.metadata, metadata)
        XCTAssertNil(records.last?.metadata)
        for record in records.prefix(2) {
            _ = try await harness.handler.requestReview(.init(libraryID: id, path: record.path, expectedRevision: record.resultingRevision))
        }
        try await harness.reconcileAndDeliver()
        let rows = await harness.inboxRows()
        XCTAssertEqual(Set(rows.map(\.documentID.relativePath)), ["notes/Note-0.md", "notes/Note-1.md"])
        XCTAssertEqual(try activity.records(), records)
    }

    func testQuietEditPreservesPendingExplicitSubmissionAndInvalidatesApproval() async throws {
        var harness = try await M4Harness.make(prefix: "QuietEdit", automaticReview: nil)
        defer { harness.cleanup() }
        let id = harness.library.id
        let path = "report.html"
        let created = try await harness.handler.createDocument(.init(libraryID: id, path: path, content: "<p>First</p>", preview: false))
        let metadata = ReviewSubmissionMetadata(message: "Check this")
        _ = try await harness.handler.requestReview(.init(libraryID: id, path: path, expectedRevision: created.resultingRevision, meta: metadata))
        let pending = try MCPReviewQueue(stateURL: harness.stateURL).pendingRequests()
        XCTAssertEqual(pending.count, 1)
        try await harness.reconcileAndDeliver()
        let original = try await harness.reviewState(for: path)
        let approval = try await harness.revisionReviewStore.approveByHuman(for: original, expected: DocumentRevisionAuthority(reviewState: original), at: Date())
        guard case .approved(let receipt) = approval else { return XCTFail("Expected approval") }

        let updated = try await harness.handler.replaceReport(.init(libraryID: id, path: path, expectedRevision: created.resultingRevision,
                                                                    content: "<p>Second</p>", preview: false, meta: .init(message: "Later edit")))
        XCTAssertEqual(updated.reviewQueued, false)
        XCTAssertNil(updated.reviewWarning)
        XCTAssertTrue(try harness.reviewQueue.pendingRequests().isEmpty)
        try await harness.reconcileAndDeliver()
        let edited = try await harness.reviewState(for: path)
        XCTAssertTrue(edited.isPendingInInbox)
        XCTAssertEqual(edited.lastReviewRequestedRevision, created.resultingRevision)
        XCTAssertEqual(edited.lastReviewRequestedAt, original.lastReviewRequestedAt)
        XCTAssertEqual(edited.submissionMetadata, metadata)
        XCTAssertNil(edited.lastReviewedRevision)
        let rows = await harness.inboxRows()
        XCTAssertEqual(rows.map(\.isModifiedSinceSubmission), [true])
        let status = await harness.revisionReviewStore.currentApprovalStatus(for: edited)
        XCTAssertEqual(status, .invalidatedByChange(previousApproval: receipt, current: DocumentRevisionAuthority(reviewState: edited)))
        let activity = AgentEditStore(stateURL: harness.stateURL)
        let record = try XCTUnwrap(activity.records().last)
        XCTAssertEqual(record.operation, .update)
        XCTAssertEqual(record.previousRevision, created.resultingRevision)
        XCTAssertEqual(record.resultingRevision, updated.resultingRevision)
        XCTAssertEqual(record.metadata?.message, "Later edit")

        try MCPAccessStore(stateURL: harness.stateURL).setAccessLevel(.readWrite, for: id, automaticReview: true)
        var revision = updated.resultingRevision
        for i in 1...3 {
            let save = try await harness.handler.replaceReport(.init(libraryID: id, path: path, expectedRevision: revision, content: "<p>Auto \(i)</p>", preview: false))
            XCTAssertEqual(save.reviewQueued, true)
            revision = save.resultingRevision
            try await harness.reconcileAndDeliver()
        }
        let latest = try await harness.reviewState(for: path)
        XCTAssertEqual(latest.lastReviewRequestedRevision, revision)
        let refreshed = await harness.inboxRows()
        XCTAssertEqual(refreshed.map(\.isModifiedSinceSubmission), [false])
        XCTAssertEqual(try activity.records().count, 5)
    }

    func testRetirementAfterFinalAuthorizationLeavesTheReportUnchanged() async throws {
        let harness = try await M4Harness.make(prefix: "RetiredBeforeRename")
        defer { harness.cleanup() }
        let file = harness.libraryRoot.appendingPathComponent("report.html")
        let original = Data("<p>Original</p>".utf8)
        try original.write(to: file)

        // A save checks access when it starts, once it holds the lock and just before committing.
        // The fourth check is the one made at the rename.
        let checks = Mutex(0)
        let submissions = AgentDocumentSubmissions(
            accessStore: MCPAccessStore(stateURL: harness.stateURL), reviewQueue: harness.reviewQueue, limits: .default,
            checkLifetime: {
                let count = checks.withLock { value -> Int in
                    value += 1
                    return value
                }
                if count == 4 { throw CancellationError() }
            }
        )
        XCTAssertThrowsError(try submissions.write(
            libraryID: harness.library.id, path: "report.html",
            expectedRevision: DocumentRevisionHasher.sha256Hex(data: original),
            content: "<p>Replacement</p>", sectionID: nil, preview: false, metadata: nil
        )) { XCTAssertTrue($0 is CancellationError, "Unexpected error: \($0)") }
        XCTAssertEqual(checks.withLock { $0 }, 4)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertTrue(try harness.reviewQueue.pendingRequests().isEmpty)
        XCTAssertTrue(try AgentEditStore(stateURL: harness.stateURL).records().isEmpty)
    }

    func testSaveBeforeEarlierAutomaticReviewLeavesOnlyTheLatestInInbox() async throws {
        var harness = try await M4Harness.make(prefix: "OverlappingSaves")
        defer { harness.cleanup() }
        let library = harness.library
        let path = "notes/plan.md"
        let file = harness.libraryRoot.appendingPathComponent(path)
        let first = ReviewSubmissionMetadata(title: "First", agent: "Planner", session: .init(provider: "test", id: "one"))
        let second = ReviewSubmissionMetadata(title: "Second", agent: "Editor", session: .init(provider: "test", id: "two"))
        let submissions = AgentDocumentSubmissions(
            accessStore: MCPAccessStore(stateURL: harness.stateURL), reviewQueue: harness.reviewQueue,
            limits: .default, checkLifetime: {}
        )

        // The second save commits and requests review while the first is between those steps.
        let overlapping = Mutex<(DocumentWriteResult, AgentDocumentSubmissions.ReviewOutcome)?>(nil)
        var handler = harness.handler
        handler.beforeAutoReviewSubmitForTesting = {
            do {
                let saved = try Data(contentsOf: file)
                let section = try XCTUnwrap(MCPReadService.outline(in: saved, libraryID: library.id, path: path).sections.first)
                let result = try submissions.write(
                    libraryID: library.id, path: path, expectedRevision: DocumentRevisionHasher.sha256Hex(data: saved),
                    content: "# Plan\n\nSecond\n", sectionID: section.sectionID, preview: false, metadata: second
                )
                overlapping.withLock { $0 = result }
            } catch {
                XCTFail("Could not save during the first request: \(error)")
            }
        }
        let response = try await handler.createDocument(.init(
            libraryID: library.id, path: path, content: "# Plan\n\nFirst\n", preview: false, meta: first
        ))
        let (latest, outcome) = try XCTUnwrap(overlapping.withLock { $0 })
        XCTAssertEqual(outcome, .queued(canonicalPath: path))
        XCTAssertTrue(response.applied)
        XCTAssertEqual(response.reviewQueued, false)
        let warning = try XCTUnwrap(response.reviewWarning)
        XCTAssertTrue(warning.contains("out of date"))
        for text in ["request_review", latest.revision, "Second", "Editor", path, harness.workspaceDir.path] {
            XCTAssertFalse(warning.contains(text), text)
        }
        XCTAssertNotEqual(response.resultingRevision, latest.revision)
        XCTAssertEqual(try DocumentRevisionHasher.sha256Hex(data: Data(contentsOf: file)), latest.revision)

        let records = try AgentEditStore(stateURL: harness.stateURL).records()
        XCTAssertEqual(records.map(\.path), [path, path])
        XCTAssertEqual(records.map(\.operation), [.create, .update])
        XCTAssertEqual(records.map(\.previousRevision), [nil, response.resultingRevision])
        XCTAssertEqual(records.map(\.resultingRevision), [response.resultingRevision, latest.revision])
        XCTAssertEqual(records.map(\.metadata), [first, second])

        let pending = try harness.reviewQueue.pendingRequests()
        XCTAssertEqual(pending.map(\.path), [path])
        XCTAssertEqual(pending.map(\.revision), [latest.revision])
        XCTAssertEqual(pending.map(\.metadata), [second])
        XCTAssertEqual(pending.map(\.isAutomatic), [true])

        try await harness.reconcileAndDeliver()
        let rows = await harness.inboxRows()
        XCTAssertEqual(rows.map(\.documentID.relativePath), [path])
        XCTAssertEqual(rows.map(\.isModifiedSinceSubmission), [false])
        let state = try await harness.reviewState(for: path)
        XCTAssertEqual(state.lastReviewRequestedRevision, latest.revision)
        XCTAssertEqual(state.submissionMetadata, second)
        XCTAssertTrue(try harness.reviewQueue.pendingRequests().isEmpty)
    }

    // MARK: - 1. Markdown End-to-End M4 Review Journey

    func testMarkdownM4ReviewLifecycleEndToEnd() async throws {
        let spec = LifecycleSpec(
            prefix: "M4MarkdownAcceptance",
            path: "plans/migration.md",
            format: .markdown,
            surface: .renderedMarkdown,
            initialTitle: "Initial migration plan",
            initialContent: """
            # Migration Plan

            ## Rollout

            MDPREFIX101 Blue-green cutover pauses writes for five seconds. MDSUFFIX102

            ## Verification

            PRIVATEMDQUOTE103 Confirm staging checksums before promoting replicas.

            """,
            sharedQuote: "Blue-green cutover pauses writes for five seconds.",
            expectedPrefixToken: "MDPREFIX101",
            expectedSuffixToken: "MDSUFFIX102",
            privateQuote: "PRIVATEMDQUOTE103 Confirm staging checksums before promoting replicas.",
            privateNoteBody: "PRIVATEMDSECRET104 Double-check on-call rotation privately.",
            expectedDiffSubstring: "revert primary traffic to blue automatically"
        )

        try await runFullReviewLifecycle(
            spec,
            loadSurface: { harness, path in
                try await harness.loadRenderedMarkdown(at: path)
            },
            commitRevisionV2: { harness, path, expectedRevision in
                let outline = try await harness.handler.getOutline(
                    MCPGetOutlineRequest(libraryID: harness.library.id, path: path)
                )
                XCTAssertEqual(outline.revision, expectedRevision)
                let rollout = try XCTUnwrap(outline.sections.first { $0.title == "Rollout" })
                return try await harness.handler.updateSection(
                    MCPUpdateSectionRequest(
                        libraryID: harness.library.id,
                        path: path,
                        sectionID: rollout.sectionID,
                        content: """
                        ## Rollout

                        MDPREFIX101 Blue-green cutover pauses writes for five seconds. MDSUFFIX102

                        If a schema check fails, drain replicas and revert primary traffic to blue automatically.

                        """,
                        preview: false,
                        meta: ReviewSubmissionMetadata(title: "Add rollback steps", agent: "Codex")
                    )
                )
            },
            applyPersonalEditV3: { harness, path, expectedRevision, currentSource in
                let personalEdit = currentSource + "\nPersonal note: notify SRE channel five minutes prior.\n"
                let library = harness.library
                let save = try HumanMarkdownSaveService.save(
                    library: library,
                    path: path,
                    expectedRevision: expectedRevision,
                    data: Data(personalEdit.utf8),
                    stateURL: harness.stateURL,
                    reauthorize: { library }
                )
                XCTAssertTrue(save.applied)
                return save.revision
            },
            commitReentryV4: { harness, path, expectedRevision in
                let outline = try await harness.handler.getOutline(
                    MCPGetOutlineRequest(libraryID: harness.library.id, path: path)
                )
                XCTAssertEqual(outline.revision, expectedRevision)
                let verification = try XCTUnwrap(outline.sections.first { $0.title == "Verification" })
                return try await harness.handler.updateSection(
                    MCPUpdateSectionRequest(
                        libraryID: harness.library.id,
                        path: path,
                        sectionID: verification.sectionID,
                        content: """
                        ## Verification

                        PRIVATEMDQUOTE103 Confirm staging checksums before promoting replicas.

                        Record post-cutover error budget burn for 30 minutes.

                        """,
                        preview: false,
                        meta: ReviewSubmissionMetadata(title: "Add post-cutover verification", agent: "Codex")
                    )
                )
            }
        )
    }

    // MARK: - 2. Regenerated HTML End-to-End M4 Review Journey

    func testRegeneratedHTMLM4ReviewLifecycleEndToEnd() async throws {
        let htmlV1 = """
        <!doctype html>
        <html>
        <head><title>Benchmark Report</title></head>
        <body>
        <h1>Write Burst Benchmark</h1>
        <p>HTMLPREFIX201 Pooled checkout p99 latency reached 18ms under burst writes. HTMLSUFFIX202</p>
        <p>PRIVATEHTMLQUOTE203 Compare against warm cache runs before sign-off.</p>
        </body>
        </html>

        """
        let htmlV2 = """
        <!doctype html>
        <html>
        <head><title>Benchmark Report</title></head>
        <body>
        <h1>Write Burst Benchmark</h1>
        <p>HTMLPREFIX201 Pooled checkout p99 latency reached 18ms under burst writes. HTMLSUFFIX202</p>
        <p>Adaptive pool sizing reduced p99 latency to 6ms with zero checkout timeouts.</p>
        <p>PRIVATEHTMLQUOTE203 Compare against warm cache runs before sign-off.</p>
        </body>
        </html>

        """

        let spec = LifecycleSpec(
            prefix: "M4HTMLAcceptance",
            path: "reports/benchmark.html",
            format: .html,
            surface: .htmlVisibleText,
            initialTitle: "Initial benchmark report",
            initialContent: htmlV1,
            sharedQuote: "Pooled checkout p99 latency reached 18ms under burst writes.",
            expectedPrefixToken: "HTMLPREFIX201",
            expectedSuffixToken: "HTMLSUFFIX202",
            privateQuote: "PRIVATEHTMLQUOTE203 Compare against warm cache runs before sign-off.",
            privateNoteBody: "PRIVATEHTMLSECRET204 Keep internal sizing target out of shared feedback.",
            expectedDiffSubstring: "Adaptive pool sizing reduced p99 latency to 6ms"
        )

        try await runFullReviewLifecycle(
            spec,
            loadSurface: { harness, path in
                try harness.loadExtractedHTML(at: path)
            },
            commitRevisionV2: { harness, path, expectedRevision in
                try await harness.handler.replaceReport(
                    MCPReplaceReportRequest(
                        libraryID: harness.library.id,
                        path: path,
                        expectedRevision: expectedRevision,
                        content: htmlV2,
                        preview: false,
                        meta: ReviewSubmissionMetadata(title: "Regenerated adaptive pool report", agent: "Codex")
                    )
                )
            },
            applyPersonalEditV3: { harness, path, _, currentSource in
                let editedHTML = currentSource.replacingOccurrences(
                    of: "</body>",
                    with: "<p>Personal footnote: verified on M4 test runner.</p>\n</body>"
                )
                let data = Data(editedHTML.utf8)
                let url = harness.libraryRoot.appendingPathComponent(path, isDirectory: false)
                try data.write(to: url, options: .atomic)
                return DocumentRevisionHasher.sha256Hex(data: data)
            },
            commitReentryV4: { harness, path, expectedRevision in
                let loaded = try harness.loadExtractedHTML(at: path)
                let htmlV4 = loaded.sourceText.replacingOccurrences(
                    of: "zero checkout timeouts.</p>",
                    with: "zero checkout timeouts across 50k ops.</p>"
                )
                return try await harness.handler.replaceReport(
                    MCPReplaceReportRequest(
                        libraryID: harness.library.id,
                        path: path,
                        expectedRevision: expectedRevision,
                        content: htmlV4,
                        preview: false,
                        meta: ReviewSubmissionMetadata(title: "Extended 50k benchmark run", agent: "Codex")
                    )
                )
            }
        )
    }

    // MARK: - 3. Ambiguous & Missing Quotes and Explicit Human Reattachment

    func testAmbiguousAndMissingAnchorsRequireHumanReattachmentAcrossMarkdownAndHTML() async throws {
        var harness = try await M4Harness.make(prefix: "M4AnchorReattach")
        defer { harness.cleanup() }

        let baseTime = Date(timeIntervalSince1970: 1_765_200_000)

        // Part A: Markdown ambiguous quote after real update_section -> human picks target and reattaches.
        let mdPath = "plans/cutover.md"
        let mdID = harness.documentID(mdPath)
        let mdCreate = try await harness.handler.createDocument(
            MCPCreateDocumentRequest(
                libraryID: harness.library.id,
                path: mdPath,
                content: """
                # Cutover Plan

                ## Gates

                Initial single-phase plan. Run automated rollback verification. Confirm staging metrics afterward.

                """,
                preview: false
            )
        )
        let mdRev1 = mdCreate.resultingRevision
        _ = try await harness.reconcileAndDeliver()

        let mdSurfaceV1 = try await harness.loadRenderedMarkdown(at: mdPath)
        let repeatedQuote = "Run automated rollback verification."
        let mdAnchorV1 = try captureAnchor(
            in: mdSurfaceV1.visibleText,
            quote: repeatedQuote,
            surface: .renderedMarkdown,
            revision: mdRev1
        )
        let mdThread = try await harness.commentStore.startThread(
            documentID: mdID,
            anchor: mdAnchorV1,
            body: "Which rollout gate owns this verification?",
            createdAt: baseTime
        )
        let mdPrivateNote = try await harness.privateNoteStore.createNote(
            documentID: mdID,
            anchor: mdAnchorV1,
            body: "PRIVATEREATTACHMD301 Keep tracking the primary gate.",
            createdAt: baseTime
        )

        let mdOutline = try await harness.handler.getOutline(
            MCPGetOutlineRequest(libraryID: harness.library.id, path: mdPath)
        )
        let gatesSection = try XCTUnwrap(mdOutline.sections.first { $0.title == "Gates" })
        let mdUpdate = try await harness.handler.updateSection(
            MCPUpdateSectionRequest(
                libraryID: harness.library.id,
                path: mdPath,
                sectionID: gatesSection.sectionID,
                content: """
                ## Gates

                Alpha canary gate: Run automated rollback verification. Record canary latency.

                Beta primary gate: Run automated rollback verification. Record primary latency.

                """,
                preview: false
            )
        )
        let mdRev2 = mdUpdate.resultingRevision
        _ = try await harness.reconcileAndDeliver()

        let mdSurfaceV2 = try await harness.loadRenderedMarkdown(at: mdPath)
        guard case .ambiguous(let candidates) = mdAnchorV1.resolve(in: mdSurfaceV2.visibleText, revision: mdRev2) else {
            return XCTFail("Expected .ambiguous resolution when quote repeats with changed context.")
        }
        XCTAssertEqual(candidates.count, 2)
        for candidate in candidates {
            XCTAssertEqual((mdSurfaceV2.visibleText as NSString).substring(with: candidate), repeatedQuote)
        }

        // Stored anchor remains unchanged until the human confirms reattachment.
        let unmutatedThread = try await harness.commentStore.thread(documentID: mdID, threadID: mdThread.id)
        XCTAssertEqual(unmutatedThread?.anchor, mdAnchorV1)

        let chosenRange = try XCTUnwrap(candidates.dropFirst().first)
        let reattachedMDAnchor = try XCTUnwrap(
            mdAnchorV1.reattaching(in: mdSurfaceV2.visibleText, range: chosenRange, revision: mdRev2)
        )
        XCTAssertEqual(reattachedMDAnchor.anchoredRevision, mdRev2)
        XCTAssertTrue(reattachedMDAnchor.prefix.contains("Beta primary gate"))

        let updatedMDThread = try await harness.commentStore.reattachAnchor(
            documentID: mdID,
            threadID: mdThread.id,
            anchor: reattachedMDAnchor,
            updatedAt: baseTime.addingTimeInterval(60)
        )
        let updatedMDNote = try await harness.privateNoteStore.reattachAnchor(
            documentID: mdID,
            noteID: mdPrivateNote.id,
            anchor: reattachedMDAnchor,
            updatedAt: baseTime.addingTimeInterval(60)
        )
        XCTAssertEqual(updatedMDThread.anchor.resolve(in: mdSurfaceV2.visibleText, revision: mdRev2), .attached(chosenRange))
        XCTAssertEqual(updatedMDNote.anchor.resolve(in: mdSurfaceV2.visibleText, revision: mdRev2), .attached(chosenRange))

        let mdCommentsAfterReattach = try await harness.handler.getComments(
            MCPGetCommentsRequest(libraryID: harness.library.id, path: mdPath)
        )
        try harness.assertCommentsPrivacy(
            mdCommentsAfterReattach,
            expectedThreadID: mdThread.id,
            expectedQuote: repeatedQuote,
            expectedRevision: mdRev2,
            forbiddenTokens: [
                "Beta primary gate",
                "PRIVATEREATTACHMD301",
                mdPrivateNote.id.uuidString.lowercased()
            ]
        )

        // Part B: Regenerated HTML missing quote after real replace_report -> human reattaches to new passage.
        let htmlPath = "reports/pool.html"
        let htmlID = harness.documentID(htmlPath)
        let htmlCreate = try await harness.handler.createDocument(
            MCPCreateDocumentRequest(
                libraryID: harness.library.id,
                path: htmlPath,
                content: """
                <!doctype html>
                <html>
                <head><title>Pool Report</title></head>
                <body>
                <h1>Pool Saturation</h1>
                <p>Legacy pool saturated at 18ms under burst load.</p>
                </body>
                </html>

                """,
                preview: false
            )
        )
        let htmlRev1 = htmlCreate.resultingRevision
        _ = try await harness.reconcileAndDeliver()

        let htmlSurfaceV1 = try harness.loadExtractedHTML(at: htmlPath)
        let htmlAnchorV1 = try captureAnchor(
            in: htmlSurfaceV1.visibleText,
            quote: "Legacy pool saturated at 18ms under burst load.",
            surface: .htmlVisibleText,
            revision: htmlRev1
        )
        let htmlThread = try await harness.commentStore.startThread(
            documentID: htmlID,
            anchor: htmlAnchorV1,
            body: "Replace this once the adaptive pool lands.",
            createdAt: baseTime
        )
        let htmlPrivateNote = try await harness.privateNoteStore.createNote(
            documentID: htmlID,
            anchor: htmlAnchorV1,
            body: "PRIVATEREATTACHHTML302 Verify chart legend matches.",
            createdAt: baseTime
        )

        let replacementQuote = "Adaptive pool reduced p99 tail to 6ms."
        let htmlReplaced = try await harness.handler.replaceReport(
            MCPReplaceReportRequest(
                libraryID: harness.library.id,
                path: htmlPath,
                expectedRevision: htmlRev1,
                content: """
                <!doctype html>
                <html>
                <head><title>Pool Report</title></head>
                <body>
                <h1>Pool Saturation</h1>
                <p>HTMLREATTACHPREFIX303 \(replacementQuote) HTMLREATTACHSUFFIX304</p>
                </body>
                </html>

                """,
                preview: false
            )
        )
        let htmlRev2 = htmlReplaced.resultingRevision
        _ = try await harness.reconcileAndDeliver()

        let htmlSurfaceV2 = try harness.loadExtractedHTML(at: htmlPath)
        XCTAssertEqual(htmlAnchorV1.resolve(in: htmlSurfaceV2.visibleText, revision: htmlRev2), .missing)

        let replacementRange = (htmlSurfaceV2.visibleText as NSString).range(of: replacementQuote)
        XCTAssertNotEqual(replacementRange.location, NSNotFound)
        let reattachedHTMLAnchor = try XCTUnwrap(
            htmlAnchorV1.reattaching(in: htmlSurfaceV2.visibleText, range: replacementRange, revision: htmlRev2)
        )

        let updatedHTMLThread = try await harness.commentStore.reattachAnchor(
            documentID: htmlID,
            threadID: htmlThread.id,
            anchor: reattachedHTMLAnchor,
            updatedAt: baseTime.addingTimeInterval(120)
        )
        let updatedHTMLNote = try await harness.privateNoteStore.reattachAnchor(
            documentID: htmlID,
            noteID: htmlPrivateNote.id,
            anchor: reattachedHTMLAnchor,
            updatedAt: baseTime.addingTimeInterval(120)
        )
        XCTAssertEqual(
            updatedHTMLThread.anchor.resolve(in: htmlSurfaceV2.visibleText, revision: htmlRev2),
            .attached(replacementRange)
        )
        XCTAssertEqual(
            updatedHTMLNote.anchor.resolve(in: htmlSurfaceV2.visibleText, revision: htmlRev2),
            .attached(replacementRange)
        )

        let htmlCommentsAfterReattach = try await harness.handler.getComments(
            MCPGetCommentsRequest(libraryID: harness.library.id, path: htmlPath)
        )
        try harness.assertCommentsPrivacy(
            htmlCommentsAfterReattach,
            expectedThreadID: htmlThread.id,
            expectedQuote: replacementQuote,
            expectedRevision: htmlRev2,
            forbiddenTokens: [
                "HTMLREATTACHPREFIX303",
                "HTMLREATTACHSUFFIX304",
                "PRIVATEREATTACHHTML302",
                htmlPrivateNote.id.uuidString.lowercased()
            ]
        )

        try assertNoMetadataLeaked(inside: [harness.libraryRoot])
    }
}
