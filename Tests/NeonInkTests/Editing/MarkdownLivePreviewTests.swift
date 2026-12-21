import AppKit
@testable import NeonInkCore
import XCTest

@MainActor
final class MarkdownLivePreviewTests: XCTestCase {
    private let theme = AppearancePreferences.default.snapshot(for: .light)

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
            let style = try XCTUnwrap(display.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertGreaterThan(style.headIndent, 0)
        }
        for other in ["- [x](url)", "- [link](url)", "- [x]invalid", "`- [ ] code`", "**bold**"] {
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
