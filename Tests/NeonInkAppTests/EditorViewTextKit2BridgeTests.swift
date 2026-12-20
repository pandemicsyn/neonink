import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class EditorViewTextKit2BridgeTests: XCTestCase {
    private var lightTheme: ResolvedThemeSnapshot {
        AppearancePreferences.default.snapshot(for: .light)
    }

    private var darkTheme: ResolvedThemeSnapshot {
        AppearancePreferences.default.snapshot(for: .dark)
    }

    // MARK: - TextKit 2 Configuration & Accessibility

    func testTextViewUsesTextKit2DisablesSmartSubstitutionsAndConfiguresAccessibility() {
        let textView = MarkdownSourceTextView.makeTextKit2Editor(
            accessibilityLabel: "Markdown source editor for Migration Plan"
        )

        // Verify TextKit 2 objects are active (never touch .layoutManager, which triggers TK1 fallback).
        XCTAssertNotNil(textView.textLayoutManager)
        XCTAssertNotNil(textView.textContentStorage)
        XCTAssertNotNil(textView.textContainer)

        // Plain text and undo
        XCTAssertTrue(textView.isEditable)
        XCTAssertTrue(textView.isSelectable)
        XCTAssertFalse(textView.isRichText)
        XCTAssertFalse(textView.importsGraphics)
        XCTAssertTrue(textView.allowsUndo)

        // All smart substitutions must stay disabled for exact Markdown source editing.
        XCTAssertFalse(textView.isAutomaticQuoteSubstitutionEnabled)
        XCTAssertFalse(textView.isAutomaticDashSubstitutionEnabled)
        XCTAssertFalse(textView.isAutomaticTextReplacementEnabled)
        XCTAssertFalse(textView.isAutomaticSpellingCorrectionEnabled)
        XCTAssertFalse(textView.isAutomaticLinkDetectionEnabled)
        XCTAssertFalse(textView.isAutomaticDataDetectionEnabled)
        XCTAssertFalse(textView.isContinuousSpellCheckingEnabled)
        XCTAssertFalse(textView.isGrammarCheckingEnabled)
        XCTAssertFalse(textView.smartInsertDeleteEnabled)
        XCTAssertFalse(textView.isAutomaticTextCompletionEnabled)

        // Accessibility
        XCTAssertEqual(textView.accessibilityRole(), .textArea)
        XCTAssertEqual(textView.accessibilityLabel(), "Markdown source editor for Migration Plan")
        XCTAssertFalse((textView.accessibilityHelp() ?? "").isEmpty)
    }

    // MARK: - Real Undo Groups

    func testMarkdownCommandsCreateDistinctRealUndoGroupsAndPreserveSelection() {
        let undoManager = UndoManager()
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo(
            "Rollback plan",
            selection: EditorSelection(location: 0, length: 8), // "Rollback"
            clearUndoStack: true
        )

        XCTAssertFalse(undoManager.canUndo)

        // 1. Apply Bold
        XCTAssertTrue(textView.applyMarkdownCommand(.bold))
        finishEventTurn()
        XCTAssertEqual(textView.string, "**Rollback** plan")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 2, length: 8))
        XCTAssertTrue(undoManager.canUndo)
        XCTAssertEqual(undoManager.groupingLevel, 0)
        XCTAssertEqual(undoManager.undoActionName, "Bold")

        // 2. Apply Heading 2 in the next event turn as a second distinct undo group
        XCTAssertTrue(textView.applyMarkdownCommand(.heading(level: 2)))
        finishEventTurn()
        XCTAssertEqual(textView.string, "## **Rollback** plan")
        XCTAssertEqual(undoManager.groupingLevel, 0)
        XCTAssertEqual(undoManager.undoActionName, "Heading 2")

        // First Undo reverts only Heading 2, leaving Bold intact.
        undoManager.undo()
        XCTAssertEqual(textView.string, "**Rollback** plan")
        XCTAssertTrue(undoManager.canUndo)

        // Second Undo reverts Bold, returning to exact original text.
        undoManager.undo()
        XCTAssertEqual(textView.string, "Rollback plan")
        XCTAssertFalse(undoManager.canUndo)

        // Redo replays Bold, then Heading 2 cleanly.
        undoManager.redo()
        XCTAssertEqual(textView.string, "**Rollback** plan")
        undoManager.redo()
        XCTAssertEqual(textView.string, "## **Rollback** plan")
        finishEventTurn()
    }

    func testFormattingPreservesDefaultGroupsByEventWithOrdinaryTypingAndIMEUndoRedo() {
        let undoManager = UndoManager()
        XCTAssertTrue(undoManager.groupsByEvent)

        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo("", selection: EditorSelection(), clearUndoStack: true)

        // 1. Ordinary typing across event turns coalesces under AppKit's default groupsByEvent.
        textView.insertText("Pl", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        textView.insertText("an", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertEqual(textView.string, "Plan")
        XCTAssertEqual(undoManager.groupingLevel, 0)

        // 2. Formatting commands in separate event turns stay independently undoable without mutating groupsByEvent.
        textView.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertTrue(textView.applyMarkdownCommand(.bold))
        finishEventTurn()
        XCTAssertTrue(undoManager.groupsByEvent)
        XCTAssertEqual(undoManager.groupingLevel, 0)
        XCTAssertEqual(undoManager.undoActionName, "Bold")

        XCTAssertTrue(textView.applyMarkdownCommand(.heading(level: 2)))
        finishEventTurn()
        XCTAssertTrue(undoManager.groupsByEvent)
        XCTAssertEqual(undoManager.groupingLevel, 0)
        XCTAssertEqual(undoManager.undoActionName, "Heading 2")
        XCTAssertEqual(textView.string, "## **Plan**")

        // 3. Ordinary typing after formatting starts its own undo step (never coalesced into Heading 2).
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText("_v", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        textView.insertText("2", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertEqual(textView.string, "## **Plan**_v2")
        XCTAssertEqual(undoManager.groupingLevel, 0)

        // Undo step by step: post-typing -> Heading 2 -> Bold -> initial typing.
        undoManager.undo()
        XCTAssertEqual(textView.string, "## **Plan**")
        XCTAssertEqual(undoManager.undoActionName, "Heading 2")

        undoManager.undo()
        XCTAssertEqual(textView.string, "**Plan**")
        XCTAssertEqual(undoManager.undoActionName, "Bold")

        undoManager.undo()
        XCTAssertEqual(textView.string, "Plan")
        XCTAssertTrue(undoManager.canUndo)

        undoManager.undo()
        XCTAssertEqual(textView.string, "")
        XCTAssertFalse(undoManager.canUndo)

        // Redo step by step reproduces every distinct boundary.
        undoManager.redo()
        XCTAssertEqual(textView.string, "Plan")
        undoManager.redo()
        XCTAssertEqual(textView.string, "**Plan**")
        undoManager.redo()
        XCTAssertEqual(textView.string, "## **Plan**")
        undoManager.redo()
        XCTAssertEqual(textView.string, "## **Plan**_v2")
        XCTAssertFalse(undoManager.canRedo)
        XCTAssertTrue(undoManager.groupsByEvent)

        // 4. IME composition commit and undo/redo work cleanly after formatting commands.
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.setMarkedText(
            "かんじ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        finishEventTurn()
        XCTAssertTrue(textView.hasMarkedText())
        textView.insertText("漢字", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "## **Plan**_v2漢字")
        XCTAssertEqual(undoManager.groupingLevel, 0)

        undoManager.undo()
        XCTAssertEqual(textView.string, "## **Plan**_v2")
        undoManager.redo()
        XCTAssertEqual(textView.string, "## **Plan**_v2漢字")
        undoManager.undo()
        XCTAssertEqual(textView.string, "## **Plan**_v2")
        finishEventTurn()
        XCTAssertTrue(undoManager.groupsByEvent)
        XCTAssertEqual(undoManager.groupingLevel, 0)
    }

    func testSameTurnTypingAndFormattingDoesNotCorruptUndoManager() {
        let undoManager = UndoManager()
        XCTAssertTrue(undoManager.groupsByEvent)

        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo("", selection: EditorSelection(), clearUndoStack: true)

        // Typing, formatting, and further typing within a single run-loop turn must never
        // corrupt NSUndoManager's implicit event group or leave an unbalanced run-loop callback.
        textView.insertText("Pl", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.insertText("an", replacementRange: NSRange(location: NSNotFound, length: 0))
        textView.setSelectedRange(NSRange(location: 0, length: 4))
        XCTAssertTrue(textView.applyMarkdownCommand(.bold))
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.insertText("_v2", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(textView.string, "**Plan**_v2")

        // Draining the run loop closes the implicit event group cleanly without throwing.
        finishEventTurn()
        XCTAssertTrue(undoManager.groupsByEvent)
        XCTAssertEqual(undoManager.groupingLevel, 0)

        undoManager.undo()
        XCTAssertEqual(textView.string, "")
        XCTAssertFalse(undoManager.canUndo)
        undoManager.redo()
        XCTAssertEqual(textView.string, "**Plan**_v2")
        finishEventTurn()
    }

    func testApplyUndoableEditRespectsExplicitOuterUndoGrouping() {
        let undoManager = UndoManager()
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo(
            "Notes",
            selection: EditorSelection(location: 0, length: 5),
            clearUndoStack: true
        )

        undoManager.beginUndoGrouping()
        XCTAssertTrue(textView.applyMarkdownCommand(.bold))
        XCTAssertTrue(textView.applyMarkdownCommand(.heading(level: 1)))
        undoManager.endUndoGrouping()
        finishEventTurn()

        XCTAssertEqual(textView.string, "# **Notes**")
        XCTAssertTrue(undoManager.groupsByEvent)
        XCTAssertEqual(undoManager.groupingLevel, 0)

        undoManager.undo()
        XCTAssertEqual(textView.string, "Notes")
        XCTAssertFalse(undoManager.canUndo)
        undoManager.redo()
        XCTAssertEqual(textView.string, "# **Notes**")
        finishEventTurn()
    }

    func testApplyUndoableEditZeroLengthInsideHigherOrderGraphemeDoesNotClobber() {
        let undoManager = UndoManager()
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo(
            "A👨‍👩‍👧‍👦B",
            selection: EditorSelection(location: 0, length: 0),
            clearUndoStack: true
        )

        let edit = EditorTextEdit(
            replacementRange: NSRange(location: 5, length: 0), // interior of 👨‍👩‍👧‍👦
            replacementText: "Hi ",
            resultingSelection: NSRange(location: 5, length: 0), // interior of shifted 👨‍👩‍👧‍👦 (4..<15)
            actionName: "Insert"
        )
        XCTAssertTrue(textView.applyUndoableEdit(edit))
        XCTAssertEqual(textView.string, "AHi 👨‍👩‍👧‍👦B")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 4, length: 0))

        undoManager.undo()
        XCTAssertEqual(textView.string, "A👨‍👩‍👧‍👦B")
        undoManager.redo()
        XCTAssertEqual(textView.string, "AHi 👨‍👩‍👧‍👦B")
    }

    // MARK: - Plain LF-Normalized Insertion

    func testInsertPlainLFTextNormalizesCRLFAndCreatesSingleUndoablePasteGroup() {
        let undoManager = UndoManager()
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo(
            "Start\n",
            selection: EditorSelection(location: 6, length: 0),
            clearUndoStack: true
        )

        let pasted = "\"quoted\" -- step 1\r\nstep 2\rstep 3..."
        XCTAssertTrue(textView.insertPlainLFText(pasted, actionName: "Paste"))
        XCTAssertEqual(textView.string, "Start\n\"quoted\" -- step 1\nstep 2\nstep 3...")
        XCTAssertFalse(EditorSourceNormalizer.containsNonLFLineEndings(textView.string))
        XCTAssertEqual(undoManager.undoActionName, "Paste")

        undoManager.undo()
        XCTAssertEqual(textView.string, "Start\n")
    }

    // MARK: - IME Composition Safety & Keyboard Shortcuts

    func testKeyboardShortcutsWorkAsFirstResponderAndYieldDuringIMEComposition() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let undoManager = UndoManager()
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo(
            "Verify backups",
            selection: EditorSelection(location: 0, length: 6), // "Verify"
            clearUndoStack: true
        )

        window.contentView = textView
        XCTAssertTrue(window.makeFirstResponder(textView))

        var saveCount = 0
        var returnToReaderCount = 0
        textView.onSaveShortcut = { saveCount += 1 }
        textView.onReturnToReaderShortcut = { returnToReaderCount += 1 }

        // Cmd+S -> save callback
        let saveEvent = try makeKeyEvent(characters: "s", keyCode: 1, modifiers: [.command], window: window)
        XCTAssertTrue(textView.performKeyEquivalent(with: saveEvent))
        XCTAssertEqual(saveCount, 1)

        // Cmd+Return -> return to rendered paragraph callback
        let returnEvent = try makeKeyEvent(characters: "\r", keyCode: 36, modifiers: [.command], window: window)
        XCTAssertTrue(textView.performKeyEquivalent(with: returnEvent))
        XCTAssertEqual(returnToReaderCount, 1)

        // Cmd+B -> bold formatting
        let boldEvent = try makeKeyEvent(characters: "b", keyCode: 11, modifiers: [.command], window: window)
        XCTAssertTrue(textView.performKeyEquivalent(with: boldEvent))
        XCTAssertEqual(textView.string, "**Verify** backups")

        // Cmd+K stays unhandled so Quick Open continues to work.
        let quickOpenEvent = try makeKeyEvent(characters: "k", keyCode: 40, modifiers: [.command], window: window)
        XCTAssertFalse(textView.performKeyEquivalent(with: quickOpenEvent))

        // Active IME composition (marked text) MUST prevent performKeyEquivalent from stealing keys.
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        textView.setMarkedText(
            "にほんご",
            selectedRange: NSRange(location: 4, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        let preIMESaveCount = saveCount
        let preIMEReturnCount = returnToReaderCount
        XCTAssertFalse(textView.performKeyEquivalent(with: returnEvent))
        XCTAssertFalse(textView.performKeyEquivalent(with: saveEvent))
        XCTAssertEqual(saveCount, preIMESaveCount)
        XCTAssertEqual(returnToReaderCount, preIMEReturnCount)
        XCTAssertTrue(textView.hasMarkedText())
    }

    // MARK: - Theme Switching Without Undo Pollution

    func testThemeUpdatePreservesSelectionAndDoesNotRegisterUndo() {
        let undoManager = UndoManager()
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo(
            "# Migration Plan\n\nPreserve my selection.",
            selection: EditorSelection(location: 18, length: 8), // "Preserve"
            clearUndoStack: true
        )

        textView.applyThemeSnapshot(darkTheme, restyleStorage: true)

        XCTAssertEqual(textView.selectedRange(), NSRange(location: 18, length: 8))
        XCTAssertEqual(textView.backgroundColor, darkTheme.colors.readerBackground.nsColor)
        XCTAssertEqual(textView.insertionPointColor, darkTheme.colors.accent.nsColor)
        XCTAssertFalse(undoManager.canUndo)
    }

    // MARK: - Coordinator Sync, Document Switch & IME Preservation

    func testCoordinatorSyncPreservesIMEAndClearsUndoOnDocumentSwitch() {
        var text = "Initial note"
        var selection = EditorSelection(location: 0, length: 7)

        let bridge = EditorTextViewBridge(
            text: Binding(get: { text }, set: { text = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "doc-a",
            undoResetRevision: 0,
            isEditable: true,
            themeSnapshot: lightTheme
        )
        let coordinator = bridge.makeCoordinator()
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.delegate = coordinator
        textView.fallbackUndoManager = coordinator.editorUndoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        coordinator.textView = textView

        coordinator.syncInitialContent(
            text: text,
            selection: selection,
            documentID: "doc-a",
            undoResetRevision: 0,
            themeSnapshot: lightTheme
        )
        XCTAssertEqual(textView.string, "Initial note")

        // Create an undoable edit on doc-a
        XCTAssertTrue(textView.applyMarkdownCommand(.bold))
        XCTAssertTrue(coordinator.editorUndoManager.canUndo)

        // Start IME composition; same-document external sync must NOT clobber marked text.
        textView.setMarkedText(
            "かんじ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())
        coordinator.syncExternalStateIfNeeded(
            incomingText: "External text ignored during IME",
            incomingSelection: EditorSelection(location: 0, length: 0),
            documentID: "doc-a",
            undoResetRevision: 0
        )
        XCTAssertTrue(textView.hasMarkedText())

        // Switching documentID clears marked text and resets UndoManager cleanly.
        coordinator.syncExternalStateIfNeeded(
            incomingText: "# Second Doc\r\nBody",
            incomingSelection: EditorSelection(location: 2, length: 6),
            documentID: "doc-b",
            undoResetRevision: 0
        )
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(textView.string, "# Second Doc\nBody")
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 2, length: 6))
        XCTAssertFalse(coordinator.editorUndoManager.canUndo)
    }

    // MARK: - Composable EditorPane & Conflict View Smoke Check

    func testEditorPaneAndConflictViewConstructCleanlyInLightAndDarkThemes() {
        var draft = "# Plan\n\nYour draft edit.\n"
        var selection = EditorSelection(location: 8, length: 4)
        let actions = EditorPaneActions(
            onSave: {},
            onReturnToReader: { _ in },
            onRecoverDraft: {},
            onDiscardDraft: {},
            onSaveAfterConflictReview: {},
            onUseDiskVersion: {}
        )

        let editingState = EditorPaneState(
            documentID: "plan.md",
            documentTitle: "Plan.md",
            relativePath: "docs/Plan.md",
            saveState: .dirty,
            canSave: true,
            draftRecovery: EditorDraftRecoveryState(summary: "Draft from 2 minutes ago"),
            lineEndingDisplayLabel: "LF"
        )
        let editingPane = EditorPane(
            text: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            state: editingState,
            themeSnapshot: lightTheme,
            actions: actions
        )
        let editingHost = NSHostingView(rootView: editingPane)
        editingHost.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        editingHost.layoutSubtreeIfNeeded()

        let conflictState = EditorPaneState(
            documentID: "plan.md",
            documentTitle: "Plan.md",
            relativePath: "docs/Plan.md",
            saveState: .conflict,
            canSave: true,
            conflict: EditorConflictState(
                diskText: "# Plan\n\nAgent revision on disk.\n",
                diskRevisionLabel: "rev-42"
            )
        )
        let conflictPane = EditorPane(
            text: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            state: conflictState,
            themeSnapshot: darkTheme,
            actions: actions
        )
        let conflictHost = NSHostingView(rootView: conflictPane)
        conflictHost.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
        conflictHost.layoutSubtreeIfNeeded()
    }

    // MARK: - Helpers

    /// Models a real AppKit event boundary by completing one pass of the default run-loop mode so
    /// `UndoManager`'s `groupsByEvent` observer closes the active implicit event group cleanly.
    private func finishEventTurn() {
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
    }

    private func makeKeyEvent(
        characters: String,
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        window: NSWindow
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: window.windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }
}
