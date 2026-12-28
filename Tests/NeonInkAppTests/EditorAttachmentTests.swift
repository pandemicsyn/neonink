import AppKit
@testable import NeonInk
@testable import NeonInkCore
import NeonInkRendering
import SwiftUI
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
        XCTAssertEqual(inputs.compactMap { if case .finderFile(let value) = $0 { return URL(string: value)?.lastPathComponent }; return nil }, ["A.png", "B.stl"])
        view.paste(from: files, plain: true)
        XCTAssertTrue(view.string.hasPrefix("A\nBA.png"))
        let image = board([item(text: "\u{FFFC}", image: true)])
        defer { image.releaseGlobally() }
        XCTAssertTrue(EditorAttachmentController.accepts(image))
    }

    func testBusyLibraryReportsRetryInsteadOfPermissions() async throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let board = board([item(file: "Photo.png")])
        defer { board.releaseGlobally() }
        var warning: String?
        view.attachments = EditorAttachmentController(message: { text, isWarning in
            if isWarning { warning = text }
        }) {
            .init(copy: { _ in throw DocumentWriteError.lockTimeout(path: "library") }, current: { true })
        }
        view.attachments?.receive(board, in: view, at: 0)
        try await wait { warning != nil }
        XCTAssertEqual(warning, "The library is busy. Try adding the attachment again.")
        XCTAssertEqual(view.string, "")
    }

    func testLiveFoldDropRevealsLastParagraph() async throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.string = "# A\nlast"
        let filter = LiveFoldFilter(view)
        view.foldFilter = filter
        filter.install([.init(range: 4..<8)])
        let board = board([item(file: "A.png")])
        defer { board.releaseGlobally() }
        let markdown = "![A](A.png)"
        view.attachments = EditorAttachmentController(message: { text, warning in
            if warning { XCTFail(text) }
        }) {
            .init(copy: { _ in AttachmentResult(markdown: markdown, copies: []) }, current: { true })
        }
        view.attachments?.receive(board, in: view, at: 8)
        try await wait { view.string.contains("A.png") }
        XCTAssertTrue(filter.hidden.isEmpty)
        XCTAssertEqual(view.accessibilityValue(), "# A\nlast" + markdown)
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
            XCTAssertTrue(warning?.contains("Notes/attachments") == true)
            XCTAssertEqual(view.string, switched ? "Other note" : "")
        }
    }

    func testFinderReferencesOnPrivateBoard() async throws {
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let library = LibraryRecord(displayName: "Library", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Test.md"))
        let state = base.appendingPathComponent("state.json")
        try PersistenceStore(fileURL: state).save(AppStateSnapshot(libraries: [library]))
        try Data().write(to: root.appendingPathComponent("Test.md"))
        let writer = AttachmentWriter(context: context, stateURL: state)
        for url in [root.appendingPathComponent("Local.png"), base.appendingPathComponent("External.png")] {
            try Data([5]).write(to: url)
            let swift = try XCTUnwrap((url as NSURL).fileReferenceURL())
            let reference = try XCTUnwrap(CFURLCreateFileReferenceURL(nil, url as CFURL, nil)?.takeRetainedValue())
            let raw = CFURLGetString(reference)! as String
            XCTAssertTrue(raw.contains("/.file/id="))
            for value in [raw, swift.absoluteString] {
                let entry = NSPasteboardItem()
                entry.setString(value, forType: .fileURL)
                let pasteboard = board([entry])
                defer { pasteboard.releaseGlobally() }
                let inputs = try EditorAttachmentController.inputs(pasteboard)
                let result = try await Task.detached { try writer.insert(inputs) }.value
                if url.lastPathComponent == "Local.png" {
                    XCTAssertEqual(result.markdown, "![Local](Local.png)")
                    XCTAssertTrue(result.copies.isEmpty)
                } else {
                    XCTAssertEqual(result.markdown, "![External](attachments/External.png)")
                    XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("attachments/External.png")), Data([5]))
                }
            }
        }
    }

    func testAddressFallbackLimitsAndMissingHandler() throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let files = board([item(text: "A.png", file: "A.png")])
        defer { files.releaseGlobally() }
        view.paste(from: files)
        XCTAssertEqual(view.string, "A.png")
        view.isEditable = false
        view.paste(from: files)
        XCTAssertEqual(view.string, "A.png")
        let address = "https://example.org/picture.png"
        for value in [address, "Example", "https://example.org/other.png"] {
            let entry = item(text: value, image: true)
            entry.setString(address, forType: .URL)
            let image = board([entry])
            defer { image.releaseGlobally() }
            XCTAssertEqual(EditorAttachmentController.accepts(image), value == address)
        }
        let text = board([item(text: "internal text")])
        defer { text.releaseGlobally() }
        XCTAssertFalse(EditorAttachmentController.accepts(text))
        let images = board([item(image: true), item(image: true)])
        defer { images.releaseGlobally() }
        // Exercise the types AppKit uses to validate Edit > Paste without
        // consulting the system pasteboard.
        view.isEditable = true
        XCTAssertNil(images.availableType(from: view.readablePasteboardTypes))
        XCTAssertNotNil(files.availableType(from: view.readablePasteboardTypes))
        view.attachments = .standalone(view)
        XCTAssertNotNil(images.availableType(from: view.readablePasteboardTypes))
        var limits = AttachmentLimits.standard
        limits.items = 2
        limits.batchBytes = 2
        XCTAssertEqual(try EditorAttachmentController.inputs(images, limits: limits).count, 2)
        limits.items = 1
        XCTAssertThrowsError(try EditorAttachmentController.inputs(images, limits: limits)) { XCTAssertEqual($0 as? AttachmentFailure, .tooMany) }
        limits.items = 2
        limits.batchBytes = 1
        XCTAssertThrowsError(try EditorAttachmentController.inputs(images, limits: limits)) { XCTAssertEqual($0 as? AttachmentFailure, .tooLarge) }
        let message = EditorAttachmentController.interrupted((0..<100).map { "Notes/attachments/\($0).png" })
        XCTAssertTrue(message.contains("100 files"))
        XCTAssertTrue(message.contains("Notes/attachments"))
        XCTAssertTrue(message.hasSuffix("."))
        XCTAssertLessThan(message.count, 300)
    }

    func testOverlapDeletionUndoAndCompositionWhileCopying() async throws {
        let image = board([item(image: true)])
        defer { image.releaseGlobally() }
        enum Edit: CaseIterable { case replace, delete, undo, beforeIME, duringIME }
        for edit in Edit.allCases {
            let view = MarkdownSourceTextView.makeTextKit2Editor()
            let undo = UndoManager()
            view.fallbackUndoManager = undo
            view.string = "ABCD"
            var warning: String?
            view.attachments = EditorAttachmentController(message: { text, failed in
                if failed { warning = text }
            }) {
                .init(copy: { _ in AttachmentResult(markdown: "![X](X.png)", copies: []) }, current: { true })
            }
            view.setSelectedRange(NSRange(location: 1, length: 0))
            if edit == .undo { XCTAssertTrue(view.insertPlainLFText("123")) }
            if edit == .beforeIME { view.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0), replacementRange: view.selectedRange()) }
            if edit == .replace { view.setSelectedRange(NSRange(location: 1, length: 2)) }
            if edit == .delete || edit == .undo {
                view.attachments?.receive(image, in: view, at: 2)
            } else {
                view.paste(from: image)
            }
            switch edit {
            case .replace:
                view.setSelectedRange(NSRange(location: 2, length: 0))
                XCTAssertTrue(view.insertPlainLFText("typed"))
            case .delete:
                view.setSelectedRange(NSRange(location: 1, length: 2))
                XCTAssertTrue(view.insertPlainLFText(""))
            case .undo: undo.undo()
            case .beforeIME:
                XCTAssertFalse(view.hasMarkedText())
                try await wait { view.string.contains("![X]") }
                XCTAssertTrue(view.string.contains("字"))
                continue
            case .duringIME:
                view.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0), replacementRange: view.selectedRange())
            }
            let expected = view.string
            try await wait { warning != nil }
            XCTAssertEqual(view.string, expected)
            if edit == .duringIME { XCTAssertTrue(view.hasMarkedText()) }
            if edit == .undo { XCTAssertEqual(expected, "ABCD") }
        }
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }
}

