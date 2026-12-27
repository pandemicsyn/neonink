import Foundation
import MarkdownKit
@testable import NeonInkCore
import NeonInkRendering
import XCTest

final class ObsidianReadingTests: XCTestCase {
    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var settings: URL { root.appendingPathComponent(".obsidian") }
        var config: URL { settings.appendingPathComponent("app.json") }
        let library: LibraryRecord

        init(vault: Bool = true) throws {
            library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            try FileManager.default.createDirectory(at: vault ? settings : root, withIntermediateDirectories: true)
        }

        func load(_ text: String) throws -> LoadedDocument {
            try Data(text.utf8).write(to: root.appendingPathComponent("Read.md"))
            return try DocumentLoader.load(documentID: DocumentID(libraryID: library.id, relativePath: "Read.md"), in: library)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    func testProjectionAndStructure() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        func read(_ source: String) throws -> DocumentNode { try XCTUnwrap(fixture.load(source).parsedDocument) }
        XCTAssertTrue(try read("%%n%%- item").children.first is ListNode)
        XCTAssertTrue(try read("%%n%%# Heading").children.first is HeaderNode)
        XCTAssertTrue(try read("%%n%%> quote").children.first is BlockQuoteNode)
        XCTAssertTrue(try read("%%c%%    text").children.first is ParagraphNode)
        XCTAssertTrue(try read("hello %%n%%_world_").children.first?.children.last is EmphasisNode)
        XCTAssertTrue(try read("_world_%%n%%").children.first?.children.first is EmphasisNode)
        XCTAssertTrue(try read("%%n%%__bold__").children.first?.children.first is StrongNode)
        XCTAssertTrue(try read("hello %%n%%#sky").children.first?.children.last is LinkNode)
        XCTAssertEqual(try read("> before\n> %%n%%\n> after").children.count, 1)
        XCTAssertEqual(try read("> before\n> %%\n> n\n> %%\n> after").children.count, 1)
        XCTAssertEqual(try read("| h |\n|---|\n| 1 |\n%%n%%\n| 2 |").children.count, 1)
        XCTAssertEqual(try read("before\n%%\nn\n%%\nafter").children.count, 2)
        let image = try read("![alt %%s%%](img.png)").children.first?.children.first as? ImageNode
        XCTAssertEqual(image?.altText, "alt ")
        let link = try read("[a](url \"tip %%s%%\")").children.first?.children.first as? LinkNode
        XCTAssertEqual(link?.title, "tip ")
        let wiki = try read("[[Page|Alias %%n%%]]").children.first?.children.first as? LinkNode
        XCTAssertEqual(wiki?.title, "[[Page|Alias ]]")
        let controls = String(decoding: Array(UInt8(0)...31), as: UTF8.self)
        XCTAssertTrue(try DocumentLoader.flattenPlainText(read(controls + "\n\na%%c%%b")).hasSuffix("ab"))
    }

    func testOpenerPrecedence() {
        let dialect = MarkdownDialect(hidesComments: true)
        for (input, expected) in [
            ("Price is $5 %%secret%% and $10.", "Price is $5  and $10."),
            ("%%cost $5%% and $6", "and $6"),
            ("%% $5 %% visible %% $10 %%", "visible"),
            ("%% note $$ %%\nImportant\n%% other $$ %%", "Important\n"),
            ("$5\\\n%%secret%%x$", "$5\\\nx$"),
            ("$a %%secret%% b$2", "$a  b$2"),
            ("a\n%%c%%\nb", "a\nb"),
            ("> before\r\n> %%🪐%%\r\n> after", "> before\r\n> after"),
            ("  %%c%%    test   %%c%%", "  test")
        ] { XCTAssertEqual(dialect.passage(in: input, atUTF16Offset: 0).text, expected, input) }
        for input in ["100%% sure\n\nimportant\n%%", "[a](https://example.com/%%1) visible [b](https://example.com/%%2)", "[l](https://example.com/%%foo%%)", "<!-- %% --> visible %%", "<a title=\"%%foo%%\">", "<https://host/%%foo%%>", "https://a/%%1 visible https://b/%%2", "<div>\n%%hello%%\n</div>", "`%%literal%%`\n|h|\n|---|", "> line\n`%%literal%%`", "|a|\n|---|\n|x\\| `%%literal%%`|"] {
            XCTAssertTrue(MarkdownReadingRanges(in: input).comments.isEmpty, input)
        }
        let runs = (1...500).map { "x" + String(repeating: "`", count: $0) }.joined()
        XCTAssertTrue(MarkdownReadingRanges(in: runs + String(repeating: "[ $ %%\n\n", count: 8000)).comments.isEmpty)
    }

