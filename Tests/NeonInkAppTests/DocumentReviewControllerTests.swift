import AppKit
import Foundation
import MarkdownKit
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class DocumentReviewControllerTests: XCTestCase {
    // MARK: - Test Surface Adapter (Deterministic Isolated HTML Bridge)

    @MainActor
    final class StubHTMLPassageAdapter: PassageSurfaceAdapter {
        let surfaceKind: PassageSurfaceKind = .isolatedHTML
        var currentDocumentIdentity: PassageDocumentIdentity?

        var visibleText: String
        var selectionRange: NSRange?
        var selectionSource: PassageSelectionSource = .none
        var captureSnapshotCalls: Int = 0
        var captureVisibleTextCalls: Int = 0
        var appliedHighlightsHistory: [[PassageHighlight]] = []
        var jumpedRanges: [NSRange] = []

        init(visibleText: String, identity: PassageDocumentIdentity) {
            self.visibleText = visibleText
            self.currentDocumentIdentity = identity
        }

        func capturePassageSnapshot(
            expectedGeneration: UInt64
        ) async -> Result<PassageDocumentSnapshot, PassageBridgeFailure> {
            captureSnapshotCalls += 1
            let selectedText = selectionRange.map { (visibleText as NSString).substring(with: $0) }
            return .success(
                PassageDocumentSnapshot(
                    surface: .isolatedHTML,
                    documentGeneration: expectedGeneration,
                    documentURL: currentDocumentIdentity?.documentURL,
                    contentRevision: currentDocumentIdentity?.contentRevision,
                    visibleText: visibleText,
                    selectionRange: selectionRange,
                    selectedText: selectedText,
                    selectionSource: selectionSource
                )
            )
        }

        func captureVisibleDocumentText(
            expectedGeneration: UInt64
        ) async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure> {
            captureVisibleTextCalls += 1
            return .success(
                PassageVisibleTextSnapshot(
                    surface: .isolatedHTML,
                    documentGeneration: expectedGeneration,
                    documentURL: currentDocumentIdentity?.documentURL,
                    contentRevision: currentDocumentIdentity?.contentRevision,
                    visibleText: visibleText
                )
            )
        }

        func applyHighlights(
            _ highlights: [PassageHighlight],
            expectedGeneration: UInt64
        ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
            appliedHighlightsHistory.append(highlights)
            return .success(
                PassageHighlightResult(
                    documentGeneration: expectedGeneration,
                    appliedCount: highlights.count,
                    skippedOutOfBoundsCount: 0,
                    mode: .cssCustomHighlight
                )
            )
        }

        func jump(
            to range: NSRange,
            expectedGeneration: UInt64
        ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
            jumpedRanges.append(range)
            return .success(
                PassageNavigationResult(
                    documentGeneration: expectedGeneration,
                    surface: .isolatedHTML,
                    resolvedRange: range,
                    didScroll: true,
                    highlightMode: .cssCustomHighlight
                )
            )
        }

        func jumpToRenderedParagraph(
            _ target: PassageParagraphJumpTarget,
            expectedGeneration: UInt64
        ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
            .failure(.unsupportedInCurrentSurface(operation: "jumpToRenderedParagraph", surface: .isolatedHTML))
        }

        func clearSelection(expectedGeneration: UInt64) async {
            selectionRange = nil
            selectionSource = .none
        }
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkDocReviewTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord]
    ) throws -> (store: AppStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        try persistence.save(
            AppStateSnapshot(
                libraries: libraries,
                selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                currentDocument: nil,
                appearance: .default,
                libraryBaselines: [:]
            )
        )
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, reviewStore)
    }

    private func reconcileLibrary(
        _ library: LibraryRecord,
        into store: AppStore,
        previousSnapshot: LibrarySnapshot? = nil
    ) async throws -> LibrarySnapshot {
        let scanner = LibrarySnapshotScanner()
        let snapshot = try await scanner.scanSnapshot(for: library).get()
        let reconciliation = previousSnapshot.map {
            LibraryReconciler.reconcile(previous: $0, current: snapshot)
        }
        await store.applySuccessfulSnapshot(
            snapshot,
            reconciliation: reconciliation,
            isInitialBaseline: previousSnapshot == nil
        )
        return snapshot
    }

    private func flushDocumentWork(_ store: AppStore) async {
        for _ in 0..<4 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            let markRead = store.markReadTask
            await markRead?.value
            if store.loadTask == nil
                || (store.loadTask == load && store.renderTask == render && store.markReadTask == markRead) {
                break
            }
        }
    }

    private struct MountedSelectableReader {
        let coordinator: SelectableReaderView.Coordinator
        let textView: NSTextView
        let scrollView: NSScrollView
    }

    private func mountSelectableReader(
        for store: AppStore,
        isSourceMode: Bool = false
    ) throws -> MountedSelectableReader {
        let view = SelectableReaderView(
            renderedDocument: store.renderedDocument,
            sourceText: store.loadedDocument?.sourceText,
            sourceRevision: store.loadedDocument?.contentRevision,
            documentFormat: store.loadedDocument?.format ?? .markdown,
            isSourceMode: isSourceMode,
            themeSnapshot: store.activeThemeSnapshot,
            findMatches: [],
            activeFindMatchIndex: 0,
            findRevision: 0,
            scrollTarget: nil,
            scrollRequestRevision: 0,
            passageSelectionController: store.passageSelection,
            onContentWidthChange: { _ in },
            onReadingPositionChange: { _, _ in },
            onLinkTap: { _ in }
        )
        let coordinator = view.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(view)
        let textView = try XCTUnwrap(coordinator.textView)
        return MountedSelectableReader(coordinator: coordinator, textView: textView, scrollView: scrollView)
    }

    // MARK: - 1. Private & Shared CRUD, Real Long Quote, Store Isolation & Highlights

    func testPrivateAndSharedCRUDCapturesRealLongQuoteAndIsolatesStores() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewCRUD")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("ProjectLib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        let longRolloutParagraph = "Rollout verification checklist: confirm blue-green traffic splitting, validate canary error budgets across every regional cluster, record database replication lag before cutover, verify automated rollback triggers under synthetic latency spikes, and archive post-migration telemetry snapshots for audit review."
        XCTAssertGreaterThan(longRolloutParagraph.utf16.count, PassageSelectionSummary.maxPreviewUTF16Length)

        let markdown = """
        # Migration Plan

        ## Rollout

        \(longRolloutParagraph)

        ## Notes

        Keep private reminder text strictly separate from shared comments.
        """
        _ = try writeUTF8(markdown, to: "plan.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Project", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let controller = store.documentReview
        let reader = try mountSelectableReader(for: store)
        defer { _ = reader }
        let textView = reader.textView
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docContext = try XCTUnwrap(controller.state.document)
        XCTAssertEqual(docContext.availability, .available)
        XCTAssertTrue(docContext.canCreatePrivateNote)
        XCTAssertTrue(docContext.canCreateSharedComment)

        // Select the long paragraph (> 240 UTF-16 chars) on real NSTextView.
        let renderedString = try XCTUnwrap(store.renderedDocument?.attributedString.string)
        let longRange = (renderedString as NSString).range(of: longRolloutParagraph)
        XCTAssertNotEqual(longRange.location, NSNotFound)
        textView.setSelectedRange(longRange)

        let selection = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        XCTAssertLessThanOrEqual(selection.quote.utf16.count, PassageSelectionSummary.maxPreviewUTF16Length)
        XCTAssertEqual(selection.sectionHeading, "Rollout")

        let quoted = await controller.draftAnchor(for: selection)
        let complete = try XCTUnwrap(quoted)
        XCTAssertEqual(complete.quote, longRolloutParagraph)
        var draftStore = ReviewInspectorDraftStore()
        draftStore.openComposer(for: docContext.documentID, selection: selection)
        draftStore.updateComposerBody("Review this first", for: docContext.documentID)
        draftStore.rememberAnchor(complete, for: selection)
        let draft = draftStore.bucket(for: docContext.documentID).composer
        XCTAssertTrue(draftStore.setComposerAudience(.sharedComment, for: docContext.documentID, reviewedDraft: draft))
        guard case .createAnnotation(let request) = draftStore.prepareCreateAnnotationAction(state: controller.state) else {
            return XCTFail("Expected an explicit shared-comment action")
        }
        XCTAssertEqual(request.expectedSelectionAnchor?.quote, longRolloutParagraph)

        // One-click highlights bypass composer state, retain the full quote and can be undone.
        let menu = NSMenu()
        store.passageSelection.appendSelectionActions(to: menu)
        XCTAssertEqual(menu.items.map(\.title), ["Private Highlight", "Private Note…", "Shared Comment…", "Research Selection…"])
        let original = await controller.draftAnchor(for: selection)
        XCTAssertEqual(original?.quote, longRolloutParagraph)
        XCTAssertTrue(store.passageSelection.requestSelectionAction(.highlight))
        await controller.waitForPendingTasks()
        let highlight = try XCTUnwrap(controller.undoableHighlight)
        XCTAssertEqual(highlight.kind, .privateNote)
        XCTAssertTrue(controller.state.document?.items.contains(where: { $0.id == highlight }) == true)
        controller.undoHighlight()
        await controller.waitForPendingTasks()
        XCTAssertNil(controller.undoableHighlight)
        XCTAssertFalse(controller.state.document?.items.contains(where: { $0.id == highlight }) == true)

        // 1. Create a shared comment -> must capture the FULL real quote (> 240 chars) in SharedCommentStore only.
        // Simulate an accidental second selection followed by Keep Original Quote.
        textView.setSelectedRange((renderedString as NSString).range(of: "Keep private reminder"))
        XCTAssertNotEqual(selection, controller.state.currentSelection)
        let shareOp = UUID()
        controller.send(
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: shareOp,
                    documentID: docContext.documentID,
                    revision: docContext.version.currentRevision,
                    selectionID: selection.selectionID,
                    originalAnchor: original,
                    audience: .sharedComment,
                    body: "How do we roll back if the migration fails?"
                )
            )
        )
        await controller.waitForPendingTasks()

        XCTAssertTrue(controller.state.operations.isCompleted(shareOp))
        let persistedThreads = try await store.sharedCommentStore.threads(for: docID)
        let persistedNotesAfterShare = try await store.privateNoteStore.notes(for: docID)
        XCTAssertEqual(persistedThreads.count, 1)
        XCTAssertEqual(persistedNotesAfterShare.count, 0)
        XCTAssertEqual(
            persistedThreads[0].anchor.quote,
            longRolloutParagraph,
            "Stored anchor quote must be the full real selection, not the truncated 240-char preview."
        )
        XCTAssertEqual(persistedThreads[0].anchor.surface, .renderedMarkdown)

        // 2. Select another phrase and create a private highlight + edit it -> must stay strictly in PrivateNoteStore.
        let privatePhrase = "Keep private reminder text strictly separate from shared comments."
        let privateRange = (renderedString as NSString).range(of: privatePhrase)
        XCTAssertNotEqual(privateRange.location, NSNotFound)
        textView.setSelectedRange(privateRange)

        let privateSelection = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        let createPrivateOp = UUID()
        controller.send(
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: createPrivateOp,
                    documentID: docContext.documentID,
                    revision: docContext.version.currentRevision,
                    selectionID: privateSelection.selectionID,
                    audience: .privateNote,
                    body: ""
                )
            )
        )
        await controller.waitForPendingTasks()

        XCTAssertTrue(controller.state.operations.isCompleted(createPrivateOp))
        let notesAfterCreate = try await store.privateNoteStore.notes(for: docID)
        XCTAssertEqual(notesAfterCreate.count, 1)
        XCTAssertTrue(notesAfterCreate[0].isHighlightOnly)
        let threadsAfterPrivateCreate = try await store.sharedCommentStore.threads(for: docID)
        XCTAssertEqual(threadsAfterPrivateCreate.count, 1)

        // Verify highlights pushed to PassageSelectionController include both private note and shared comment.
        XCTAssertEqual(store.passageSelection.persistentHighlights.count, 2)
        XCTAssertTrue(store.passageSelection.persistentHighlights.contains { $0.role == .privateNote })
        XCTAssertTrue(store.passageSelection.persistentHighlights.contains { $0.role == .sharedComment })

        // A load problem must preserve both highlights and any unrelated action failure.
        controller.send(.selectBaseline(operationID: UUID(), documentID: docContext.documentID, baselineID: "obsolete"))
        await controller.waitForPendingTasks()
        let failure = try XCTUnwrap(controller.state.operations.failure)
        let urls = [store.privateNoteStore.storageFileURL, store.sharedCommentStore.storageFileURL]
        let backups = try urls.map { try Data(contentsOf: $0) }
        for url in urls { try Data("invalid".utf8).write(to: url) }
        await controller.refresh()
        XCTAssertEqual(controller.state.operations.failure, failure)
        XCTAssertEqual(controller.state.storageWarnings.count, 2)
        XCTAssertEqual(controller.state.document?.items.count, 2)
        XCTAssertEqual(store.passageSelection.persistentHighlights.count, 2)
        controller.send(.dismissError(failureID: failure.id))
        XCTAssertEqual(controller.state.storageWarnings.count, 2)
        for (url, backup) in zip(urls, backups) { try backup.write(to: url) }
        await controller.refresh()
        XCTAssertTrue(controller.state.storageWarnings.isEmpty)

        // Edit private note.
        let editPrivateOp = UUID()
        controller.send(
            .editPrivateNote(
                ReviewEditPrivateNoteRequest(
                    operationID: editPrivateOp,
                    documentID: docContext.documentID,
                    noteID: notesAfterCreate[0].id,
                    body: "Double-check prod metrics personally"
                )
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(editPrivateOp))
        let editedNotes = try await store.privateNoteStore.notes(for: docID)
        XCTAssertEqual(editedNotes.first?.body, "Double-check prod metrics personally")

        // 3. Human reply + Agent reply + Resolve thread (must NOT approve revision).
        let threadID = persistedThreads[0].id
        let replyOp = UUID()
        controller.send(
            .replyToThread(
                ReviewReplyRequest(
                    operationID: replyOp,
                    documentID: docContext.documentID,
                    threadID: threadID,
                    body: "Please include the exact SQL rollback steps."
                )
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(replyOp))

        // Simulate agent reply via SharedCommentStore and refresh.
        _ = try await store.sharedCommentStore.reply(
            documentID: docID,
            threadID: threadID,
            body: "Added rollback steps in Section 2.",
            author: .agent
        )
        await controller.refresh()

        let refreshedDoc = try XCTUnwrap(controller.state.document)
        let threadItem = refreshedDoc.items.compactMap { item -> ReviewSharedThreadItem? in
            if case .sharedThread(let thread) = item, thread.id == threadID { return thread }
            return nil
        }.first
        XCTAssertEqual(threadItem?.messages.map(\.author), [.human, .human, .agent])

        let resolveOp = UUID()
        controller.send(
            .setThreadResolved(
                operationID: resolveOp,
                documentID: docContext.documentID,
                threadID: threadID,
                isResolved: true
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(resolveOp))
        XCTAssertEqual(controller.state.document?.resolvedSharedThreadCount, 1)
        XCTAssertFalse(
            controller.state.document?.version.approval.isApproved ?? true,
            "Resolving a shared thread must never auto-approve the revision."
        )

        // 4. Delete private note and shared thread.
        let deleteNoteOp = UUID()
        controller.send(
            .deleteAnnotation(
                operationID: deleteNoteOp,
                documentID: docContext.documentID,
                target: ReviewAnnotationTarget(id: notesAfterCreate[0].id, kind: .privateNote)
            )
        )
        let deleteThreadOp = UUID()
        controller.send(
            .deleteAnnotation(
                operationID: deleteThreadOp,
                documentID: docContext.documentID,
                target: ReviewAnnotationTarget(id: threadID, kind: .sharedComment)
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(deleteNoteOp))
        XCTAssertTrue(controller.state.operations.isCompleted(deleteThreadOp))
        let remainingNotes = try await store.privateNoteStore.notes(for: docID)
        let remainingThreads = try await store.sharedCommentStore.threads(for: docID)
        XCTAssertEqual(remainingNotes.count, 0)
        XCTAssertEqual(remainingThreads.count, 0)
    }

    // MARK: - 2. Baseline Pinning Across Reads, Independent Comparison & Explicit Advance

    func testBaselinePinsOncePreservesAcrossReadsAndComparesIndependentlyOfM2() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewBaseline")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        let v1Text = "# Plan\n\nInitial draft without rollback steps.\n"
        let v2Text = "# Plan\n\nRevised draft with explicit rollback steps.\n"
        _ = try writeUTF8(v1Text, to: "plan.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        let snap1 = try await reconcileLibrary(library, into: store)

        store.selectInspector(.review)
        store.openDocument(docID, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)

        let controller = store.documentReview
        await controller.refresh()
        await controller.waitForPendingTasks()

        let v1Rev = try XCTUnwrap(store.currentDocumentRevision)
        let initialBaseline = try XCTUnwrap(controller.state.document?.version.baseline)
        XCTAssertEqual(initialBaseline.revision.revision, v1Rev)
        XCTAssertFalse(initialBaseline.hasChangesSinceBaseline)
        let current = try XCTUnwrap(controller.state.document)
        controller.send(.compareWithBaseline(documentID: current.documentID, baselineID: initialBaseline.id,
                                             currentRevision: current.version.currentRevision))
        await controller.waitForPendingTasks()
        XCTAssertNil(controller.comparison, "A known equal baseline needs no sheet")

        // Update disk to v2, reconcile, reload, and mark v2 read (advancing M2 last-read).
        _ = try writeUTF8(v2Text, to: "plan.md", in: libraryDir)
        _ = try await reconcileLibrary(library, into: store, previousSnapshot: snap1)
        await flushDocumentWork(store)
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docV2 = try XCTUnwrap(controller.state.document)
        let v2Rev = docV2.version.currentRevision.revision
        XCTAssertNotEqual(v1Rev, v2Rev)

        let markReadOp = UUID()
        controller.send(
            .markRevisionRead(
                operationID: markReadOp,
                documentID: docV2.documentID,
                revision: docV2.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(markReadOp))
        XCTAssertEqual(controller.state.document?.version.readingStatus, .read)

        // Pinned review baseline must STILL point to v1 even after reading v2!
        let pinnedBaseline = try XCTUnwrap(controller.state.document?.version.baseline)
        XCTAssertEqual(pinnedBaseline.revision.revision, v1Rev)
        XCTAssertTrue(pinnedBaseline.hasChangesSinceBaseline)
        XCTAssertTrue(pinnedBaseline.canCompare)

        controller.send(.compareWithBaseline(documentID: docV2.documentID, baselineID: "obsolete", currentRevision: docV2.version.currentRevision))
        await controller.waitForPendingTasks()
        XCTAssertNil(controller.comparison)
        XCTAssertEqual(controller.state.operations.failure?.scope, .version)

        // Open M4 baseline comparison sheet -> must not mutate M2 sheet presentation.
        XCTAssertFalse(store.isDocumentChangesPresented)
        controller.send(
            .compareWithBaseline(
                documentID: docV2.documentID,
                baselineID: pinnedBaseline.id,
                currentRevision: docV2.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()

        let sheet = try XCTUnwrap(controller.comparison)
        XCTAssertEqual(sheet.relativePath, "plan.md")
        XCTAssertEqual(sheet.format, .markdown)
        XCTAssertEqual(sheet.priorRevisionID, v1Rev)
        XCTAssertEqual(sheet.currentRevisionID, v2Rev)
        XCTAssertEqual(controller.state.document?.version.readingStatus, .read)
        XCTAssertEqual(controller.state.document?.version.approval, docV2.version.approval)
        XCTAssertEqual(sheet.priorText, v1Text)
        XCTAssertEqual(sheet.currentText, v2Text)
        XCTAssertFalse(store.isDocumentChangesPresented)

        controller.dismissComparison()
        XCTAssertNil(controller.comparison)

        // Equal text in an independently retained revision offers a direct switch.
        // Dismissing a sheet must not silently change the requested pair.
        let savedLastRead = store.currentDocumentComparison
        func retain(_ prior: String, text: String) -> DocumentChangeComparisonContext {
            DocumentChangeComparisonContext(documentID: docID, title: "Plan", relativePath: docID.relativePath,
                                            format: .markdown, priorRevision: prior, currentRevision: v2Rev,
                                            priorText: text, currentText: v2Text, priorCapturedAt: nil,
                                            unavailableReason: nil, detectedWhileOpen: true)
        }
        store.currentDocumentComparison = retain(v1Rev, text: v1Text)
        XCTAssertNil(ComparisonSwitch(from: .reviewBaseline, store: store))
        XCTAssertNil(ComparisonSwitch(from: .lastRead, store: store))
        store.currentDocumentComparison = retain("independent-revision", text: v2Text)
        let toLastRead = try XCTUnwrap(ComparisonSwitch(from: .reviewBaseline, store: store))
        XCTAssertEqual(toLastRead.title, "Compare with Last Read Version")
        toLastRead.open(in: store)
        XCTAssertTrue(store.isDocumentChangesPresented)
        store.isDocumentChangesPresented = false
        let toReview = try XCTUnwrap(ComparisonSwitch(from: .lastRead, store: store))
        XCTAssertEqual(toReview.title, "Compare with Review Version")
        toReview.open(in: store)
        await controller.waitForPendingTasks()
        XCTAssertEqual(controller.comparison?.pair, .reviewBaseline)
        XCTAssertEqual(controller.comparison?.priorText, v1Text)
        XCTAssertEqual(controller.state.document?.version.approval, docV2.version.approval)
        controller.dismissComparison()
        store.currentDocumentComparison = retain("newer-revision", text: v1Text)
        toLastRead.open(in: store)
        XCTAssertFalse(store.isDocumentChangesPresented)
        store.currentDocumentComparison = savedLastRead

        // Explicit advance updates baseline to v2.
        let advanceOp = UUID()
        controller.send(
            .advanceBaselineToCurrent(
                operationID: advanceOp,
                documentID: docV2.documentID,
                revision: docV2.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(advanceOp))
        XCTAssertEqual(controller.state.document?.version.baseline?.revision.revision, v2Rev)
        XCTAssertEqual(controller.state.document?.version.baseline?.hasChangesSinceBaseline, false)
    }

    // MARK: - 3. Approval Distinctness, Revert Invalidation (A -> B -> A) & Stale Disk Guard

    func testApprovalStaysDistinctFromReadAndInboxInvalidatesOnRevertAndRejectsStaleDisk() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewApproval")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        let textA = "# Report\n\nVersion A content.\n"
        let textB = "# Report\n\nVersion B content.\n"
        _ = try writeUTF8(textA, to: "report.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "report.md")
        let (store, reviewStore) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        let snap1 = try await reconcileLibrary(library, into: store)
        let revA = try XCTUnwrap(snap1.documents[docID]?.revision)

        // Submit as agent review request so Inbox has a pending item.
        _ = try await reviewStore.applyReviewRequest(documentID: docID, expectedRevision: revA)
        await store.refreshReviewInboxFromStore()

        store.selectedInspectorTab = .review
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let controller = store.documentReview
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docA1 = try XCTUnwrap(controller.state.document)
        XCTAssertEqual(docA1.version.readingStatus, .unread)
        XCTAssertEqual(docA1.version.inboxReviewStatus, .pendingReview)
        XCTAssertEqual(docA1.version.approval, .notApproved)

        // Mark Inbox reviewed -> must NOT approve revision!
        let inboxReviewedOp = UUID()
        controller.send(
            .markInboxReviewed(
                operationID: inboxReviewedOp,
                documentID: docA1.documentID,
                revision: docA1.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(inboxReviewedOp))
        XCTAssertEqual(controller.state.document?.version.inboxReviewStatus, .reviewed)
        XCTAssertEqual(controller.state.document?.version.approval, .notApproved)

        // Explicitly approve A (gen 0).
        let approveOp = UUID()
        controller.send(
            .approveCurrentRevision(
                operationID: approveOp,
                documentID: docA1.documentID,
                revision: docA1.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(approveOp))
        XCTAssertTrue(controller.state.document?.version.approval.isApproved ?? false)

        // Edit A -> B -> A so bytes revert while revisionGeneration increments!
        _ = try writeUTF8(textB, to: "report.md", in: libraryDir)
        let snap2 = try await reconcileLibrary(library, into: store, previousSnapshot: snap1)
        await flushDocumentWork(store)
        await controller.refresh()
        XCTAssertTrue(controller.state.document?.version.approval.isInvalidated ?? false)

        _ = try writeUTF8(textA, to: "report.md", in: libraryDir)
        _ = try await reconcileLibrary(library, into: store, previousSnapshot: snap2)
        await flushDocumentWork(store)
        await controller.refresh()

        let docAReverted = try XCTUnwrap(controller.state.document)
        XCTAssertEqual(docAReverted.version.currentRevision.revision, revA)
        XCTAssertGreaterThan(docAReverted.version.currentRevision.revisionGeneration, docA1.version.currentRevision.revisionGeneration)
        XCTAssertTrue(
            docAReverted.version.approval.isInvalidated,
            "Reverting A -> B -> A must keep prior approval invalidated because revisionGeneration changed."
        )

        // Identical text in a pinned comparison doesn't restore approval for this generation.
        let baseline = try XCTUnwrap(docAReverted.version.baseline)
        controller.send(
            .compareWithBaseline(
                documentID: docAReverted.documentID,
                baselineID: baseline.id,
                currentRevision: docAReverted.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertEqual(baseline.revision.revision, docAReverted.version.currentRevision.revision)
        XCTAssertTrue(baseline.revertedToBaselineContent)
        XCTAssertNil(controller.comparison)
        XCTAssertTrue(controller.state.document?.version.approval.isInvalidated ?? false)
        controller.dismissComparison()

        // Modify file on disk WITHOUT reconciling/reloading AppStore -> live disk check must block approval!
        _ = try writeUTF8("# Report\n\nUnloaded external change.\n", to: "report.md", in: libraryDir)
        let staleApproveOp = UUID()
        controller.send(
            .approveCurrentRevision(
                operationID: staleApproveOp,
                documentID: docAReverted.documentID,
                revision: docAReverted.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()

        XCTAssertFalse(controller.state.operations.isCompleted(staleApproveOp))
        XCTAssertEqual(controller.state.operations.failure?.operationID, staleApproveOp)
        XCTAssertFalse(controller.state.document?.availability.isAvailable ?? true)
        let revStore = try XCTUnwrap(store.revisionReviewStore)
        let fetchedState = await reviewStore.documentState(for: docID)
        let currentState = try XCTUnwrap(fetchedState)
        let isApproved = await revStore.isRevisionApproved(for: currentState)
        XCTAssertFalse(isApproved)
    }

    // MARK: - 4. Missing/Ambiguous Anchors, Navigation & Reattachment

    func testMissingAndAmbiguousAnchorsSurfaceAndReattachCleanly() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewAnchors")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        let v1 = """
        # Spec

        Unique paragraph to be removed later.

        Check latency budget carefully.
        """
        let v2 = """
        # Spec

        Replacement introduction section.

        Check latency budget carefully.

        Check latency budget carefully.
        """
        _ = try writeUTF8(v1, to: "spec.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "spec.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        let snap1 = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let controller = store.documentReview
        let reader1 = try mountSelectableReader(for: store)
        defer { _ = reader1 }
        let textView1 = reader1.textView
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docV1 = try XCTUnwrap(controller.state.document)
        let renderedV1 = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString

        // Create private note on the paragraph that will disappear.
        textView1.setSelectedRange(renderedV1.range(of: "Unique paragraph to be removed later."))
        let sel1 = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        let op1 = UUID()
        controller.send(
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: op1,
                    documentID: docV1.documentID,
                    revision: docV1.version.currentRevision,
                    selectionID: sel1.selectionID,
                    audience: .privateNote,
                    body: "Will disappear"
                )
            )
        )
        await controller.waitForPendingTasks()

        // Create shared comment on the phrase that will become duplicated (ambiguous).
        textView1.setSelectedRange(renderedV1.range(of: "Check latency budget carefully."))
        let sel2 = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        let op2 = UUID()
        controller.send(
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: op2,
                    documentID: docV1.documentID,
                    revision: docV1.version.currentRevision,
                    selectionID: sel2.selectionID,
                    audience: .sharedComment,
                    body: "Clarify exact threshold"
                )
            )
        )
        await controller.waitForPendingTasks()

        let notes = try await store.privateNoteStore.notes(for: docID)
        let threads = try await store.sharedCommentStore.threads(for: docID)
        let noteID = try XCTUnwrap(notes.first?.id)
        let threadID = try XCTUnwrap(threads.first?.id)

        // Navigate to attached shared comment -> PassageSelectionController records navigation.
        controller.send(
            .navigateToAnnotation(
                documentID: docV1.documentID,
                target: ReviewAnnotationTarget(id: threadID, kind: .sharedComment)
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertNotNil(store.passageSelection.lastNavigationResult)

        // Update to v2: note becomes .missing, thread becomes .ambiguous(matchCount: 2).
        _ = try writeUTF8(v2, to: "spec.md", in: libraryDir)
        _ = try await reconcileLibrary(library, into: store, previousSnapshot: snap1)
        await flushDocumentWork(store)

        let reader2 = try mountSelectableReader(for: store)
        defer { _ = reader2 }
        let textView2 = reader2.textView
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docV2 = try XCTUnwrap(controller.state.document)
        XCTAssertEqual(docV2.needsReattachmentCount, 2)

        let noteItem = docV2.items.compactMap { item -> ReviewPrivateNoteItem? in
            if case .privateNote(let note) = item, note.id == noteID { return note }
            return nil
        }.first
        let threadItem = docV2.items.compactMap { item -> ReviewSharedThreadItem? in
            if case .sharedThread(let thread) = item, thread.id == threadID { return thread }
            return nil
        }.first

        XCTAssertEqual(noteItem?.anchorStatus.isMissing, true)
        XCTAssertEqual(noteItem?.canNavigate, false)
        XCTAssertEqual(threadItem?.anchorStatus.isAmbiguous, true)
        XCTAssertEqual(threadItem?.anchorStatus.badgeLabel, "2 possible matches")
        XCTAssertTrue(noteItem?.anchorStatus.detailMessage?.contains("We couldn’t find this passage") == true)
        XCTAssertEqual(threadItem?.canNavigate, false)

        // Reattach missing note to the new replacement section in v2.
        let renderedV2 = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
        textView2.setSelectedRange(renderedV2.range(of: "Replacement introduction section."))
        let reattachSel = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        let reattachOp = UUID()
        controller.send(
            .reattachAnnotation(
                ReviewReattachRequest(
                    operationID: reattachOp,
                    documentID: docV2.documentID,
                    target: ReviewAnnotationTarget(id: noteID, kind: .privateNote),
                    selectionID: reattachSel.selectionID,
                    revision: docV2.version.currentRevision
                )
            )
        )
        await controller.waitForPendingTasks()

        XCTAssertTrue(controller.state.operations.isCompleted(reattachOp))
        XCTAssertEqual(controller.state.document?.needsReattachmentCount, 1)
        let reattachedNote = controller.state.document?.items.compactMap { item -> ReviewPrivateNoteItem? in
            if case .privateNote(let note) = item, note.id == noteID { return note }
            return nil
        }.first
        XCTAssertEqual(reattachedNote?.anchorStatus.needsReattachment, false)
        XCTAssertEqual(reattachedNote?.canNavigate, true)
    }

    // MARK: - 5. HTML Visible Text Surface, Zero Drag Scans & HTML Source Guard

    func testHTMLVisibleTextAnnotationsAvoidDragScansAndDisableHTMLSourceAnchoring() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewHTML")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Reports", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        let html = """
        <!doctype html>
        <html><body><h1>Benchmark Report</h1><p>P99 latency dropped to 14ms after indexing.</p></body></html>
        """
        let fileURL = try writeUTF8(html, to: "bench.html", in: libraryDir)

        let library = LibraryRecord(displayName: "Reports", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "bench.html")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let loaded = try XCTUnwrap(store.loadedDocument)
        let visibleText = "Benchmark Report\nP99 latency dropped to 14ms after indexing."
        let identity = PassageDocumentIdentity(
            surface: .isolatedHTML,
            documentURL: fileURL.standardizedFileURL,
            contentRevision: loaded.contentRevision,
            contentToken: "bench-v1"
        )
        let adapter = StubHTMLPassageAdapter(visibleText: visibleText, identity: identity)
        let controller = store.documentReview
        let generation = store.passageSelection.attachAdapter(adapter, identity: identity, isReady: true)
        await controller.waitForPendingTasks()
        await controller.refresh()

        let snapshotCallsBeforeDrag = adapter.captureSnapshotCalls

        // Simulate multiple selection drag ticks (with utf16Range: nil as HTML bridge emits) -> zero snapshot calls!
        let quote = "P99 latency dropped to 14ms after indexing."
        let quoteRange = (visibleText as NSString).range(of: quote)
        adapter.selectionRange = quoteRange
        adapter.selectionSource = .live

        for prefixLen in [5, 12, 24, quote.count] {
            let preview = String(quote.prefix(prefixLen))
            store.passageSelection.adapterDidUpdateSelection(
                adapter,
                generation: generation,
                utf16Range: nil,
                previewText: preview,
                source: .live
            )
        }
        XCTAssertEqual(
            adapter.captureSnapshotCalls,
            snapshotCallsBeforeDrag,
            "Selection drags must never invoke full on-demand passage snapshot capture."
        )

        let selection = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        let docContext = try XCTUnwrap(controller.state.document)
        let createOp = UUID()
        controller.send(
            .createAnnotation(
                ReviewCreateAnnotationRequest(
                    operationID: createOp,
                    documentID: docContext.documentID,
                    revision: docContext.version.currentRevision,
                    selectionID: selection.selectionID,
                    audience: .sharedComment,
                    body: "Confirm hardware profile for this benchmark."
                )
            )
        )
        await controller.waitForPendingTasks()

        XCTAssertEqual(adapter.captureSnapshotCalls, snapshotCallsBeforeDrag + 1)
        XCTAssertTrue(controller.state.operations.isCompleted(createOp))
        let threads = try await store.sharedCommentStore.threads(for: docID)
        XCTAssertEqual(threads.first?.anchor.surface, .htmlVisibleText)
        XCTAssertEqual(threads.first?.anchor.quote, quote)
        XCTAssertFalse(adapter.appliedHighlightsHistory.last?.isEmpty ?? true)

        // Switching HTML report to raw HTML source view must disable creating annotations on raw markup.
        _ = store.setShowSourceView(true)
        await controller.refresh()
        XCTAssertEqual(controller.state.document?.canCreatePrivateNote, false)
        XCTAssertEqual(controller.state.document?.canCreateSharedComment, false)
        XCTAssertNil(controller.state.currentSelection)
    }

    // MARK: - 6. Reset Clears Stale State & Failed Operations Preserve Drafts

    func testResetClearsStateAndFailedActionPreservesInspectorDraft() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewReset")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha paragraph.\n", to: "a.md", in: libraryDir)
        _ = try writeUTF8("# Doc B\n\nBeta paragraph.\n", to: "b.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.openDocument(docA, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let controller = store.documentReview
        let reader = try mountSelectableReader(for: store)
        defer { _ = reader }
        let textView = reader.textView
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docAContext = try XCTUnwrap(controller.state.document)
        let renderedA = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
        textView.setSelectedRange(renderedA.range(of: "Alpha paragraph."))

        let selection = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        var draftStore = ReviewInspectorDraftStore()
        draftStore.openComposer(for: docAContext.documentID, selection: selection, audience: .sharedComment)
        draftStore.updateComposerBody("Preserve this draft on failure", for: docAContext.documentID)

        // Mutate file on disk so createAnnotation fails live-disk verification.
        _ = try writeUTF8("# Doc A\n\nChanged on disk before submit.\n", to: "a.md", in: libraryDir)

        let failOp = UUID()
        let action = try XCTUnwrap(
            draftStore.prepareCreateAnnotationAction(state: controller.state, operationID: failOp)
        )
        controller.send(action)
        await controller.waitForPendingTasks()

        draftStore.reconcile(with: controller.state)
        let composerAfterFailure = draftStore.bucket(for: docAContext.documentID).composer
        XCTAssertTrue(composerAfterFailure.isExpanded)
        XCTAssertEqual(composerAfterFailure.audience, .sharedComment)
        XCTAssertEqual(composerAfterFailure.body, "Preserve this draft on failure")
        XCTAssertNil(composerAfterFailure.pendingOperationID)
        XCTAssertEqual(controller.state.operations.failure?.operationID, failOp)

        // Reset clears active state, selection, and comparison sheet cleanly.
        controller.comparison = ReviewBaselineSheet(
            title: "Doc A",
            relativePath: "a.md",
            format: .markdown,
            priorText: "old",
            currentText: "new",
            priorLabel: "Baseline",
            currentLabel: "Current"
        )
        controller.reset()
        XCTAssertEqual(controller.state, .empty)
        XCTAssertNil(controller.comparison)
    }

    // MARK: - 7. Anchor Engine Expansion, Disk Verifier Cancellation & Coalesced Refresh Regressions

    func testOversizedSurfaceIsUnavailableForCaptureAndResolution() async throws {
        let text = String(repeating: "x", count: TextQuoteAnchor.maxDocumentUTF16Length + 1)
        let range = NSRange(location: 0, length: 1)
        let target = ReviewAnnotationTarget(id: UUID(), kind: .privateNote)
        let anchor = try XCTUnwrap(TextQuoteAnchor.capture(in: "x", range: range, surface: .htmlVisibleText, revision: "a"))
        let results = await DocumentReviewAnchorEngine.resolveBatchOffMain(
            inputs: [AnnotationResolutionInput(target: target, anchor: anchor)], activeSurface: .htmlVisibleText,
            visibleText: text, fallbackSurface: nil, fallbackVisibleText: nil, revision: "b", headings: []
        )
        let status = try XCTUnwrap(results[target]?.status)
        XCTAssertFalse(status.needsReattachment)
        guard case .rejected(let reason) = DocumentReviewAnchorEngine.captureUnambiguousAnchor(
            in: text, range: range, surface: .htmlVisibleText, revision: "b"
        ) else { return XCTFail("Expected size limit rejection") }
        XCTAssertEqual(status.detailMessage, reason)
        XCTAssertTrue(reason.contains("too large"))
    }

    func testAnchorEngineExpandsContextUsingCoreAPIWithoutProbeRevisionHack() {
        let sharedPad = String(repeating: "x", count: 80)
        let quote = "Verify rollback plan."
        let block1 = "SECTION_ALPHA " + sharedPad + quote + sharedPad + " END_ALPHA"
        let block2 = "SECTION_BETA  " + sharedPad + quote + sharedPad + " END_BETA"
        let visibleText = block1 + "\n\n" + block2
        let ns = visibleText as NSString
        let firstRange = ns.range(of: quote)
        let secondRange = ns.range(
            of: quote,
            options: .literal,
            range: NSRange(location: firstRange.location + firstRange.length, length: ns.length - (firstRange.location + firstRange.length))
        )
        XCTAssertNotEqual(secondRange.location, NSNotFound)

        // Even when the real revision string equals "__probe__", expansion uses ignoringRangeHint cleanly.
        let outcome = DocumentReviewAnchorEngine.captureUnambiguousAnchor(
            in: visibleText,
            range: secondRange,
            surface: .renderedMarkdown,
            revision: "__probe__"
        )
        guard case .captured(let anchor) = outcome else {
            return XCTFail("Expected expanded anchor capture, got \(outcome)")
        }
        XCTAssertEqual(anchor.anchoredRevision, "__probe__")
        XCTAssertGreaterThan(anchor.prefix.utf16.count, TextQuoteAnchor.defaultContextUTF16Length)
        XCTAssertTrue(anchor.prefix.contains("SECTION_BETA"))
        XCTAssertEqual(anchor.resolve(in: visibleText, revision: "__probe__", ignoringRangeHint: true), .attached(secondRange))
    }

    func testDiskVerifierVerifyOffMainRespectsTaskCancellation() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewDiskCancel")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        let text = "# Plan\n\nBody.\n"
        _ = try writeUTF8(text, to: "plan.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))

        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await DocumentReviewDiskVerifier.verifyOffMain(
                documentID: docID,
                in: library,
                expectedRevision: rev
            )
        }
        let result = await task.value
        XCTAssertEqual(result, .unavailable(reason: "Verification was cancelled."))
    }

    func testAgentFeedbackBurstCoalescesControllerRefreshWhilePreservingExplicitRefresh() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewFeedbackCoalesce")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        let textA = "# Plan A\n\nVerify rollback triggers before cutover.\n"
        let textB = "# Plan B\n\nSeparate document.\n"
        _ = try writeUTF8(textA, to: "a.md", in: libraryDir)
        _ = try writeUTF8(textB, to: "b.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

        store.selectedInspectorTab = .review
        store.showOutline = true
        store.openDocument(docA, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let controller = store.documentReview
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docARev = try XCTUnwrap(store.loadedDocument?.contentRevision)
        let renderedA = try XCTUnwrap(store.renderedDocument?.attributedString.string)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: renderedA,
                range: (renderedA as NSString).range(of: "Verify rollback triggers before cutover."),
                surface: .renderedMarkdown,
                revision: docARev
            )
        )
        let thread = try await store.sharedCommentStore.startThread(
            documentID: docA,
            anchor: anchor,
            body: "Add concrete rollback steps."
        )
        await controller.refresh()
        await controller.waitForPendingTasks()

        var refreshCount = 0
        controller.agentFeedbackDebounceDuration = .milliseconds(80)
        controller.onPerformRefreshForTesting = {
            refreshCount += 1
        }

        // Fire a burst of 4 agent replies through the live MCP handler callback.
        let handler = store.makeMCPToolHandler()
        for index in 1...4 {
            _ = try await handler.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: library.id,
                    path: "a.md",
                    expectedRevision: docARev,
                    threadID: thread.id,
                    body: "Agent reply #\(index)"
                )
            )
        }

        // Let the MainActor callback hops enqueue and coalesce, then wait for the debounced refresh.
        try? await Task.sleep(for: .milliseconds(20))
        await controller.waitForPendingTasks()

        let threadItem = controller.state.document?.items.compactMap { item -> ReviewSharedThreadItem? in
            if case .sharedThread(let value) = item, value.id == thread.id { return value }
            return nil
        }.first
        XCTAssertEqual(threadItem?.messages.count, 5, "All 4 agent replies must surface after the coalesced refresh.")
        XCTAssertLessThan(refreshCount, 4, "Burst of 4 agent feedback events must coalesce instead of running 4 full refreshes.")
        XCTAssertGreaterThanOrEqual(refreshCount, 1)

        // Feedback for a non-active document must not trigger any refresh.
        let countBeforeInactive = refreshCount
        controller.handleAgentFeedbackChange(for: docB)
        await controller.waitForPendingTasks()
        XCTAssertEqual(refreshCount, countBeforeInactive)

        // Explicit refresh preserves immediate non-coalesced execution.
        await controller.refresh()
        XCTAssertEqual(refreshCount, countBeforeInactive + 1)
    }

    func testCoalescedRefreshSwitchingDocumentsDoesNotCancelItself() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewCoalescedSwitch")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha content.\n", to: "a.md", in: libraryDir)
        _ = try writeUTF8("# Doc B\n\nBeta content.\n", to: "b.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.showOutline = true
        store.openDocument(docA, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let controller = store.documentReview
        await controller.refresh()
        await controller.waitForPendingTasks()
        XCTAssertEqual(controller.state.document?.documentID, DocumentReviewFormatting.documentKey(for: docA))

        // Transition AppStore's active document directly to docB without calling controller.reset(),
        // then trigger a coalesced refresh (which runs performRefresh inside activeRefreshTask).
        let loadedB = try DocumentLoader.load(documentID: docB, in: library)
        store.currentDocumentID = docB
        store.loadedDocument = loadedB
        store.currentDocumentRevision = loadedB.contentRevision

        controller.agentFeedbackDebounceDuration = .zero
        controller.handleAgentFeedbackChange(for: docB)
        await controller.waitForPendingTasks()

        XCTAssertFalse(controller.state.isLoading, "Document switch inside a coalesced refresh must not cancel itself and stall in loading.")
        XCTAssertEqual(controller.state.document?.documentID, DocumentReviewFormatting.documentKey(for: docB))
        XCTAssertEqual(controller.state.document?.title, "b")
        XCTAssertNil(controller.state.currentSelection)
    }

    func testSuccessfulWriteReconcilesCompletionAcrossMidFlightSessionResetWithoutCrossDocumentLeak() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewMidFlightReset")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryDir = tempRoot.appendingPathComponent("Lib", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nRollout paragraph in document A.\n", to: "a.md", in: libraryDir)
        _ = try writeUTF8("# Doc B\n\nIndependent content in document B.\n", to: "b.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Lib", rootPath: libraryDir.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.showOutline = true
        store.openDocument(docA, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let controller = store.documentReview
        let reader = try mountSelectableReader(for: store)
        defer { _ = reader }
        await controller.refresh()
        await controller.waitForPendingTasks()

        let docAContext = try XCTUnwrap(controller.state.document)
        let renderedA = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
        reader.textView.setSelectedRange(renderedA.range(of: "Rollout paragraph in document A."))
        let selectionA = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)

        var draftStore = ReviewInspectorDraftStore()
        draftStore.openComposer(for: docAContext.documentID, selection: selectionA, audience: .sharedComment)
        draftStore.updateComposerBody("Committed before switching to B", for: docAContext.documentID)

        // Deterministically switch to Doc B (which calls controller.reset()) right after startThread commits.
        let createOp = UUID()
        controller.afterCommitBeforeSessionCheckForTesting = { [weak store] opID in
            guard opID == createOp, let store else { return }
            store.documentReview.reset()
            draftStore.reconcile(with: store.documentReview.state)
            XCTAssertEqual(draftStore.bucket(for: docAContext.documentID).composer.pendingOperationID, createOp)
            store.openDocument(docB, recordHistory: false, userInitiated: true)
        }

        let createAction = try XCTUnwrap(
            draftStore.prepareCreateAnnotationAction(state: controller.state, operationID: createOp)
        )
        controller.send(createAction)
        await controller.waitForPendingTasks()
        await flushDocumentWork(store)
        await controller.waitForPendingTasks()
        controller.afterCommitBeforeSessionCheckForTesting = nil

        // 1. Thread persisted for Doc A, and completion survived the mid-flight reset so Doc A's draft clears.
        let persistedA = try await store.sharedCommentStore.threads(for: docA)
        XCTAssertEqual(persistedA.count, 1)
        XCTAssertTrue(
            controller.state.operations.isCompleted(createOp),
            "Committed write must still record operation completion across a mid-flight session reset."
        )

        draftStore.reconcile(with: controller.state)
        let composerAfterSwitch = draftStore.bucket(for: docAContext.documentID).composer
        XCTAssertFalse(composerAfterSwitch.isExpanded)
        XCTAssertEqual(composerAfterSwitch.body, "")
        XCTAssertNil(composerAfterSwitch.pendingOperationID)

        // 2. Active Doc B must show zero stale UI or cross-document leakage from Doc A's write.
        let docBKey = DocumentReviewFormatting.documentKey(for: docB)
        XCTAssertEqual(controller.state.document?.documentID, docBKey)
        XCTAssertTrue(controller.state.document?.items.isEmpty ?? false)
        XCTAssertNil(controller.state.selectedAnnotation)
        XCTAssertNil(controller.state.operations.failure)

        // 3. Same-document reset mid-flight reconciles completion AND refreshes Doc A to surface the committed reply.
        store.openDocument(docA, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        await controller.refresh()
        await controller.waitForPendingTasks()

        let threadID = persistedA[0].id
        let docAReloaded = try XCTUnwrap(controller.state.document)
        let threadItemForReply = try XCTUnwrap(
            docAReloaded.items.compactMap { item -> ReviewSharedThreadItem? in
                if case .sharedThread(let value) = item, value.id == threadID { return value }
                return nil
            }.first
        )
        draftStore.openReply(for: threadID, documentID: docAReloaded.documentID)
        draftStore.updateReplyBody("Reply committed during same-doc reset", threadID: threadID, documentID: docAReloaded.documentID)

        let replyOp = UUID()
        controller.afterCommitBeforeSessionCheckForTesting = { [weak controller] opID in
            guard opID == replyOp else { return }
            controller?.reset()
        }

        let replyAction = try XCTUnwrap(
            draftStore.prepareReplyAction(thread: threadItemForReply, state: controller.state, operationID: replyOp)
        )
        controller.send(replyAction)
        await controller.waitForPendingTasks()
        controller.afterCommitBeforeSessionCheckForTesting = nil

        XCTAssertTrue(controller.state.operations.isCompleted(replyOp))
        draftStore.reconcile(with: controller.state)
        XCTAssertNil(draftStore.bucket(for: docAReloaded.documentID).replies[threadID])

        let refreshedThread = controller.state.document?.items.compactMap { item -> ReviewSharedThreadItem? in
            if case .sharedThread(let value) = item, value.id == threadID { return value }
            return nil
        }.first
        XCTAssertEqual(refreshedThread?.messages.count, 2)
        XCTAssertEqual(refreshedThread?.messages.last?.body, "Reply committed during same-doc reset")
    }
}
