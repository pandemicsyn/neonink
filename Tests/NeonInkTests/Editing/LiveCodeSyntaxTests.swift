import AppKit
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class LiveCodeSyntaxTests: XCTestCase {
    private let theme = AppearancePreferences.default.snapshot(for: .dark)

    func testTypeScriptColorsStayInTheDisplayAndFollowLanguageEdits() throws {
        let root = FileManager.default.temporaryDirectory
        let preview = MarkdownLivePreview(document: .init(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root), theme: theme)
        let view = NSTextView(usingTextLayoutManager: true)
        view.string = "~~~TypeScript title\nconst key = '🌌 // sessions' + 42 // return true\n~~~\n"
        preview.attach(to: view)
        defer { preview.detach() }
        let content = try XCTUnwrap(view.textContentStorage)
        let storage = try XCTUnwrap(view.textStorage)
        let original = NSAttributedString(attributedString: storage)
        func color(_ token: String) throws -> NSColor {
            let text = storage.mutableString
            let offset = text.range(of: token).location
            let range = text.paragraphRange(for: NSRange(location: offset, length: 0))
            let display = try XCTUnwrap(preview.textContentStorage(content, textParagraphWith: range)?.attributedString)
            XCTAssertEqual(display.string, text.substring(with: range))
            return try XCTUnwrap(display.attribute(.foregroundColor, at: offset - range.location, effectiveRange: nil) as? NSColor)
        }
        let palette = MarkdownDocumentRenderer.syntaxColors(for: theme.colors, useExtendedPalette: theme.useExtendedPalette)
        XCTAssertEqual(try color("TypeScript"), theme.colors.codeText.nsColor)
        XCTAssertEqual(try color("const"), palette.keyword)
        XCTAssertEqual(try color("sessions"), palette.string)
        XCTAssertEqual(try color("42"), palette.number)
        XCTAssertEqual(try color("return"), palette.comment)
        XCTAssertEqual(try color("~~~\n"), theme.colors.codeText.nsColor)
        XCTAssertEqual(storage, original)
        storage.replaceCharacters(in: storage.mutableString.range(of: "TypeScript"), with: "plaintext")
        XCTAssertEqual(try color("const"), theme.colors.codeText.nsColor)
        storage.replaceCharacters(in: storage.mutableString.range(of: "plaintext"), with: "ts")
        XCTAssertEqual(try color("const"), palette.keyword)
    }

    func testNestedAndUnfinishedFencesAndLongLines() {
        let root = FileManager.default.temporaryDirectory
        let media = LivePreviewMedia(document: root.appendingPathComponent("test.md"), libraryRoot: root, theme: .lightDefault)
        let source = "> ```py\n> def example():\n> ```\n\n```swift\nlet value = 1" as NSString
        media.index(source)
        XCTAssertEqual(media.codeLanguage(at: source.range(of: "def").location), "py")
        XCTAssertEqual(media.codeLanguage(at: source.range(of: "let").location), "swift")
        let storage = NSTextStorage(string: "let " + String(repeating: "1", count: 4096))
        let paragraph = LivePreviewMarkup(theme: theme).codeParagraph(storage: storage, range: NSRange(location: 0, length: storage.length), language: "swift")
        XCTAssertEqual(paragraph.attributedString.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, theme.colors.codeText.nsColor)
    }
}