    func testBreakIdentityAndSpacing() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for (line, expected) in [("*a* *b*", "a b"), ("a<br>b *\\<br>*", "a\u{2028}b <br>"), ("a<br>b<BR>c", "a\u{2028}b\u{2028}c")] {
            let ast = try XCTUnwrap(fixture.load(line + "\n|h|\n|---|").parsedDocument)
            XCTAssertEqual(DocumentLoader.flattenPlainText(try XCTUnwrap(ast.children.first)), expected)
        }
        let ast = try XCTUnwrap(fixture.load("<br>\n**bold** and [[Page]]").parsedDocument)
        XCTAssertTrue(ast.children.flatMap(\.children).contains { $0 is StrongNode })
        XCTAssertTrue(ast.children.flatMap(\.children).contains { $0 is LinkNode })
        for vault in [true, false] {
            let folder = try Fixture(vault: vault)
            defer { folder.remove() }
            let doc = try XCTUnwrap(folder.load("a  \nb\\\nc\n\nd").parsedDocument)
            XCTAssertEqual(DocumentLoader.flattenPlainText(doc), vault ? "a\u{2028}b\u{2028}cd" : "a\nb\ncd")
        }
    }

    func testProjectionRoundTripsAndIndexedTitles() throws {
        let dialect = MarkdownDialect(hardLineBreaks: true, hidesComments: true)
        let source = "%%gone%%\r\n# 🪐%%é%%星\r\n> %%\r\n> gone\r\n> %%\r\n> hello%%尾%%"
        let projection = dialect.projection(of: source)
        XCTAssertEqual(projection.text, "# 🪐星\r\n> \r\n> hello")
        let bytes = Array(source.utf8), units = Array(source.utf16)
        for (i, byte) in projection.text.utf8.enumerated() {
            XCTAssertEqual(bytes[projection.originalUTF8Offset(forVisible: i)], byte)
        }
        for (i, unit) in projection.text.utf16.enumerated() {
            let raw = projection.originalUTF16Offset(forVisible: i)
            XCTAssertEqual(units[raw], unit)
            XCTAssertEqual(projection.visibleUTF16Offset(forOriginal: raw), i)
        }
        XCTAssertEqual(projection.originalUTF16Offset(forVisible: projection.text.utf16.count), units.count)
        let fixture = try Fixture()
        defer { fixture.remove() }
        for heading in ["North<BR />Star", "Title %%note%%"] {
            let note = "# " + heading + "\n\n[Map](Map.md)"
            let loaded = try fixture.load(note)
            let indexed = MarkdownRecordExtractor.extract(source: note, fallbackTitle: "Note", recordLink: { _ in })
            let reference = try XCTUnwrap(indexed.references["Map.md"]?.first)
            XCTAssertEqual(loaded.readerSlug(indexed: try XCTUnwrap(reference.slug), title: reference.heading), loaded.outline.first?.slug)
        }
    }

    func testSettingsAndReload() throws {
        let fixture = try Fixture(vault: false)
        defer { fixture.remove() }
        let source = "one\ntwo %%literal%%"
        func read() throws -> String {
            let document = try fixture.load(source)
            XCTAssertEqual(document.sourceText, source)
            return DocumentLoader.flattenPlainText(try XCTUnwrap(document.parsedDocument))
        }
        XCTAssertEqual(try read(), "one two %%literal%%")
        try FileManager.default.createDirectory(at: fixture.settings, withIntermediateDirectories: false)
        XCTAssertEqual(try read(), "one\u{2028}two")
        let strict = #"{"strictLineBreaks":true}"#
        for value in ["invalid", "{}", #"{"strictLineBreaks":false}"#, #"{"strictLineBreaks":1}"#, strict + String(repeating: " ", count: 65536)] {
            try Data(value.utf8).write(to: fixture.config)
            XCTAssertEqual(try read(), "one\u{2028}two")
        }
        try Data(strict.utf8).write(to: fixture.config)
        XCTAssertEqual(try read(), "one two")
        let provider = ICloudDrive(metadata: { url in
            url.lastPathComponent == "app.json" ? ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) : ICloudMetadata(isUbiquitous: false, availability: .local)
        }, startDownload: { _ in XCTFail("Unexpected download") })
        try ICloudDrive.$current.withValue(provider) { XCTAssertEqual(try read(), "one\u{2028}two") }
        let other = fixture.root.appendingPathComponent("other")
        try FileManager.default.moveItem(at: fixture.config, to: other)
        try FileManager.default.createSymbolicLink(at: fixture.config, withDestinationURL: other)
        XCTAssertEqual(try read(), "one\u{2028}two")
        let moved = fixture.root.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: fixture.settings, to: moved)
        try FileManager.default.createSymbolicLink(at: fixture.settings, withDestinationURL: moved)
        XCTAssertEqual(try read(), "one two %%literal%%")
    }

    func testProtectedRanges() {
        let source = """
        🌃 %%one%%%%二%%%%%%
        `%%inline%%` and $%%formula%%$

            %%indented%%

        ~~~mermaid
        %%diagram%%
        ~~~

        $$
        %%display%%
        $$

        %%open
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let ranges = MarkdownReadingRanges(in: source)
        let bytes = Array(source.utf8)
        XCTAssertEqual(ranges.comments.map { String(decoding: bytes[$0], as: UTF8.self) }, ["%%one%%", "%%二%%", "%%%%"])
        XCTAssertEqual(ranges.code.count, 3)
        XCTAssertEqual(ranges.math.count, 2)
    }

    func testManyDelimiters() {
        let source = String(repeating: "%%%%\\%% ", count: 30000) + "%%unfinished"
        XCTAssertEqual(MarkdownReadingRanges(in: source).comments.count, 30000)
    }

    func testLiteralExamplesAndUnclosedComment() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = "A%%%%%%gone%%B\n\n`%%code%%` $%%math%%$\n\n    %%indented%%\n\n%%unclosed\n\n# Keep"
        let loaded = try fixture.load(source)
        let ast = try XCTUnwrap(loaded.parsedDocument)
        let text = DocumentLoader.flattenPlainText(ast)
        XCTAssertEqual(ast.children.compactMap { ($0 as? CodeBlockNode)?.code }, ["%%indented%%\n"])
        XCTAssertTrue(text.hasPrefix("AB"))
        for literal in ["%%code%%", "%%math%%", "%%unclosed"] { XCTAssertTrue(text.contains(literal)) }
        XCTAssertEqual(loaded.outline.map(\.title), ["Keep"])
    }

    func testCommentOnlyRevisionIsVisibleInSourceComparison() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let before = try fixture.load("%%old%%")
        let after = try fixture.load("%%new%%")
        XCTAssertTrue(before.canRenderRichMarkdown && after.canRenderRichMarkdown)
        XCTAssertTrue(before.onlyHiddenComments && after.onlyHiddenComments)
        XCTAssertNotEqual(before.contentRevision, after.contentRevision)
        XCTAssertTrue(DocumentDiffEngine.diff(prior: before.sourceText, current: after.sourceText).summary.hasChanges)
        XCTAssertTrue(try XCTUnwrap(after.parsedDocument).children.isEmpty)
    }

    func testOrdinaryMarkdownKeepsCommentsAndEscapedBreaks() throws {
        let fixture = try Fixture(vault: false)
        defer { fixture.remove() }
        let source = #"%%visible%%<BR>abc<br/>xyz<br />def \<br> `<br>` <br id="x">"#
        let loaded = try fixture.load(source)
        XCTAssertEqual(DocumentLoader.flattenPlainText(try XCTUnwrap(loaded.parsedDocument)),
                       "%%visible%%\u{2028}abc\u{2028}xyz\u{2028}def <br> <br> <br id=\"x\">")
    }

    @MainActor func testPassageAndBacklinkAcrossCommentEdit() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = "%%# Hidden\r\n\r\nsecret%%\r\n# Route\r\n\r\nFirst%%🪐%%<br>last [map](Map.md)"
        let loaded = try fixture.load(source)
        let raw = (source as NSString).range(of: "last").location
        let passage = loaded.dialect.passage(in: source, atUTF16Offset: raw)
        XCTAssertEqual(passage.offset, (passage.text as NSString).range(of: "last").location)
        XCTAssertFalse(passage.text.contains("secret"))
        let indexed = MarkdownRecordExtractor.extract(source: source, fallbackTitle: "Read", recordLink: { _ in })
        XCTAssertTrue(indexed.body.contains("secret"))
        let reference = try XCTUnwrap(indexed.references["Map.md"]?.first)
        let occurrence = BacklinkOccurrence(reference: reference, revision: loaded.contentRevision, href: "Map.md", index: 0, labels: ["map"])
        func render(_ document: LoadedDocument) async throws -> RenderedMarkdownDocument {
            await MarkdownDocumentRenderer.render(document: try XCTUnwrap(document.parsedDocument), outline: document.outline, snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 600)
        }
        let before = try await render(loaded)
        let text = before.attributedString.string as NSString
        XCTAssertEqual(before.backlinkRange(occurrence, revision: loaded.contentRevision), text.range(of: "map"))
        let range = text.range(of: "First\u{2028}last")
        let anchor = try XCTUnwrap(TextQuoteAnchor.capture(in: text as String, range: range, surface: .renderedMarkdown, revision: loaded.contentRevision))
        let updated = try fixture.load(source.replacingOccurrences(of: "🪐", with: "edited"))
        let after = try await render(updated)
        XCTAssertEqual(anchor.resolve(in: after.attributedString.string, revision: updated.contentRevision), .attached(range))
        let position = before.makeReadingAnchor(atCharacterOffset: range.location, scrollFraction: 0.5)
        XCTAssertEqual(after.resolveCharacterOffset(for: position), range.location)
    }

    @MainActor func testReadAndPositions() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let source = """
        %%

        # Secret
        - Hidden
        | a |
        |---|

        %%
        # North<BR />Star
        🌃%%隠す%%[[Map|Route]] #sky
        second

        - left%%no%%<br>right

        > [!tip] %%private%%
        > up<br/>down

        | Label |
        | --- |
        | east<Br>west %%secret%% |

        `<br> %%literal%%` and \\<br>

        ```dataview
        TABLE <br> %%plugin%%
        ```
        """.replacingOccurrences(of: "\n", with: "\r\n")
        let loaded = try fixture.load(source)
        let ast = try XCTUnwrap(loaded.parsedDocument)
        XCTAssertEqual(loaded.outline.map(\.title), ["North Star"])
        XCTAssertEqual(ast.children.first?.range?.lowerBound.line, 2)
        let paragraph = try XCTUnwrap(ast.children.dropFirst().first)
        let link = try XCTUnwrap(paragraph.children.compactMap { $0 as? LinkNode }.first)
        XCTAssertEqual(link.range?.lowerBound.column, "🌃".utf8.count + 1)
        XCTAssertEqual(link.range?.lowerBound.line, 3)
        let rendered = await MarkdownDocumentRenderer.render(document: ast, outline: loaded.outline, snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 600)
        let text = rendered.attributedString.string
        for expected in ["North\u{2028}Star", "🌃Route #sky\u{2028}second", "left\u{2028}right", "up\u{2028}down", "east\u{2028}west", "<br> %%literal%%", "and <br>", "TABLE <br> %%plugin%%"] {
            XCTAssertTrue(text.contains(expected), "\(expected) missing from \(text.debugDescription)")
        }
        for hidden in ["Secret", "Hidden", "private", "secret", "隠す"] { XCTAssertFalse(text.contains(hidden)) }
    }
}
