import AppKit
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class LivePreviewListTests: XCTestCase {
    private let theme = AppearancePreferences.default.snapshot(for: .light)

    @MainActor private struct Editor {
        let view: NSTextView
        let preview: MarkdownLivePreview
        let content: NSTextContentStorage
        let layout: NSTextLayoutManager

        func line(_ needle: String) throws -> NSAttributedString {
            let offset = (view.string as NSString).range(of: needle).location
            let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: offset))
            layout.ensureLayout(for: content.documentRange)
            return try XCTUnwrap((layout.textLayoutFragment(for: location)?.textElement as? NSTextParagraph)?.attributedString)
        }

        /// Where the needle is drawn, from the leading edge of the text.
        func x(_ needle: String) throws -> CGFloat {
            let range = (view.string as NSString).range(of: needle)
            layout.ensureLayout(for: content.documentRange)
            let start = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: range.location))
            var x: CGFloat?
            layout.enumerateTextSegments(in: NSTextRange(location: start), type: .standard) { _, rect, _, _ in
                x = rect.minX
                return false
            }
            return try XCTUnwrap(x)
        }
    }

    private func withEditor(_ source: String, check: @MainActor (Editor) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
        let view = NSTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 540, height: 640)
        view.string = source
        view.textStorage?.setAttributes(MarkdownLivePreview.bodyAttributes(for: theme), range: NSRange(location: 0, length: source.utf16.count))
        let preview = MarkdownLivePreview(document: .init(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root), theme: theme)
        preview.attach(to: view)
        defer { preview.detach() }
        try await check(Editor(view: view, preview: preview, content: XCTUnwrap(view.textContentStorage), layout: XCTUnwrap(view.textLayoutManager)))
    }

    private func isCode(_ line: NSAttributedString, _ needle: String) -> Bool {
        let at = (line.string as NSString).range(of: needle).location
        guard at != NSNotFound, let font = line.attribute(.font, at: at, effectiveRange: nil) as? NSFont else { return false }
        return font.isFixedPitch
    }

    func testTwoSpacesFourSpacesAndTabsShareOneStep() async throws {
        let step = theme.typography.fontSize
        for indent in ["  ", "    ", "\t"] {
            for gap in ["\n", "\n\n"] {
                let source = ["- parent", indent + "- child **bold**", indent + indent + "- [ ] grandchild", "- sibling"].joined(separator: gap) + "\n\nafter\n"
                try await withEditor(source) { editor in
                    let child = try editor.line("child"), task = try editor.line("grandchild")
                    XCTAssertFalse(isCode(child, "child"), source)
                    XCTAssertFalse(isCode(task, "grandchild"), source)
                    XCTAssertTrue(child.string.contains("•"), source)
                    XCTAssertFalse(child.string.contains("**"), source)
                    XCTAssertTrue(task.string.contains("☐"), source)
                    XCTAssertEqual(child.length, (indent + "- child **bold**\n").utf16.count)
                    let parent = try editor.x("parent")
                    XCTAssertEqual(try editor.x("child") - parent, step, accuracy: 1.5, "\(source.debugDescription)")
                    XCTAssertEqual(try editor.x("sibling"), parent, accuracy: 0.5)
                    XCTAssertGreaterThan(try editor.x("grandchild"), try editor.x("child") + step - 1)
                    XCTAssertEqual(editor.view.string, source)
                }
            }
        }
    }

    func testContinuedTextLinesUpWithItsItem() async throws {
        try await withEditor("- parent\n    - child\n\n        more words\n\n        - deep\n") { editor in
            XCTAssertFalse(isCode(try editor.line("more"), "more"))
            XCTAssertEqual(try editor.x("more"), try editor.x("child"), accuracy: 1.5)
        }
    }

    func testRealIndentedCodeStaysCode() async throws {
        for source in ["Before\n\n    let code = 1\n\nafter", "- item\n\n      let code = 1\n\n- next", "1. item\n\n       let code = 1\n",
                       "- item\n    - child\n\n          let code = 1\n", "Before\n\n\tlet code = 1\n"] {
            try await withEditor(source) { editor in
                let line = try editor.line("let code")
                XCTAssertTrue(isCode(line, "let code"), source)
            }
        }
        // Literal list syntax inside code isn’t a list.
        try await withEditor("Before\n\n    - [ ] literal\n") { editor in
            XCTAssertTrue(try editor.line("literal").string.hasPrefix("    - [ ]"))
        }
    }

    func testMarkersKeepTheLineInPlaceWhenRevealed() throws {
        let markup = LivePreviewMarkup(theme: theme)
        for line in ["    - child", "  - child", "  1. child"] {
            let storage = NSTextStorage(string: line, attributes: MarkdownLivePreview.bodyAttributes(for: theme))
            let range = NSRange(location: 0, length: storage.length)
            for reveal in [false, true] {
                let text = try XCTUnwrap(markup.paragraph(line, range: range, storage: storage, reveal: reveal, context: .item(parents: 1))?.attributedString)
                XCTAssertEqual(text.length, storage.length)
                let marker = (line as NSString).rangeOfCharacter(from: CharacterSet.whitespaces.inverted).location
                XCTAssertEqual(CTLineGetOffsetForStringIndex(CTLineCreateWithAttributedString(text), marker, nil), theme.typography.fontSize,
                               accuracy: 0.5)
            }
            XCTAssertEqual(storage.string, line)
        }
    }

    func testChangingTheParentRestylesItsChildrenButTypingDoesNot() async throws {
        let source = "- parent\n\n    - child\n\nend"
        try await withEditor(source) { editor in
            XCTAssertFalse(isCode(try editor.line("child"), "child"))
            let parses = editor.preview.listParseCount
            editor.view.insertText("x", replacementRange: NSRange(location: 8, length: 0))
            await Task.yield()
            XCTAssertFalse(isCode(try editor.line("child"), "child"))
            XCTAssertLessThanOrEqual(editor.preview.listParseCount - parses, 2)
            editor.view.insertText("", replacementRange: NSRange(location: 0, length: 2))
            await Task.yield()
            XCTAssertTrue(isCode(try editor.line("child"), "child"))
            editor.view.insertText("- ", replacementRange: NSRange(location: 0, length: 0))
            await Task.yield()
            XCTAssertFalse(isCode(try editor.line("child"), "child"))
        }
    }

    func testOneParseServesTheWholeListAndLargeRunsFallBack() async throws {
        let list = "- parent\n" + String(repeating: "    - child\n", count: 400)
        try await withEditor(list) { editor in
            XCTAssertFalse(isCode(try editor.line("child"), "child"))
            XCTAssertGreaterThan(editor.preview.listParseCount, 0)
            XCTAssertLessThanOrEqual(editor.preview.listParseCount, 2)
        }
        let lists = LivePreviewLists()
        let long = "- parent\n" + String(repeating: "    - child\n", count: LivePreviewLists.limit / 8) as NSString
        var cursor = 0
        var contexts: [LivePreviewLists.Context?] = []
        let clock = ContinuousClock().now
        while cursor < long.length {
            let line = long.paragraphRange(for: NSRange(location: cursor, length: 0))
            contexts.append(lists.context(at: line, in: long, isFenced: { _ in false }))
            cursor = NSMaxRange(line)
        }
        XCTAssertEqual(contexts[1], .item(parents: 1))
        XCTAssertGreaterThan(lists.parseCount, 0)
        XCTAssertLessThanOrEqual(lists.parseCount, 2)
        XCTAssertLessThan(clock.duration(to: .now), .seconds(5))
    }

    func testDeletingAcrossTheStartOfAListRestylesWhatIsLeft() async throws {
        let source = "Some words before the list.\n\n- parent\n\n    - sub\n"
        try await withEditor(source) { editor in
            XCTAssertFalse(isCode(try editor.line("sub"), "sub"))
            let end = NSMaxRange((source as NSString).range(of: "- "))
            editor.view.insertText("", replacementRange: NSRange(location: 0, length: end))
            await Task.yield()
            XCTAssertEqual(editor.view.string, "parent\n\n    - sub\n")
            XCTAssertTrue(isCode(try editor.line("sub"), "sub"))
        }
    }

    func testVeryLongListsAreSearchedOnceInEitherDirection() {
        for gap in ["\n", "\n\n"] {
            let text = "- parent" + gap + String(repeating: "    - child" + gap, count: LivePreviewLists.limit / 4) as NSString
            var lines: [NSRange] = []
            var cursor = 0
            while cursor < text.length {
                lines.append(text.paragraphRange(for: NSRange(location: cursor, length: 0)))
                cursor = NSMaxRange(lines[lines.count - 1])
            }
            let children = lines.indices.filter { LivePreviewLists.isIndented(lines[$0].location, in: text) }
            var results: [[LivePreviewLists.Context?]] = []
            for order in [lines, lines.reversed()] {
                let lists = LivePreviewLists()
                let found = order.map { lists.context(at: $0, in: text, isFenced: { _ in false }) }
                XCTAssertLessThan(lists.searchedLines, lines.count * 3, gap.debugDescription)
                XCTAssertLessThanOrEqual(lists.parseCount, 2)
                results.append(order.first?.location == 0 ? found : found.reversed())
            }
            XCTAssertEqual(try results[0][XCTUnwrap(children.first)], .item(parents: 1), gap.debugDescription)
            XCTAssertNil(try results[0][XCTUnwrap(children.last)], "A child past the limit is read alone")
            XCTAssertEqual(results[0], results[1], "Scrolling direction can’t change how a line looks")
        }
    }

    func testShortListAfterLongProseKeepsItsNesting() {
        let prose = String(repeating: "Ordinary prose.\n", count: LivePreviewLists.limit / 8)
        let text = (prose + "\n- parent\n    - child\n") as NSString
        XCTAssertGreaterThan(text.length, LivePreviewLists.limit)
        let line = text.paragraphRange(for: text.range(of: "    - child"))
        XCTAssertEqual(LivePreviewLists().context(at: line, in: text, isFenced: { _ in false }), .item(parents: 1))
    }

    func testNestedTasksToggleOnlyTheirMarker() async throws {
        let source = "- parent\n    - [ ] child\n"
        try await withEditor(source) { editor in
            editor.view.setSelectedRange((source as NSString).range(of: "child"))
            editor.preview.selectionDidChange()
            XCTAssertTrue(editor.preview.canToggleTaskAtSelection)
            XCTAssertTrue(editor.preview.toggleTaskAtSelection())
            XCTAssertEqual(editor.view.string, "- parent\n    - [x] child\n")
        }
    }
}
