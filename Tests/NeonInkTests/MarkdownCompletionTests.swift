import Foundation
@testable import NeonInkCore
import XCTest

final class MarkdownCompletionTests: XCTestCase {
    private func token(_ input: String) -> MarkdownCompletion? {
        let caret = input.firstIndex(of: "¦") ?? input.endIndex
        let text = input.replacingOccurrences(of: "¦", with: "")
        guard let token = MarkdownCompletion.token(in: text as NSString, caret: input[..<caret].utf16.count) else { return nil }
        var context = CompletionContext()
        return context.permits(token, in: text) ? token : nil
    }

    func testProseAndBoundaries() {
        for prefix in ["", "(", "‘", " ", "\n", "* ", "> ", "😀 "] {
            XCTAssertEqual(token(prefix + "#travel/ja")?.kind, .tag, prefix)
        }
        for start in ["#", "   #", "> #", "- #", "1. #", "> * #"] { XCTAssertNil(token(start), start) }
        XCTAssertEqual(token("here #")?.kind, .tag)
        XCTAssertEqual(token("[[broken\n#ok")?.kind, .tag)
        XCTAssertEqual(token("![[")?.kind, .note)
        XCTAssertEqual(token("[[Note#A")?.kind, .heading("Note"))
        XCTAssertEqual(token("[[#")?.kind, .heading(""))
        XCTAssertEqual(token("~~~\ncode\n~~~\n[[")?.kind, .note)
        XCTAssertEqual(token("---\ntags: [one]\n---\n#t")?.kind, .tag)
        XCTAssertEqual(token("Use `#code` then [[")?.kind, .note)
        XCTAssertEqual(token("Before <!-- note --> #ok")?.kind, .tag)
        for input in ["# ", "##", "a#tag", "\\#tag", "\\[[x", "https://site/#a", "[x](#r", "[x]([[", "[x]: #r",
                      "https://site/[[", "[[Note|label", "[[x]]", "[[Note| #t¦]]", "x#"] {
            XCTAssertNil(token(input), input)
        }
    }

    func testParagraphContexts() {
        for input in ["Use \\` then [[", "Use ``a ` b`` then [[", "Use `<!--` then [[", "```\n<!--\n```\n[[",
                      "Use `open\n\n[[", "one ``two\n` x`` [[", "\u{FEFF}---\r\nkey: value\r\n---\r\n[["] {
            XCTAssertEqual(token(input)?.kind, .note, input)
        }
        for input in ["one `open\n[[", "Use ``open ` [[", "\u{FEFF}---\r\nkey: [[", "Use <!-- x\n[[",
                      "```\n" + String(repeating: "long line\n", count: 500) + "[["] {
            XCTAssertNil(token(input), String(input.prefix(30)))
        }
    }

    func testOuterLinkClosersAndSetextSpans() throws {
        for tail in ["](https://example.com)", "][ref]\n\n[ref]: https://example.com"] {
            let prefix = "[see [[No"
            let text = prefix + tail
            let match = try XCTUnwrap(MarkdownCompletion.token(in: text as NSString, caret: prefix.utf16.count))
            XCTAssertEqual(NSMaxRange(match.range), prefix.utf16.count)
            XCTAssertNil(token(prefix + "¦" + tail))
        }
        XCTAssertNil(token("First `open\nsecond [[No¦\n==="))
        XCTAssertEqual(token("First `closed`\nsecond [[No¦\n---")?.kind, .note)
    }

    func testProtectedRegions() {
        for trigger in ["[[ti", "#ta"] {
            for template in ["    @", "\t@", "~~~md\n@", "```\n@\n```", "> ```\n> @", "`@¦`", "Use `@", "Use `` @¦ ``",
                             "one `two\n@¦`", "<!-- @¦ -->", "<!--\n@", "---\ntags: @¦\n---\nBody", "---\nkey: @",
                             "[label](<@¦>)", "[text](https://site/@¦)", "[text](file @¦)"] {
                let input = template.replacingOccurrences(of: "@", with: trigger)
                XCTAssertNil(token(input), input)
            }
        }
    }

    func testFrontmatterAndLeadingRuleCompletion() {
        for (trigger, kind) in [("[[Tr", MarkdownCompletion.Kind.note), ("#tr", .tag)] {
            XCTAssertEqual(token("---\n\nProse " + trigger)?.kind, kind)
            XCTAssertEqual(token("---\ntags: [one]\n---\u{A0}\n" + trigger)?.kind, kind)
            XCTAssertNil(token("--- \nkey: " + trigger))
            XCTAssertNil(token("---\n  ---\nkey: " + trigger))
            XCTAssertNil(token("---\n  ...\nkey: " + trigger))
            XCTAssertEqual(token("---\n" + String(repeating: "a", count: 65537) + "\nProse " + trigger)?.kind, kind)
            XCTAssertNil(token("---\nkey: " + trigger))
        }
    }

    func testClosingDelimiterMustFinishBeforeCompletionToken() {
        for delimiter in ["---", "..."] {
            let header = "---\nkey: 1\n" + delimiter
            XCTAssertEqual(MarkdownMetadata.body(from: header), "")
            XCTAssertNil(token(header + " #ta"))
            XCTAssertNil(token(header + "[[Tr"))
            XCTAssertEqual(token(header + "\n#ta")?.kind, .tag)
            XCTAssertEqual(token(header + "\n[[Tr")?.kind, .note)
        }
    }

