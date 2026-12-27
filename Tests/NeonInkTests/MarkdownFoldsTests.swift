@testable import NeonInkCore
import XCTest

@MainActor
final class MarkdownFoldsTests: XCTestCase {
    private func slice(_ source: String, _ span: MarkdownFolds.Span) -> String {
        let string = String(decoding: Array(source.utf8)[span.utf8], as: UTF8.self)
        XCTAssertEqual(string, (source as NSString).substring(with: NSRange(span.utf16)))
        return string
    }

    func testSectionsRespectSourceLinesAndBlockSyntax() async throws {
        let source = "\u{FEFF}---\r\ntitle: hi\r# skip\n---\nÉ🌊\r===\r\ntext\r## Sub\n\n```\r# code\n```\r\n\n<div>\n# html\n</div>\n\n# Empty\n\n# Last\nfin"
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(model.regions.map(\.kind), [.heading(level: 1), .heading(level: 2), .heading(level: 1)])
        XCTAssertEqual(model.regions.map { slice(source, $0.label) }, ["É🌊\r===\r\n", "## Sub\n", "# Last\n"])
        XCTAssertEqual(model.regions.map { slice(source, $0.body) }, [
            "text\r## Sub\n\n```\r# code\n```\r\n\n<div>\n# html\n</div>\n\n",
            "\n```\r# code\n```\r\n\n<div>\n# html\n</div>\n\n", "fin"
        ])
        let empty = try await MarkdownFolds.parse("\u{FEFF}# Title\n\n")
        XCTAssertTrue(empty.regions.isEmpty)
    }

    func testMultilineSetextWithBlankLine() async throws {
        let source = "first\nsecond\n---\n\nbody"
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(model.regions.map { slice(source, $0.label) }, ["first\nsecond\n---\n"])
        XCTAssertEqual(model.regions.map { slice(source, $0.body) }, ["\nbody"])
    }

    func testDefinitionOnlyBodiesAndSetextLabel() async throws {
        let source = "# References\n[ref]: /page\nTitle\n===\n[^note]: text\n# Blank\n \t\n# End\n[id]: /url"
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(model.regions.map { slice(source, $0.label) }, ["# References\n", "Title\n===\n", "# End\n"])
        XCTAssertEqual(model.regions.map { slice(source, $0.body) }, ["[ref]: /page\n", "[^note]: text\n", "[id]: /url"])
        let quote = "> [ref]:\n>   /url\n> Real\n> title\n> ---\n> body"
        let nested = try await MarkdownFolds.parse(quote)
        XCTAssertEqual(nested.regions.map { slice(quote, $0.label) }, ["> Real\n> title\n> ---\n"])
    }

    func testEmptyTitleNULIndentedCodeAndLazyContinuation() async throws {
        let source = "#\na\0b\n\n    # code\n\n> # Quote\n> first\nlazy\n\n# Empty"
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(model.regions.map { slice(source, $0.label) }, ["#\n", "> # Quote\n"])
        XCTAssertEqual(model.regions.last.map { slice(source, $0.body) }, "> first\nlazy\n")
    }

    func testHeadingOnListMarkerOwnsSharedControl() async throws {
        let model = try await MarkdownFolds.parse("- # Heading\n  - nested\n- sibling")
        XCTAssertEqual(model.regions.map(\.kind), [.heading(level: 1)])
    }

    func testNestedFingerprintsIncludeChildBodyAndFollowingSiblings() async throws {
        let text = "# Root\n- Parent\n  - Child\n- Sibling\n# Next\nother"
        let original = try await MarkdownFolds.parse(text)
        let ids = Set(original.regions.map(\.id))
        for word in ["Child", "Sibling", "other"] {
            let revised = try await MarkdownFolds.parse(text.replacingOccurrences(of: word, with: "changed"))
            XCTAssertEqual(revised.restored(ids).count, word == "Child" ? 1 : 2)
        }
    }

    func testContainerBoundaries() async throws {
        let source = "> # Quote\n> quoted\n\noutside\n\n- # Inside\n  body\n- sibling\n\n# Done"
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(model.regions.map { slice(source, $0.body) }, ["> quoted\n", "  body\n"])
    }