@MainActor
final class AttachmentDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard: NSPasteboard
    init(_ board: NSPasteboard) { draggingPasteboard = board }
    weak var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = .copy
    var draggingLocation: NSPoint = .zero
    var draggedImageLocation: NSPoint { .zero }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any?
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override nonisolated func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
    func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
}

extension EditorAttachmentTests {
    func testDropHooksAndInternalText() async throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        let pasteboard = board([item(file: "test.png")])
        defer { pasteboard.releaseGlobally() }
        let drag = AttachmentDrag(pasteboard)
        view.attachments = EditorAttachmentController(message: { text, warning in
            if warning { XCTFail(text) }
        }) {
            .init(copy: { _ in AttachmentResult(markdown: "![test](test.png)", copies: []) }, current: { true })
        }
        XCTAssertEqual(view.dragOperation(for: drag, type: .fileURL), .copy)
        XCTAssertTrue(view.performDragOperation(drag))
        try await wait { view.string == "![test](test.png)" }
        let text = board([item(text: "text")])
        defer { text.releaseGlobally() }
        let internalDrag = AttachmentDrag(text)
        internalDrag.draggingSource = view
        internalDrag.draggingSourceOperationMask = .move
        XCTAssertFalse(EditorAttachmentController.accepts(internalDrag.draggingPasteboard))
        XCTAssertNotEqual(view.dragOperation(for: internalDrag, type: .string), .copy)
    }

    func testInternalTextDragsKeepTheNativeOperation() throws {
        let pasteboard = board([item(text: "this")])
        defer { pasteboard.releaseGlobally() }
        func operation(in view: NSTextView) -> NSDragOperation {
            let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = view
            defer {
                window.contentView = nil
                window.close()
            }
            view.string = "Move this word to the end"
            view.setSelectedRange(NSRange(location: 5, length: 4))
            XCTAssertTrue(window.makeFirstResponder(view))
            view.layoutSubtreeIfNeeded()
            let drag = AttachmentDrag(pasteboard)
            drag.draggingDestinationWindow = window
            drag.draggingSource = view
            drag.draggingSourceOperationMask = [.move, .copy]
            drag.draggingLocation = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            return view.dragOperation(for: drag, type: .string)
        }
        let editor = MarkdownSourceTextView.makeTextKit2Editor()
        editor.attachments = EditorAttachmentController(message: { text, warning in if warning { XCTFail(text) } }) {
            .init(copy: { _ in AttachmentResult(markdown: "", copies: []) }, current: { true })
        }
        let plain = NSTextView(usingTextLayoutManager: true)
        plain.isRichText = false
        let native = operation(in: plain)
        XCTAssertEqual(operation(in: editor), native)
        try XCTSkipIf(native.isEmpty, "AppKit refused this simulated move, so only a real drag can check it.")
    }

    /// Follow AppKit's path: find the registered destination under the pointer,
    /// then negotiate, prepare, perform and conclude with window coordinates.
    func testMountedEditorsNegotiateDropsAtThePointer() async throws {
        let text = (0..<80).map { "Line \($0) for the drop 🌱 test" }.joined(separator: "\n")
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let folder = URL(fileURLWithPath: "/private/tmp/neonink-drop")
        let preview = LivePreviewDocument(fileURL: folder.appendingPathComponent("Note.md"), libraryRoot: folder)
        for live in [false, true] {
            for (line, image, folded) in [(0, false, false), (2, true, false), (60, false, false), (60, false, true)] {
                if folded && !live { continue }
                var value = text
                let host = NSHostingView(rootView: EditorTextViewBridge(
                    text: Binding(get: { value }, set: { value = $0 }), selection: .constant(.init()),
                    documentID: "drop", themeSnapshot: theme, previewDocument: live ? preview : nil
                ))
                let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 640, height: 400), styleMask: [.titled],
                                      backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer { window.close() }
                host.layoutSubtreeIfNeeded()
                let view = try XCTUnwrap(descendant(of: host))
                view.attachments = EditorAttachmentController(message: { text, warning in if warning { XCTFail(text) } }) {
                    .init(copy: { _ in AttachmentResult(markdown: "![A](A.png)", copies: []) }, current: { true })
                }
                if line == 60 {
                    view.enclosingScrollView?.autohidesScrollers = false
                    if folded {
                        let lower = (text as NSString).range(of: "Line 4 for").location
                        let upper = (text as NSString).range(of: "Line 10 for").location
                        view.foldFilter = LiveFoldFilter(view)
                        view.foldFilter?.install([.init(range: lower..<upper)])
                    }
                    host.layoutSubtreeIfNeeded()
                }
                let offset = (text as NSString).range(of: "Line \(line) for").location + 9
                view.scrollRangeToVisible(NSRange(location: offset, length: 1))
                host.layoutSubtreeIfNeeded()
                view.setSelectedRange(NSRange(location: 0, length: 0))
                let character = window.convertFromScreen(view.firstRect(forCharacterRange: NSRange(location: offset, length: 1), actualRange: nil))
                let point = NSPoint(x: character.minX + 1, y: character.midY)
                XCTAssertEqual(view.characterIndexForInsertion(at: view.convert(point, from: nil)), offset)
                if line == 60 {
                    let anchor = try XCTUnwrap(MarkdownViewport.capture(in: view))
                    XCTAssertGreaterThan(anchor.offset, 0)
                    view.scroll(.zero)
                    anchor.restore(in: view)
                    XCTAssertEqual(MarkdownViewport.capture(in: view)?.offset, anchor.offset)
                    XCTAssertEqual(view.characterIndexForInsertion(at: view.convert(point, from: nil)), offset)
                }
                let pasteboard = board([image ? item(image: true) : item(file: "A.png")])
                defer { pasteboard.releaseGlobally() }
                let drag = AttachmentDrag(pasteboard)
                drag.draggingDestinationWindow = window
                drag.draggingSourceOperationMask = [.copy, .generic, .link]
                drag.draggingLocation = NSPoint(x: point.x, y: point.y + 20)

                var target = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
                while let candidate = target, pasteboard.availableType(from: candidate.registeredDraggedTypes) == nil { target = candidate.superview }
                let destination = try XCTUnwrap(target)
                XCTAssertTrue(destination === view, "Found \(destination)")
                XCTAssertEqual(destination.draggingEntered(drag), .copy)
                drag.draggingLocation = point
                XCTAssertEqual(destination.draggingUpdated(drag), .copy)
                XCTAssertEqual(view.string, text)
                XCTAssertTrue(destination.prepareForDragOperation(drag))
                XCTAssertTrue(destination.performDragOperation(drag))
                destination.concludeDragOperation(drag)
                destination.draggingEnded(drag)
                let expected = (text as NSString).replacingCharacters(in: NSRange(location: offset, length: 0), with: "![A](A.png)")
                try await wait { view.string != text && value != text }
                XCTAssertEqual(view.string, expected, "live \(live), line \(line)")
                XCTAssertEqual(value, expected, "live \(live), line \(line)")

                view.isEditable = false
                XCTAssertTrue(view.registeredDraggedTypes.isEmpty)
                XCTAssertEqual(destination.draggingEntered(drag), [])
                destination.draggingExited(drag)
            }
        }
    }

    private func descendant(of view: NSView) -> MarkdownSourceTextView? {
        view as? MarkdownSourceTextView ?? view.subviews.lazy.compactMap { self.descendant(of: $0) }.first
    }
}
