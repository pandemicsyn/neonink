import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class EditorCompletionTests: XCTestCase {
    private let original = "# One\n## Other\n\n😀 [[#O"
    private lazy var view = MarkdownSourceTextView.makeTextKit2Editor()
    private var window: NSWindow!
    private var completion: EditorCompletionController { view.completion! }

    private func host() {
        let theme = AppearancePreferences.default.snapshot(for: .light)
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 280, height: 320),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: window.contentView!.bounds)
        window.contentView = scroll
        view.frame = scroll.bounds
        scroll.documentView = view
        view.fallbackUndoManager = UndoManager()
        view.applyThemeSnapshot(theme)
        EditorCompletionController.configure(view, source: .buffer, document: "test", theme: theme)
        XCTAssertTrue(window.makeFirstResponder(view))
        load(original)
    }

    private func load(_ text: String) {
        view.replaceDocumentTextWithoutUndo(text, selection: .init(location: text.utf16.count), clearUndoStack: true)
        view.layoutSubtreeIfNeeded()
        completion.changed(text)
    }

    private func cleanup() {
        completion.close()
        window.close()
    }

    func testArrowsTabAndSingleUndoRedo() async throws {
        host()
        defer { cleanup() }
        await completion.request?.value
        let list = try XCTUnwrap(completion.panel?.contentView)
        XCTAssertEqual(list.accessibilityLabel(), "Markdown suggestions")
        XCTAssertTrue(window.firstResponder === view)
        XCTAssertLessThanOrEqual(list.frame.width, 280)
        view.doCommand(by: #selector(NSResponder.moveUp(_:)))
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        view.doCommand(by: #selector(NSResponder.moveDown(_:)))
        view.doCommand(by: #selector(NSResponder.insertTab(_:)))
        let result = original + "ther]]"
        XCTAssertEqual(Array(view.string.utf8), Array(result.utf8))
        XCTAssertNil(completion.panel)
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(Array(view.string.utf8), Array(original.utf8))
        XCTAssertFalse(undo.canUndo)
        undo.redo()
        XCTAssertEqual(Array(view.string.utf8), Array(result.utf8))
        XCTAssertNil(completion.panel)
    }

    func testEscapeStaysInDraftAndReturnRequiresMatch() async {
        host()
        defer { cleanup() }
        var cancelled = false
        view.onCancelDraft = { cancelled = true }
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.cancelOperation(nil)
        XCTAssertFalse(cancelled)
        completion.changed(original)
        await completion.request?.value
        XCTAssertNil(completion.panel)
        view.cancelOperation(nil)
        XCTAssertTrue(cancelled)
        load(original + "n")
        await completion.request?.value
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, original + "ne]]")
        load(original + "zzz")
        await completion.request?.value
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, original + "zzz\n")
    }

    func testMarkedTextAndStaleCodeResult() async {
        host()
        defer { cleanup() }
        let earlier = completion.request
        load("# One\n\n```\n[[#O")
        await earlier?.value
        await completion.request?.value
        XCTAssertNil(completion.panel)
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(view.hasMarkedText())
        XCTAssertFalse(completion.handle(#selector(NSResponder.insertTab(_:))))
        completion.changed(view.string)
        XCTAssertNil(completion.panel)
        XCTAssertNil(completion.request)
        view.unmarkText()
    }

    func testNativeTypingThroughCoordinator() async throws {
        host()
        defer { cleanup() }
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let bridge = EditorTextViewBridge(text: .constant(original), selection: .constant(.init()), documentID: "test", themeSnapshot: theme)
        let coordinator = bridge.makeCoordinator()
        coordinator.textView = view
        coordinator.undoController.observeTextStorage(of: view)
        coordinator.undoController.recordSynchronizedText(original)
        view.delegate = coordinator
        defer { view.delegate = nil }
        view.insertText("n", replacementRange: view.selectedRange())
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        view.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(view.string, original + "ne]]")
        XCTAssertNil(completion.panel)
        let undo = try XCTUnwrap(view.undoManager)
        undo.undo()
        XCTAssertEqual(view.string, original + "n")
        XCTAssertNil(completion.request)
        undo.redo()
        XCTAssertEqual(view.string, original + "ne]]")
        XCTAssertNil(completion.request)
    }

    func testMouseAndFocusLoss() async throws {
        host()
        defer { cleanup() }
        await completion.request?.value
        let row = try XCTUnwrap(completion.panel?.contentView?.subviews.first as? NSButton)
        XCTAssertEqual(row.accessibilityLabel(), "One")
        row.performClick(nil)
        XCTAssertEqual(view.string, original + "ne]]")
        load(original)
        await completion.request?.value
        XCTAssertNotNil(completion.panel)
        window.makeFirstResponder(nil)
        XCTAssertNil(completion.panel)
    }
}

extension EditorCompletionTests {
    func testLibraryScopeExclusionsCloudAndIndexedHeadings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Synthetic", rootPath: root.path, exclusions: ["Hidden"])
        let database = root.appendingPathComponent("index.sqlite")
        let index = try SearchIndex(databaseURL: database)
        let search = SearchIndexCoordinator(databaseURL: database, initialIndex: index)
        var items: [DocumentItem] = []
        for (path, tag) in [("Note.md", "travel/japan"), ("Hidden/Secret.md", "excluded"),
                            ("Cloud.md", "placeholder"), ("Elsewhere.md", "other")] {
            let id = DocumentID(libraryID: tag == "other" ? UUID() : library.id, relativePath: path)
            let item = DocumentItem(id: id, title: path, fileName: (path as NSString).lastPathComponent,
                                    relativePath: path, directoryPath: (path as NSString).deletingLastPathComponent,
                                    format: .markdown, fileSize: 20, modifiedAt: nil, isCloudOnly: tag == "placeholder")
            if id.libraryID == library.id { items.append(item) }
            let target = LibraryRecord(id: id.libraryID, displayName: "Fixture", rootPath: root.path)
            try await index.upsert(.make(item: item, library: target, revision: "1", source: "## Tokyo\n\n#\(tag)"))
        }
        let provider = EditorCompletionProvider(.init(library: library, path: "Source.md", items: items, search: search,
                                                      revision: 1, metadataRevision: 1))
        for (input, expected) in [("[[", ["Note"]), ("[[Note#", ["Tokyo"]), ("#", ["travel", "travel/japan"]),
                                  ("[[Cloud#", []), ("[[Hidden/Secret#", []), ("[[Elsewhere#", [])] {
            let token = try XCTUnwrap(MarkdownCompletion.token(in: input as NSString, caret: input.utf16.count))
            let results = await provider.results(token, text: input)
            XCTAssertEqual(results.map(\.target), expected, input)
        }
    }
}