    func testTightTaskOrderedAndLooseListItems() async throws {
        let source = "- [x] parent\n\t1. child\n\t   - leaf\n- next\n\n1. loose\n   continued\n\n   second\n\n   - nested\n\n       text\n\n   ```\n   code\n   ```\n2. end"
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(model.regions.map(\.kind), [.listItem, .listItem, .listItem])
        XCTAssertEqual(model.regions.map { slice(source, $0.label) }, ["- [x] parent\n", "\t1. child\n", "1. loose\n   continued\n"])
        XCTAssertEqual(model.regions.map { slice(source, $0.body) }, [
            "\t1. child\n\t   - leaf\n", "\t   - leaf\n", "\n   second\n\n   - nested\n\n       text\n\n   ```\n   code\n   ```\n"
        ])
    }

    func testCompactListKeepsMarkerLine() async throws {
        let source = "- - first\n  - second\n- sibling"
        let model = try await MarkdownFolds.parse(source)
        XCTAssertEqual(model.regions.map { slice(source, $0.body) }, ["  - second\n"])
    }

    func testNestedStateAndPartialIntersections() async throws {
        let model = try await MarkdownFolds.parse("# H\n## Child\n- list\n  - x\n# Next\nend")
        let ids = model.regions.map(\.id)
        guard ids.count == 4 else { return XCTFail("Expected four regions") }
        let all = Set(ids)
        let inner = model.regions[2].body.utf8
        XCTAssertEqual(model.enclosing(inner.lowerBound).map(\.id), Array(ids.prefix(3)))
        XCTAssertEqual(model.enclosing(inner).map(\.id), Array(ids.prefix(3)))
        XCTAssertTrue(model.enclosing(inner.upperBound..<inner.upperBound).isEmpty)
        XCTAssertEqual(model.toReveal((inner.lowerBound - 1)..<(inner.lowerBound + 1), closed: all), Set(ids.prefix(3)))
        XCTAssertEqual(model.toReveal(inner.lowerBound..<inner.lowerBound, closed: all), Set(ids.prefix(3)))
        XCTAssertEqual(model.hidden(closed: all), [model.regions[0].body, model.regions[3].body])
        XCTAssertEqual(model.hidden(closed: all.subtracting([ids[0], ids[3]])), [model.regions[1].body])
    }

    func testProjectionMapsLastIncludedUnitAndSkipsGaps() async throws {
        let first = "# É\n", body = "🌊\n", last = "# B\nend"
        let gap = "> %%🌊%%  \n"
        let original = first + gap + body + gap + last + " %%tail%%"
        let visible = first + body + last
        let bytes = [first.utf8.count, (first + body).utf8.count, visible.utf8.count]
        let units = [first.utf16.count, (first + body).utf16.count, visible.utf16.count]
        let model = try await MarkdownFolds.parse(visible, originalUTF8Offset: { i in
            i + bytes.prefix(2).filter { $0 <= i }.count * gap.utf8.count + (i == bytes[2] ? 9 : 0)
        }, originalUTF16Offset: { i in
            i + units.prefix(2).filter { $0 <= i }.count * gap.utf16.count + (i == units[2] ? 9 : 0)
        })
        XCTAssertEqual(model.regions.map { slice(original, $0.label) }, [first, "# B\n"])
        XCTAssertEqual(model.regions.map { slice(original, $0.body) }, [body, "end"])
        XCTAssertEqual(MarkdownFolds.original(0..<0) { $0 + 4 }, 4..<4)
    }

    func testProjectionKeepsInteriorGapButExcludesTrailingComment() async throws {
        let original = "# H\nleft %%hidden%% right %%tail%%"
        let model = try await MarkdownFolds.parse("# H\nleft right", originalUTF8Offset: { i in
            i < 9 ? i : i + (i == 14 ? 20 : 11)
        }, originalUTF16Offset: { i in
            i < 9 ? i : i + (i == 14 ? 20 : 11)
        })
        XCTAssertEqual(model.enclosing(12).count, 1)
        XCTAssertEqual(model.enclosing(26).count, 0)
        XCTAssertEqual(model.regions.map { slice(original, $0.body) }, ["left %%hidden%% right"])
    }

