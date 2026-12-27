import AppKit
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class EditorAttachmentTests: XCTestCase {
    private func board(_ items: [NSPasteboardItem]) -> NSPasteboard {
        let board = NSPasteboard(name: .init("app.neonink.tests." + UUID().uuidString))
        board.clearContents()
        XCTAssertTrue(board.writeObjects(items))
        return board
    }

    private func item(text: String? = nil, file: String? = nil, image: Bool = false) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        if let text { item.setString(text, forType: .string) }
        if let file { item.setString("file:///private/tmp/" + file, forType: .fileURL) }
        if image { item.setData(Data([1]), forType: .png) }
        return item
    }

    func testMixedTextWinsAndPlainPasteNeverImports() throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.attachments = EditorAttachmentController(message: { _, _ in XCTFail() }, request: { XCTFail(); return nil })
        let mixed = board([item(text: "A\r\nB", image: true)])
        defer { mixed.releaseGlobally() }
        view.paste(from: mixed)
        XCTAssertEqual(view.string, "A\nB")
        let files = board([item(text: "A.png", file: "A.png"), item(text: "B.stl", file: "B.stl")])
        defer { files.releaseGlobally() }
        XCTAssertTrue(EditorAttachmentController.accepts(files))
        let inputs = try EditorAttachmentController.inputs(files)
        XCTAssertEqual(inputs.compactMap { if case .file(let url) = $0 { return url.lastPathComponent }; return nil }, ["A.png", "B.stl"])
        view.paste(from: files, plain: true)
        XCTAssertTrue(view.string.hasPrefix("A\nBA.png"))
        let image = board([item(text: "\u{FFFC}", image: true)])
        defer { image.releaseGlobally() }
        XCTAssertTrue(EditorAttachmentController.accepts(image))
    }

    func testTypingDuringDropMovesAnchorAndBatchUndoesOnce() async throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let undo = UndoManager()
        undo.groupsByEvent = false
        view.fallbackUndoManager = undo
        view.string = "AB"
        view.setSelectedRange(NSRange(location: 0, length: 0))
        let board = board([item(file: "A.png"), item(file: "B.stl")])
        defer { board.releaseGlobally() }
        let markdown = "![A](A.png)\n[B.stl](B.stl)"
        view.attachments = EditorAttachmentController(message: { text, warning in
            if warning { XCTFail(text) }
        }) {
            .init(copy: { inputs in
                XCTAssertEqual(inputs.count, 2)
                return AttachmentResult(markdown: markdown, copies: [])
            }, current: { true })
        }
        view.attachments?.receive(board, in: view, at: 1)
        XCTAssertTrue(view.insertPlainLFText("🌱"))
        try await wait { view.string.contains("A.png") }
        XCTAssertEqual(view.string, "🌱A" + markdown + "B")
        undo.undo()
        XCTAssertEqual(view.string, "🌱AB")
        undo.redo()
        XCTAssertEqual(view.string, "🌱A" + markdown + "B")
    }

    func testDocumentSwitchAndReadOnlyDuringCopyLeaveNewTextAlone() async throws {
        for switched in [true, false] {
            let view = MarkdownSourceTextView.makeTextKit2Editor()
            let board = board([item(image: true)])
            defer { board.releaseGlobally() }
            var current = true
            var warning: String?
            view.attachments = EditorAttachmentController(message: { text, isWarning in
                if isWarning { warning = text }
            }) {
                .init(copy: { _ in AttachmentResult(markdown: "![A](attachments/A.png)", copies: ["Notes/attachments/A.png"]) },
                      current: { current })
            }
            view.paste(from: board)
            if switched {
                current = false
                view.string = "Other note"
            } else {
                view.isEditable = false
            }
            try await wait { warning != nil }
            XCTAssertTrue(warning?.contains("Notes/attachments/A.png") == true)
            XCTAssertEqual(view.string, switched ? "Other note" : "")
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
}
