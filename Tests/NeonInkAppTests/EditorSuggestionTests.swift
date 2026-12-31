import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import SwiftUI
import XCTest

@MainActor
final class EditorSuggestionTests: XCTestCase {
    private var view: MarkdownSourceTextView!
    private var window: NSWindow!
    private var coordinator: EditorTextViewBridge.Coordinator!
    private var undoController: EditorUndoController!
    private var requests: [SuggestionRequest] = []
    private var reply: String? = " stop and copy those files again."
    private var suggestion: EditorSuggestionController { view.suggestion! }

    private func host(_ text: String, caret: Int? = nil, live: Bool = false, width: CGFloat = 420, pause: Duration = .zero, usage: UsageHistory? = nil) {
        undoController = EditorUndoController()
        let theme = AppearancePreferences.default.snapshot(for: .light)
        coordinator = EditorTextViewBridge(
            text: .constant(text), selection: .constant(.init()), documentID: "test", themeSnapshot: theme, undoController: undoController
        ).makeCoordinator()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 360))
        view = undoController.attach(coordinator: coordinator, to: scroll, accessibilityLabel: "Editor", isEditable: true, themeSnapshot: theme)
        coordinator.textView = view
        window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        view.frame = scroll.bounds
        let folder = URL(fileURLWithPath: "/tmp/neonink-suggestions")
        view.setPresentation(live ? LivePreviewDocument(fileURL: folder.appendingPathComponent("note.md"), libraryRoot: folder) : nil, theme: theme)
        view.replaceDocumentTextWithoutUndo(text, selection: .init(location: caret ?? text.utf16.count), clearUndoStack: true)
        undoController.recordSynchronizedText(text)
        let source = EditorSuggestionSource(usage: usage, id: UUID(), prepare: {}, suggest: { [weak self] request in
            self?.requests.append(request)
            return self?.reply
        })
        view.suggestion = EditorSuggestionController(view: view, source: source, document: "test", theme: theme, pause: pause)
        XCTAssertTrue(window.makeFirstResponder(view))
    }

    override func tearDown() async throws {
        view?.suggestion?.close()
        view?.delegate = nil
        window?.close()
    }

    private func type(_ text: String) { view.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0)) }

    private func suggest(typing text: String) async {
        type(text)
        await suggestion.request?.value
    }

    private func top(of text: String) throws -> CGFloat {
        let layout = try XCTUnwrap(view.textLayoutManager), content = try XCTUnwrap(view.textContentStorage)
        layout.ensureLayout(for: layout.documentRange)
        let start = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: (view.string as NSString).range(of: text).location))
        return try XCTUnwrap(layout.textLayoutFragment(for: start)).layoutFragmentFrame.minY
    }

    func testUsageCountsCommittedCompositionAndJoinedWords() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = UsageHistory(stateURL: root.appendingPathComponent("state.json"))
        host("")
        view.writingHistory = history
        view.setMarkedText("e", selectedRange: NSRange(location: 1, length: 0), replacementRange: view.selectedRange())
        type("é")
        for letter in "cole don't 3.14" { type(String(letter)) }
        XCTAssertEqual(view.string, "école don't 3.14")
        let rows = await history.rows(from: .now)
        XCTAssertEqual(rows.first { $0.metric == .words }?.value, 3)
    }

    func testUsageSeparatesTypingFromAcceptedTextAndUndo() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = UsageHistory(stateURL: root.appendingPathComponent("state.json"))
        host("If ", usage: history)
        view.writingHistory = history
        for letter in ["a", "n", "y", " ", "d", "i", "f", "f", "e", "r"] { type(letter) }
        await suggest(typing: ",")
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        undoController.undoManager.undo()
        let rows = await history.rows(from: .now)
        XCTAssertEqual(rows.first { $0.metric == .words }?.value, 2)
        XCTAssertEqual(rows.first { $0.metric == .shown }?.value, 1)
        XCTAssertEqual(rows.first { $0.metric == .accepted }?.value, 1)
        XCTAssertEqual(rows.first { $0.metric == .acceptedWords }?.value, 6)
    }

    func testTabInsertsOneUndoStepAndTheNoteIsUntouchedBefore() async {
        host("If any differ")
        await suggest(typing: ",")
        XCTAssertEqual(suggestion.text, " stop and copy those files again.")
        XCTAssertEqual(view.string, "If any differ,")
        XCTAssertEqual(requests, [.init(before: "If any differ,", after: "")])
        XCTAssertTrue(view.subviews.contains { $0 === suggestion.overlay })
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "If any differ, stop and copy those files again.")
        XCTAssertEqual(view.selectedRange().location, view.string.utf16.count)
        XCTAssertNil(suggestion.text)
        let undo = undoController.undoManager
        undo.undo()
        XCTAssertEqual(view.string, "If any differ,")
        XCTAssertNil(suggestion.request, "Undo must not ask for another suggestion")
        undo.redo()
        XCTAssertEqual(view.string, "If any differ, stop and copy those files again.")
        XCTAssertNil(suggestion.request)
    }

    func testEscapeDismissesOnceAndTabThenWorksNormally() async {
        host("Tea")
        await suggest(typing: ",")
        XCTAssertNotNil(suggestion.overlay)
        var cancelled = false
        view.onCancelDraft = { cancelled = true }
        view.cancelOperation(nil)
        XCTAssertNil(suggestion.overlay)
        XCTAssertFalse(cancelled)
        view.cancelOperation(nil)
        XCTAssertTrue(cancelled)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(view.string, "Tea,\t")
    }

    func testEscapeWithNothingToCancelReachesTheNextResponder() {
        final class Recorder: NSResponder {
            var commands: [Selector] = []
            override func doCommand(by selector: Selector) { commands.append(selector) }
        }
        host("Tea")
        let recorder = Recorder()
        let next = view.nextResponder
        view.nextResponder = recorder
        defer { view.nextResponder = next }
        let cancel = #selector(NSResponder.cancelOperation(_:))
        view.doCommand(by: cancel)
        XCTAssertEqual(recorder.commands, [cancel])
        XCTAssertEqual(view.string, "Tea")
    }

    func testTypingTheSuggestionShortensItWithoutAnotherRequest() async {
        host("If any differ")
        await suggest(typing: ",")
        type(" ")
        type("s")
        XCTAssertEqual(suggestion.text, "top and copy those files again.")
        XCTAssertNil(suggestion.request)
        XCTAssertEqual(requests.count, 1)
        type("x")
        XCTAssertNil(suggestion.text)
        await suggestion.request?.value
        XCTAssertEqual(requests.count, 2)
    }

    func testMovingTheCaretCancelsAndSelectionOrLostFocusHides() async {
        host("If any differ", pause: .milliseconds(20))
        type(",")
        let pending = suggestion.request
        view.setSelectedRange(NSRange(location: 3, length: 0))
        await pending?.value
        XCTAssertEqual(requests, [])
        XCTAssertNil(suggestion.text)

        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        await suggest(typing: " ")
        XCTAssertNotNil(suggestion.text)
        view.setSelectedRange(NSRange(location: 0, length: 2))
        XCTAssertNil(suggestion.text)

        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        await suggest(typing: "a")
        XCTAssertNotNil(suggestion.text)
        window.makeFirstResponder(nil)
        XCTAssertNil(suggestion.text)
        XCTAssertNil(suggestion.overlay)
    }

    func testFastTypingSendsOneRequest() async {
        host("If", pause: .milliseconds(30))
        for letter in " any differ" { type(String(letter)) }
        await suggestion.request?.value
        XCTAssertEqual(requests.map(\.before), ["If any differ"])
    }

    func testWrappedSuggestionMovesTheNextParagraphAndGivesTheRoomBack() async throws {
        for live in [false, true] {
            host("## Plan\n\nIf any of them differ\n\nThe next paragraph.\n", caret: 30, live: live)
            reply = " stop and copy those files again before anyone wipes the old disks or gives them away."
            let before = try top(of: "The next")
            await suggest(typing: ",")
            let during = try top(of: "The next")
            let overlay = try XCTUnwrap(suggestion.overlay)
            XCTAssertTrue(overlay.isInline)
            XCTAssertEqual(during - before, overlay.contentHeight - overlay.firstLineHeight, accuracy: 1, "live: \(live)")
            XCTAssertGreaterThan(during, before + 10)
            XCTAssertLessThanOrEqual(overlay.frame.maxY, during + view.textContainerOrigin.y + 1)
            try snapshot("wrapped-\(live ? "live" : "source")")
            view.cancelOperation(nil)
            XCTAssertEqual(try top(of: "The next"), before, accuracy: 1)
            if live { XCTAssertTrue(view.textContentStorage?.delegate === view.livePreview) } else { XCTAssertNil(view.textContentStorage?.delegate) }
            XCTAssertNotNil(view.textLayoutManager)
        }
    }

    func testSuggestionSitsOnTheTypedLine() async throws {
        for (name, text) in [("heading", "# Moving day"), ("list", "- Passport\n- Phone"), ("bold", "Bring the **heavy** boxes")] {
            host(text, live: true)
            reply = " and charger"
            await suggest(typing: " ")
            let overlay = try XCTUnwrap(suggestion.overlay)
            let caret = view.convert(window.convertFromScreen(view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)), from: nil)
            XCTAssertLessThan(abs(overlay.frame.minY + overlay.firstLineHeight - caret.maxY), 4, name)
            try snapshot(name)
        }
    }

    func testTextAfterTheCaretStaysPutUnderABubble() async throws {
        host("Only then should we and recycle the old disks.\nNext line.", caret: 19, live: true)
        reply = " wipe"
        let before = try top(of: "Next line")
        view.insertText("d", replacementRange: NSRange(location: 18, length: 1))
        await suggestion.request?.value
        let overlay = try XCTUnwrap(suggestion.overlay)
        XCTAssertFalse(overlay.isInline)
        XCTAssertEqual(try top(of: "Next line"), before, accuracy: 0.5)
        try snapshot("bubble")
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(view.string.hasPrefix("Only then should wd wipe and recycle"))
    }

    func testWrappedSuggestionBesideAFoldedSection() async throws {
        let text = "Intro text\n\n# Folded\nhidden\n# Later\nend"
        host(text, caret: 10, live: true)
        let regions = try await MarkdownFolds.parse(text).regions
        let filter = LiveFoldFilter(view)
        view.foldFilter = filter
        filter.install(regions.filter { $0.label.utf16.lowerBound == 12 }.map(LiveFoldFilter.Body.init))
        XCTAssertFalse(filter.hidden.isEmpty)
        reply = " stop and copy those files again before anyone wipes the old disks or gives them away."
        let before = try top(of: "# Later")
        await suggest(typing: ",")
        let overlay = try XCTUnwrap(suggestion.overlay)
        XCTAssertEqual(try top(of: "# Later") - before, overlay.contentHeight - overlay.firstLineHeight, accuracy: 1)
        XCTAssertFalse(filter.hidden.isEmpty)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertFalse(filter.hidden.isEmpty)
        XCTAssertTrue(view.textContentStorage?.delegate === filter)
        XCTAssertTrue(view.string.hasPrefix("Intro text, stop and copy"))
    }

    func testFoldingAboveAShortNoteMovesTheSuggestion() async throws {
        let text = "# Folded\nhidden\nhidden too\n# Later\nend"
        host(text, live: true)
        await suggest(typing: ",")
        let overlay = try XCTUnwrap(suggestion.overlay)
        let before = overlay.frame.minY, height = view.frame.height
        let regions = try await MarkdownFolds.parse(text).regions
        let filter = LiveFoldFilter(view)
        view.foldFilter = filter
        filter.install(regions.filter { $0.label.utf16.lowerBound == 0 }.map(LiveFoldFilter.Body.init))
        XCTAssertFalse(filter.hidden.isEmpty)
        XCTAssertEqual(view.frame.height, height, "The height alone doesn’t reveal the move")
        XCTAssertLessThan(overlay.frame.minY, before - 20)
        let caret = view.convert(window.convertFromScreen(view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)), from: nil)
        XCTAssertLessThan(abs(overlay.frame.minY + overlay.firstLineHeight - caret.maxY), 4)
        let folded = overlay.frame.minY
        filter.install([])
        XCTAssertGreaterThan(overlay.frame.minY, folded + 20)
    }

    func testAnEditAboveGivesTheRoomBack() async throws {
        for live in [false, true] {
            for change in ["A new line of text above.\n", ""] {
                host("## Plan\n\nIf any of them differ\n\nThe next paragraph.\n", caret: 30, live: live)
                reply = " stop and copy those files again before anyone wipes the old disks or gives them away."
                func gap() throws -> CGFloat { try top(of: "The next") - top(of: "If any") }
                let before = try gap()
                await suggest(typing: ",")
                XCTAssertGreaterThan(try gap(), before + 10)
                // As a finished image drop does, without moving the caret first.
                let range = NSRange(location: 0, length: change.isEmpty ? 9 : 0)
                view.textStorage?.replaceCharacters(in: range, with: change)
                view.didChangeText()
                XCTAssertNil(suggestion.text)
                XCTAssertEqual(try gap(), before, accuracy: 1, "live: \(live), inserted: \(change.count)")
            }
        }
    }

    func testLinesWithAnyRightToLeftTextGetABubble() async throws {
        for (text, answer) in [("TODO: שלום", " עולם"), ("שלום", " עולם"), ("Hello", " עולם"), ("Note: مرحبا", " again")] {
            host(text, live: true)
            reply = answer
            await suggest(typing: ",")
            XCTAssertFalse(try XCTUnwrap(suggestion.overlay, text).isInline, text)
        }
    }

    func testTableCellGetsABubbleAndKeepsItsRow() async throws {
        let text = "| Item | Count |\n| - | - |\n| Passport | 1 |\n\nEnd"
        host(text, caret: (text as NSString).range(of: "Passport").location + 8, live: true, width: 600)
        reply = " and visa"
        await suggest(typing: "s")
        XCTAssertFalse(try XCTUnwrap(suggestion.overlay).isInline)
        try snapshot("table")
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(view.string.contains("| Passports and visa | 1 |"))
    }

    func testCompletionPopupComesFirst() async {
        host("# One\n## Other\n\nRead [[#", pause: .milliseconds(300))
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        type("O")
        XCTAssertTrue(view.completion?.isCompleting == true)
        await view.completion?.request?.value
        await suggestion.request?.value
        XCTAssertNotNil(view.completion?.panel)
        XCTAssertNil(suggestion.text)
        view.completion?.close()
    }

    func testTagsStayLocalAfterEscapeAndWhenThereAreNoMatches() async {
        host("#travel\n\nA day out ", live: true)
        let library = LibraryRecord(displayName: "Trip", rootPath: "/tmp/Trip")
        let source = EditorCompletionSource(library: library, path: "Today.md", items: [], search: nil, revision: 1, metadataRevision: 1)
        EditorCompletionController.configure(view, source: source, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        type("#tr")
        await view.completion?.request?.value
        XCTAssertNotNil(view.completion?.panel)
        view.cancelOperation(nil)
        await suggest(typing: "a")
        XCTAssertNil(view.completion?.panel)
        XCTAssertNil(suggestion.text)
        type("\n#new")
        await view.completion?.request?.value
        await suggestion.request?.value
        XCTAssertNil(view.completion?.panel)
        XCTAssertTrue(requests.isEmpty)
        await suggest(typing: " in town")
        XCTAssertEqual(requests.count, 1)
    }

    func testUnfinishedLinkAndHeadingMarkerLeaveWritingSuggestionsOff() async {
        host("Field notes\n\n")
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        for part in ["#", "#", "####", "\n> ##", " Welcome\n\n[[", "Aurora", "|the lights", "]"] {
            await suggest(typing: part)
            XCTAssertTrue(requests.isEmpty, part)
        }
        await suggest(typing: "] are")
        XCTAssertEqual(requests.count, 1)
    }

    func testTypingThroughAGeneratedHashSwitchesToLocalCompletion() async {
        host("Look up")
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        reply = "#trip this week"
        await suggest(typing: " ")
        XCTAssertNotNil(suggestion.text)
        await suggest(typing: "#")
        XCTAssertNil(suggestion.text)
        XCTAssertEqual(requests.count, 1)
    }

    func testAcceptingTextThatEndsInALocalTokenDoesNotAskAgain() async {
        for token in ["#new", "[[Aurora", "[[Aurora|the"] {
            requests = []
            host("Look up", pause: .milliseconds(90))
            EditorCompletionController.configure(view, source: .buffer, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
            reply = token
            await suggest(typing: " ")
            view.doCommand(by: #selector(NSResponder.insertTab(_:)))
            XCTAssertEqual(view.string, "Look up " + token)
            await view.completion?.request?.value
            await suggestion.request?.value
            XCTAssertEqual(requests.count, 1, token)
            XCTAssertNil(suggestion.text, token)
        }
    }

    func testTagAndLinkPrefixesStayLocalEvenWhenCodeHidesTheList() async {
        host("~~~sh\n")
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: AppearancePreferences.default.snapshot(for: .light))
        for input in ["#include", "\nif [[ -f path"] {
            await suggest(typing: input)
            await view.completion?.request?.value
            XCTAssertNil(view.completion?.panel)
            XCTAssertTrue(requests.isEmpty)
        }
        await suggest(typing: " ]]\n~~~\n\nOutside")
        XCTAssertEqual(requests.count, 1)
    }

    private let paragraphs = String(repeating: "Another line of the note.\n\n", count: 60)

    func testScrollingAwayHidesTheSuggestionAndStopsAPendingOne() async {
        host(paragraphs + "If any differ", live: true)
        view.layoutSubtreeIfNeeded()
        view.scrollRangeToVisible(view.selectedRange())
        await suggest(typing: ",")
        XCTAssertNotNil(suggestion.text)
        view.scroll(.zero)
        XCTAssertNil(suggestion.text)
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertTrue(view.string.hasSuffix("If any differ,\t"))

        view.scrollRangeToVisible(view.selectedRange())
        type(" ")
        view.scroll(.zero)
        await suggestion.request?.value
        XCTAssertEqual(requests.count, 1, "Nothing is sent once the line is out of sight")
    }

    func testABubbleIsNeverLeftOutOfSight() async throws {
        host(paragraphs + "Only then we and recycle.\n\n" + paragraphs, live: true)
        view.layoutSubtreeIfNeeded()
        let caret = (view.string as NSString).range(of: "then we").location + 7
        view.setSelectedRange(NSRange(location: caret, length: 0))
        view.scrollRangeToVisible(view.selectedRange())
        await suggest(typing: "l")
        XCTAssertFalse(try XCTUnwrap(suggestion.overlay).isInline)
        let start = view.visibleRect.minY
        for step in 0..<60 {
            view.scroll(NSPoint(x: 0, y: start - CGFloat(step) * 12))
            guard let overlay = suggestion.overlay else { return }
            XCTAssertGreaterThanOrEqual(overlay.frame.minY, view.visibleRect.minY - 2)
            XCTAssertLessThanOrEqual(overlay.frame.maxY, view.visibleRect.maxY + 2)
        }
        XCTFail("The line is out of sight")
    }

    func testWrappedSuggestionAtTheEndOfALongNoteIsFullyVisible() async throws {
        reply = "Stop and copy those files again before anyone wipes the old disks or gives them away to a friend."
        for (name, ending) in [("end", "If any differ"), ("empty-end", "")] {
            host(paragraphs + ending, live: true, width: 300)
            view.layoutSubtreeIfNeeded()
            view.sizeToFit()
            view.scrollRangeToVisible(view.selectedRange())
            await suggest(typing: ending.isEmpty ? "\n" : ",")
            let overlay = try XCTUnwrap(suggestion.overlay, name)
            XCTAssertTrue(overlay.isInline, name)
            XCTAssertGreaterThanOrEqual(overlay.frame.minY, view.visibleRect.minY - 1, name)
            XCTAssertLessThanOrEqual(overlay.frame.maxY, view.visibleRect.maxY + 1, name)
            try snapshot(name)
            let height = view.frame.height
            view.cancelOperation(nil)
            XCTAssertLessThan(view.frame.height, height, name)
            XCTAssertNil(suggestion.requiredHeight)
        }
    }

    func testCompositionHidesAVisibleSuggestion() async {
        host("If any differ")
        await suggest(typing: ",")
        XCTAssertNotNil(suggestion.overlay)
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertNil(suggestion.overlay)
        XCTAssertTrue(view.hasMarkedText())
        view.unmarkText()
    }

    func testSuggestionFollowsTheColumnWhenItMoves() async throws {
        host("If any differ")
        await suggest(typing: ",")
        view.textContainerInset = NSSize(width: 90, height: 28)
        suggestion.reposition()
        XCTAssertEqual(try XCTUnwrap(suggestion.overlay).frame.minX, view.textContainerOrigin.x, accuracy: 0.5)
    }

    func testNoRequestInsideAWordAndNoneWhileComposing() async {
        host("server", caret: 3)
        await suggest(typing: "x")
        XCTAssertEqual(requests, [])
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await suggestion.request?.value
        XCTAssertEqual(requests, [])
        view.unmarkText()
    }

    private func snapshot(_ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["NEONINK_SUGGESTION_SNAPSHOTS"] else { return }
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.visibleRect))
        view.cacheDisplay(in: view.visibleRect, to: image)
        try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