    func testIdentityFollowsContentAndAmbiguityOpens() async throws {
        func ids(_ source: String) async throws -> [MarkdownFoldID] {
            try await MarkdownFolds.parse(source).regions.map(\.id)
        }
        let a = "# Repeat\na\n", b = "# Repeat\nb\n"
        let before = try await ids(a + b)
        let after = try await ids("intro\n" + b + a)
        guard before.count == 2 else { return XCTFail() }
        XCTAssertEqual(before, after.reversed())
        let revised = try await MarkdownFolds.parse("# Repeat\nc\n" + b)
        XCTAssertEqual(revised.restored(Set(before)), [before[1]])
        let changed = revised.regions.map(\.id)
        XCTAssertNotEqual(before.first, changed.first)
        XCTAssertEqual(before.last, changed.last)
        let same = try await ids(a + a)
        XCTAssertEqual(Set(same).count, 2)
        XCTAssertTrue(Set(same).isDisjoint(with: before))
        let edited = try await ids("intro\n" + a + a)
        XCTAssertTrue(Set(same).isDisjoint(with: edited))
    }

    func testBoundsAndCancellation() async throws {
        let deep = String(repeating: "> ", count: 5000)
        let model = try await MarkdownFolds.parse(deep + "# Nested\n" + deep + "body\n\n# OK\nbody")
        XCTAssertEqual(model.regions.count, 1)
        let large = "# H\n" + String(repeating: "x", count: DocumentSource.defaultMaxRenderBytes)
        let skipped = try await MarkdownFolds.parse(large)
        XCTAssertTrue(skipped.regions.isEmpty)
        let full = "# H\n" + String(repeating: "x", count: DocumentSource.defaultMaxRenderBytes - 4)
        let task = Task { try await MarkdownFolds.parse(full) }
        try await Task.sleep(for: .milliseconds(2))
        let clock = ContinuousClock()
        let start = clock.now
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(5))
    }

    func testWorkspaceRoundTripLimitsAndRenameSwap() async throws {
        var library = LibraryRecord(displayName: "Example", rootPath: "/example")
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let old = try encoder.encode(library)
        XCTAssertNil(try decoder.decode(LibraryRecord.self, from: old).documentFolds)
        var folds = DocumentFolds()
        let ids = try await MarkdownFolds.parse("# A\nsecret\n# B\nother").regions.map(\.id)
        guard ids.count == 2 else { return XCTFail() }
        folds["A.md"] = [ids[0]]
        folds["B.md"] = [ids[1]]
        library.documentFolds = folds
        let data = try encoder.encode(library)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret"))
        XCTAssertEqual(try decoder.decode(LibraryRecord.self, from: data), library)
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let result = LibraryRenameAnchorCarryover.carryOver(readingPositions: [:], documentFolds: folds, lastDocumentPath: nil, renamed: [a: b, b: a], libraryID: library.id)
        XCTAssertTrue(result.changed)
        XCTAssertEqual(result.documentFolds?["A.md"], [ids[1]])
        XCTAssertEqual(result.documentFolds?["B.md"], [ids[0]])
        let overwrite = LibraryRenameAnchorCarryover.carryOver(readingPositions: [:], documentFolds: folds, lastDocumentPath: nil, renamed: [a: b], libraryID: library.id)
        XCTAssertEqual(overwrite.documentFolds?["B.md"], [ids[0]])
        XCTAssertEqual(overwrite.documentFolds?["A.md"], [])
        for i in 0..<128 { folds["\(i)"] = [ids[0]] }
        XCTAssertTrue(folds["A.md"].isEmpty)
        folds["big"] = Set((0..<300).map { MarkdownFoldID(Data(String(format: "%032d", $0).utf8)) })
        XCTAssertEqual(folds["big"].count, 256)
        folds["big"] = []
        XCTAssertTrue(folds["big"].isEmpty)
    }
}
