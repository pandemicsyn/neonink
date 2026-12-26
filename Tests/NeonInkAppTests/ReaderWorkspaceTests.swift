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

        let readerWithVisibleReviewAndSyncedSelection = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .markdown,
            isEditing: false,
            canBeginEditing: true,
            canReturnToReaderState: true,
            hasRecoverableDraft: false,
            isDistractionFree: false,
            showInspector: true,
            isReviewTabSelected: true,
            hasActionableSelection: true,
            hasActiveReviewSelection: true
        )

        XCTAssertFalse(readerWithVisibleReviewAndSyncedSelection.showsPassageCaptureBar)

        let readerWithVisibleReviewAwaitingCapture = ReaderWorkspaceCapabilities(
            hasDocument: true,
            documentFormat: .html,
            isEditing: false,
            canBeginEditing: false,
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
        XCTAssertEqual(summary.needsAttentionCount, 2)
        XCTAssertTrue(summary.hasAttentionNeeded)
        XCTAssertEqual(summary.pendingCount, 2, "A comment that also lost its place counts once")
        XCTAssertEqual(
            ReaderWorkspaceCopy.reviewAccessibilityLabel(summary: summary),
            "Review, 2 items, 1 open comment, 2 passages need attention"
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
        XCTAssertTrue(quitCoordinator.hasInFlightDraftFlush)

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
        var firstFlushContinuation: CheckedContinuation<Bool, Never>?
        let flushEntered = expectation(description: "first flush entered")
        let firstTimeoutReply = expectation(description: "first quit timed out")
        let secondQuitReply = expectation(description: "retry quit succeeded using in-flight flush")
        defer {
            if let pending = firstFlushContinuation {
                firstFlushContinuation = nil
                pending.resume(returning: false)
            }
        }

        let firstResult = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .milliseconds(25),
            shutdownTimeout: .seconds(2),
            flushDraft: {
                flushStarts += 1
                return await withCheckedContinuation { continuation in
                    firstFlushContinuation = continuation
                    flushEntered.fulfill()
                }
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

        guard let continuation = firstFlushContinuation else {
            XCTFail("Expected in-flight flush continuation")
            return
        }
        firstFlushContinuation = nil
        continuation.resume(returning: true)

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
        var firstFlushContinuation: CheckedContinuation<Bool, Never>?
        let flushEntered = expectation(description: "first flush entered")
        let firstTimeoutReply = expectation(description: "first timeout reply")
        let secondTimeoutReply = expectation(description: "second timeout reply")
        let lateFlushFinished = expectation(description: "first flush finished late")
        let thirdQuitReply = expectation(description: "third quit succeeded")
        defer {
            if let pending = firstFlushContinuation {
                firstFlushContinuation = nil
                pending.resume(returning: false)
            }
        }

        _ = quitCoordinator.handleApplicationShouldTerminate(
            sceneCoordinator: sceneCoordinator,
            needsDraftFlush: true,
            draftFlushTimeout: .milliseconds(25),
            flushDraft: {
                flushStarts += 1
                let result = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    firstFlushContinuation = continuation
                    flushEntered.fulfill()
                }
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
        guard let continuation = firstFlushContinuation else {
            XCTFail("Expected in-flight flush continuation")
            return
        }
        firstFlushContinuation = nil
        continuation.resume(returning: false)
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
        var windowFlushContinuation: CheckedContinuation<Bool, Never>?
        var windowCloseFailures = 0
        var quitFlushStarts = 0
        var prepareCalls = 0
        var replies: [Bool] = []
        let windowFlushEntered = expectation(description: "window close flush entered")
        let quitReply = expectation(description: "quit completed after window close flush")
        defer {
            if let pending = windowFlushContinuation {
                windowFlushContinuation = nil
                pending.resume(returning: false)
            }
        }

        quitCoordinator.scheduleWindowCloseDraftFlush(
            flush: {
                await withCheckedContinuation { continuation in
                    windowFlushContinuation = continuation
                    windowFlushEntered.fulfill()
                }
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

        guard let continuation = windowFlushContinuation else {
            XCTFail("Expected window-close flush continuation")
            return
        }
        windowFlushContinuation = nil
        continuation.resume(returning: true)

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
        var windowFlushContinuation: CheckedContinuation<Bool, Never>?
        var windowCloseFailures = 0
        var quitFailures = 0
        var replies: [Bool] = []
        let windowFlushEntered = expectation(description: "window close flush entered")
        let timeoutReply = expectation(description: "quit timed out waiting for window close flush")
        let windowFlushFinished = expectation(description: "late window close flush finished")
        defer {
            if let pending = windowFlushContinuation {
                windowFlushContinuation = nil
                pending.resume(returning: false)
            }
        }

        quitCoordinator.scheduleWindowCloseDraftFlush(
            flush: {
                let succeeded = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                    windowFlushContinuation = continuation
                    windowFlushEntered.fulfill()
                }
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

        guard let continuation = windowFlushContinuation else {
            XCTFail("Expected window-close flush continuation")
            return
        }
        windowFlushContinuation = nil
        continuation.resume(returning: false)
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
