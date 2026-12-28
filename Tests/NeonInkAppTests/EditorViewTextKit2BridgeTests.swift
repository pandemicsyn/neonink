import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
@testable import NeonInkRendering
import SwiftUI
import XCTest

@MainActor
final class EditorViewTextKit2BridgeTests: XCTestCase {
    private let sourceHelp =
        "Edit Markdown source. Changes save automatically. Command-S saves now. Command-Return returns to the rendered paragraph."

    // MARK: - TextKit 2 Configuration & Accessibility

    func testInitialPositionWaitsForNonemptyLayoutAndHonorsCancellation() async {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let scroll = NSScrollView()
        scroll.documentView = view
        func layout() async {
            view.needsLayout = true
            view.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        var calls = 0
        view.pendingPositionRestore = { calls += 1 }
        await layout()
        XCTAssertTrue(view.visibleRect.isEmpty)
        XCTAssertEqual(calls, 0)

        scroll.setFrameSize(NSSize(width: 600, height: 400))
        view.setFrameSize(scroll.contentSize)
        await layout()
        XCTAssertEqual(calls, 1)
        XCTAssertNil(view.pendingPositionRestore)
        view.pendingPositionRestore = { XCTFail("Cancelled restoration ran") }
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        view.pendingPositionRestore = nil
        await layout()
        XCTAssertEqual(calls, 1)
    }

    func testEditorFocusWaitsForWindowAndHonorsCancellation() async {
        let view = MarkdownSourceTextView.makeTextKit2Editor(accessibilityLabel: "New note")
        let scroll = NSScrollView()
        scroll.documentView = view
        view.pendingFocus = { editor in editor.window?.makeFirstResponder(editor) }
        await Task.yield()
        XCTAssertNotNil(view.pendingFocus)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = scroll
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertNil(view.pendingFocus)

        view.pendingFocus = { _ in XCTFail("Cancelled focus request ran") }
        view.pendingFocus = nil
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    func testFirstClickShowsMarkdownOnlyOnTheClickedLine() throws {
        let window = FocusWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let source = "# Trip\n\nPack **wool** socks.\n"
        let folder = FileManager.default.temporaryDirectory
        var boundSelection = EditorSelection()
        let host = NSHostingView(rootView: EditorTextViewBridge(
            text: .constant(source),
            selection: Binding(get: { boundSelection }, set: { boundSelection = $0 }),
            documentID: "Trip.md",
            themeSnapshot: lightTheme,
            previewDocument: LivePreviewDocument(fileURL: folder.appending(path: "Trip.md"), libraryRoot: folder)
        ))
        window.contentView = host
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(findSourceTextViews(in: host).first)
        window.makeFirstResponder(nil)
        window.layoutIfNeeded()

        let preview = try XCTUnwrap(view.livePreview)
        let content = try XCTUnwrap(view.textContentStorage)
        let text = source as NSString
        func shown(_ word: String) -> String {
            let line = text.paragraphRange(for: text.range(of: word))
            return preview.textContentStorage(content, textParagraphWith: line)?.attributedString.string ?? text.substring(with: line)
        }
        let title = shown("Trip")
        let body = shown("Pack")
        XCTAssertNotEqual(title, "# Trip\n")

        // Sample the title when the view gets focus, before the caret moves.
        var pressed: [String] = []
        window.onFocus = { if window.firstResponder === view { pressed.append(shown("Trip")) } }
        defer {
            window.onFocus = nil
            window.onWaitForMouseUp = nil
        }
        func click(_ word: String) throws {
            let glyph = try XCTUnwrap(preview.glyphRect(at: text.range(of: word).location))
            let point = view.convert(NSPoint(x: glyph.minX + 1, y: glyph.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                    pressure: type == .leftMouseDown ? 1 : 0
                )), atStart: false)
            }
            // Take the press from the queue so it becomes the current event. AppKit drops clicks
            // while tests run in the background, so focus the view and send the press as it would.
            let press = try XCTUnwrap(NSApp.nextEvent(matching: .leftMouseDown, until: Date(), inMode: .default, dequeue: true))
            window.makeFirstResponder(view)
            view.mouseDown(with: press)
            _ = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true)
        }

