import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

/// Exact Find highlights and full-height quote rules in Read.
@MainActor
final class ReaderTextDecorationTests: XCTestCase {
    @MainActor private final class Reader {
        let coordinator: SelectableReaderView.Coordinator
        let scroll: NSScrollView
        let window: NSWindow
        let document: RenderedMarkdownDocument
        let view: ([NSRange], Int, Int) -> SelectableReaderView
        private var revision = 0

        var text: NeonInkTextView { coordinator.textView! }
        var layout: NeonInkLayoutManager { coordinator.layoutManager! }
        var string: NSString { text.string as NSString }

        init(_ source: String, vault: Bool = true, width: CGFloat = 600, typeface: ReadingTypeface = .systemSans, appearance: ThemeAppearance = .dark) async throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: vault ? root.appendingPathComponent(".obsidian") : root, withIntermediateDirectories: true)
            let file = root.appendingPathComponent("Crossing.md")
            try Data(source.utf8).write(to: file)
            let library = LibraryRecord(displayName: "Northlight", rootPath: root.path)
            let loaded = try DocumentLoader.load(documentID: DocumentID(libraryID: library.id, relativePath: "Crossing.md"), in: library)
            let theme = AppearancePreferences(typography: ReadingTypographySettings(typeface: typeface)).snapshot(for: appearance)
            let rendered = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: theme, contentWidth: width - 56)
            document = rendered
            view = { matches, active, revision in
                SelectableReaderView(documentID: loaded.id, renderedDocument: rendered, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, findMatches: matches, activeFindMatchIndex: active, findRevision: revision, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
            }
            coordinator = view([], 0, 0).makeCoordinator()
            scroll = coordinator.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: width, height: 700)
            window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            find([])
            XCTAssertEqual(try Data(contentsOf: file), Data(source.utf8), "Reading must never write the note.")
        }

        func find(_ matches: [NSRange], active: Int = 0) {
            revision += 1
            coordinator.applyViewUpdate(view(matches, active, revision))
            layout.ensureLayout(for: text.textContainer!)
        }

        func matches(_ query: String) -> [NSRange] {
            ReaderFind(text: document.attributedString.string, query: query, caseSensitive: false).matches()
        }

        func bitmap() throws -> NSBitmapImageRep {
            let bitmap = try XCTUnwrap(text.bitmapImageRepForCachingDisplay(in: text.bounds))
            text.cacheDisplay(in: text.bounds, to: bitmap)
            return bitmap
        }

        /// The advance of one run of text on a single line. A bounding rect also
        /// includes padding for ink outside the glyphs.
        func glyphRect(_ range: NSRange) -> NSRect {
            let glyphs = layout.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            var union = NSRect.null
            layout.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: text.textContainer!) { rect, _ in
                union = union.union(rect)
            }
            return union
        }

        func lineRect(_ index: Int) -> NSRect {
            layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: index), effectiveRange: nil)
        }

        func rules() -> [NSRect] {
            var rects: [NSRect] = []
            let storage = text.textStorage!
            storage.enumerateAttribute(.readerQuoteMarker, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if value != nil, let rule = layout.quoteRule(forMarker: range) { rects.append(rule.full) }
            }
            return rects
        }
    }

    /// Every changed pixel must be inside `rects`, and each rect must show a change.
    private func assertPaint(_ reader: Reader, before: NSBitmapImageRep, staysIn rects: [NSRect], file: StaticString = #filePath, line: UInt = #line) throws {
        let after = try reader.bitmap()
        XCTAssertEqual(before.pixelsWide, after.pixelsWide, file: file, line: line)
        let scale = CGFloat(after.pixelsWide) / reader.text.bounds.width
        let origin = reader.text.textContainerOrigin
        let areas = rects.map { $0.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1, dy: -1) }
        var painted = Set<Int>(), stray = 0
        let bytes = after.bitsPerPixel / 8
        let old = try XCTUnwrap(before.bitmapData), new = try XCTUnwrap(after.bitmapData)
        for y in 0..<after.pixelsHigh {
            let row = y * after.bytesPerRow
            guard memcmp(old + row, new + row, after.pixelsWide * bytes) != 0 else { continue }
            for x in 0..<after.pixelsWide {
                let offset = row + x * bytes
                guard memcmp(old + offset, new + offset, bytes) != 0,
                      (0..<bytes).contains(where: { abs(Int(old[offset + $0]) - Int(new[offset + $0])) > 6 }) else { continue }
                let point = NSPoint(x: (CGFloat(x) + 0.5) / scale, y: (CGFloat(y) + 0.5) / scale)
                if let area = areas.firstIndex(where: { $0.contains(point) }) { painted.insert(area) } else { stray += 1 }
            }
        }
        XCTAssertEqual(stray, 0, "Painted outside the matched text", file: file, line: line)
        XCTAssertEqual(painted.count, rects.count, file: file, line: line)
    }

    func testMatchAcrossHiddenCommentAndBreakCoversOnlyItsWords() async throws {
        let reader = try await Reader("# On the water\n\nLook for the red lantern %%hidden\nnote%%\nnear the lighthouse.\n\nAshore")
        XCTAssertFalse(reader.text.string.contains("hidden"))
        let match = try XCTUnwrap(reader.matches("lantern near").first)
        XCTAssertEqual(reader.matches("lantern near").count, 1)
        let before = try reader.bitmap()
        reader.find([match])

        let rects = reader.layout.matchRects(for: match)
        XCTAssertEqual(rects.count, 2)
        for (rect, word) in zip(rects, ["lantern", "near"]) {
            let expected = reader.glyphRect(reader.string.range(of: word))
            XCTAssertEqual(rect.minX, expected.minX, accuracy: 0.5)
            XCTAssertEqual(rect.maxX, expected.maxX, accuracy: 0.5)
            XCTAssertLessThan(rect.height, expected.height)
        }
        try assertPaint(reader, before: before, staysIn: rects)

        // The result and the text it copies stay the same.
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        board.declareTypes([.string], owner: nil)
        reader.text.setSelectedRange(match)
        XCTAssertTrue(reader.text.writeSelection(to: board, type: .string))
        let words = try XCTUnwrap(board.string(forType: .string))
        XCTAssertEqual(words.split(whereSeparator: \.isWhitespace), ["lantern", "near"])
        XCTAssertTrue(words.contains("\n"))

        reader.text.setSelectedRange(NSRange(location: 0, length: 0))
        reader.find([])
        try assertPaint(reader, before: before, staysIn: [])
    }

    /// Copy writes every type at once and uses AppKit's older name for plain text.
    func testCopyingAcrossAVaultBreakWritesALineFeed() async throws {
        let reader = try await Reader("Look for the **red** lantern\nnear the lighthouse.")
        let view = reader.text
        func copy(_ range: NSRange) throws -> (plain: String, rich: NSAttributedString) {
            let board = NSPasteboard(name: .init(UUID().uuidString))
            defer { board.releaseGlobally() }
            view.setSelectedRange(range)
            board.clearContents()
            XCTAssertTrue(view.writeSelection(to: board, types: view.writablePasteboardTypes))
            let plain = try XCTUnwrap(board.string(forType: .string))
            XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), plain)
            let data = try XCTUnwrap(board.data(forType: .rtf))
            return (plain, try NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil))
        }

        let match = try XCTUnwrap(reader.matches("lantern near").first)
        XCTAssertEqual(reader.string.substring(with: match), "lantern\u{2028}near")
        let broken = try copy(match)
        XCTAssertEqual(broken.plain, "lantern\nnear")
        XCTAssertEqual(broken.rich.string, "lantern\u{2028}near", "Rich text keeps its line break.")

        let ordinary = try copy(reader.string.range(of: "the red lantern"))
        XCTAssertEqual(ordinary.plain, "the red lantern")
        XCTAssertEqual(ordinary.rich.string, "the red lantern")
        XCTAssertEqual(reader.string.substring(with: match), "lantern\u{2028}near", "Copying never changes the text.")
    }

    func testCopyingAcrossHeadingListTableAndCodeKeepsEveryBlockInOrder() async throws {
        let reader = try await Reader("""
        # Selection Heading

        - List item alpha
        - List item beta

        | ColOne | ColTwo |
        | --- | --- |
        | CellRed | CellBlue |

        ```swift
        let selectionSentinel = 42
        ```
        """, vault: false)
        let board = NSPasteboard(name: .init(UUID().uuidString))
        defer { board.releaseGlobally() }
        reader.text.setSelectedRange(NSRange(location: 0, length: reader.string.length))
        board.clearContents()
        XCTAssertTrue(reader.text.writeSelection(to: board, types: reader.text.writablePasteboardTypes))
        let plain = try XCTUnwrap(board.string(forType: .string))
        var rest = plain[...]
        for part in ["Selection Heading", "List item alpha", "List item beta", "ColOne", "ColTwo", "CellRed", "CellBlue",
                     "let selectionSentinel = 42"] {
            let found = try XCTUnwrap(rest.range(of: part), "\(part) is missing or out of order in \(plain)")
            rest = rest[found.upperBound...]
        }
    }

    /// The drawn areas of several matches. Each match must have one of its own.
    private func visibleRects(_ matches: [NSRange], in reader: Reader, file: StaticString = #filePath, line: UInt = #line) -> [NSRect] {
        matches.flatMap { match in
            let rects = reader.layout.matchRects(for: match)
            XCTAssertFalse(rects.isEmpty, "Nothing marks \(reader.string.substring(with: match)) at \(match)", file: file, line: line)
            return rects
        }
    }

    func testWrappedMultibyteAndNeighboringMatches() async throws {
        let phrase = "Þórsmörk 山の灯り 👩🏽‍🚀 café"
        let prose = Array(repeating: phrase, count: 14).joined(separator: " ")
        let reader = try await Reader("| Place | Light |\n|---|---|\n| lantern | 灯り |\n\n" + prose, width: 420)
        let matches = reader.matches(phrase)
        XCTAssertEqual(matches.count, 14)
        let before = try reader.bitmap()
        reader.find(matches, active: 3)
        let rects = visibleRects(matches, in: reader)
        XCTAssertGreaterThan(rects.count, matches.count, "Expected a match to wrap.")
        for rect in rects {
            XCTAssertGreaterThan(rect.width, 0)
            XCTAssertGreaterThan(rect.height, 0)
        }
        try assertPaint(reader, before: before, staysIn: rects)

        // Words touching each other, repeated letters and a table cell.
        for query in ["灯り", "é", "lantern", "a"] {
            let found = reader.matches(query)
            XCTAssertFalse(found.isEmpty, query)
            reader.find(found, active: found.count - 1)
            let rects = visibleRects(found, in: reader)
            if query == "lantern" {
                let cell = reader.glyphRect(try XCTUnwrap(found.first))
                XCTAssertEqual(rects.count, 1)
                XCTAssertEqual(try XCTUnwrap(rects.first).minX, cell.minX, accuracy: 0.5)
                XCTAssertEqual(try XCTUnwrap(rects.first).maxX, cell.maxX, accuracy: 0.5)
                XCTAssertTrue(cell.insetBy(dx: -1, dy: -1).contains(try XCTUnwrap(rects.first)))
            }
            try assertPaint(reader, before: before, staysIn: rects)
        }
    }

    func testCodeCardKeepsFindAndSelectionVisible() async throws {
        for appearance in [ThemeAppearance.light, .dark] {
            let reader = try await Reader("```\nfirst line\nunique sentinel here\nlast line\n```", appearance: appearance)
            let match = try XCTUnwrap(reader.matches("sentinel").first)
            XCTAssertTrue(reader.layout.codeBlockRanges.contains { NSLocationInRange(match.location, $0) })
            reader.window.makeFirstResponder(reader.text)
            let before = try reader.bitmap()
            reader.find([match])
            try assertPaint(reader, before: before, staysIn: reader.layout.matchRects(for: match))
            reader.find([])
            reader.text.setSelectedRange(match)
            try assertPaint(reader, before: before, staysIn: [reader.glyphRect(match)])
        }
    }

    func testOrdinarySelectionKeepsItsNativeShape() async throws {
        let reader = try await Reader("Look for the red lantern\nnear the lighthouse.")
        let match = try XCTUnwrap(reader.matches("lantern near").first)
        reader.window.makeFirstResponder(reader.text)
        reader.text.setSelectedRange(match)
        let selected = try reader.bitmap()
        reader.find([match])
        // An opaque selection sits over the match, exactly as it did before.
        try assertPaint(reader, before: selected, staysIn: [])

        reader.text.setSelectedRange(NSRange(location: 0, length: 0))
        let found = try reader.bitmap()
        XCTAssertNotEqual(found.tiffRepresentation, selected.tiffRepresentation)
        reader.find([])
        reader.text.setSelectedRange(match)
        try assertPaint(reader, before: selected, staysIn: [])
    }

    func testQuoteRuleCoversEachParagraphWithoutCrossingGaps() async throws {
        let long = String(repeating: "Wait by the blue gate 山の灯り. ", count: 10)
        let source = "> Shelter on the lower deck.<br>**Keep the camera dry.**\n>\n> \(long)\n>\n> Short.\n>\n> > Nested first.<br>Nested second.\n\nBetween\n\n> Neighbor.\n\n<!-- -->\n\n> Last."
        for vault in [true, false] {
            let reader = try await Reader(source, vault: vault, width: 480)
            let rules = reader.rules()
            let starts = ["Shelter", "Wait", "Short", "Nested first", "Neighbor", "Last"]
            let ends = ["dry.", "Short", "Short", "second", "Neighbor", "Last"]
            guard rules.count == starts.count else {
                XCTFail("Expected \(starts.count) quote rules, found \(rules.count) (vault: \(vault))")
                continue
            }
            for (i, rule) in rules.enumerated() {
                let first = reader.lineRect(reader.string.range(of: starts[i]).location)
                var end = reader.string.range(of: ends[i]).location
                if i == 1 { end = NSMaxRange(reader.string.paragraphRange(for: reader.string.range(of: "Wait"))) - 1 }
                let last = reader.lineRect(end)
                XCTAssertGreaterThanOrEqual(rule.minY, first.minY - 1, starts[i])
                XCTAssertLessThan(rule.minY, first.maxY, starts[i])
                XCTAssertGreaterThan(rule.maxY, last.maxY - 0.5 * last.height, starts[i])
                XCTAssertLessThanOrEqual(rule.maxY, last.maxY + 1, starts[i])
                XCTAssertLessThan(rule.maxX, reader.glyphRect(reader.string.range(of: starts[i])).minX, starts[i])
                if i > 0 { XCTAssertGreaterThan(rule.minY, rules[i - 1].maxY, starts[i]) }
            }
            XCTAssertGreaterThan(rules[1].height, 3 * rules[2].height)
            XCTAssertEqual(rules[0].minX, rules[2].minX, accuracy: 0.5)
        }
    }

    func testQuoteRulePaintsBesideLaterLines() async throws {
        let reader = try await Reader("> Shelter on the lower deck.<br>**Keep the camera dry.**\n\nAshore")
        let rule = try XCTUnwrap(reader.rules().first)
        let origin = reader.text.textContainerOrigin
        let storage = try XCTUnwrap(reader.text.textStorage)
        let color = try XCTUnwrap(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor)
        let keep = reader.string.range(of: "Keep")
        guard keep.location != NSNotFound else { return XCTFail("The second line is missing") }
        let second = reader.lineRect(keep.location)

        // Redraw the second line alone, as scrolling does.
        let area = second.offsetBy(dx: origin.x, dy: origin.y)
        let bitmap = try XCTUnwrap(reader.text.bitmapImageRepForCachingDisplay(in: area))
        reader.text.cacheDisplay(in: area, to: bitmap)
        let scale = CGFloat(bitmap.pixelsWide) / area.width
        let x = Int((rule.midX - second.minX) * scale)
        let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: 2)?.usingColorSpace(.sRGB))
        let background = try XCTUnwrap(bitmap.colorAt(x: x + Int(4 * scale), y: 2)?.usingColorSpace(.sRGB))
        let wanted = try XCTUnwrap(color.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(abs(pixel.blueComponent - background.blueComponent), 0.2)
        XCTAssertEqual(pixel.blueComponent, wanted.blueComponent, accuracy: 0.12)

        // The marker stays in the text, so stored passages keep their offsets.
        XCTAssertTrue(reader.text.string.hasPrefix("┃ Shelter"))
        XCTAssertEqual(reader.document.attributedString.string, reader.text.string)
    }

    /// AppKit draws the bar itself with a substitute font. The rest of the rule
    /// must continue that same column of pixels.
    func testQuoteRuleContinuesTheBarInEveryTypeface() async throws {
        for typeface in ReadingTypeface.allCases {
            let reader = try await Reader("> Shelter on the lower deck.<br>**Keep the camera dry.**\n\nAshore", typeface: typeface)
            let rule = try XCTUnwrap(reader.rules().first, typeface.rawValue)
            let origin = reader.text.textContainerOrigin
            let bitmap = try reader.bitmap()
            let scale = CGFloat(bitmap.pixelsWide) / reader.text.bounds.width
            let background = try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)?.usingColorSpace(.sRGB)).blueComponent
            func painted(_ y: CGFloat) throws -> ClosedRange<Int> {
                let center = (rule.midX + origin.x) * scale
                let columns = try (Int(center - 5 * scale)...Int(center + 5 * scale)).filter { x in
                    let pixel = try XCTUnwrap(bitmap.colorAt(x: x, y: Int((y + origin.y) * scale))?.usingColorSpace(.sRGB))
                    return pixel.blueComponent - background > 0.4
                }
                return try XCTUnwrap(columns.first, typeface.rawValue)...XCTUnwrap(columns.last)
            }
            let bar = try painted(rule.minY + 4)
            // Find the last line without asking the rule, which could stop early.
            let keep = reader.string.range(of: "Keep")
            guard keep.location != NSNotFound else { return XCTFail("The last line is missing in \(typeface.rawValue)") }
            let tail = reader.lineRect(keep.location).midY
            XCTAssertGreaterThan(rule.maxY, tail, typeface.rawValue)
            for y in Array(stride(from: rule.minY + 5, to: rule.maxY - 2, by: 1)) + [tail] {
                let row = try painted(y)
                XCTAssertLessThanOrEqual(abs(row.lowerBound - bar.lowerBound), 1, typeface.rawValue)
                XCTAssertLessThanOrEqual(abs(row.upperBound - bar.upperBound), 1, typeface.rawValue)
            }
        }
    }

    func testQuoteRuleStopsAtTheLastLineBeingDrawn() async throws {
        let reader = try await Reader("> " + String(repeating: "Wait by the blue gate. ", count: 80), width: 420)
        let full = try XCTUnwrap(reader.rules().first)
        let marker = NSRange(location: 0, length: 2)
        let middle = NSRange(location: 300, length: 100)
        let rule = try XCTUnwrap(reader.layout.quoteRule(forMarker: marker, visible: middle)).full
        XCTAssertEqual(rule.maxY, reader.lineRect(399).maxY, accuracy: 0.5)
        XCTAssertEqual(rule.minY, full.minY, accuracy: 0.5)
        XCTAssertGreaterThan(full.maxY, rule.maxY)

        // A redraw of one word on the final line keeps the rule out of the gap.
        for source in ["> Short quote.\n\nAshore", "> Shelter below.<br>Short quote.\n\nAshore"] {
            let reader = try await Reader(source)
            let full = try XCTUnwrap(reader.rules().first)
            let word = reader.string.range(of: "Short")
            let partial = try XCTUnwrap(reader.layout.quoteRule(forMarker: marker, visible: word))
            XCTAssertEqual(partial.full, full)
            XCTAssertEqual(partial.tail.isEmpty, !source.contains("<br>"))
        }
    }

    func testBidirectionalMatchLeavesTheLettersBetweenUnpainted() async throws {
        let reader = try await Reader("hello שלום world")
        let match = reader.string.range(of: "lo של")
        let rects = reader.layout.matchRects(for: match)
        let between = reader.glyphRect(reader.string.range(of: "ום"))
        XCTAssertGreaterThan(rects.count, 1)
        for rect in rects { XCTAssertLessThan(rect.intersection(between).width, 1) }
        let before = try reader.bitmap()
        reader.find([match])
        try assertPaint(reader, before: before, staysIn: rects)
    }

    func testMatchesBesideInvisibleCharactersAtTheEnd() async throws {
        let reader = try await Reader("> lantern\u{200B}\u{FEFF}")
        XCTAssertEqual(reader.rules().count, 1)
        for location in 0..<reader.string.length {
            _ = reader.layout.matchRects(for: NSRange(location: location, length: reader.string.length - location))
            _ = reader.layout.matchRects(for: NSRange(location: location, length: 1))
        }
        reader.find([NSRange(location: 0, length: reader.string.length)])
        _ = try reader.bitmap()
    }
}
