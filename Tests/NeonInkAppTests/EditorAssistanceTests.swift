import AppKit
@testable import NeonInk
import NeonInkCore
import XCTest

/// Suggestions and attachments share one text view and one undo stack.
@MainActor
final class EditorAssistanceTests: XCTestCase {
    private let text = "# One\n## Other\n\n[[#O"
    private let image = "![Map](attachments/Map.png)"
    private var undo: UndoManager { view.undoManager! }
    private lazy var view = MarkdownSourceTextView.makeTextKit2Editor()
    private var window: NSWindow!
    private var coordinator: EditorTextViewBridge.Coordinator!

    private func host(copy: @escaping @Sendable () async -> Void) throws -> EditorCompletionController {
        let theme = AppearancePreferences.default.snapshot(for: .light)
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 400, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        // Attach the way the app does, so Undo reaches the controller's observers.
        coordinator = EditorTextViewBridge(text: .constant(text), selection: .constant(.init()), documentID: "test", themeSnapshot: theme).makeCoordinator()
        view = coordinator.undoController.attach(coordinator: coordinator, to: scroll, accessibilityLabel: "Editor", isEditable: true, themeSnapshot: theme)
        coordinator.textView = view
        view.frame = scroll.bounds
        view.applyThemeSnapshot(theme)
        view.replaceDocumentTextWithoutUndo(text, selection: .init(location: text.utf16.count))
        coordinator.undoController.recordSynchronizedText(text)
        XCTAssertTrue(undo === coordinator.undoController.undoManager)
        undo.groupsByEvent = false
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: theme)
        XCTAssertTrue(window.makeFirstResponder(view))
        view.attachments = EditorAttachmentController(message: { text, warning in if warning { XCTFail(text) } }) { [image] in
            .init(copy: { _ in
                await copy()
                return AttachmentResult(markdown: image, copies: [])
            }, current: { true })
        }
        let completion = try XCTUnwrap(view.completion)
        completion.changed(text)
        return completion
    }

    private func board() -> NSPasteboard {
        let board = NSPasteboard(name: .init("app.neonink.tests." + UUID().uuidString))
        board.clearContents()
        let item = NSPasteboardItem()
        item.setData(Data([1]), forType: .png)
        XCTAssertTrue(board.writeObjects([item]))
        return board
    }

    private func close() {
        view.delegate = nil
        view.completion?.close()
        window.close()
    }

    private func waitForImage() async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !view.string.contains(image), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(view.string.contains(image))
    }

    func testPasteClosesOpenSuggestionsAndInsertsAtTheCaret() async throws {
        let completion = try host {}
        defer { close() }
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        let board = board()
        defer { board.releaseGlobally() }
        view.paste(from: board)
        try await waitForImage()
        XCTAssertNil(completion.panel)
        XCTAssertEqual(view.string, text + image)
        undo.undo()
        XCTAssertEqual(view.string, text)
        // The restored caret follows a valid query. A new lookup would leave a request right away.
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertEqual(view.selectedRange(), NSRange(location: text.utf16.count, length: 0))
        XCTAssertNil(completion.request)
        XCTAssertNil(completion.panel)
    }

    func testAcceptingDuringACopyKeepsBothEditsAndSeparateUndoSteps() async throws {
        for offset in [0, text.utf16.count] {
            let (gate, open) = AsyncStream<Void>.makeStream()
            let completion = try host { for await _ in gate { break } }
            defer { close() }
            await completion.request?.value
            XCTAssertNotNil(completion.panel)
            let board = board()
            defer { board.releaseGlobally() }
            view.attachments?.receive(board, in: view, at: offset)
            view.doCommand(by: #selector(NSResponder.moveDown(_:)))
            view.doCommand(by: #selector(NSResponder.insertTab(_:)))
            let linked = text + "ther]]"
            XCTAssertEqual(view.string, linked)
            open.yield()
            try await waitForImage()
            let both = offset == 0 ? image + linked : linked + image
            XCTAssertEqual(view.string, both)
            undo.undo()
            XCTAssertEqual(view.string, linked)
            undo.undo()
            XCTAssertEqual(view.string, text)
            undo.redo()
            undo.redo()
            XCTAssertEqual(view.string, both)
            XCTAssertNil(completion.panel)
        }
    }

    func testMarkedTextBlocksSuggestionsWhilePasteCommitsIt() async throws {
        let completion = try host {}
        defer { close() }
        // AppKit registers marked text outside an explicit undo group.
        undo.groupsByEvent = true
        let earlier = try XCTUnwrap(completion.request)
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await earlier.value
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertNil(completion.panel, "The earlier lookup must not open over a composition")
        XCTAssertFalse(completion.handle(#selector(NSResponder.insertTab(_:))))
        XCTAssertNil(completion.panel)
        XCTAssertEqual(view.string, text + "か")
        let board = board()
        defer { board.releaseGlobally() }
        view.paste(from: board)
        XCTAssertFalse(view.hasMarkedText())
        try await waitForImage()
        XCTAssertEqual(view.string, text + "か" + image)
    }
}