        let coordinator = try XCTUnwrap(view.delegate as? EditorTextViewBridge.Coordinator)
        func syncFromSwiftUI() {
            coordinator.syncExternalStateIfNeeded(
                incomingText: source, incomingSelection: boundSelection, documentID: "Trip.md", undoResetRevision: 0
            )
        }

        // Leaving the note list can trigger a SwiftUI update while AppKit is tracking
        // the click. The binding still holds the previous caret until mouse-up.
        let clicked = NSRange(location: text.range(of: "Pack").location, length: 0)
        var tracked = false
        window.onWaitForMouseUp = {
            guard view.selectedRange() == clicked else { return }
            tracked = true
            XCTAssertEqual(boundSelection, EditorSelection())
            syncFromSwiftUI()
            XCTAssertEqual(view.selectedRange(), clicked)
            XCTAssertEqual(shown("Trip"), title)
        }
        try click("Pack")
        window.onWaitForMouseUp = nil
        XCTAssertTrue(tracked, "Expected a SwiftUI update between placing the caret and mouse-up.")
        XCTAssertEqual(boundSelection.nsRange, clicked)
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertFalse(pressed.isEmpty)
        XCTAssertEqual(Set(pressed), [title])
        XCTAssertEqual(view.selectedRange(), clicked)
        XCTAssertEqual(shown("Trip"), title)
        XCTAssertNotEqual(shown("Pack"), body)

        // A click that leaves the caret where it was still shows that line’s Markdown.
        window.makeFirstResponder(nil)
        XCTAssertEqual(shown("Pack"), body)
        try click("Pack")
        XCTAssertNotEqual(shown("Pack"), body)

        // Keyboard focus shows it right away.
        window.makeFirstResponder(nil)
        window.makeFirstResponder(view)
        XCTAssertNotEqual(shown("Pack"), body)

