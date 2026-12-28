import AppKit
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

    func testCommentsAfterStandaloneBreaks() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        for newline in ["\n", "\r\n"] {
            for prefix in ["", "> "] {
                let source = ["<br>", "%%hidden%%", "**visible**"].map { prefix + $0 }.joined(separator: newline)
                let ast = try XCTUnwrap(fixture.load(source).parsedDocument)
                let text = DocumentLoader.flattenPlainText(ast)
                XCTAssertTrue(text.contains("visible"))
                XCTAssertFalse(text.contains("hidden"))
            }
        }
        let html = "<br>\n<div>\n%%literal%%\n</div>"
        XCTAssertTrue(MarkdownReadingRanges(in: html).comments.isEmpty)
    }

    func testReferenceDestinationsKeepLiteralPercentPairs() {
        let dialect = MarkdownDialect(hidesComments: true)
        for destination in ["images/a%%b%%.png", "<images/a a%%b%%.png>"] {
            for link in ["[photo](\(destination) \"tip %%hidden%%\")",
                         "[photo][p]\n\n[p]: \(destination) \"tip %%hidden%%\""] {
                XCTAssertEqual(dialect.projection(of: link).text, link.replacingOccurrences(of: "%%hidden%%", with: ""))
            }
        }
        for newline in ["\n", "\r", "\r\n"] {
            for prefix in ["", "- ", "1. ", ">   "] {
                let text = ["[photo][p]", "", prefix + "[p]: images/a%%b%%.png", ""].joined(separator: newline)
                XCTAssertEqual(dialect.projection(of: text).text, text)
            }
        }
        for prose in ["[p]: a)%%hidden%%b", "[ ]: a%%hidden%%b", #"[p]: <a%%hidden%%b\>"#] {
            XCTAssertEqual(dialect.projection(of: prose).text, prose.replacingOccurrences(of: "%%hidden%%", with: ""))
        }
        // The pinned cmark parser consumes an unmatched opening parenthesis
        // in a bare reference destination. Preserve that resolved filename.
        let reference = "[photo][p]\n\n[p]: a(%%literal%%b"
        guard case .parsed(let document, _) = MarkdownSource.parser().parseOutcome(reference) else { return XCTFail(reference) }
        XCTAssertEqual((document.children.first?.children.first as? LinkNode)?.destination, "a(%%literal%%b")
        XCTAssertEqual(dialect.projection(of: reference).text, reference)
        for title in ["(note) extra", "\"unfinished", "'unfinished", "(unfinished"] {
            XCTAssertEqual(dialect.projection(of: "[p]: a%%hidden%%b " + title).text, "[p]: ab " + title)
        }
        for prefix in ["text ", "text\n"] {
            XCTAssertEqual(dialect.projection(of: prefix + "[p]: a%%hidden%%b").text, prefix + "[p]: ab")
        }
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

    func testMultilineCommentsKeepVisibleLinesSeparate() {
        let dialect = MarkdownDialect(hidesComments: true)
        for newline in ["\n", "\r\n"] {
            for prefix in ["", "> "] {
                for (before, after) in [("# Heading", "Body"), ("Hello", "World"), ("-", "- next")] {
                    for tail in ["%%" + newline + prefix + after, "%% " + after] {
                        let source = prefix + before + " %%" + newline + prefix + "note" + newline + prefix + tail
                        let result = dialect.projection(of: source).text
                        XCTAssertEqual(result, prefix + before + newline + prefix + after, source.debugDescription)
                    }
                }
            }
        }
    }

    func testLiteralClosersAndDestinations() {
        let dialect = MarkdownDialect(hidesComments: true)
        for (source, expected) in [
            (#"Use `\` for escapes %%secret%% and `x` for variables."#, #"Use `\` for escapes  and `x` for variables."#),
            (#"`%%foo\` visible %%bar%%"#, #"`%%foo\` visible"#),
            (#"\` %%secret%% `"#, #"\`  `"#),
            ("Costs $5 %%secret%% for $n$ items.", "Costs $5  for $n$ items."),
            ("Use `https://example.com` %%secret%% and `foo`", "Use `https://example.com`  and `foo`"),
            ("Use `https://example.com` and `%%code%%`", "Use `https://example.com` and `%%code%%`"),
            ("Links use `[text](` before. %%secret%% See `foo`.", "Links use `[text](` before.  See `foo`."),
            ("Links use `[text](` and `%%code%%`", "Links use `[text](` and `%%code%%`"),
            ("Escape `](<` %%secret%% and `>`", "Escape `](<`  and `>`"),
            (#"Use `[text](\` %%secret%% and `foo`"#, #"Use `[text](\`  and `foo`"#),
            (#"Use `[text](\` and `%%code%%`"#, #"Use `[text](\` and `%%code%%`"#),
            (#"Escape `](<\` %%secret%% > and `foo`"#, #"Escape `](<\`  > and `foo`"#)
        ] { XCTAssertEqual(dialect.projection(of: source).text, expected) }
        for source in ["[a](<path %%1.md>) visible %%", "[a](https://en.wikipedia.org/wiki/Foo_(bar)_%%1) visible %%", "<a title=\"%%foo%%\">a</a>\n| h |\n|---|",
                       "[a < b](<path %%1.md>) <a title=\"x\">y</a> visible %%\n| h |\n|---|", "[a < b](path%%1.md) <span>x</span> visible %%\n| h |\n|---|"] {
            XCTAssertTrue(MarkdownReadingRanges(in: source).comments.isEmpty, source)
        }
        let source = "foo $$ bar\n\n%%\nnote $$\n%%\n\nImportant\n\n%%\nb\n%%"
        XCTAssertTrue(dialect.projection(of: source).text.contains("Important"))
        XCTAssertTrue(MarkdownReadingRanges(in: "$$\n\n%%literal%%\n\n$$").comments.isEmpty)
        XCTAssertEqual(dialect.projection(of: "See ](<unclosed %%secret%%").text, "See ](<unclosed")
        let math = "$$\n\n%%math%%\n\n$$"
        XCTAssertTrue(dialect.projection(of: "%%\n\n$$\n\n%%\n\n" + math).text.hasSuffix(math))
        let start = ContinuousClock.now
        _ = MarkdownReadingRanges(in: String(repeating: "](<", count: 60000))
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
    }

    func testStandaloneBreaksKeepContainersAndUnicode() throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        func bold(_ node: MarkdownNode) -> Bool { node is StrongNode || node.children.contains(where: bold) }
        for newline in ["\r\n", "\n", "\r"] {
            for (prefix, continuation) in [("", ""), ("> ", "> "), ("- ", "  ")] {
                let source = prefix + "<br>" + newline + continuation + "**bold**"
                let doc = try XCTUnwrap(fixture.load(source).parsedDocument)
                XCTAssertTrue(bold(doc), source.debugDescription)
                if !prefix.isEmpty { XCTAssertEqual(doc.children.count, 1, source.debugDescription) }
            }
        }
        let adjacent = try XCTUnwrap(fixture.load("> <br>\n> **bold**\n<br>\n**also bold**").parsedDocument)
        func strongCount(_ node: MarkdownNode) -> Int { (node is StrongNode ? 1 : 0) + node.children.map(strongCount).reduce(0, +) }
        let adjacentText = DocumentLoader.flattenPlainText(adjacent)
        XCTAssertFalse(adjacentText.contains("*"))
        let firstBold = try XCTUnwrap(adjacentText.range(of: "bold"))
        XCTAssertNotNil(adjacentText.range(of: "also bold", range: firstBold.upperBound..<adjacentText.endIndex))
        XCTAssertEqual(strongCount(adjacent), 2)
        XCTAssertTrue(try fixture.load("> %%\n> only\n> %%").onlyHiddenComments)
        let original = "before\u{2028}line\u{85}next\n\n<br>\n**bold**"
        let doc = try XCTUnwrap(fixture.load(original).parsedDocument)
        XCTAssertTrue(DocumentLoader.flattenPlainText(doc).contains("before\u{2028}line\u{85}next"))
        XCTAssertTrue(bold(doc))
    }

    func testVisibleRangesMeetHiddenCommentsAtUTF8Joins() throws {
        // Source, visible text to find, and the bytes it must map back to.
        let cases = [
            ("café🪐%%é🌌%%naïve", "café🪐", "café🪐"),
            ("café🪐%%é🌌%%naïve", "naïve", "naïve"),
            ("café🪐%%é🌌%%naïve", "🪐naïve", "🪐%%é🌌%%naïve"),
            ("%%é%%🪐 tail", "🪐 tail", "🪐 tail"),
            ("tail 🪐%%é%%", "tail 🪐", "tail 🪐"),
            ("é%%a%%%%b%%ü", "ü", "ü"),
            ("## Été\r\n%%é%%\r\nBody 🪐\r\n", "Body 🪐", "Body 🪐")
        ]
        for (source, visible, expected) in cases {
            let projection = MarkdownDialect(hidesComments: true).projection(of: source)
            let found = try XCTUnwrap(projection.text.range(of: visible, options: .literal), source)
            let start = projection.text.utf8.distance(from: projection.text.startIndex, to: found.lowerBound)
            let end = start + visible.utf8.count
            let low = projection.originalUTF8Offset(forVisible: start)
            let high = projection.originalUTF8Offset(forVisible: end - 1) + 1
            XCTAssertEqual(String(bytes: Array(source.utf8)[low..<high], encoding: .utf8), expected, source)
        }
        // At the end of the text, a trailing comment is passed as well.
        let trailing = "🪐%%é%%"
        let projection = MarkdownDialect(hidesComments: true).projection(of: trailing)
        XCTAssertEqual(projection.originalUTF8Offset(forVisible: projection.text.utf8.count), trailing.utf8.count)
    }

    @MainActor func testQuoteLinesAlignAfterABreakOrWrap() async throws {
        let fixture = try Fixture(vault: false)
        defer { fixture.remove() }
        let long = String(repeating: "Wait by the blue gate. ", count: 12)
        let loaded = try fixture.load("> Shelter below.<br>**Keep dry.**\n>\n> " + long + "\n\nAshore")
        let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 400)
        let storage = NSTextStorage(attributedString: rendered.attributedString)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let text = storage.string as NSString
        func left(_ index: Int) -> CGFloat { layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil), in: container).minX }
        func location(_ phrase: String) throws -> Int {
            let index = text.range(of: phrase).location
            return try XCTUnwrap(index == NSNotFound ? nil : index, "Missing rendered text: \(phrase)")
        }
        let shelter = try location("Shelter")
        let keep = try location("Keep")
        let start = try location("Wait")
        let ashore = try location("Ashore")
        XCTAssertEqual(left(shelter), left(keep), accuracy: 0.5)

        var line = NSRange()
        layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: start), effectiveRange: &line)
        guard NSMaxRange(line) < layout.numberOfGlyphs else {
            return XCTFail("Expected another line after the first Wait line")
        }
        let next = layout.characterIndexForGlyph(at: NSMaxRange(line))
        XCTAssertLessThan(next, ashore)
        XCTAssertEqual(left(start), left(next), accuracy: 0.5)
    }

    /// Compare with a direct search for the next backtick run of equal width.
    func testGeneratedCodeSpansDecideWhichCommentsHide() {
        var seed: UInt64 = 0xC0DE
        let fragments = ["`", "``", "https://x.co", "[t](`", "](<`", " text ", " %%a%%", ">"]
        for _ in 0..<1500 {
            var source = "x "
            for _ in 0..<16 {
                seed = seed &* 6364136223846793005 &+ 1
                source += fragments[Int(seed >> 32) % fragments.count]
            }
            let bytes = Array(source.utf8)
            var expected: [Range<Int>] = []
            func run(at start: Int) -> Int { bytes[start...].prefix { $0 == 96 }.count }
            var i = 0
            while i < bytes.count {
                if bytes[i] == 96 {
                    let width = run(at: i)
                    var next = i + width
                    while next < bytes.count, bytes[next] != 96 || run(at: next) != width { next += max(1, run(at: next)) }
                    i = next < bytes.count ? next + width : i + width
                } else if bytes[i] == 37 {
                    expected.append(i..<(i + 5))
                    i += 5
                } else { i += 1 }
            }
            XCTAssertEqual(MarkdownReadingRanges(in: source).comments, expected, source)
        }
    }

    func testGeneratedProjectionInvariants() {
        var seed: UInt64 = 0xDEC0DE
        let fragments = ["%%", "$", "$$", "`", "``", "\\", "\n\n", "> ", "- ", "<br>", "[a](<p %%x>)", "\r\n", "🪐", "text", " ", "\n", "<", "<span>x</span>", "\n| h |\n|---|\n"]
        let dialect = MarkdownDialect(hidesComments: true)
        for _ in 0..<1500 {
            var source = ""
            for _ in 0..<24 {
                seed = seed &* 6364136223846793005 &+ 1
                source += fragments[Int(seed >> 32) % fragments.count]
            }
            let ranges = MarkdownReadingRanges(in: source)
            let projection = dialect.projection(of: source)
            let bytes = Array(source.utf8)
            let units = Array(source.utf16)
            for (i, unit) in projection.text.utf16.enumerated() {
                let raw = projection.originalUTF16Offset(forVisible: i)
                guard units.indices.contains(raw), units[raw] == unit, projection.visibleUTF16Offset(forOriginal: raw) == i else {
                    return XCTFail("Incorrect UTF-16 offset: " + source.debugDescription)
                }
            }
            var removed = Set(bytes.indices)
            var prior: Int?
            var brokeLine = true
            for (offset, byte) in projection.text.utf8.enumerated() {
                let index = projection.originalUTF8Offset(forVisible: offset)
                guard bytes.indices.contains(index), bytes[index] == byte else { return XCTFail(source.debugDescription) }
                removed.remove(index)
                if byte == 10 || byte == 13 { brokeLine = true }
                guard byte > 32 else { continue }
                if let prior, !brokeLine, bytes[(prior + 1)..<index].contains(where: { $0 == 10 || $0 == 13 }) {
                    return XCTFail("Joined lines: " + source.debugDescription)
                }
                prior = index
                brokeLine = false
            }
            for range in ranges.comments {
                if (ranges.code + ranges.math).contains(where: { $0.overlaps(range) }) { return XCTFail(source.debugDescription) }
                // Line endings, indentation and quote markers may stay. The comment text may not.
                if range.contains(where: { bytes[$0] > 32 && bytes[$0] != 62 && !removed.contains($0) }) {
                    return XCTFail("Visible comment: " + source.debugDescription)
                }
                removed.subtract(range)
            }
            // A quote-only comment row also loses its structural quote prefix.
            for index in removed where bytes[index] > 32 {
                let start = bytes[..<index].lastIndex { $0 == 10 || $0 == 13 }.map { $0 + 1 } ?? 0
                let end = bytes[index...].firstIndex { $0 == 10 || $0 == 13 } ?? bytes.count
                guard bytes[index] == 62, bytes[start...index].allSatisfy({ $0 == 62 || $0 == 32 || $0 == 9 }),
                      (start..<end).allSatisfy({ position in removed.contains(position) || ranges.comments.contains(where: { $0.contains(position) }) }) else {
                    return XCTFail("Removed prose: " + source.debugDescription)
                }
            }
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
