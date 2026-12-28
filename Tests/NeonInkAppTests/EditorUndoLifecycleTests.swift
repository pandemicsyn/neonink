import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI
import XCTest

@MainActor
final class EditorUndoLifecycleTests: XCTestCase {
    private func mountBridge(
        text: Binding<String>,
        selection: Binding<EditorSelection>,
        documentID: String,
        undoController: EditorUndoController,
        accessibilityLabel: String = "Editor",
        frame: NSRect = NSRect(x: 0, y: 0, width: 600, height: 400),
        pendingCommand: EditorCommandRequest? = nil,
        onCommandHandled: @escaping (Int) -> Void = { _ in }
    ) -> (scrollView: NSScrollView, coordinator: EditorTextViewBridge.Coordinator, textView: MarkdownSourceTextView) {
        let scrollView = NSScrollView(frame: frame)
        let bridge = EditorTextViewBridge(
            text: text,
            selection: selection,
            documentID: documentID,
            undoResetRevision: 0,
            isEditable: true,
            themeSnapshot: lightTheme,
            pendingCommand: pendingCommand,
            undoController: undoController,
            onCommandHandled: onCommandHandled
        )
        let coordinator = bridge.makeCoordinator()
        let textView = undoController.attach(
            coordinator: coordinator,
            to: scrollView,
            accessibilityLabel: accessibilityLabel,
            isEditable: true,
            themeSnapshot: lightTheme
        )
        coordinator.scrollView = scrollView
        coordinator.textView = textView
        coordinator.syncInitialContent(
            text: text.wrappedValue,
            selection: selection.wrappedValue,
            documentID: documentID,
            undoResetRevision: 0,
            themeSnapshot: lightTheme
        )
        return (scrollView, coordinator, textView)
    }

