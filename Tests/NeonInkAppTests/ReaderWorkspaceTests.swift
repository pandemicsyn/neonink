import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class ReaderWorkspaceTests: XCTestCase {
    // MARK: - Responsive Layout

    func testInspectorWidthsPreserveReviewRailAndNarrowWindowReadability() {
        XCTAssertEqual(
            ReaderWorkspaceLayout.inspectorWidth(isReviewTab: true, containerWidth: 720),
            330
        )
        XCTAssertEqual(
            ReaderWorkspaceLayout.inspectorWidth(isReviewTab: true, containerWidth: 0),
            330
        )
        XCTAssertEqual(
            ReaderWorkspaceLayout.inspectorWidth(isReviewTab: false, containerWidth: 720),
            284
        )

        // Minimum 920pt window leaves ~490pt for the reader container; clamp without crushing tabs or reader.
        let narrowReviewWidth = ReaderWorkspaceLayout.inspectorWidth(isReviewTab: true, containerWidth: 490)
        XCTAssertEqual(narrowReviewWidth, 296)
        XCTAssertGreaterThanOrEqual(490 - narrowReviewWidth, 190)

        let narrowStandardWidth = ReaderWorkspaceLayout.inspectorWidth(isReviewTab: false, containerWidth: 490)
        XCTAssertEqual(narrowStandardWidth, 270)
        XCTAssertGreaterThanOrEqual(narrowStandardWidth, 264)
    }

    func testCompactToolbarThreshold() {
        XCTAssertFalse(ReaderWorkspaceLayout.isCompactToolbar(containerWidth: 0))
        XCTAssertFalse(ReaderWorkspaceLayout.isCompactToolbar(containerWidth: 660))
        XCTAssertFalse(ReaderWorkspaceLayout.isCompactToolbar(containerWidth: 720))
        XCTAssertTrue(ReaderWorkspaceLayout.isCompactToolbar(containerWidth: 659))
        XCTAssertTrue(ReaderWorkspaceLayout.isCompactToolbar(containerWidth: 490))
    }

    // MARK: - Workspace Capabilities (HTML Read-Only, Editor Conflicts, Passage Capture)

    func testHTMLDocumentsStayReadOnlyAndNeverShowEditorOrDraftCue() {
        let capabilities = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .html,
            isEditing: true,
            canBeginEditing: true,
            isStandardSaveEnabled: true,
            canReturnToReaderState: true,
            hasRecoverableDraft: true,
            isDistractionFree: false,
            showInspector: false,
            isReviewTabSelected: false,
            hasActionableSelection: true,
            hasActiveReviewSelection: false
        )

        XCTAssertTrue(capabilities.isHTMLDocument)
        XCTAssertFalse(capabilities.canStartEditing)
        XCTAssertFalse(capabilities.shouldDisplayEditorPane)
        XCTAssertFalse(capabilities.canSaveInEditor)
        XCTAssertFalse(capabilities.showsRecoverableDraftCue)
        XCTAssertTrue(capabilities.showsPassageCaptureBar)
        XCTAssertEqual(
            ReaderWorkspaceCopy.editButtonHelp(capabilities: capabilities),
            "HTML reports are read-only"
        )
    }

    func testEditingModeSuppressesReaderOnlyControlsAndRespectsConflictSaveGuard() {
        let editingWithConflict = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .markdown,
            isEditing: true,
            canBeginEditing: true,
            isStandardSaveEnabled: false,
            canReturnToReaderState: true,
            hasRecoverableDraft: true,
            isDistractionFree: false,
            showInspector: true,
            isReviewTabSelected: true,
            hasActionableSelection: true,
            hasActiveReviewSelection: false
        )

        XCTAssertTrue(editingWithConflict.shouldDisplayEditorPane)
        XCTAssertFalse(editingWithConflict.showsReaderOnlyToolbarControls)
        XCTAssertFalse(editingWithConflict.canSaveInEditor)
        XCTAssertTrue(editingWithConflict.canReturnToReader)
        XCTAssertFalse(editingWithConflict.showsRecoverableDraftCue)
        XCTAssertFalse(editingWithConflict.showsPassageCaptureBar)
        XCTAssertFalse(editingWithConflict.canFindInDocument)
        XCTAssertFalse(editingWithConflict.canToggleSourceView(storeCanToggleSourceView: true))
    }

    func testReaderModeShowsRecoverableDraftCueAndDeduplicatesPassageCaptureWhenReviewHasSelection() {
        let readerWithSelectionAndClosedReview = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .markdown,
            isEditing: false,
            canBeginEditing: true,
            isStandardSaveEnabled: false,
            canReturnToReaderState: true,
            hasRecoverableDraft: true,
            isDistractionFree: false,
            showInspector: false,
            isReviewTabSelected: false,
            hasActionableSelection: true,
            hasActiveReviewSelection: false
        )

        XCTAssertTrue(readerWithSelectionAndClosedReview.canStartEditing)
        XCTAssertTrue(readerWithSelectionAndClosedReview.showsRecoverableDraftCue)
        XCTAssertTrue(readerWithSelectionAndClosedReview.showsPassageCaptureBar)
        XCTAssertTrue(
            ReaderWorkspaceCopy.editButtonHelp(capabilities: readerWithSelectionAndClosedReview)
                .contains("Unsaved draft available")
        )

        let readerWithVisibleReviewAndSyncedSelection = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .markdown,
            isEditing: false,
            canBeginEditing: true,
            isStandardSaveEnabled: false,
            canReturnToReaderState: true,
            hasRecoverableDraft: false,
            isDistractionFree: false,
            showInspector: true,
            isReviewTabSelected: true,
            hasActionableSelection: true,
            hasActiveReviewSelection: true
        )

        XCTAssertFalse(readerWithVisibleReviewAndSyncedSelection.showsPassageCaptureBar)
        XCTAssertTrue(readerWithVisibleReviewAndSyncedSelection.canCapturePassageForReview)

        let readerWithVisibleReviewAwaitingCapture = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .html,
            isEditing: false,
            canBeginEditing: false,
            isStandardSaveEnabled: false,
            canReturnToReaderState: true,
            hasRecoverableDraft: false,
            isDistractionFree: false,
            showInspector: true,
            isReviewTabSelected: true,
            hasActionableSelection: true,
            hasActiveReviewSelection: false
        )

        XCTAssertTrue(readerWithVisibleReviewAwaitingCapture.showsPassageCaptureBar)
    }

    // MARK: - Review Summary & Copy

    func testReviewSummaryCountsAndBoundedSelectionPreview() {
        XCTAssertEqual(ReaderWorkspaceReviewSummary(state: .empty), .empty)

        let token = ReviewRevisionToken(revision: "abc1234567", revisionGeneration: 2)
        let note = ReviewPrivateNoteItem(
            id: UUID(),
            quote: "Rollback plan",
            body: "Private check",
            anchorStatus: .missing(),
            timestampLabel: "Just now"
        )
        let thread = ReviewSharedThreadItem(
            id: UUID(),
            quote: "Migration step",
            messages: [
                ReviewThreadMessageItem(
                    id: UUID(),
                    author: .human,
                    body: "How do we roll back?",
                    timestampLabel: "2m ago"
                )
            ],
            anchorStatus: .ambiguous(matchCount: 2),
            isResolved: false,
            updatedAtLabel: "2m ago"
        )
        let document = ReviewDocumentContext(
            documentID: "lib:plan.md",
            title: "Plan",
            version: ReviewVersionSummary(currentRevision: token),
            items: [.privateNote(note), .sharedThread(thread)]
        )
        let summary = ReaderWorkspaceReviewSummary(state: ReviewInspectorState(document: document))

        XCTAssertEqual(summary.itemCount, 2)
        XCTAssertEqual(summary.openSharedCount, 1)
        XCTAssertEqual(summary.needsAttentionCount, 2)
        XCTAssertTrue(summary.hasAttentionNeeded)
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: summary),
            "Review, 2, 2 need attention"
        )

        XCTAssertEqual(ReaderWorkspaceCopy.boundedSelectionPreview("   \n\t  "), "Selected passage")
        XCTAssertEqual(
            ReaderWorkspaceCopy.boundedSelectionPreview("Line one\n   line two"),
            "Line one line two"
        )
        let longText = String(repeating: "a", count: 140)
        let bounded = ReaderWorkspaceCopy.boundedSelectionPreview(longText, maxCharacters: 40)
        XCTAssertTrue(bounded.hasSuffix("…"))
        XCTAssertLessThanOrEqual(bounded.count, 40)
    }

    func testNewMenuShortcutsDoNotClashWithEditorShortcuts() {
        // Editor uses Cmd+E for inline code, Cmd+S for save, Cmd+Return for return to reader.
        XCTAssertEqual(
            EditorShortcutMatcher.match(charactersIgnoringModifiers: "e", keyCode: 14, modifiers: [.command]),
            .format(.inlineCode)
        )
        // New Navigate commands use Option+Command+E / R / N, which must stay distinct from editor shortcuts.
        XCTAssertNil(
            EditorShortcutMatcher.match(
                charactersIgnoringModifiers: "e",
                keyCode: 14,
                modifiers: [.command, .option]
            )
        )
        XCTAssertNil(
            EditorShortcutMatcher.match(
                charactersIgnoringModifiers: "r",
                keyCode: 15,
                modifiers: [.command, .option]
            )
        )
        XCTAssertNil(
            EditorShortcutMatcher.match(
                charactersIgnoringModifiers: "n",
                keyCode: 45,
                modifiers: [.command, .option]
            )
        )
    }

    // MARK: - Quit & Last-Window-Close Protection

    func testQuitWithoutDraftOrServerTerminatesImmediately() {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        var prepareCalls = 0
        var replies: [Bool] = []

        let result = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: false,
            flushDraft: {
                XCTFail("Should not flush when no draft flush is needed")
                return true
            },
            onDraftFlushFailed: {
                XCTFail("Should not report draft failure")
            },
            prepareShutdown: {
                prepareCalls += 1
                return false
            },
            runShutdownCleanup: {
                XCTFail("Should not defer cleanup")
            },
            reply: { replies.append($0) }
        )

        XCTAssertEqual(result, .terminateNow)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertTrue(replies.isEmpty)
        XCTAssertEqual(quitCoordinator.phase, .completedTermination)
    }

    func testQuitFlushesDraftBeforePreparingShutdownAndRepliesOnce() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        var events: [String] = []
        var replies: [Bool] = []
        let replied = expectation(description: "single terminate reply")

        let initialReply = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .seconds(2),
            shutdownTimeout: .seconds(2),
            flushDraft: {
                events.append("flush-start")
                await Task.yield()
                events.append("flush-done")
                return true
            },
            onDraftFlushFailed: {
                XCTFail("Flush succeeded")
            },
            prepareShutdown: {
                events.append("prepare-shutdown")
                return true
            },
            runShutdownCleanup: {
                events.append("server-shutdown")
                await Task.yield()
            },
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                replied.fulfill()
            }
        )

        XCTAssertEqual(initialReply, .terminateLater)
        XCTAssertEqual(quitCoordinator.phase, .flushingDraft)

        // Re-entrant Cmd+Q during flush must not trigger a second flush or double reply.
        let reentrantReply = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            flushDraft: {
                XCTFail("Re-entrant quit must not start second flush")
                return true
            },
            onDraftFlushFailed: {},
            prepareShutdown: { false },
            runShutdownCleanup: {},
            reply: { replies.append($0) }
        )
        XCTAssertEqual(reentrantReply, .terminateLater)

        await fulfillment(of: [replied], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(events, ["flush-start", "flush-done", "prepare-shutdown", "server-shutdown"])
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(quitCoordinator.phase, .completedTermination)
    }

    func testFailedDraftFlushCancelsQuitWithoutKillingServerAndAllowsLaterRetry() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        var prepareCalls = 0
        var failureCallbacks = 0
        var replies: [Bool] = []
        let firstReply = expectation(description: "first quit cancelled on failed flush")

        let firstResult = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .seconds(2),
            flushDraft: { false },
            onDraftFlushFailed: { failureCallbacks += 1 },
            prepareShutdown: {
                prepareCalls += 1
                return false
            },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                firstReply.fulfill()
            }
        )

        XCTAssertEqual(firstResult, .terminateLater)
        await fulfillment(of: [firstReply], timeout: 1.0)

        XCTAssertEqual(replies, [false])
        XCTAssertEqual(failureCallbacks, 1)
        XCTAssertEqual(prepareCalls, 0, "Server prepareToQuit must not run when draft flush fails")
        XCTAssertEqual(quitCoordinator.phase, .idle)
        XCTAssertFalse(sceneCoordinator.isTerminating)

        // User fixes the issue and quits again: retry must succeed cleanly.
        let secondReply = expectation(description: "second quit succeeds")
        let secondResult = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .seconds(2),
            flushDraft: { true },
            onDraftFlushFailed: { XCTFail("Second flush succeeded") },
            prepareShutdown: {
                prepareCalls += 1
                return false
            },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                secondReply.fulfill()
            }
        )

        XCTAssertEqual(secondResult, .terminateLater)
        await fulfillment(of: [secondReply], timeout: 1.0)

        XCTAssertEqual(replies, [false, true])
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(quitCoordinator.phase, .completedTermination)
    }

    func testTimedOutDraftFlushCancelsSafelyAndIgnoresLateCompletionWithoutDoubleReply() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        var failureCallbacks = 0
        var replies: [Bool] = []
        var lateFlushContinuation: CheckedContinuation<Bool, Never>?
        let flushEntered = expectation(description: "flush entered non-cooperative wait")
        let timedOutReply = expectation(description: "timeout cancels quit once")
        let lateFlushCompleted = expectation(description: "late non-cooperative flush completed")
        defer {
            if let pending = lateFlushContinuation {
                lateFlushContinuation = nil
                pending.resume(returning: false)
            }
        }

        let result = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .milliseconds(25),
            flushDraft: {
                // Non-cooperative hang that ignores cancellation and resolves only after the timeout fires.
                let succeeded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    lateFlushContinuation = continuation
                    flushEntered.fulfill()
                }
                lateFlushCompleted.fulfill()
                return succeeded
            },
            onDraftFlushFailed: { failureCallbacks += 1 },
            prepareShutdown: {
                XCTFail("Must not prepare shutdown after flush timeout")
                return false
            },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                timedOutReply.fulfill()
            }
        )

        XCTAssertEqual(result, .terminateLater)
        await fulfillment(of: [flushEntered, timedOutReply], timeout: 1.0)
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(failureCallbacks, 1)
        XCTAssertEqual(quitCoordinator.phase, .idle)

        // Deterministically deliver the late non-cooperative completion and verify it produces no second reply.
        guard let continuation = lateFlushContinuation else {
            XCTFail("Expected non-cooperative flush continuation to be waiting")
            return
        }
        lateFlushContinuation = nil
        continuation.resume(returning: true)
        await fulfillment(of: [lateFlushCompleted], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(replies, [false])
        XCTAssertEqual(failureCallbacks, 1)
        XCTAssertEqual(quitCoordinator.phase, .idle)
    }

    func testWindowCloseBestEffortFlushTracksFailureForSubsequentQuit() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        let failureShown = expectation(description: "window close flush failure reported")

        quitCoordinator.scheduleWindowCloseDraftFlush(
            flush: { false },
            onFailure: { failureShown.fulfill() }
        )

        await fulfillment(of: [failureShown], timeout: 1.0)
        XCTAssertTrue(quitCoordinator.hasPendingOrFailedWindowCloseFlush)

        // Even if needsDraftFlush were false on the next quit, coordinator re-verifies flush before quitting.
        var flushRetried = false
        var replies: [Bool] = []
        let quitReply = expectation(description: "quit verified flush")
        let result = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: false,
            flushDraft: {
                flushRetried = true
                return true
            },
            onDraftFlushFailed: { XCTFail("Retry succeeded") },
            prepareShutdown: { false },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                quitReply.fulfill()
            }
        )

        XCTAssertEqual(result, .terminateLater)
        await fulfillment(of: [quitReply], timeout: 1.0)
        XCTAssertTrue(flushRetried)
        XCTAssertEqual(replies, [true])
        XCTAssertFalse(quitCoordinator.hasPendingOrFailedWindowCloseFlush)
    }
}
