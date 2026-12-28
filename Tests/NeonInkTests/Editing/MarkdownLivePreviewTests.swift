import AppKit
import CoreServices
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class MarkdownLivePreviewTests: XCTestCase {
    private let theme = AppearancePreferences.default.snapshot(for: .light)

    func testNestedModelLinkAndIndentedExampleUseTheSameContextAsLiveMarkup() throws {
        let root = FileManager.default.temporaryDirectory
        let library = LibraryRecord(displayName: "Trip", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Trips/Iceland.md")
        let wiki = WikiLibrary(library: library, source: id)
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent(id.relativePath), libraryRoot: root, wiki: wiki)
        let text = "- Camera\n    - 🌌 [Model](lens.stl)\n\nOutside the list.\n\n    - [Example](sample.stl)\n"
        let source = text as NSString
        let view = NSTextView(usingTextLayoutManager: true)
        view.string = text
        let preview = MarkdownLivePreview(document: document, theme: theme)
        preview.attach(to: view)
        defer { preview.detach() }

        view.setSelectedRange(NSRange(location: source.range(of: "Model").location, length: 0))
        let model = try XCTUnwrap(preview.selectedModel)
        XCTAssertEqual(model.href, "lens.stl")
        XCTAssertEqual(model.range, source.range(of: "[Model](lens.stl)"))

        view.setSelectedRange(NSRange(location: source.range(of: "Example").location, length: 0))
        XCTAssertNil(preview.selectedModel)
        XCTAssertEqual(view.string, text)
    }

    func testMarkupKeepsOffsetsAcrossHiddenUnicodeDestinationsAndUsesReaderTypography() throws {
        let line = "## 🌌 **night** · [路线](地图/🗺.md) · `code` · ~~cloudy~~\n"
        let attributes = MarkdownLivePreview.bodyAttributes(for: theme)
        let storage = NSTextStorage(string: line, attributes: attributes)
        let markup = LivePreviewMarkup(theme: theme)
        let range = NSRange(location: 0, length: storage.length)
        let hidden = try XCTUnwrap(markup.paragraph(line, range: range, storage: storage, reveal: false)?.attributedString)
        let revealed = try XCTUnwrap(markup.paragraph(line, range: range, storage: storage, reveal: true)?.attributedString)
        XCTAssertEqual(hidden.length, storage.length)
        XCTAssertEqual(revealed.string, line)
        XCTAssertEqual(storage.string, line)
        XCTAssertFalse(hidden.string.contains("#"))
        XCTAssertFalse(hidden.string.contains(".md"))
        XCTAssertFalse(hidden.string.contains("**"))
        XCTAssertFalse(hidden.string.contains("~~"))
        for word in ["🌌", "night", "路线", "code", "cloudy"] {
            XCTAssertEqual((hidden.string as NSString).range(of: word), (line as NSString).range(of: word))
        }
        let label = (line as NSString).range(of: "路线")
        XCTAssertEqual(markup.link(in: line, at: label.location), "地图/🗺.md")
        XCTAssertNil(markup.link(in: line, at: 0))
        let heading = try XCTUnwrap(hidden.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertGreaterThan(heading.pointSize, theme.typography.fontSize)
        let word = (line as NSString).range(of: "night")
        let bold = try XCTUnwrap(hidden.attribute(.font, at: word.location, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(heading.pointSize, bold.pointSize)
        let code = (line as NSString).range(of: "code").location
        XCTAssertEqual(hidden.attribute(.backgroundColor, at: code, effectiveRange: nil) as? NSColor,
                       theme.colors.inlineCodeBackground.nsColor)
        XCTAssertNil(storage.attribute(.backgroundColor, at: code, effectiveRange: nil))
    }

    func testLiteralMarkersAndNestedInlineMarkupMatchCommonMark() {
        let markup = LivePreviewMarkup(theme: theme)
        func displayed(_ line: String) -> String {
            let storage = NSTextStorage(string: line, attributes: MarkdownLivePreview.bodyAttributes(for: theme))
            let value = markup.paragraph(line, range: NSRange(location: 0, length: storage.length),
                                         storage: storage, reveal: false)?.attributedString.string ?? line
            XCTAssertEqual(value.utf16.count, storage.length)
            XCTAssertEqual(storage.string, line)
            return value.replacingOccurrences(of: "\u{2060}", with: "")
        }
        for line in ["Delete *.txt and *.md files", "2 * 3 * 4", "    cp *.txt *.bak", "a ~~ b ~~ c", "* * *", "- - -", "#\n"] {
            XCTAssertEqual(displayed(line), line)
        }
        XCTAssertEqual(displayed("***both***"), "both")
        XCTAssertEqual(displayed("**bold *nested* tail**"), "bold nested tail")
        XCTAssertEqual(displayed("Use ``a ` b``"), "Use a ` b")
        XCTAssertEqual(displayed("🌊 [**notes**](<file name.md> \"title\")"), "🌊 notes")
    }

    func testCommandClickUsesParsedDestinationsAtUTF16Offsets() {
        let markup = LivePreviewMarkup(theme: theme)
        for (source, target) in [
            ("🌊 [label](a.md \"Title\")", "a.md"),
            ("[label](<my file.md>)", "my file.md"),
            ("See [label](https://example.org/Foo_(bar))", "https://example.org/Foo_(bar)"),
            ("[**label**](docs/note.md#heading)", "docs/note.md#heading")
        ] {
            let at = (source as NSString).range(of: "label").location
            XCTAssertEqual(markup.link(in: source, at: at), target)
            XCTAssertNil(markup.link(in: source, at: source.utf16.count - 2))
        }
        for source in ["![label](image.png)", "`[label](url)`", "    [label](url)", "[label](unbalanced("] {
            XCTAssertNil(markup.link(in: source, at: (source as NSString).range(of: "label").location))
        }
    }

    func testHeadingFenceBoundaries() {
        for source in ["```foo``` is inline", "   ```info`", "    ```swift", "\t~~~",
                       "```\n    ```\n# Hidden\n```", "~~~\n\t~~~\n# Hidden\n~~~",
                       "10. Run\n\n    ```sh\n    # Hidden\n    ```",
                       "- Run\n\n    ```sh\n  # Hidden\n  ```",
                       "1. Run\n\n\t```sh\n\techo\n   ```",
                       "- Run\n\n\t```sh\n  # Hidden\n\t```",
                       "-\tRun\n\n  ```sh\n# Hidden\n  ```",
                       "* * *\n\n  ```sh\n# Hidden\n  ```",
                       "- Run\n\n  ```sh\n  # Hidden"] {
            let headings = SourceHeadingExtractor.extractMarkdownHeadings(from: source + "\n# Next")
            XCTAssertEqual(headings.map(\.title), ["Next"], source)
        }
    }

    func testImageMonitorMatchesEncodedDelimitersBeforeFirstLoad() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var invalidated: Set<String> = []
        let monitor = LivePreviewImageMonitor(document: root.appendingPathComponent("Note.md"), root: root) { _, lines in
            invalidated.formUnion(lines)
        }
        for href in ["#assets/diagram.png", "?assets/diagram.png"] {
            await monitor.observe(href, line: href)
        }
        let watching = await monitor.isWatching
        XCTAssertFalse(watching)
        for (href, name) in [("Chart%231.png?size=2", "Chart#1.png"), ("img%3F.png#view", "img?.png")] {
            await monitor.observe(href, line: href)
            let url = root.appendingPathComponent(name)
            try Data().write(to: url)
            await monitor.changed([RawFileSystemEvent(path: url.path, flags: UInt32(kFSEventStreamEventFlagItemIsFile))])
            XCTAssertTrue(invalidated.contains(href))
        }
    }

    func testContainerFencesKeepCodeLiteralAndReleaseFollowingBlocks() throws {
        for prefix in ["- Run\n\n  ```sh\n  **literal**", "- ```sh\n  **literal**\n  ```", "10. ~~~sh\n    **literal**\n    ~~~",
                       "10. Run\n\n    ```sh\n    **literal**\n    ```", "> ```sh\n> **literal**\n> ```",
                       "- ```sh\n  **literal**", "> - ~~~js\n>   **literal**\n>   ~~~"] {
            let root = FileManager.default.temporaryDirectory
            let document = LivePreviewDocument(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root)
            let view = NSTextView(usingTextLayoutManager: true)
            view.string = prefix + "\n\n# Next\n\n- [ ] Real\n\n| A | B |\n|---|---|\n| a | b |\n"
            let preview = MarkdownLivePreview(document: document, theme: theme)
            preview.attach(to: view)
            defer { preview.detach() }
            let content = try XCTUnwrap(view.textContentStorage)
            let source = view.string as NSString
            func display(_ needle: String) -> String {
                let line = source.paragraphRange(for: source.range(of: needle))
                return preview.textContentStorage(content, textParagraphWith: line)?.attributedString.string
                    ?? source.substring(with: line)
            }
            XCTAssertTrue(display("literal").contains("**literal**"), prefix)
            XCTAssertFalse(display("Next").contains("#"), prefix)
            XCTAssertTrue(display("Real").hasPrefix("☐"), prefix)
            XCTAssertTrue(display("| A").hasPrefix("\u{fffc}"), prefix)
            XCTAssertEqual(SourceHeadingExtractor.extractMarkdownHeadings(from: view.string).last?.title, "Next", prefix)
        }
    }

    func testEditingListMarkerChangesScopeOfContinuationFence() {
        let root = FileManager.default.temporaryDirectory
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root)
        let view = NSTextView(usingTextLayoutManager: true)
        view.string = "- Run\n\n  ```sh\n  # Hidden\n# Next\n- [ ] Real"
        let preview = MarkdownLivePreview(document: document, theme: theme)
        preview.attach(to: view)
        defer { preview.detach() }
        func selectTask() {
            view.setSelectedRange(NSRange(location: (view.string as NSString).range(of: "Real").location, length: 0))
        }
        selectTask()
        XCTAssertTrue(preview.canToggleTaskAtSelection)
        view.insertText("A", replacementRange: NSRange(location: 0, length: 1))
        selectTask()
        XCTAssertFalse(preview.canToggleTaskAtSelection)
        view.insertText("-", replacementRange: NSRange(location: 0, length: 1))
        selectTask()
        XCTAssertTrue(preview.toggleTaskAtSelection())
        XCTAssertTrue(view.string.hasSuffix("- [x] Real"))
    }

    func testTaskMarkerRefreshAtEOF() throws {
        let root = FileManager.default.temporaryDirectory
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root)
        for source in ["- [ ] item", "- [ ] item\n"] {
            let view = NSTextView(usingTextLayoutManager: true)
            view.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
            view.string = source
            let preview = MarkdownLivePreview(document: document, theme: theme)
            preview.attach(to: view)
            defer { preview.detach() }
            let manager = try XCTUnwrap(view.textLayoutManager)
            func display(at offset: Int) throws -> String {
                view.setSelectedRange(NSRange(location: offset, length: 0))
                preview.selectionDidChange()
                manager.ensureLayout(for: manager.documentRange)
                let paragraph = try XCTUnwrap(manager.textLayoutFragment(for: manager.documentRange.location)?.textElement as? NSTextParagraph)
                return paragraph.attributedString.string
            }
            XCTAssertTrue(try display(at: 3).hasPrefix("- [ ]"))
            XCTAssertTrue(try display(at: source.utf16.count).hasPrefix("☐"))
            XCTAssertTrue(try display(at: 3).hasPrefix("- [ ]"))
        }
    }

    func testCombiningMarkAfterListIndentPreservesLinkOffsets() throws {
        let line = "  \u{0301}[X](a.md)"
        let markup = LivePreviewMarkup(theme: theme)
        let storage = NSTextStorage(string: line)
        XCTAssertEqual(markup.link(in: line, at: 4, context: .text(parents: 1)), "a.md")
        let paragraph = try XCTUnwrap(markup.paragraph(line, range: NSRange(location: 0, length: storage.length),
                                                       storage: storage, reveal: false, context: .text(parents: 1)))
        let text = paragraph.attributedString.string as NSString
        XCTAssertEqual(text.range(of: "X").location, 4)
        XCTAssertEqual(text.range(of: "[").location, NSNotFound)
    }

    func testRestorePartiallyScrolledFirstLine() throws {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let view = NSTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 400, height: 2000)
        view.textContainerInset = NSSize(width: 10, height: 28)
        view.string = String(repeating: "First line\n", count: 80)
        scroll.documentView = view
        scroll.layoutSubtreeIfNeeded()
        let manager = try XCTUnwrap(view.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        view.scroll(NSPoint(x: 0, y: 10))
        let anchor = try XCTUnwrap(MarkdownViewport.capture(in: view))
        XCTAssertEqual(anchor.offset, 0)
        XCTAssertNotEqual(anchor.y, 0)
        view.scroll(NSPoint(x: 0, y: 200))
        anchor.restore(in: view)
        XCTAssertEqual(scroll.contentView.bounds.minY, 10, accuracy: 0.5)
        MarkdownViewport(offset: 0, y: 0).restore(in: view)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)
    }

    func testJoiningTheFinalEmptyLineRevealsTheNewCaretParagraph() throws {
        let root = FileManager.default.temporaryDirectory
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root)
        let view = NSTextView(usingTextLayoutManager: true)
        view.string = "Top\n\n**bold** tail\n"
        let preview = MarkdownLivePreview(document: document, theme: theme)
        preview.attach(to: view)
        defer { preview.detach() }
        let content = try XCTUnwrap(view.textContentStorage)
        let manager = try XCTUnwrap(view.textLayoutManager)
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        preview.selectionDidChange()
        manager.ensureLayout(for: content.documentRange)
        view.deleteBackward(nil)
        preview.selectionDidChange()
        manager.ensureLayout(for: content.documentRange)
        let start = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: 5))
        let paragraph = try XCTUnwrap(manager.textLayoutFragment(for: start)?.textElement as? NSTextParagraph)
        XCTAssertEqual(paragraph.attributedString.string, "**bold** tail")
    }

    func testTasksStayClickableOnActiveLineAndCodeStaysLiteral() throws {
        let markup = LivePreviewMarkup(theme: theme)
        for line in ["- [ ] Plan", "- [] Plan", "  * [X] Plan", "+ [x] Plan"] {
            let box = try XCTUnwrap(markup.task(in: line))
            let storage = NSTextStorage(string: line)
            let display = try XCTUnwrap(markup.paragraph(line, range: NSRange(location: 0, length: storage.length),
                                                         storage: storage, reveal: true)?.attributedString)
            XCTAssertEqual(display.length, storage.length)
            XCTAssertEqual((display.string as NSString).substring(with: NSRange(location: box.marker.location, length: 1)),
                           line.lowercased().contains("[x]") ? "☑" : "☐")
            XCTAssertEqual((display.string as NSString).range(of: "Plan"), (line as NSString).range(of: "Plan"))
            let raw = markup.paragraph(line, range: NSRange(location: 0, length: storage.length),
                                       storage: storage, reveal: true, caret: box.state.location)
            XCTAssertEqual(raw?.attributedString.string, line)
            let style = try XCTUnwrap(display.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertGreaterThan(style.headIndent, 0)
        }
        for other in ["- [x](url)", "- [link](url)", "- [x]invalid", "`- [ ] code`", "    - [x] code", "**bold**"] {
            XCTAssertNil(markup.task(in: other))
        }
        let line = "`**literal** [link](url)`"
        let storage = NSTextStorage(string: line)
        let display = try XCTUnwrap(markup.paragraph(line, range: NSRange(location: 0, length: storage.length),
                                                     storage: storage, reveal: false))
        XCTAssertTrue(display.attributedString.string.contains("**literal** [link](url)"))
        XCTAssertNil(markup.link(in: line, at: (line as NSString).range(of: "link").location))
    }

    func testFencedMarkdownIsInertAndDetachingReleasesTextKitDelegates() throws {
        let root = FileManager.default.temporaryDirectory
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root)
        let view = NSTextView(usingTextLayoutManager: true)
        view.string = "```markdown\n- [ ] example **not bold**\n```\n- [ ] real"
        let preview = MarkdownLivePreview(document: document, theme: theme)
        preview.attach(to: view)
        let content = try XCTUnwrap(view.textContentStorage)
        let text = view.string as NSString
        let example = text.paragraphRange(for: text.range(of: "example"))
        let real = text.paragraphRange(for: text.range(of: "real"))
        let code = try XCTUnwrap(preview.textContentStorage(content, textParagraphWith: example))
        XCTAssertEqual(code.attributedString.string, text.substring(with: example))
        let task = try XCTUnwrap(preview.textContentStorage(content, textParagraphWith: real))
        XCTAssertTrue(task.attributedString.string.hasPrefix("☐"))
        preview.detach()
        XCTAssertNil(content.delegate)
        XCTAssertNil(view.textStorage?.delegate)
        XCTAssertEqual(view.string, text as String)
        XCTAssertNotNil(view.textLayoutManager)
    }

    func testFenceEditsRefreshPreviouslyLaidOutParagraphs() async throws {
        let root = FileManager.default.temporaryDirectory
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root)
        let view = NSTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 540, height: 640)
        view.string = "start\n\ntext\n\n- [ ] item\n\nend"
        let preview = MarkdownLivePreview(document: document, theme: theme)
        preview.attach(to: view)
        defer { preview.detach() }
        let content = try XCTUnwrap(view.textContentStorage)
        let manager = try XCTUnwrap(view.textLayoutManager)
        func displayedItem() throws -> String {
            manager.ensureLayout(for: content.documentRange)
            let offset = (view.string as NSString).range(of: "item").location
            let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: offset))
            let paragraph = try XCTUnwrap(manager.textLayoutFragment(for: location)?.textElement as? NSTextParagraph)
            return paragraph.attributedString.string
        }
        XCTAssertTrue(try displayedItem().hasPrefix("☐"))
        view.insertText("~~~", replacementRange: NSRange(location: 0, length: 5))
        await Task.yield()
        XCTAssertTrue(try displayedItem().hasPrefix("- [ ]"))
        view.insertText("start", replacementRange: NSRange(location: 0, length: 3))
        await Task.yield()
        XCTAssertTrue(try displayedItem().hasPrefix("☐"))
    }
}
