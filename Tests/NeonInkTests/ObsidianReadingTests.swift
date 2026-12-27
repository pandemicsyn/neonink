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
        XCTAssertEqual(try read(), "one\ntwo ")
        let strict = #"{"strictLineBreaks":true}"#
        for value in ["invalid", "{}", #"{"strictLineBreaks":false}"#, #"{"strictLineBreaks":1}"#, strict + String(repeating: " ", count: 65536)] {
            try Data(value.utf8).write(to: fixture.config)
            XCTAssertEqual(try read(), "one\ntwo ")
        }
        try Data(strict.utf8).write(to: fixture.config)
        XCTAssertEqual(try read(), "one two ")
        let provider = ICloudDrive(metadata: { url in
            url.lastPathComponent == "app.json" ? ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) : ICloudMetadata(isUbiquitous: false, availability: .local)
        }, startDownload: { _ in XCTFail("Unexpected download") })
        try ICloudDrive.$current.withValue(provider) { XCTAssertEqual(try read(), "one\ntwo ") }
        let other = fixture.root.appendingPathComponent("other")
        try FileManager.default.moveItem(at: fixture.config, to: other)
        try FileManager.default.createSymbolicLink(at: fixture.config, withDestinationURL: other)
        XCTAssertEqual(try read(), "one\ntwo ")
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
                       "%%visible%%\nabc\nxyz\ndef <br> <br> <br id=\"x\">")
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
        let range = text.range(of: "First\nlast")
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
        XCTAssertEqual(ast.children.first?.range?.lowerBound.line, 9)
        let paragraph = try XCTUnwrap(ast.children.dropFirst().first)
        let link = try XCTUnwrap(paragraph.children.compactMap { $0 as? LinkNode }.first)
        XCTAssertEqual(link.range?.lowerBound.column, "🌃%%隠す%%".utf8.count + 1)
        XCTAssertEqual(link.range?.lowerBound.line, 10)
        let rendered = await MarkdownDocumentRenderer.render(document: ast, outline: loaded.outline, snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 600)
        let text = rendered.attributedString.string
        for expected in ["North\nStar", "🌃Route #sky\nsecond", "left\nright", "up\ndown", "east\u{2028}west", "<br> %%literal%%", "and <br>", "TABLE <br> %%plugin%%"] {
            XCTAssertTrue(text.contains(expected), "\(expected) missing from \(text.debugDescription)")
        }
        for hidden in ["Secret", "Hidden", "private", "secret", "隠す"] { XCTAssertFalse(text.contains(hidden)) }
    }
}
