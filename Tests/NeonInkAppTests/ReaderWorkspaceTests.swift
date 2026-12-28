import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class ReaderWorkspaceTests: XCTestCase {
    /// A draft flush that ignores cancellation until the test completes it.
    @MainActor
    private final class SuspendedFlush {
        private var continuation: CheckedContinuation<Bool, Never>?

        func wait(entered: XCTestExpectation) async -> Bool {
            await withCheckedContinuation {
                continuation = $0
                entered.fulfill()
            }
        }

        /// Returns false when no flush is waiting.
        @discardableResult
        func resume(returning succeeded: Bool) -> Bool {
            guard let pending = continuation else { return false }
            continuation = nil
            pending.resume(returning: succeeded)
            return true
        }
    }

    func testClosingTheLastWindowKeepsTheAppOpen() {
        let delegate = NeonInkAppDelegate()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
        var closed = 0
        delegate.onLastWindowClosed = { closed += 1 }
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(.shared))
        XCTAssertEqual(closed, 1, "Unsaved work is still kept when the window closes")
    }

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

        let narrowStandardWidth = ReaderWorkspaceLayout.inspectorWidth(isReviewTab: false, containerWidth: 490)
        XCTAssertEqual(narrowStandardWidth, 270)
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
        XCTAssertFalse(capabilities.showsRecoverableDraftCue)
        XCTAssertTrue(capabilities.showsPassageCaptureBar)
        XCTAssertEqual(
            ReaderWorkspaceCopy.documentModeHelp(capabilities: capabilities),
            "HTML files are read-only"
        )

        // Not editing, so the format alone must hold back editing and recovery.
        for (format, allowed) in [(DocumentFormat.html, false), (.markdown, true)] {
            let reading = ReaderWorkspaceCapabilities(
                hasDocument: true,
                documentFormat: format,
                isEditing: false,
                canBeginEditing: true,
                canReturnToReaderState: true,
                hasRecoverableDraft: true,
                isDistractionFree: false,
                showInspector: false,
                isReviewTabSelected: false,
                hasActionableSelection: false,
                hasActiveReviewSelection: false
            )
            XCTAssertEqual(reading.canStartEditing, allowed, "\(format)")
            XCTAssertEqual(reading.showsRecoverableDraftCue, allowed, "\(format)")
        }
    }

    func testEditingModeSuppressesReaderOnlyControlsAndRespectsConflictSaveGuard() {
        let editingWithConflict = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .markdown,
            isEditing: true,
            canBeginEditing: true,
            canReturnToReaderState: true,
            hasRecoverableDraft: true,
            isDistractionFree: false,
            showInspector: true,
            isReviewTabSelected: true,
            hasActionableSelection: true,
            hasActiveReviewSelection: false,
            hasEditorConflict: true
        )

        XCTAssertTrue(editingWithConflict.shouldDisplayEditorPane)
        XCTAssertTrue(editingWithConflict.canReturnToReader)
        XCTAssertFalse(editingWithConflict.showsRecoverableDraftCue)
        XCTAssertFalse(editingWithConflict.showsPassageCaptureBar)
        XCTAssertFalse(editingWithConflict.canFindInDocument)
        var normalEditor = editingWithConflict
        normalEditor.hasEditorConflict = false
        XCTAssertTrue(normalEditor.canFindInDocument)
    }

    func testReaderModeShowsRecoverableDraftCueAndDeduplicatesPassageCaptureWhenReviewHasSelection() {
        let readerWithSelectionAndClosedReview = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .markdown,
            isEditing: false,
            canBeginEditing: true,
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
        XCTAssertEqual(ReaderWorkspaceCopy.recoverableDraftTitle, "You have unsaved changes")
        XCTAssertEqual(ReaderWorkspaceCopy.recoverableDraftActionTitle, "Review Changes")
        XCTAssertTrue(readerWithSelectionAndClosedReview.showsPassageCaptureBar)
        XCTAssertTrue(
            ReaderWorkspaceCopy.documentModeHelp(capabilities: readerWithSelectionAndClosedReview)
                .contains("You have unsaved changes")
        )

        // With Review open, only a selection it already shows hides the bar.
        for format in [DocumentFormat.markdown, .html] {
            for synced in [true, false] {
                let readerWithVisibleReview = ReaderWorkspaceCapabilities(
                    hasDocument: true,
                    documentFormat: format,
                    isEditing: false,
                    canBeginEditing: format == .markdown,
                    canReturnToReaderState: true,
                    hasRecoverableDraft: false,
                    isDistractionFree: false,
                    showInspector: true,
                    isReviewTabSelected: true,
                    hasActionableSelection: true,
                    hasActiveReviewSelection: synced
                )
                XCTAssertEqual(readerWithVisibleReview.showsPassageCaptureBar, !synced, "\(format), synced \(synced)")
            }
        }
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
        let attached = ReviewSharedThreadItem(
            id: UUID(),
            quote: "Release step",
            messages: [
                ReviewThreadMessageItem(
                    id: UUID(),
                    author: .human,
                    body: "Who signs off?",
                    timestampLabel: "1m ago"
                )
            ],
            anchorStatus: .attached(),
            isResolved: false,
            updatedAtLabel: "1m ago"
        )
        let document = ReviewDocumentContext(
            documentID: "lib:plan.md",
            title: "Plan",
            version: ReviewVersionSummary(currentRevision: token),
            items: [.privateNote(note), .sharedThread(thread), .sharedThread(attached)]
        )
        let summary = ReaderWorkspaceReviewSummary(state: ReviewInspectorState(document: document))

        XCTAssertEqual(summary.itemCount, 3)
        XCTAssertEqual(summary.openCommentCount, 2)
        XCTAssertEqual(summary.needsAttentionCount, 2)
        XCTAssertTrue(summary.hasAttentionNeeded)
        XCTAssertEqual(summary.pendingCount, 3, "A comment that also lost its place counts once")
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: summary),
            "Review, 3 items, 2 open comments, 2 passages need attention"
        )

        XCTAssertEqual(ReaderWorkspaceCopy.boundedSelectionPreview("   \n\t  "), "Selected passage")
        XCTAssertEqual(
            ReaderWorkspaceCopy.boundedSelectionPreview("Line one\n   line two"),
            "Line one line two"
        )
        XCTAssertEqual(
            ReaderWorkspaceCopy.boundedSelectionPreview("Exact length   ", maxCharacters: 12),
            "Exact length"
        )
        let longText = "   \n\t" + String(repeating: "a", count: 140)
        let bounded = ReaderWorkspaceCopy.boundedSelectionPreview(longText, maxCharacters: 40)
        XCTAssertTrue(bounded.hasSuffix("…"))
        XCTAssertLessThanOrEqual(bounded.count, 40)
    }

    func testReviewButtonHelpOnlyAdvertisesShortcutForShowReview() {
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewButtonHelp(isActive: false, summary: .empty),
            "Show Review (⌥⌘R)"
        )
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewButtonHelp(isActive: true, summary: .empty),
            "Hide Review"
        )

        let oneAttention = ReaderWorkspaceReviewSummary(itemCount: 1, needsAttentionCount: 1)
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewButtonHelp(isActive: false, summary: oneAttention),
            "Show Review (⌥⌘R) · 1 passage needs attention"
        )
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewButtonHelp(isActive: true, summary: oneAttention),
            "Hide Review · 1 passage needs attention"
        )

        let twoAttention = ReaderWorkspaceReviewSummary(itemCount: 2, needsAttentionCount: 2)
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewButtonHelp(isActive: true, summary: twoAttention),
            "Hide Review · 2 passages need attention"
        )
    }

    func testReviewSignalsAnUnreviewedSubmissionButNotFinishedWork() {
        let token = ReviewRevisionToken(revision: "abc1234567", revisionGeneration: 1)
        let resolved = ReviewSharedThreadItem(id: UUID(), quote: "Scope", messages: [], isResolved: true, updatedAtLabel: "Now")
        let note = ReviewPrivateNoteItem(id: UUID(), quote: "Scope", body: "Done", timestampLabel: "Now")
        func summary(_ status: ReviewInboxStatus) -> ReaderWorkspaceReviewSummary {
            ReaderWorkspaceReviewSummary(state: ReviewInspectorState(document: ReviewDocumentContext(
                documentID: "lib:plan.md", title: "Plan",
                version: ReviewVersionSummary(currentRevision: token, inboxReviewStatus: status),
                items: [.sharedThread(resolved), .privateNote(note)]
            )))
        }
        XCTAssertEqual(summary(.reviewed).pendingCount, 0)
        XCTAssertEqual(ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: summary(.reviewed)), "Review, 2 items")
        XCTAssertEqual(ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: .empty), "Review")
        XCTAssertEqual(summary(.pendingReview).pendingCount, 1)
        XCTAssertEqual(ReaderWorkspaceCopy.reviewButtonHelp(isActive: false, summary: summary(.pendingReview)),
                       "Show Review (⌥⌘R) · Ready for review")
    }

    func testNewMenuShortcutsDoNotClashWithEditorShortcuts() {
        // Editor uses Cmd+E for inline code, Cmd+S for save, Cmd+Return for return to reader.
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
        let lateFlush = SuspendedFlush()
        let flushEntered = expectation(description: "flush entered non-cooperative wait")
        let timedOutReply = expectation(description: "timeout cancels quit once")
        let lateFlushCompleted = expectation(description: "late non-cooperative flush completed")
        defer { lateFlush.resume(returning: false) }

        let result = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .milliseconds(25),
            flushDraft: {
                // Non-cooperative hang that ignores cancellation and resolves only after the timeout fires.
                let succeeded = await lateFlush.wait(entered: flushEntered)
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
        XCTAssertTrue(quitCoordinator.hasInFlightDraftFlush)

        // Deterministically deliver the late non-cooperative completion and verify it produces no second reply.
        guard lateFlush.resume(returning: true) else { return XCTFail("Expected non-cooperative flush continuation to be waiting") }
        await fulfillment(of: [lateFlushCompleted], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(replies, [false])
        XCTAssertEqual(failureCallbacks, 1)
        XCTAssertEqual(quitCoordinator.phase, .idle)
        XCTAssertFalse(quitCoordinator.hasInFlightDraftFlush)
    }

    func testRetryQuitAfterTimeoutAwaitsInFlightFlushWithoutOverlap() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        var flushStarts = 0
        var failureCallbacks = 0
        var prepareCalls = 0
        var shutdownCalls = 0
        var replies: [Bool] = []
        let firstFlush = SuspendedFlush()
        let flushEntered = expectation(description: "first flush entered")
        let firstTimeoutReply = expectation(description: "first quit timed out")
        let secondQuitReply = expectation(description: "retry quit succeeded using in-flight flush")
        defer { firstFlush.resume(returning: false) }

        let firstResult = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .milliseconds(25),
            shutdownTimeout: .seconds(2),
            flushDraft: {
                flushStarts += 1
                return await firstFlush.wait(entered: flushEntered)
            },
            onDraftFlushFailed: { failureCallbacks += 1 },
            prepareShutdown: {
                XCTFail("First timed-out attempt must not prepare shutdown")
                return false
            },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                firstTimeoutReply.fulfill()
            }
        )

        XCTAssertEqual(firstResult, .terminateLater)
        await fulfillment(of: [flushEntered, firstTimeoutReply], timeout: 1.0)
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(failureCallbacks, 1)
        XCTAssertEqual(flushStarts, 1)
        XCTAssertEqual(quitCoordinator.phase, .idle)
        XCTAssertTrue(quitCoordinator.hasInFlightDraftFlush)

        // Retry Cmd+Q while the first flush is still running: must await it instead of starting a second flush.
        let secondResult = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .seconds(2),
            shutdownTimeout: .seconds(2),
            flushDraft: {
                flushStarts += 1
                XCTFail("Retry must not start a concurrent flush while one is in flight")
                return true
            },
            onDraftFlushFailed: {
                XCTFail("Retry succeeded once in-flight flush completed")
            },
            prepareShutdown: {
                prepareCalls += 1
                return true
            },
            runShutdownCleanup: {
                shutdownCalls += 1
                await Task.yield()
            },
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                secondQuitReply.fulfill()
            }
        )

        XCTAssertEqual(secondResult, .terminateLater)
        XCTAssertEqual(quitCoordinator.phase, .flushingDraft)
        XCTAssertEqual(flushStarts, 1)

        guard firstFlush.resume(returning: true) else { return XCTFail("Expected in-flight flush continuation") }

        await fulfillment(of: [secondQuitReply], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(flushStarts, 1)
        XCTAssertEqual(failureCallbacks, 1)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(shutdownCalls, 1)
        XCTAssertEqual(replies, [false, true])
        XCTAssertEqual(quitCoordinator.phase, .completedTermination)
        XCTAssertFalse(quitCoordinator.hasInFlightDraftFlush)
    }

    func testRepeatedTimeoutIgnoresLateCompletionAndStartsFreshFlushAfterPriorCompletes() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        var flushStarts = 0
        var failureCallbacks = 0
        var prepareCalls = 0
        var replies: [Bool] = []
        let firstFlush = SuspendedFlush()
        let flushEntered = expectation(description: "first flush entered")
        let firstTimeoutReply = expectation(description: "first timeout reply")
        let secondTimeoutReply = expectation(description: "second timeout reply")
        let lateFlushFinished = expectation(description: "first flush finished late")
        let thirdQuitReply = expectation(description: "third quit succeeded")
        defer { firstFlush.resume(returning: false) }

        _ = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .milliseconds(25),
            flushDraft: {
                flushStarts += 1
                let result = await firstFlush.wait(entered: flushEntered)
                lateFlushFinished.fulfill()
                return result
            },
            onDraftFlushFailed: { failureCallbacks += 1 },
            prepareShutdown: { false },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                firstTimeoutReply.fulfill()
            }
        )
        await fulfillment(of: [flushEntered, firstTimeoutReply], timeout: 1.0)

        // Second attempt attaches to the same in-flight flush and also times out without overlapping.
        _ = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .milliseconds(25),
            flushDraft: {
                flushStarts += 1
                XCTFail("Second attempt must not launch a concurrent flush")
                return true
            },
            onDraftFlushFailed: { failureCallbacks += 1 },
            prepareShutdown: { false },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                secondTimeoutReply.fulfill()
            }
        )
        await fulfillment(of: [secondTimeoutReply], timeout: 1.0)
        XCTAssertEqual(flushStarts, 1)
        XCTAssertEqual(failureCallbacks, 2)
        XCTAssertEqual(replies, [false, false])
        XCTAssertEqual(quitCoordinator.phase, .idle)
        XCTAssertTrue(quitCoordinator.hasInFlightDraftFlush)

        // Late failure from the first flush while idle must be ignored cleanly.
        guard firstFlush.resume(returning: false) else { return XCTFail("Expected in-flight flush continuation") }
        await fulfillment(of: [lateFlushFinished], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(failureCallbacks, 2)
        XCTAssertEqual(replies, [false, false])
        XCTAssertEqual(quitCoordinator.phase, .idle)
        XCTAssertFalse(quitCoordinator.hasInFlightDraftFlush)

        // Once the prior flush has finished, a third quit starts a fresh flush cleanly.
        let thirdResult = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .seconds(2),
            flushDraft: {
                flushStarts += 1
                return true
            },
            onDraftFlushFailed: { XCTFail("Third flush succeeded") },
            prepareShutdown: {
                prepareCalls += 1
                return false
            },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                thirdQuitReply.fulfill()
            }
        )
        XCTAssertEqual(thirdResult, .terminateLater)
        await fulfillment(of: [thirdQuitReply], timeout: 1.0)

        XCTAssertEqual(flushStarts, 2)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(replies, [false, false, true])
        XCTAssertEqual(quitCoordinator.phase, .completedTermination)
    }

    func testQuitWhileWindowCloseFlushInFlightAwaitsExistingFlushWithoutOverlap() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        let windowFlush = SuspendedFlush()
        var windowCloseFailures = 0
        var quitFlushStarts = 0
        var prepareCalls = 0
        var replies: [Bool] = []
        let windowFlushEntered = expectation(description: "window close flush entered")
        let quitReply = expectation(description: "quit completed after window close flush")
        defer { windowFlush.resume(returning: false) }

        quitCoordinator.scheduleWindowCloseDraftFlush(
            flush: {
                await windowFlush.wait(entered: windowFlushEntered)
            },
            onFailure: { windowCloseFailures += 1 }
        )

        await fulfillment(of: [windowFlushEntered], timeout: 1.0)
        XCTAssertTrue(quitCoordinator.hasInFlightWindowCloseFlush)
        XCTAssertTrue(quitCoordinator.hasInFlightDraftFlush)

        let result = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: false,
            draftFlushTimeout: .seconds(2),
            flushDraft: {
                quitFlushStarts += 1
                XCTFail("Quit must await the in-flight window-close flush instead of starting a second flush")
                return true
            },
            onDraftFlushFailed: { XCTFail("In-flight window-close flush succeeded") },
            prepareShutdown: {
                prepareCalls += 1
                return false
            },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                quitReply.fulfill()
            }
        )

        XCTAssertEqual(result, .terminateLater)
        XCTAssertEqual(quitCoordinator.phase, .flushingDraft)

        guard windowFlush.resume(returning: true) else { return XCTFail("Expected window-close flush continuation") }

        await fulfillment(of: [quitReply], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(quitFlushStarts, 0)
        XCTAssertEqual(windowCloseFailures, 0)
        XCTAssertEqual(prepareCalls, 1)
        XCTAssertEqual(replies, [true])
        XCTAssertFalse(quitCoordinator.hasInFlightWindowCloseFlush)
        XCTAssertFalse(quitCoordinator.hasInFlightDraftFlush)
        XCTAssertEqual(quitCoordinator.phase, .completedTermination)
    }

    func testQuitAdoptingWindowCloseFlushSuppressesLateWindowCloseFailureAfterTimeout() async {
        let sceneCoordinator = AppSceneCoordinator()
        let quitCoordinator = ReaderWorkspaceQuitCoordinator()
        let windowFlush = SuspendedFlush()
        var windowCloseFailures = 0
        var quitFailures = 0
        var replies: [Bool] = []
        let windowFlushEntered = expectation(description: "window close flush entered")
        let timeoutReply = expectation(description: "quit timed out waiting for window close flush")
        let windowFlushFinished = expectation(description: "late window close flush finished")
        defer { windowFlush.resume(returning: false) }

        quitCoordinator.scheduleWindowCloseDraftFlush(
            flush: {
                let succeeded = await windowFlush.wait(entered: windowFlushEntered)
                windowFlushFinished.fulfill()
                return succeeded
            },
            onFailure: { windowCloseFailures += 1 }
        )
        await fulfillment(of: [windowFlushEntered], timeout: 1.0)

        let result = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: false,
            draftFlushTimeout: .milliseconds(25),
            flushDraft: {
                XCTFail("Quit must adopt in-flight window-close flush")
                return true
            },
            onDraftFlushFailed: { quitFailures += 1 },
            prepareShutdown: {
                XCTFail("Timed-out quit must not prepare shutdown")
                return false
            },
            runShutdownCleanup: {},
            reply: { shouldTerminate in
                replies.append(shouldTerminate)
                timeoutReply.fulfill()
            }
        )
        XCTAssertEqual(result, .terminateLater)
        await fulfillment(of: [timeoutReply], timeout: 1.0)
        XCTAssertEqual(replies, [false])
        XCTAssertEqual(quitFailures, 1)
        XCTAssertEqual(windowCloseFailures, 0)

        guard windowFlush.resume(returning: false) else { return XCTFail("Expected window-close flush continuation") }
        await fulfillment(of: [windowFlushFinished], timeout: 1.0)
        await Task.yield()

        XCTAssertEqual(replies, [false])
        XCTAssertEqual(quitFailures, 1)
        XCTAssertEqual(windowCloseFailures, 0)
        XCTAssertFalse(quitCoordinator.hasInFlightWindowCloseFlush)
        XCTAssertFalse(quitCoordinator.hasInFlightDraftFlush)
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
