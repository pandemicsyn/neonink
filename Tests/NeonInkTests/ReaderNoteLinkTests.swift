import AppKit
import MarkdownKit
@testable import NeonInkCore
import NeonInkLinks
import NeonInkRendering
import XCTest

@MainActor
final class ReaderNoteLinkTests: XCTestCase {
    private func render(_ source: String) async throws -> (DocumentNode, NSAttributedString) {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Field notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Source.md")
        try source.write(to: root.appendingPathComponent(id.relativePath), atomically: true, encoding: .utf8)
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        XCTAssertEqual(loaded.sourceText, source)
        let document = try XCTUnwrap(loaded.parsedDocument)
        let rendered = await MarkdownDocumentRenderer.render(document: document, outline: loaded.outline,
                                                             snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 600)
        return (document, rendered.attributedString)
    }

    private func links(_ text: NSAttributedString) -> [String: URL] {
        var result: [String: URL] = [:]
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let value else { return }
            // AppKit also makes a plain string clickable.
            guard let url = value as? URL else { return XCTFail("Unexpected link value \(value)") }
            result[(text.string as NSString).substring(with: range)] = url
        }
        return result
    }

    func testNativeDestinationsAndOriginalRanges() async throws {
        let target = NoteLink(library: UUID(), path: "Field Notes/2) Café & C++ #1%.md",
                              heading: .init(title: "1) Setup (draft 東京? A+B & 10%", occurrence: 2, count: 3))
        let copied = try XCTUnwrap(target.url)
        XCTAssertFalse(copied.absoluteString.contains("("))
        XCTAssertFalse(copied.absoluteString.contains(")"))
        XCTAssertEqual(NoteLink(copied), target)
        let file = try XCTUnwrap(NoteLink(library: nil, path: "/tmp/My Project/Plan (draft.md", heading: .init(title: "Implementation")).url)
        let source = """
        🐦 [**Read more**](\(copied.absoluteString) "Original title") and [Project][plan]. [Ordinary](Next.md)

        [plan]: \(file.absoluteString)

        | Destination |
        | --- |
        | [Table](\(copied.absoluteString)) |
        """
        let (document, text) = try await render(source)
        let actual = links(text)
        XCTAssertEqual(actual["Read more"]?.absoluteString, copied.absoluteString)
        XCTAssertEqual(actual["Project"], file)
        XCTAssertEqual(actual["Table"], copied)
        XCTAssertEqual(actual["Ordinary"]?.absoluteString, "Next.md")
        let link = try XCTUnwrap(document.children.first?.children.compactMap { $0 as? LinkNode }.first)
        let original = try XCTUnwrap(MarkdownSource.parser().parse(source).children.first?.children.compactMap { $0 as? LinkNode }.first)
        XCTAssertEqual(link.title, "Original title")
        XCTAssertEqual(link.range, original.range)
        XCTAssertEqual(link.children.first?.range, original.children.first?.range)
        var indexed: [String] = []
        _ = MarkdownRecordExtractor.extract(source: source, fallbackTitle: "Source") { indexed.append($0) }
        XCTAssertEqual(indexed, ["Next.md"])
    }

    func testInterruptedParagraphsWithMissingOrRepeatedRanges() async throws {
        let first = "neonink://open?file=/tmp/A.md"
        let second = "neonink://open?file=/tmp/B.md"
        let source = """
        - [Plan](\(first))

        [Skip](javascript:alert) and [Read](\(first))
        or [Plan](\(second))
        | A | B |
        | --- | --- |
        | 1 | 2 |
        """
        let (_, text) = try await render(source)
        var hrefs: [String] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, _, _ in
            guard let value else { return }
            guard let url = value as? URL else { return XCTFail("Unexpected link value \(value)") }
            hrefs.append(url.absoluteString)
        }
        XCTAssertEqual(hrefs, [first, first, second])
    }

    func testRejectedDestinationsAndLiteralExamples() async throws {
        let url = "neonink://open?file=/tmp/A.md"
        let source = """
        [Invalid](\(url)&grant=yes) [Mixed](\(url)&path=A.md) [Other](other://open?file=/tmp/A.md)
        [Traversal](neonink://open?file=/tmp/%2E%2E/A.md) [Action](neonink://delete?file=/tmp/A.md)
        [Script](javascript:alert) [Token](?neonink-note=Zm9v) [Fragment](\(url)#test)

        `[Code](\(url))` <a href="\(url)">HTML</a> ![Image](\(url))

        ```
        [Example](\(url))
        ```
        """
        let (_, text) = try await render(source)
        XCTAssertTrue(links(text).isEmpty, "\(links(text))")
    }
}