    func testBridgeUpdatesHelpAndLinkActionsWithoutRestyling() throws {
        let source = "![[photo.png]]"
        let undo = EditorUndoController()
        let selection = EditorSelection(location: source.utf16.count, length: 0)
        let mounted = mountBridge(text: .constant(source), selection: .constant(selection), documentID: "A.md", undoController: undo)
        let view = mounted.textView
        let coordinator = mounted.coordinator
        defer { coordinator.dismantle(from: mounted.scrollView) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("A.md"), libraryRoot: root)
        func update(_ help: String?, preview: LivePreviewDocument? = nil, open: ((String) -> Void)? = nil) {
            coordinator.parent = EditorTextViewBridge(text: .constant(source), selection: .constant(selection), documentID: "A.md",
                                                      themeSnapshot: lightTheme, previewDocument: preview, onOpenLink: open,
                                                      accessibilityHelp: help, undoController: undo)
            coordinator.syncPresentation(lightTheme)
        }
        XCTAssertEqual(view.accessibilityHelp(), MarkdownSourceTextView.sourceAccessibilityHelp)
        update(MarkdownSourceTextView.conflictAccessibilityHelp)
        XCTAssertTrue(view.accessibilityHelp()?.contains("Review") == true)
        XCTAssertFalse(view.accessibilityHelp()?.contains("Command-S") == true)
        update(nil)
        XCTAssertEqual(view.accessibilityHelp(), MarkdownSourceTextView.sourceAccessibilityHelp)

        update(MarkdownSourceTextView.draftAccessibilityHelp, preview: document)
        XCTAssertTrue(view.accessibilityHelp()?.contains("Command-S") == true)
        XCTAssertFalse(view.accessibilityHelp()?.contains("automatically") == true)
        XCTAssertNotNil(view.livePreview?.selectedAttachment)
        XCTAssertNil(view.onOpenLink)
        XCTAssertFalse(view.accessibilityCustomActions()?.contains { $0.name.hasPrefix("Show attachment") } == true)
        var opened: String?
        update(nil, preview: document) { opened = $0 }
        let action = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name.hasPrefix("Show attachment") })
        XCTAssertTrue(action.handler?() == true)
        XCTAssertEqual(opened.flatMap(WikiLink.decode)?.path, "photo.png")
        update(MarkdownSourceTextView.draftAccessibilityHelp, preview: document)
        XCTAssertNil(view.onOpenLink)
        XCTAssertFalse(action.handler?() == true)
    }

    // MARK: - [21] Formatting Command Replay Prevention & Acknowledgment

    func testNewlyMountedBridgeDoesNotReplayPreExistingPendingCommand() {
        var text = "Rollback plan"
        var selection = EditorSelection(location: 0, length: 8)
        var handledIDs: [Int] = []
        let undoController = EditorUndoController()

        let staleCommand = EditorCommandRequest(id: 7, command: .bold)
        let (_, coordinator, textView) = mountBridge(
            text: Binding(get: { text }, set: { text = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "plan.md",
            undoController: undoController,
            pendingCommand: staleCommand,
            onCommandHandled: { handledIDs.append($0) }
        )

        // Immediate update with the pre-existing command token must NOT replay Bold.
        coordinator.handlePendingCommandIfNeeded(staleCommand)
        drainMainRunLoop()
        XCTAssertEqual(textView.string, "Rollback plan")
        XCTAssertEqual(text, "Rollback plan")
        XCTAssertTrue(handledIDs.isEmpty)

        // A genuinely new command token executes once and acknowledges completion.
        let freshCommand = EditorCommandRequest(id: 8, command: .bold)
        coordinator.handlePendingCommandIfNeeded(freshCommand)
        drainMainRunLoop()
        XCTAssertEqual(textView.string, "**Rollback** plan")
        XCTAssertEqual(text, "**Rollback** plan")
        XCTAssertEqual(handledIDs, [8])

        // Re-evaluating with the same handled token stays a no-op.
        coordinator.handlePendingCommandIfNeeded(freshCommand)
        drainMainRunLoop()
        XCTAssertEqual(textView.string, "**Rollback** plan")
        XCTAssertEqual(handledIDs, [8])

        // Recreating a bridge with that still-populated command token (e.g. Merge -> Diff -> Merge)
        // must never replay it.
        let (_, secondCoordinator, reusedView) = mountBridge(
            text: Binding(get: { text }, set: { text = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "plan.md",
            undoController: undoController,
            pendingCommand: freshCommand,
            onCommandHandled: { handledIDs.append($0) }
        )
        secondCoordinator.handlePendingCommandIfNeeded(freshCommand)
        drainMainRunLoop()

        XCTAssertTrue(reusedView === textView)
        XCTAssertEqual(reusedView.string, "**Rollback** plan")
        XCTAssertEqual(handledIDs, [8])
    }

    func testDismantledBridgeCancelsQueuedFormattingCommand() {
        var text = "Rollback plan"
        var selection = EditorSelection(location: 0, length: 8)
        var handledIDs: [Int] = []
        let undoController = EditorUndoController()

        let (scrollView, coordinator, textView) = mountBridge(
            text: Binding(get: { text }, set: { text = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "plan.md",
            undoController: undoController,
            onCommandHandled: { handledIDs.append($0) }
        )

        coordinator.handlePendingCommandIfNeeded(EditorCommandRequest(id: 1, command: .bold))
        // Dismantle before the queued async block drains.
        coordinator.dismantle(from: scrollView)
        drainMainRunLoop()

        XCTAssertEqual(textView.string, "Rollback plan")
        XCTAssertTrue(handledIDs.isEmpty)
    }

    // MARK: - [22] Undo History Preserved Across Normal <-> Conflict <-> Diff Transitions

    func testEditorPanePreservesUndoHistoryAcrossNormalConflictAndReturn() throws {
        var draft = "# Rollout\n\nInitial step.\n"
        var selection = EditorSelection(location: 11, length: 7) // "Initial"
        let actions = EditorPaneActions(
            onSaveAfterConflictReview: {},
            onUseDiskVersion: {}
        )

        func makePane(
            documentID: String = "rollout.md",
            undoResetRevision: Int = 0,
            conflict: EditorConflictState? = nil
        ) -> EditorPane {
            EditorPane(
                text: Binding(get: { draft }, set: { draft = $0 }),
                selection: Binding(get: { selection }, set: { selection = $0 }),
                state: EditorPaneState(
                    documentID: documentID,
                    documentTitle: "Rollout.md",
                    saveState: conflict == nil ? .dirty : .conflict,
                    canSave: true,
                    conflict: conflict,
                    undoResetRevision: undoResetRevision
                ),
                themeSnapshot: lightTheme,
                actions: actions
            )
        }

        let host = NSHostingView(rootView: makePane())
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        host.layoutSubtreeIfNeeded()

        let normalTextView = try XCTUnwrap(findSourceTextViews(in: host).first(where: \.isEditable))
        let undoManager = try XCTUnwrap(normalTextView.undoManager)
        XCTAssertNotNil(normalTextView.textLayoutManager)
        XCTAssertEqual(normalTextView.string, draft)

        // Make two distinct edits in Normal mode.
        XCTAssertTrue(normalTextView.applyMarkdownCommand(.bold))
        finishEventTurn()
        XCTAssertEqual(draft, "# Rollout\n\n**Initial** step.\n")

        normalTextView.setSelectedRange(NSRange(location: (normalTextView.string as NSString).length, length: 0))
        normalTextView.insertText("Added note.\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertEqual(draft, "# Rollout\n\n**Initial** step.\nAdded note.\n")
        XCTAssertTrue(undoManager.canUndo)

        // Transition into Conflict mode (same documentID and undoResetRevision).
        let conflict = EditorConflictState(
            diskText: "# Rollout\n\nAgent revised step.\n",
            diskRevisionLabel: "rev-10"
        )
        host.rootView = makePane(conflict: conflict)
        host.layoutSubtreeIfNeeded()

        // Diff is the initial conflict view. It keeps the editor detached until Edit Text.
        XCTAssertNil(findSourceTextViews(in: host).first(where: \.isEditable))
        XCTAssertNotNil(normalTextView.textLayoutManager)
        XCTAssertTrue(undoManager.canUndo)

        // Undo works right inside Conflict mode and reverts the Normal-mode edit.
        undoManager.undo()
        finishEventTurn()
        XCTAssertEqual(draft, "# Rollout\n\n**Initial** step.\n")
        XCTAssertEqual(normalTextView.string, draft)
        XCTAssertTrue(undoManager.canUndo)
        XCTAssertTrue(undoManager.canRedo)

        // Return from Conflict mode back to Normal mode (same undoResetRevision, e.g. after Save Reviewed Draft).
        host.rootView = makePane(conflict: nil)
        host.layoutSubtreeIfNeeded()

        let returnedTextView = try XCTUnwrap(findSourceTextViews(in: host).first(where: \.isEditable))
        XCTAssertTrue(returnedTextView === normalTextView)
        XCTAssertTrue(undoManager.canUndo)
        XCTAssertTrue(undoManager.canRedo)

        // Undo reverts the earlier Bold formatting made before the conflict ever arrived.
        undoManager.undo()
        finishEventTurn()
        XCTAssertEqual(draft, "# Rollout\n\nInitial step.\n")
        XCTAssertFalse(undoManager.canUndo)

        // Explicit undoResetRevision bump (e.g. Use Disk Version or Draft Recovery) clears undo stack.
        undoManager.redo()
        finishEventTurn()
        XCTAssertTrue(undoManager.canUndo)

        draft = "# Rollout\n\nDisk version.\n"
        host.rootView = makePane(undoResetRevision: 1, conflict: nil)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(returnedTextView.string, "# Rollout\n\nDisk version.\n")
        XCTAssertFalse(undoManager.canUndo)
        XCTAssertFalse(undoManager.canRedo)

        // Switching documentID also clears undo history cleanly.
        XCTAssertTrue(returnedTextView.applyMarkdownCommand(.heading(level: 2)))
        finishEventTurn()
        XCTAssertTrue(undoManager.canUndo)

        draft = "# Another Doc\n"
        host.rootView = makePane(documentID: "other.md", undoResetRevision: 1, conflict: nil)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(returnedTextView.string, "# Another Doc\n")
        XCTAssertFalse(undoManager.canUndo)
    }

    func testHoistedUndoControllerPreservesHistoryAndUnicodeBytesAcrossBridgeDetachAndRemount() {
        let nfc = "caf\u{00E9}\n"
        let nfd = "cafe\u{0301}\n"
        var draft = nfc
        var selection = EditorSelection(location: 3, length: 1)
        let undoController = EditorUndoController()

        let (scroll1, coordinator1, textView) = mountBridge(
            text: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "unicode.md",
            undoController: undoController,
            accessibilityLabel: "Draft",
            frame: NSRect(x: 0, y: 0, width: 640, height: 420)
        )

        textView.insertText("e\u{0301}", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(draft, nfd))
        XCTAssertTrue(undoController.undoManager.canUndo)

        // Simulate switching Merge -> Diff (bridge dismantled, controller stays alive).
        coordinator1.dismantle(from: scroll1)
        XCTAssertNil(scroll1.documentView)
        XCTAssertNil(undoController.activeCoordinator)
        XCTAssertTrue(undoController.undoManager.canUndo)

        // Simulate switching Diff -> Merge (fresh bridge attaches same textView).
        let (scroll2, coordinator2, reattached) = mountBridge(
            text: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "unicode.md",
            undoController: undoController,
            accessibilityLabel: "Draft",
            frame: NSRect(x: 0, y: 0, width: 640, height: 420)
        )

        undoController.onDetachedUndoRedo = { _, _ in XCTFail("A mounted editor must handle its own undo") }

        XCTAssertTrue(reattached === textView)
        XCTAssertTrue(undoController.activeCoordinator === coordinator2)
        XCTAssertTrue(scroll2.documentView === textView)
        XCTAssertTrue(undoController.undoManager.canUndo)

        undoController.undoManager.undo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(reattached.string, nfc))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(draft, nfc))

        undoController.undoManager.redo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(reattached.string, nfd))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(draft, nfd))
        // The controller only holds the coordinator weakly.
        withExtendedLifetime((scroll2, coordinator2)) {}
    }

    // MARK: - [23] Undoable Hunk Merges in Both Merge and Diff Modes

    func testConflictHunkMergeIsUndoableWithMergeActionNameInBothMergeAndDiffModes() async throws {
        let initialDraft = """
        # Migration Plan

        ## Phase 1
        Local phase 1 edit.

        1. Inventory
        2. Back up
        3. Validate
        4. Stage
        5. Monitor
        6. Verify
        7. Sign off

        ## Phase 2
        Local phase 2 edit.
        """ + "\n"
        let diskText = """
        # Migration Plan

        ## Phase 1
        Disk phase 1 revision.

        1. Inventory
        2. Back up
        3. Validate
        4. Stage
        5. Monitor
        6. Verify
        7. Sign off

        ## Phase 2
        Disk phase 2 revision.
        """ + "\n"

        var draft = initialDraft
        var selection = EditorSelection(location: 0, length: 0)
        let undoController = EditorUndoController()
        undoController.onDetachedUndoRedo = { updatedText, updatedSelection in
            draft = updatedText
            selection = updatedSelection
        }

        // 1. Mount in Merge mode.
        let (mergeScroll, mergeCoordinator, textView) = mountBridge(
            text: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "migration.md",
            undoController: undoController,
            accessibilityLabel: "Your draft",
            frame: NSRect(x: 0, y: 0, width: 500, height: 400)
        )

        // Merge hunk 1 while mounted in Merge mode.
        let scheduler = EditorConflictDiffScheduler(debounceDuration: .zero)
        await scheduler.schedule(documentID: "migration.md", draftText: draft, diskText: diskText).value
        let snapshot1 = try XCTUnwrap(scheduler.snapshot)
        XCTAssertEqual(snapshot1.result.hunks.count, 2)
        let hunk1 = try XCTUnwrap(snapshot1.result.hunks.first)
        let merged1 = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(hunk1, from: snapshot1, toDraft: draft, diskText: diskText)
        )

        XCTAssertNotNil(
            undoController.mergeDiskChange(
                currentText: draft,
                to: merged1,
                selection: selection,
                documentID: "migration.md",
                undoResetRevision: 0
            )
        )
        draft = merged1
        finishEventTurn()

        // Echo back through bridge must stay an O(1) no-op and preserve "Merge Disk Change" action name.
        mergeCoordinator.syncExternalStateIfNeeded(
            incomingText: draft,
            incomingSelection: selection,
            documentID: "migration.md",
            undoResetRevision: 0
        )
        XCTAssertEqual(undoController.undoManager.undoActionName, "Merge Disk Change")
        XCTAssertTrue(draft.contains("Disk phase 1 revision."))
        XCTAssertTrue(draft.contains("Local phase 2 edit."))

        // 2. Switch to Diff mode (dismantle Merge bridge so no bridge is mounted).
        mergeCoordinator.dismantle(from: mergeScroll)
        XCTAssertNil(undoController.activeCoordinator)

        XCTAssertNil(EditorConflictMerger.applyDiskHunk(
            hunk1, from: snapshot1, toDraft: draft, diskText: diskText
        ))
        XCTAssertNil(undoController.mergeDiskChange(
            currentText: initialDraft, to: diskText, selection: selection,
            documentID: "migration.md", undoResetRevision: 0
        ))
        XCTAssertEqual(textView.string, merged1)
        // Merge hunk 2 while in Diff mode (detached).
        await scheduler.schedule(documentID: "migration.md", draftText: draft, diskText: diskText).value
        let snapshot2 = try XCTUnwrap(scheduler.snapshot)
        XCTAssertEqual(snapshot2.result.hunks.count, 1)
        let hunk2 = try XCTUnwrap(snapshot2.result.hunks.first)
        let merged2 = try XCTUnwrap(
            EditorConflictMerger.applyDiskHunk(hunk2, from: snapshot2, toDraft: draft, diskText: diskText)
        )

        XCTAssertNotNil(
            undoController.mergeDiskChange(
                currentText: draft,
                to: merged2,
                selection: selection,
                documentID: "migration.md",
                undoResetRevision: 0
            )
        )
        draft = merged2
        finishEventTurn()

        XCTAssertEqual(draft, diskText)
        XCTAssertEqual(undoController.undoManager.undoActionName, "Merge Disk Change")

        // Undo while STILL in Diff mode reverts hunk 2 and syncs `draft` via detached observer!
        undoController.undoManager.undo()
        finishEventTurn()
        XCTAssertEqual(draft, merged1)
        XCTAssertEqual(textView.string, merged1)

        // Redo in Diff mode reapplies hunk 2.
        undoController.undoManager.redo()
        finishEventTurn()
        XCTAssertEqual(draft, diskText)

        // 3. Switch back to Merge mode: both Diff-mode and Merge-mode merges undo cleanly step by step!
        let (remountedScroll, remountedCoordinator, reattached) = mountBridge(
            text: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "migration.md",
            undoController: undoController,
            accessibilityLabel: "Your draft",
            frame: NSRect(x: 0, y: 0, width: 500, height: 400)
        )
        undoController.onDetachedUndoRedo = { _, _ in XCTFail("A mounted editor must handle its own undo") }
        XCTAssertTrue(reattached === textView)
        XCTAssertTrue(undoController.activeCoordinator === remountedCoordinator)
        XCTAssertTrue(remountedScroll.documentView === textView)

        undoController.undoManager.undo()
        finishEventTurn()
        XCTAssertEqual(draft, merged1)
        XCTAssertEqual(reattached.string, merged1)

        undoController.undoManager.undo()
        finishEventTurn()
        XCTAssertEqual(draft, initialDraft)
        XCTAssertEqual(reattached.string, initialDraft)
        XCTAssertFalse(undoController.undoManager.canUndo)
        withExtendedLifetime((remountedScroll, remountedCoordinator)) {}
    }

    // MARK: - [24] & [25] Coalesced Nonblocking Diff, Cancellation, Stable Snapshot & Stale Guards

    func testSavedChangeRemapsSelectionBeforeAndAfterShorteningTitle() throws {
        for (before, after, start, end) in [("A", "Long title", 2, 11), ("Long title", "A", 11, 2)] {
            let draft = before + "\nkeep"
            let merged = after + "\nkeep"
            let selection = EditorSelection(location: start, length: 4)
            let undo = EditorUndoController()
            let mounted = mountBridge(text: .constant(draft), selection: .constant(selection), documentID: "A.md", undoController: undo)
            mounted.coordinator.dismantle(from: mounted.scrollView)
            let result = try XCTUnwrap(undo.mergeDiskChange(currentText: draft, to: merged, selection: selection,
                                                            documentID: "A.md", undoResetRevision: 0))
            XCTAssertEqual(result, EditorSelection(location: end, length: 4))
            XCTAssertEqual(mounted.textView.selectedRange(), result.nsRange)
            finishEventTurn()
            undo.undoManager.undo()
            XCTAssertEqual(mounted.textView.string, draft)
            undo.undoManager.redo()
            XCTAssertEqual(mounted.textView.string, merged)
        }
    }

    func testReviewAndMergeRequireCurrentComparisonInDiff() async {
        let scheduler = EditorConflictDiffScheduler(debounceDuration: .zero)
        let diff = EditorConflictDisplayMode.sideBySideDiff
        for disk in ["first", "second"] {
            let pending = scheduler.schedule(documentID: "A.md", draftText: "draft", diskText: disk)
            let stale = scheduler.isSnapshotFresh(draftText: "draft", diskText: disk)
            XCTAssertFalse(diff.canConfirmReview(isFresh: stale))
            XCTAssertTrue(EditorConflictDisplayMode.sideBySideMerge.canConfirmReview(isFresh: stale))
            XCTAssertFalse(EditorConflictView.canApplySavedChange(isFresh: stale, isSaving: false))
            await pending.value
            let fresh = scheduler.isSnapshotFresh(draftText: "draft", diskText: disk)
            XCTAssertTrue(diff.canConfirmReview(isFresh: fresh))
            XCTAssertFalse(EditorConflictView.canApplySavedChange(isFresh: fresh, isSaving: true))
            XCTAssertTrue(EditorConflictView.canApplySavedChange(isFresh: fresh, isSaving: false))
        }
    }

    func testConflictDiffSchedulerCoalescesRapidEditsAndKeepsPreviousSnapshotStable() async throws {
        let scheduler = EditorConflictDiffScheduler(debounceDuration: .milliseconds(80))
        let disk = "# Plan\n\nDisk body.\n"
        let draft0 = "# Plan\n\nDraft v0.\n"

        // 1. Initial load runs immediately (no debounce) and produces a fresh snapshot.
        let initialTask = scheduler.schedule(documentID: "plan.md", draftText: draft0, diskText: disk)
        await initialTask.value

        let initialSnapshot = try XCTUnwrap(scheduler.snapshot)
        XCTAssertTrue(scheduler.isSnapshotFresh(draftText: draft0, diskText: disk))
        XCTAssertTrue(initialSnapshot.canMergeHunks)

        // 2. Rapid typing bursts coalesce into ONE background diff while keeping previous snapshot visible.
        let draft1 = "# Plan\n\nDraft v1.\n"
        let draft2 = "# Plan\n\nDraft v12.\n"
        let draft3 = "# Plan\n\nDraft v123.\n"

        let first = scheduler.schedule(documentID: "plan.md", draftText: draft1, diskText: disk)
        // Snapshot stays non-nil (stable layout), but immediately marked stale so merge buttons disable.
        XCTAssertEqual(scheduler.snapshot, initialSnapshot)
        XCTAssertFalse(scheduler.isSnapshotFresh(draftText: draft1, diskText: disk))
        XCTAssertNil(
            EditorConflictMerger.applyDiskHunk(
                try XCTUnwrap(initialSnapshot.result.hunks.first),
                from: initialSnapshot,
                toDraft: draft1,
                diskText: disk
            )
        )

        let second = scheduler.schedule(documentID: "plan.md", draftText: draft2, diskText: disk)
        let finalBurstTask = scheduler.schedule(documentID: "plan.md", draftText: draft3, diskText: disk)
        await finalBurstTask.value

        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(second.isCancelled)
        XCTAssertTrue(scheduler.isSnapshotFresh(draftText: draft3, diskText: disk))
        XCTAssertEqual(scheduler.snapshot?.inputPair.draftText, draft3)

        // 3. Typing and reverting back to the current snapshot during debounce skips diff work entirely.
        let pending = scheduler.schedule(documentID: "plan.md", draftText: draft3 + "x", diskText: disk)
        let revertTask = scheduler.schedule(documentID: "plan.md", draftText: draft3, diskText: disk)
        await revertTask.value
        XCTAssertTrue(pending.isCancelled)
        XCTAssertTrue(scheduler.isSnapshotFresh(draftText: draft3, diskText: disk))

        // 4. Post-merge immediate recompute runs without blanking the previous snapshot.
        let snapshotBeforeMerge = try XCTUnwrap(scheduler.snapshot)
        scheduler.requestImmediateNextDiff()
        let postMergeTask = scheduler.schedule(documentID: "plan.md", draftText: disk, diskText: disk)
        // Snapshot remains visible until replacement arrives (never cleared to nil).
        XCTAssertNotNil(scheduler.snapshot)
        await postMergeTask.value
        XCTAssertNotEqual(scheduler.snapshot, snapshotBeforeMerge)
        XCTAssertFalse(try XCTUnwrap(scheduler.snapshot).result.summary.hasChanges)
        XCTAssertTrue(scheduler.isSnapshotFresh(draftText: disk, diskText: disk))

        // 5. Canonical-equivalent NFC -> NFD change is detected as stale and recomputed cleanly.
        let nfc = "caf\u{00E9}\n"
        let nfd = "cafe\u{0301}\n"
        let nfcTask = scheduler.schedule(documentID: "unicode.md", draftText: nfc, diskText: nfc)
        await nfcTask.value
        XCTAssertTrue(scheduler.isSnapshotFresh(draftText: nfc, diskText: nfc))
        XCTAssertFalse(scheduler.isSnapshotFresh(draftText: nfd, diskText: nfc))

        let nfdTask = scheduler.schedule(documentID: "unicode.md", draftText: nfd, diskText: nfc)
        await nfdTask.value
        XCTAssertTrue(scheduler.isSnapshotFresh(draftText: nfd, diskText: nfc))
        let snapshot = try XCTUnwrap(scheduler.snapshot)
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(snapshot.inputPair.draftText, nfd))
        XCTAssertTrue(snapshot.result.summary.hasChanges)
        XCTAssertFalse(snapshot.result.summary.hasLineEndingOnlyChanges)
        XCTAssertEqual(snapshot.result.hunks.first?.lines.map(\.kind), [.removed, .added])
    }

    func testConflictDiffSchedulerOnlyDelaysTyping() async throws {
        // Anything that waits for this delay misses the deadline below.
        let scheduler = EditorConflictDiffScheduler(debounceDuration: .seconds(60))
        defer { scheduler.cancelActive() }
        func finishes(_ task: Task<Void, Never>, within timeout: TimeInterval = 10) async -> Bool {
            let finished = XCTestExpectation(description: "Diff task finished")
            Task {
                await task.value
                finished.fulfill()
            }
            return await XCTWaiter.fulfillment(of: [finished], timeout: timeout) == .completed
        }
        let disk = "# Plan\n\nDisk body.\n"
        let draft = "# Plan\n\nDraft body.\n"

        let initialFinished = await finishes(scheduler.schedule(documentID: "plan.md", draftText: draft, diskText: disk))
        XCTAssertTrue(initialFinished, "The first diff must not wait")
        let shown = try XCTUnwrap(scheduler.snapshot)

        // Typing waits, and returning to the displayed draft needs no new diff.
        let first = scheduler.schedule(documentID: "plan.md", draftText: draft + "a", diskText: disk)
        let typingFinished = await finishes(first, within: 1)
        XCTAssertFalse(typingFinished, "Typing must wait")
        XCTAssertFalse(first.isCancelled)
        XCTAssertEqual(scheduler.snapshot, shown)
        let second = scheduler.schedule(documentID: "plan.md", draftText: draft + "ab", diskText: disk)
        let revertFinished = await finishes(scheduler.schedule(documentID: "plan.md", draftText: draft, diskText: disk))
        XCTAssertTrue(revertFinished, "Reverting must not schedule another diff")
        XCTAssertTrue(first.isCancelled)
        XCTAssertTrue(second.isCancelled)
        XCTAssertEqual(scheduler.snapshot, shown)

        scheduler.requestImmediateNextDiff()
        let mergeFinished = await finishes(scheduler.schedule(documentID: "plan.md", draftText: disk, diskText: disk))
        XCTAssertTrue(mergeFinished, "The diff after a merge must not wait")
        XCTAssertTrue(scheduler.isSnapshotFresh(draftText: disk, diskText: disk))
    }

    // MARK: - [26] Bridge Echo Optimization Without Losing External / Unicode Fidelity

    func testBridgeEchoRoundTripSkipsFullTextCompareWhilePreservingExternalAndUnicodeSync() throws {
        let original = String(repeating: "Markdown paragraph line.\n", count: 80)
        var text = original
        var selection = EditorSelection(location: 0, length: 0)
        let undoController = EditorUndoController()

        let (_, coordinator, textView) = mountBridge(
            text: Binding(get: { text }, set: { text = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "large.md",
            undoController: undoController,
            frame: NSRect(x: 0, y: 0, width: 700, height: 500)
        )

        // Simulate 5 sequential keystrokes, each followed by SwiftUI echoing `text` back to `updateNSView`.
        for char in ["a", "b", "c", "d", "e"] {
            textView.insertText(char, replacementRange: NSRange(location: NSNotFound, length: 0))
            coordinator.syncExternalStateIfNeeded(
                incomingText: text,
                incomingSelection: selection,
                documentID: "large.md",
                undoResetRevision: 0
            )
        }
        finishEventTurn()
        XCTAssertEqual(text, "abcde" + original)
        XCTAssertEqual(textView.string, "abcde" + original)

        // A full sync would compare the view with the binding and remove this mark.
        let storage = try XCTUnwrap(textView.textStorage)
        let mark = NSRange(location: storage.length, length: 1)
        storage.append(NSAttributedString(string: "!"))
        undoController.recordSynchronizedText(text)
        coordinator.syncExternalStateIfNeeded(
            incomingText: text,
            incomingSelection: selection,
            documentID: "large.md",
            undoResetRevision: 0
        )
        XCTAssertEqual(textView.string, text + "!")

        // Selection-only external update on the same echoed buffer also stays on the O(1) fast path.
        let movedSelection = EditorSelection(location: 10, length: 5)
        coordinator.syncExternalStateIfNeeded(
            incomingText: text,
            incomingSelection: movedSelection,
            documentID: "large.md",
            undoResetRevision: 0
        )
        XCTAssertEqual(textView.selectedRange(), movedSelection.nsRange)
        XCTAssertEqual(textView.string, text + "!")
        storage.replaceCharacters(in: mark, with: "")
        undoController.recordSynchronizedText(text)
        XCTAssertTrue(undoController.isEchoText(text, documentID: "large.md", undoResetRevision: 0))

        // Genuine external text edit (including canonical-equivalent NFC/NFD mutation) MUST take the full path.
        let externalReplacement = text + "caf\u{00E9}\n"
        text = externalReplacement
        coordinator.syncExternalStateIfNeeded(
            incomingText: externalReplacement,
            incomingSelection: EditorSelection(location: 0, length: 0),
            documentID: "large.md",
            undoResetRevision: 0
        )
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, externalReplacement))

        let nfdVariant = String(externalReplacement.dropLast(2)) + "e\u{0301}\n"
        XCTAssertEqual(externalReplacement, nfdVariant)
        XCTAssertFalse(SourceTextCodec.utf8BytesEqual(externalReplacement, nfdVariant))
        text = nfdVariant
        coordinator.syncExternalStateIfNeeded(
            incomingText: nfdVariant,
            incomingSelection: EditorSelection(location: 0, length: 0),
            documentID: "large.md",
            undoResetRevision: 0
        )
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfdVariant))
    }

    func testNativeStorageChangesPreserveExactTextAndLineIndexAcrossBatchedEdits() throws {
        let owner = EditorUndoController()
        let view = owner.ensureTextView(accessibilityLabel: "Live", themeSnapshot: lightTheme)
        let storage = try XCTUnwrap(view.textStorage)
        let original = "# Trip\n\nCafé 水\n- [ ] Pack\n🌱"
        view.replaceDocumentTextWithoutUndo(original, selection: EditorSelection())
        owner.recordSynchronizedText(original)
        _ = owner.lineIndexCache.lineIndex(for: original)
        var expected = original
        for (before, after) in [("é", "e\u{0301}"), ("水", "🌊\n\n"), ("[ ]", "[x]"), ("Pack\n", ""), ("🌱", "🧑‍🚀")] {
            let range = (expected as NSString).range(of: before)
            storage.replaceCharacters(in: range, with: after)
            expected = (expected as NSString).replacingCharacters(in: range, with: after)
            let updated = owner.textAfterEditing(in: view)
            XCTAssertEqual(Array(updated.utf8), Array(expected.utf8))
            XCTAssertEqual(owner.lineIndexCache.lineIndex(for: updated), EditorLineIndex(text: expected))
            owner.recordSynchronizedText(updated)
        }
        // Add a line break to the cached index that isn't in the text. A single edit
        // must carry that index forward. Rebuilding it would hide the difference.
        let synced = try XCTUnwrap(owner.lastSynchronizedText)
        owner.lineIndexCache.applyEdit(to: synced, range: NSRange(location: 0, length: 1), replacement: "\n", result: synced)
        storage.append(NSAttributedString(string: "!"))
        let updated = owner.textAfterEditing(in: view)
        XCTAssertEqual(Array(updated.utf8), Array((expected + "!").utf8))
        XCTAssertNotEqual(owner.lineIndexCache.lineIndex(for: updated), EditorLineIndex(text: updated))
        owner.recordSynchronizedText(updated)
        // More than one mutation before the bridge syncs requires a full snapshot.
        storage.replaceCharacters(in: NSRange(location: 0, length: 1), with: "##")
        storage.append(NSAttributedString(string: "\n\nFinal note."))
        XCTAssertEqual(Array(owner.textAfterEditing(in: view).utf8), Array(view.string.utf8))
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: "")
        XCTAssertEqual(owner.textAfterEditing(in: view), "")
    }

    // MARK: - [33] Shared Theme Surface Helper & Fast Comparison

    func testSharedThemeSurfaceAndFastUTF8ComparisonHelpers() {
        XCTAssertFalse(lightTheme.isDarkSurface)
        XCTAssertTrue(darkTheme.isDarkSurface)

        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        XCTAssertFalse(EditorTextComparison.isExactUTF8Equal(nfc, nfd))
        XCTAssertTrue(EditorTextComparison.isExactUTF8Equal(nfc, nfc))

        let largeA = String(repeating: "Neon Ink ", count: 200)
        let largeSameBuffer = largeA
        let largeCopy = String(largeA.utf8.map { Character(UnicodeScalar($0)) })
        XCTAssertTrue(EditorTextComparison.isFastSameString(largeA, largeSameBuffer))
        XCTAssertTrue(EditorTextComparison.isExactUTF8Equal(largeA, largeCopy))
        XCTAssertFalse(EditorTextComparison.isExactUTF8Equal(largeA, largeA + "!"))
    }

    // MARK: - Helpers

    private func drainMainRunLoop() {
        let deadline = Date().addingTimeInterval(0.05)
        while Date() < deadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.005, true)
        }
    }
}