        // Returning to the same title after the click is a real selection change.
        boundSelection = EditorSelection()
        syncFromSwiftUI()
        XCTAssertEqual(view.selectedRange(), boundSelection.nsRange)
        XCTAssertEqual(shown("Trip"), "# Trip\n")
    }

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
        XCTAssertEqual(textView.accessibilityHelp(), sourceHelp)

        let tempRoot = FileManager.default.temporaryDirectory
        let liveDoc = LivePreviewDocument(
            fileURL: tempRoot.appendingPathComponent("Plan.md"),
            libraryRoot: tempRoot
        )
        textView.setPresentation(liveDoc, theme: lightTheme)
        XCTAssertEqual(
            textView.accessibilityHelp(),
            "Edit Markdown in Live Preview. Move the insertion point to see formatting. Command-click a link to open it. Option-Command-Return toggles a task, shows image options or previews a 3D model. Changes save automatically. Command-S saves now."
        )

        textView.setPresentation(nil, theme: lightTheme)
        XCTAssertEqual(textView.accessibilityHelp(), sourceHelp)
        XCTAssertFalse((textView.accessibilityHelp() ?? "").contains("Option-Command-Return"))
    }

    // MARK: - Real Undo Groups

    private func makeEditor(
        text: String = "",
        selection: EditorSelection = EditorSelection(),
        undoManager: UndoManager = UndoManager()
    ) -> (textView: MarkdownSourceTextView, undoManager: UndoManager) {
        let textView = MarkdownSourceTextView.makeTextKit2Editor()
        textView.fallbackUndoManager = undoManager
        textView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        textView.replaceDocumentTextWithoutUndo(
            text,
            selection: selection,
            clearUndoStack: true
        )
        return (textView, undoManager)
    }

    private func attachAndSync(
        _ bridge: EditorTextViewBridge,
        text: String,
        selection: EditorSelection,
        documentID: String
    ) -> (coordinator: EditorTextViewBridge.Coordinator, textView: MarkdownSourceTextView) {
        let coordinator = bridge.makeCoordinator()
        let textView = coordinator.undoController.attach(
            coordinator: coordinator,
            to: NSScrollView(),
            accessibilityLabel: "Editor",
            isEditable: true,
            themeSnapshot: lightTheme
        )
        coordinator.textView = textView
        coordinator.syncInitialContent(
            text: text,
            selection: selection,
            documentID: documentID,
            undoResetRevision: 0,
            themeSnapshot: lightTheme
        )
        return (coordinator, textView)
    }

    func testMarkdownCommandsCreateDistinctRealUndoGroupsAndPreserveSelection() {
        let (textView, undoManager) = makeEditor(
            text: "Rollback plan",
            selection: EditorSelection(location: 0, length: 8) // "Rollback"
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

        let (textView, _) = makeEditor(undoManager: undoManager)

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

        let (textView, _) = makeEditor(undoManager: undoManager)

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
        let (textView, undoManager) = makeEditor(
            text: "Notes",
            selection: EditorSelection(location: 0, length: 5)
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
        let (textView, undoManager) = makeEditor(text: "A👨‍👩‍👧‍👦B")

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
        let (textView, undoManager) = makeEditor(
            text: "Start\n",
            selection: EditorSelection(location: 6, length: 0)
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
        let (textView, _) = makeEditor(
            text: "Verify backups",
            selection: EditorSelection(location: 0, length: 6) // "Verify"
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
        let composition = CompositionState(textView)
        XCTAssertFalse(textView.performKeyEquivalent(with: returnEvent))
        XCTAssertFalse(textView.performKeyEquivalent(with: saveEvent))
        XCTAssertFalse(textView.performKeyEquivalent(with: boldEvent))
        XCTAssertEqual(saveCount, preIMESaveCount)
        XCTAssertEqual(returnToReaderCount, preIMEReturnCount)
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(CompositionState(textView), composition)
    }

    func testKeyboardShortcutsLeaveAnUnfocusedEditorAlone() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let (textView, _) = makeEditor(
            text: "Verify backups",
            selection: EditorSelection(location: 0, length: 6) // "Verify"
        )
        let sibling = NSTextView(frame: NSRect(x: 0, y: 0, width: 640, height: 40))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        textView.frame = NSRect(x: 0, y: 40, width: 640, height: 380)
        container.addSubview(textView)
        container.addSubview(sibling)
        window.contentView = container

        var saveCount = 0
        textView.onSaveShortcut = { saveCount += 1 }
        let saveEvent = try makeKeyEvent(characters: "s", keyCode: 1, modifiers: [.command], window: window)
        let boldEvent = try makeKeyEvent(characters: "b", keyCode: 11, modifiers: [.command], window: window)

        XCTAssertTrue(window.makeFirstResponder(sibling))
        _ = textView.performKeyEquivalent(with: saveEvent)
        _ = textView.performKeyEquivalent(with: boldEvent)
        XCTAssertEqual(saveCount, 0)
        XCTAssertEqual(textView.string, "Verify backups")

        XCTAssertTrue(window.makeFirstResponder(textView))
        textView.setSelectedRange(NSRange(location: 0, length: 6))
        XCTAssertTrue(textView.performKeyEquivalent(with: saveEvent))
        XCTAssertTrue(textView.performKeyEquivalent(with: boldEvent))
        XCTAssertEqual(saveCount, 1)
        XCTAssertEqual(textView.string, "**Verify** backups")
    }

    // MARK: - Theme Switching Without Undo Pollution

    func testThemeUpdatePreservesSelectionAndDoesNotRegisterUndo() {
        let (textView, undoManager) = makeEditor(
            text: "# Migration Plan\n\nPreserve my selection.",
            selection: EditorSelection(location: 18, length: 8) // "Preserve"
        )

        textView.applyThemeSnapshot(darkTheme, restyleStorage: true)

        XCTAssertEqual(textView.selectedRange(), NSRange(location: 18, length: 8))
        XCTAssertEqual(textView.backgroundColor, darkTheme.colors.readerBackground.nsColor)
        XCTAssertEqual(textView.insertionPointColor, darkTheme.colors.accent.nsColor)
        XCTAssertFalse(undoManager.canUndo)
    }

    func testThemeUpdateKeepsExistingUndoHistory() {
        let source = "# Migration Plan\n\nPreserve my selection."
        let (textView, undoManager) = makeEditor(
            text: source,
            selection: EditorSelection(location: 18, length: 8) // "Preserve"
        )
        XCTAssertTrue(textView.applyMarkdownCommand(.bold))
        finishEventTurn()
        let formatted = textView.string
        let selection = textView.selectedRange()
        XCTAssertNotEqual(formatted, source)
        XCTAssertEqual(undoManager.undoActionName, "Bold")

        textView.applyThemeSnapshot(darkTheme, restyleStorage: true)

        XCTAssertEqual(textView.string, formatted)
        XCTAssertEqual(textView.selectedRange(), selection)
        XCTAssertEqual(undoManager.undoActionName, "Bold")
        undoManager.undo()
        finishEventTurn()
        XCTAssertEqual(textView.string, source)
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
        let (coordinator, textView) = attachAndSync(
            bridge,
            text: text,
            selection: selection,
            documentID: "doc-a"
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
        let composition = CompositionState(textView)
        let parentText = text
        let parentSelection = selection
        coordinator.syncExternalStateIfNeeded(
            incomingText: "External text ignored during IME",
            incomingSelection: EditorSelection(location: 0, length: 0),
            documentID: "doc-a",
            undoResetRevision: 0
        )
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(CompositionState(textView), composition)
        XCTAssertEqual(Array(text.utf8), Array(parentText.utf8))
        XCTAssertEqual(selection, parentSelection)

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

    // MARK: - Canonical-Equivalent Byte Fidelity & UTF-16 Boundary Safety

    func testSwiftUIEchoDuringNativeTypingCannotRestoreAnOlderBufferOrCaret() {
        var text = ""
        var selection = EditorSelection(location: 0, length: 0)
        weak var updating: EditorTextViewBridge.Coordinator?
        // SwiftUI may call updateNSView synchronously from a binding setter
        // while the note title field and editor share the same focus scope.
        func echoPreviousState() {
            updating?.syncExternalStateIfNeeded(incomingText: text, incomingSelection: selection,
                                                documentID: "typing", undoResetRevision: 0)
        }
        let bridge = EditorTextViewBridge(
            text: Binding(get: { text }, set: { echoPreviousState(); text = $0 }),
            selection: Binding(get: { selection }, set: { echoPreviousState(); selection = $0 }),
            documentID: "typing", undoResetRevision: 0, isEditable: true, themeSnapshot: lightTheme
        )
        let (coordinator, view) = attachAndSync(
            bridge,
            text: text,
            selection: selection,
            documentID: "typing"
        )
        updating = coordinator
        let phrase = "1234567890"
        for key in phrase {
            view.insertText(String(key), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        XCTAssertEqual(view.string, phrase)
        XCTAssertEqual(text, phrase)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 10, length: 0))
        XCTAssertEqual(selection.nsRange, view.selectedRange())
        // The next real external edit must still come through.
        coordinator.syncExternalStateIfNeeded(incomingText: "Next", incomingSelection: .init(location: 4, length: 0),
                                              documentID: "typing", undoResetRevision: 0)
        XCTAssertEqual(view.string, "Next")
    }

    func testLiveBridgePreservesCanonicalEquivalentByteChangesAcrossBindingSyncAndUndoRedo() {
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        XCTAssertEqual(nfc, nfd)
        XCTAssertFalse(SourceTextCodec.utf8BytesEqual(nfc, nfd))

        var text = nfc
        var selection = EditorSelection(location: 3, length: 1)
        var textWriteCount = 0

        let bridge = EditorTextViewBridge(
            text: Binding(
                get: { text },
                set: {
                    text = $0
                    textWriteCount += 1
                }
            ),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "doc-unicode",
            undoResetRevision: 0,
            isEditable: true,
            themeSnapshot: lightTheme
        )
        let (coordinator, textView) = attachAndSync(
            bridge,
            text: text,
            selection: selection,
            documentID: "doc-unicode"
        )
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfc))

        // Byte-identical external sync is a synchronous no-op.
        coordinator.syncExternalStateIfNeeded(
            incomingText: nfc,
            incomingSelection: selection,
            documentID: "doc-unicode",
            undoResetRevision: 0
        )
        XCTAssertFalse(coordinator.editorUndoManager.canUndo)
        XCTAssertEqual(textWriteCount, 0)

        // 1. Live edit NFC -> NFD propagates exact bytes to binding and round-trips undo/redo.
        textView.setSelectedRange(NSRange(location: 3, length: 1))
        textView.insertText("e\u{0301}", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfd))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfd))
        XCTAssertEqual(textWriteCount, 1)

        // Echoing the updated binding back into the bridge stays a synchronous no-op.
        coordinator.syncExternalStateIfNeeded(
            incomingText: text,
            incomingSelection: selection,
            documentID: "doc-unicode",
            undoResetRevision: 0
        )

        coordinator.editorUndoManager.undo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfc))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfc))

        coordinator.editorUndoManager.redo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfd))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfd))

        // 2. Live edit NFD -> NFC propagates exact bytes to binding and round-trips undo/redo.
        textView.setSelectedRange(NSRange(location: 3, length: 2))
        textView.insertText("\u{00E9}", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfc))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfc))

        coordinator.editorUndoManager.undo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfd))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfd))

        coordinator.editorUndoManager.redo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfc))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfc))

        // 3. Same-document external sync applies NFC -> NFD and NFD -> NFC undoably.
        text = nfd
        let writesBeforeExternalSync = textWriteCount
        coordinator.syncExternalStateIfNeeded(
            incomingText: nfd,
            incomingSelection: EditorSelection(location: 5, length: 0),
            documentID: "doc-unicode",
            undoResetRevision: 0
        )
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfd))
        XCTAssertEqual(textWriteCount, writesBeforeExternalSync)

        coordinator.editorUndoManager.undo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfc))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfc))

        coordinator.editorUndoManager.redo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfd))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfd))

        text = nfc
        coordinator.syncExternalStateIfNeeded(
            incomingText: nfc,
            incomingSelection: EditorSelection(location: 4, length: 0),
            documentID: "doc-unicode",
            undoResetRevision: 0
        )
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfc))

        coordinator.editorUndoManager.undo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfd))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfd))

        coordinator.editorUndoManager.redo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(textView.string, nfc))
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(text, nfc))

        // 4. Active IME composition is never clobbered by a canonical-equivalent external sync.
        textView.setMarkedText(
            "かんじ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        let composition = CompositionState(textView)
        let parentText = text
        let parentSelection = selection
        coordinator.syncExternalStateIfNeeded(
            incomingText: nfd,
            incomingSelection: EditorSelection(location: 0, length: 0),
            documentID: "doc-unicode",
            undoResetRevision: 0
        )
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(CompositionState(textView), composition)
        XCTAssertEqual(Array(text.utf8), Array(parentText.utf8))
        XCTAssertEqual(selection, parentSelection)
    }

    func testMountedEditorSavesVisibleTextWithCommandSAfterUndo() throws {
        var text = "Rollback"
        var selection = EditorSelection(location: 8, length: 0)
        var saved: [String] = []
        let host = NSHostingView(rootView: EditorTextViewBridge(
            text: Binding(get: { text }, set: { text = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "mounted-save",
            themeSnapshot: lightTheme,
            onSaveShortcut: { saved.append(text) }
        ))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()

        let textView = try XCTUnwrap(findSourceTextViews(in: host).first)
        XCTAssertTrue(window.makeFirstResponder(textView))
        textView.insertText(" plan", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertEqual(text, "Rollback plan")
        try XCTUnwrap(textView.undoManager).undo()
        XCTAssertEqual(textView.string, "Rollback")

        // The parent can lag behind the view. Command-S has to sync before it saves.
        text = "Rollback plan"
        let save = try makeKeyEvent(characters: "s", keyCode: 1, modifiers: [.command], window: window)
        XCTAssertTrue(window.performKeyEquivalent(with: save))
        XCTAssertEqual(saved, ["Rollback"])
        XCTAssertEqual(text, "Rollback")
        XCTAssertEqual(textView.string, "Rollback")
    }

    func testLiveBridgeUndoRedoSynchronizesOrdinaryTypingFormattingIMEAndAvoidsEcho() {
        var text = "Rollback"
        var selection = EditorSelection(location: 8, length: 0)
        var textWriteCount = 0

        let bridge = EditorTextViewBridge(
            text: Binding(
                get: { text },
                set: {
                    text = $0
                    textWriteCount += 1
                }
            ),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            documentID: "doc-undo-sync",
            undoResetRevision: 0,
            isEditable: true,
            themeSnapshot: lightTheme
        )
        let (coordinator, textView) = attachAndSync(
            bridge,
            text: text,
            selection: selection,
            documentID: "doc-undo-sync"
        )

        // 1. Ordinary typing -> undo -> echo check -> redo.
        textView.insertText(" plan", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertEqual(textView.string, "Rollback plan")
        XCTAssertEqual(text, "Rollback plan")
        XCTAssertEqual(textWriteCount, 1)

        coordinator.editorUndoManager.undo()
        XCTAssertEqual(textView.string, "Rollback")
        XCTAssertEqual(text, "Rollback")
        XCTAssertEqual(selection, EditorSelection(textView.selectedRange()))
        XCTAssertEqual(textWriteCount, 2)
        XCTAssertTrue(coordinator.editorUndoManager.canRedo)

        // Echoing the post-undo binding back into the bridge stays a no-op and preserves redo.
        coordinator.syncExternalStateIfNeeded(
            incomingText: text,
            incomingSelection: selection,
            documentID: "doc-undo-sync",
            undoResetRevision: 0
        )
        XCTAssertEqual(textWriteCount, 2)
        XCTAssertTrue(coordinator.editorUndoManager.canRedo)

        finishEventTurn()

        coordinator.editorUndoManager.redo()
        XCTAssertEqual(textView.string, "Rollback plan")
        XCTAssertEqual(text, "Rollback plan")
        XCTAssertEqual(textWriteCount, 3)
        finishEventTurn()

        // 2. Formatting command -> undo -> redo keeps binding aligned and preserves groupsByEvent.
        textView.setSelectedRange(NSRange(location: 0, length: 8))
        XCTAssertTrue(textView.applyMarkdownCommand(.bold))
        finishEventTurn()
        XCTAssertEqual(text, "**Rollback** plan")
        XCTAssertTrue(coordinator.editorUndoManager.groupsByEvent)
        XCTAssertEqual(coordinator.editorUndoManager.groupingLevel, 0)

        let writesAfterBold = textWriteCount
        coordinator.editorUndoManager.undo()
        finishEventTurn()
        XCTAssertEqual(textView.string, "Rollback plan")
        XCTAssertEqual(text, "Rollback plan")
        XCTAssertEqual(textWriteCount, writesAfterBold + 1)

        coordinator.editorUndoManager.redo()
        finishEventTurn()
        XCTAssertEqual(textView.string, "**Rollback** plan")
        XCTAssertEqual(text, "**Rollback** plan")
        XCTAssertEqual(textWriteCount, writesAfterBold + 2)

        // 3. IME marked text stays out of binding; commit + undo/redo stay aligned.
        textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
        let writesBeforeIME = textWriteCount
        textView.setMarkedText(
            "かんじ",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        finishEventTurn()
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(text, "**Rollback** plan")
        XCTAssertEqual(textWriteCount, writesBeforeIME)

        textView.insertText("漢字", replacementRange: NSRange(location: NSNotFound, length: 0))
        finishEventTurn()
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(text, "**Rollback** plan漢字")
        XCTAssertEqual(textWriteCount, writesBeforeIME + 1)

        coordinator.editorUndoManager.undo()
        finishEventTurn()
        XCTAssertEqual(textView.string, "**Rollback** plan")
        XCTAssertEqual(text, "**Rollback** plan")
        XCTAssertEqual(textWriteCount, writesBeforeIME + 2)

        coordinator.editorUndoManager.redo()
        finishEventTurn()
        XCTAssertEqual(textView.string, "**Rollback** plan漢字")
        XCTAssertEqual(text, "**Rollback** plan漢字")
        XCTAssertEqual(textWriteCount, writesBeforeIME + 3)
        XCTAssertTrue(coordinator.editorUndoManager.groupsByEvent)
        XCTAssertEqual(coordinator.editorUndoManager.groupingLevel, 0)
    }

    func testCanonicalEquivalentReadOnlySyncAndMinimalUTF16ReplacementBoundaries() throws {
        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"

        // Direct applyExternalTextChangeUndoably honors exact bytes and preserves no-op.
        let (editableView, undoManager) = makeEditor(text: nfc)
        XCTAssertFalse(
            editableView.applyExternalTextChangeUndoably(
                to: nfc,
                selection: EditorSelection(location: 0, length: 0)
            )
        )
        XCTAssertFalse(undoManager.canUndo)

        XCTAssertTrue(
            editableView.applyExternalTextChangeUndoably(
                to: nfd,
                selection: EditorSelection(location: 5, length: 0)
            )
        )
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(editableView.string, nfd))
        undoManager.undo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(editableView.string, nfc))
        undoManager.redo()
        finishEventTurn()
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(editableView.string, nfd))

        // Read-only disk pane updates exact UTF-8 bytes in both directions and skips identical syncs.
        let readOnlyView = EditorReadOnlySourceView(
            text: nfc,
            themeSnapshot: lightTheme,
            accessibilityLabel: "Disk source"
        )
        let readOnlyCoordinator = readOnlyView.makeCoordinator()
        let diskTextView = MarkdownSourceTextView.makeTextKit2Editor(accessibilityLabel: "Disk source")
        diskTextView.isEditable = false
        diskTextView.allowsUndo = false
        diskTextView.applyThemeSnapshot(lightTheme, restyleStorage: false)
        readOnlyCoordinator.textView = diskTextView

        readOnlyCoordinator.syncIfNeeded(text: nfc, themeSnapshot: lightTheme, accessibilityLabel: "Disk source")
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(diskTextView.string, nfc))

        diskTextView.setSelectedRange(NSRange(location: 1, length: 2))
        let edits = try CharacterEditCounter(XCTUnwrap(diskTextView.textStorage))
        readOnlyCoordinator.syncIfNeeded(text: nfc, themeSnapshot: lightTheme, accessibilityLabel: "Disk source")
        XCTAssertEqual(edits.count, 0)
        XCTAssertEqual(diskTextView.selectedRange(), NSRange(location: 1, length: 2))

        readOnlyCoordinator.syncIfNeeded(text: nfd, themeSnapshot: lightTheme, accessibilityLabel: "Disk source")
        XCTAssertGreaterThan(edits.count, 0)
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(diskTextView.string, nfd))

        readOnlyCoordinator.syncIfNeeded(text: nfc, themeSnapshot: lightTheme, accessibilityLabel: "Disk source")
        XCTAssertTrue(SourceTextCodec.utf8BytesEqual(diskTextView.string, nfc))

        // Minimal UTF-16 replacement never splits composed sequences on either old or new boundaries.
        let boundaryPairs: [(String, String, NSRange, String)] = [
            ("caf\u{00E9}!", "cafe\u{0301}!", NSRange(location: 3, length: 1), "e\u{0301}"),
            ("cafe\u{0301}!", "caf\u{00E9}!", NSRange(location: 3, length: 2), "\u{00E9}"),
            ("ex", "e\u{0301}x", NSRange(location: 0, length: 1), "e\u{0301}"),
            ("e\u{0301}x", "ex", NSRange(location: 0, length: 2), "e"),
            ("a👦", "👩\u{200D}👦", NSRange(location: 0, length: 3), "👩\u{200D}👦"),
            ("😀", "😁", NSRange(location: 0, length: 2), "😁")
        ]
        for (old, new, expectedRange, expectedReplacement) in boundaryPairs {
            let (range, replacement) = EditorSourceChange.minimalUTF16Replacement(from: old, to: new)
            XCTAssertEqual(range, expectedRange)
            XCTAssertTrue(SourceTextCodec.utf8BytesEqual(replacement, expectedReplacement))
            XCTAssertEqual(EditorSelection.safeRange(range, in: old as NSString), range)
            let applied = (old as NSString).replacingCharacters(in: range, with: replacement)
            XCTAssertTrue(SourceTextCodec.utf8BytesEqual(applied, new))
        }
    }

    // MARK: - Composable EditorPane & Conflict View Hosted Bridges

    func testEditorPaneAndConflictViewHostTextKit2BridgesInLightAndDarkThemes() throws {
        // The panes can write to these bindings, so compare with values they can't change.
        let mountedDraft = "# Plan\n\nYour draft edit.\n"
        let mountedSelection = EditorSelection(location: 8, length: 4)
        var draft = mountedDraft
        var selection = mountedSelection
        let diskText = "# Plan\n\nAgent revision on disk.\n"
        let actions = EditorPaneActions(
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

        let editingTextViews = findSourceTextViews(in: editingHost)
        XCTAssertEqual(editingTextViews.count, 1)
        let editorView = try XCTUnwrap(editingTextViews.first)
        XCTAssertNotNil(editorView.textLayoutManager)
        XCTAssertTrue(editorView.isEditable)
        XCTAssertTrue(editorView.allowsUndo)
        XCTAssertEqual(editorView.string, mountedDraft)
        XCTAssertEqual(draft, mountedDraft)
        XCTAssertEqual(editorView.selectedRange(), mountedSelection.nsRange)
        XCTAssertEqual(selection, mountedSelection)
        XCTAssertEqual(editorView.backgroundColor, lightTheme.colors.readerBackground.nsColor)
        XCTAssertGreaterThan(editingHost.fittingSize.height, 0)
        XCTAssertLessThan(editingHost.fittingSize.height, 450)

        let conflictState = EditorPaneState(
            documentID: "plan.md",
            documentTitle: "Plan.md",
            relativePath: "docs/Plan.md",
            saveState: .conflict,
            canSave: true,
            conflict: EditorConflictState(
                diskText: diskText,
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
        let conflictHost = NSHostingView(rootView: conflictPane.environment(\.completionSource, .buffer))
        conflictHost.frame = NSRect(x: 0, y: 0, width: 1000, height: 640)
        conflictHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(findSourceTextViews(in: conflictHost).isEmpty, "Conflicts start in Diff.")
        func picker(in view: NSView) -> NSSegmentedControl? {
            if let control = view as? NSSegmentedControl { return control }
            for child in view.subviews {
                if let control = picker(in: child) { return control }
            }
            return nil
        }
        let mode = try XCTUnwrap(picker(in: conflictHost))
        XCTAssertEqual(mode.selectedSegment, 0)
        mode.selectedSegment = 1
        XCTAssertTrue(mode.sendAction(mode.action, to: mode.target))
        conflictHost.layoutSubtreeIfNeeded()
        let conflictTextViews = findSourceTextViews(in: conflictHost)
        XCTAssertEqual(conflictTextViews.count, 2)
        XCTAssertTrue(conflictTextViews.allSatisfy { $0.completion == nil })
        let draftViews = conflictTextViews.filter { $0.isEditable }
        let diskViews = conflictTextViews.filter { !$0.isEditable }
        XCTAssertEqual(draftViews.count, 1)
        XCTAssertEqual(diskViews.count, 1)

        let draftView = try XCTUnwrap(draftViews.first)
        let diskView = try XCTUnwrap(diskViews.first)
        XCTAssertNotNil(draftView.textLayoutManager)
        XCTAssertNotNil(diskView.textLayoutManager)
        XCTAssertTrue(draftView.allowsUndo)
        XCTAssertFalse(diskView.allowsUndo)
        XCTAssertEqual(draftView.string, mountedDraft)
        XCTAssertEqual(draft, mountedDraft)
        XCTAssertEqual(diskView.string, diskText)
        XCTAssertEqual(draftView.backgroundColor, darkTheme.colors.readerBackground.nsColor)
        XCTAssertEqual(diskView.backgroundColor, darkTheme.colors.readerBackground.nsColor)
        XCTAssertGreaterThan(conflictHost.fittingSize.height, 0)
        XCTAssertLessThan(conflictHost.fittingSize.height, 500)
    }

    // MARK: - Helpers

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

/// What the input method would lose if a sync or shortcut touched the composition.
private struct CompositionState: Equatable {
    let text: [UInt8]
    let markedRange: NSRange
    let selectedRange: NSRange

    @MainActor
    init(_ view: NSTextView) {
        text = Array(view.string.utf8)
        markedRange = view.markedRange()
        selectedRange = view.selectedRange()
    }
}

/// Counts character edits. Restyling alone doesn't count.
@MainActor
private final class CharacterEditCounter: NSObject {
    private(set) var count = 0

    init(_ storage: NSTextStorage) {
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(edited), name: NSTextStorage.didProcessEditingNotification, object: storage
        )
    }

    @objc private func edited(_ notification: Notification) {
        if (notification.object as? NSTextStorage)?.editedMask.contains(.editedCharacters) == true { count += 1 }
    }
}

private final class FocusWindow: NSWindow {
    var onFocus: (() -> Void)?
    var onWaitForMouseUp: (() -> Void)?

    override func nextEvent(
        matching mask: NSEvent.EventTypeMask, until expiration: Date?, inMode mode: RunLoop.Mode, dequeue deqFlag: Bool
    ) -> NSEvent? {
        if mask.contains(.leftMouseUp), mode == .eventTracking {
            onWaitForMouseUp?()
        }
        return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: deqFlag)
    }

    @discardableResult
    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        let accepted = super.makeFirstResponder(responder)
        onFocus?()
        return accepted
    }
}