    func testExactReplacements() throws {
        for (input, target, expected) in [
            ("| [[No¦ | Second |", "Note", "| [[Note]] | Second |"),
            ("See [[No¦ and #travel", "Note", "See [[Note]] and #travel"),
            ("See [[No¦ (draft])", "Note", "See [[Note]] (draft])"),
            ("See [[No¦ and prose]]", "Note", "See [[Note]] and prose]]"),
            ("[[No¦ then [[Next]]", "Note", "[[Note]] then [[Next]]"),
            ("😀 [[Cafe\u{301}¦|cafe\u{301}]]", "Café", "😀 [[Café|cafe\u{301}]]"),
            ("😀 [[no¦|A & B]]!", "Folder/Note", "😀 [[Folder/Note|A & B]]!"),
            ("[[No¦te.md|Plan]]", "Notebook", "[[Notebook|Plan]]"),
            ("| [[No¦te\\|Plan]] |", "Notebook", "| [[Notebook\\|Plan]] |"),
            ("[[no¦]]", "Note", "[[Note]]"),
            ("[[no¦]", "Note", "[[Note]]"),
            ("![[no¦#Details|caption]]", "Note", "![[Note#Details|caption]]"),
            ("[[Note#d¦|Alias]]", "Details", "[[Note#Details|Alias]]"),
            ("[[#de¦ and more", "Details", "[[#Details]] and more"),
            ("Go #tra¦vel/other!", "travel/japan", "Go #travel/japan!")
        ] {
            let match = try XCTUnwrap(token(input), input)
            let source = input.replacingOccurrences(of: "¦", with: "") as NSString
            let actual = source.replacingCharacters(in: match.range, with: match.replacement(target))
            XCTAssertEqual(Array(actual.utf8), Array(expected.utf8))
        }
    }

    func testRankLimitAndStability() {
        let tags = ["daytrip", "my/trip", "trip", "trips", "trip/z", "trip/a", "trip/b", "trip/c"]
        let catalog = CompletionCatalog(tags: tags)
        XCTAssertEqual(catalog.rows(for: "TRIP", limit: 8).map(\.target),
                       ["trip", "trip/a", "trip/b", "trip/c", "trip/z", "trips", "my/trip", "daytrip"])
        XCTAssertEqual(catalog.rows(for: "").count, 6)
        XCTAssertEqual(catalog.rows(for: "tri"), CompletionCatalog(tags: tags.reversed()).rows(for: "tri"))
        XCTAssertTrue(catalog.rows(for: "absent").isEmpty)
    }

    func testTargetsRoundTripThroughNavigation() throws {
        let paths = ["A/Trip.md", "B/Trip.md", "More/A/Trip.md", "Trip.md", "A/Trip.markdown",
                     "B/Road.md", "Else.md", "Invalid#Title.md", "X|Y.md", "Case.md", "case.md"]
        let source = "My/Source.md"
        let aliases = ["Else.md": ["Road"]]
        let catalog = CompletionCatalog(paths: paths, eligible: Set(paths), aliases: aliases, source: source)
        let index = WikiIndex(paths: paths)
        let rows = catalog.rows(for: "", limit: 100)
        XCTAssertEqual(rows.map(\.label).sorted(), paths.prefix(7).sorted())
        XCTAssertEqual(rows.first { $0.label == "Trip.md" }?.target, "/Trip")
        XCTAssertEqual(rows.first { $0.label == "B/Trip.md" }?.target, "B/Trip")
        XCTAssertEqual(rows.first { $0.label == "B/Road.md" }?.target, "B/Road")
        for row in rows {
            let match = try XCTUnwrap(token("[[t¦|caption]]"))
            let raw = match.replacement(row.target)
            let link = try XCTUnwrap(WikiLink.matches(raw).first)
            XCTAssertEqual(link.raw, raw)
            XCTAssertEqual(index.targets(link, from: source, indexedAliases: aliases), [row.label])
        }
        XCTAssertNil(catalog.resolve("Trip"))
        XCTAssertEqual(catalog.resolve("Road.md"), "B/Road.md")
    }

    func testHeadingFragmentsUseNumberedReaderSlugs() throws {
        let titles = ["Route", "Route", "Route-1", "A # B", "A | B"]
        let text = titles.map { "## " + $0 }.joined(separator: "\n")
        let headings = SourceHeadingExtractor.extractMarkdownHeadings(from: text)
        let rows = CompletionCatalog(document: DocumentLoader.preview(text, path: "", in: nil), source: text).rows(for: "")
        XCTAssertEqual(rows.count, titles.count)
        XCTAssertEqual(headings.count, titles.count)
        for (row, heading) in zip(rows, headings) {
            let raw = "[[#\(row.target)]]"
            let fragment = try XCTUnwrap(WikiLink.matches(raw).first?.heading)
            XCTAssertEqual(SourceHeadingExtractor.resolve(fragment, in: headings)?.index, heading.index)
        }
    }
}
