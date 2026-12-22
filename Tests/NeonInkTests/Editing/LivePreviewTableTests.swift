import AppKit
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class LivePreviewTableTests: XCTestCase {
    private let theme = AppearancePreferences.default.snapshot(for: .light)
    private let sample = """
    # Camera settings

    | Lens | Exposure | ISO |
    | :--- | :---: | ---: |
    | **20 mm** | 3 sec | 1600 |
    | 35 mm | 5 sec | 2000 |

    After the shoot
    """

    private func makeView(_ source: String, width: CGFloat = 600) -> (NSTextView, MarkdownLivePreview) {
        let root = FileManager.default.temporaryDirectory
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("sample.md"), libraryRoot: root)
        let view = NSTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: width, height: 820)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.lineFragmentPadding = 0
        view.textContainerInset = NSSize(width: 20, height: 20)
        view.isRichText = false
        view.isEditable = true
        view.allowsUndo = true
        view.backgroundColor = theme.colors.readerBackground.nsColor
        view.textStorage?.setAttributedString(NSAttributedString(string: source, attributes: MarkdownLivePreview.bodyAttributes(for: theme)))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        let preview = MarkdownLivePreview(document: document, theme: theme)
        preview.attach(to: view)
        return (view, preview)
    }

    private func paragraph(_ view: NSTextView, containing text: String) throws -> NSAttributedString {
        let storage = try XCTUnwrap(view.textContentStorage)
        let manager = try XCTUnwrap(view.textLayoutManager)
        manager.ensureLayout(for: storage.documentRange)
        let source = view.string as NSString
        let target = source.range(of: text)
        XCTAssertNotEqual(target.location, NSNotFound)
        let start = try XCTUnwrap(storage.location(storage.documentRange.location, offsetBy: target.location))
        let paragraph = try XCTUnwrap(manager.textLayoutFragment(for: start)?.textElement as? NSTextParagraph)
        XCTAssertEqual(paragraph.attributedString.length, source.paragraphRange(for: target).length)
        return paragraph.attributedString
    }

    func testEntireBlockRevealsOnceAndDoesNotReparseWhileTyping() throws {
        let (view, preview) = makeView(sample)
        defer { preview.detach() }
        let header = try paragraph(view, containing: "Lens")
        let table = try XCTUnwrap(header.attribute(.attachment, at: 0, effectiveRange: nil) as? LivePreviewTableSection)
        XCTAssertNotNil(table.image)
        XCTAssertFalse(try paragraph(view, containing: "35 mm").string.contains("|"))
        XCTAssertEqual(preview.tableParseCount, 1)
        let edit = (sample as NSString).range(of: "20 mm").location
        view.setSelectedRange(NSRange(location: edit, length: 0))
        preview.selectionDidChange()
        XCTAssertEqual(try paragraph(view, containing: "Lens").string, "| Lens | Exposure | ISO |\n")
        XCTAssertEqual(try paragraph(view, containing: "20 mm").string, "| **20 mm** | 3 sec | 1600 |\n")
        XCTAssertEqual(try paragraph(view, containing: "2000").string, "| 35 mm | 5 sec | 2000 |\n")
        for _ in 0..<12 {
            view.insertText("x", replacementRange: view.selectedRange())
            preview.selectionDidChange()
            XCTAssertTrue(try paragraph(view, containing: "20 mm").string.contains("**"))
        }
        view.setSelectedRange((view.string as NSString).range(of: "2000"))
        preview.selectionDidChange()
        XCTAssertTrue(try paragraph(view, containing: "Lens").string.contains("|"))
        XCTAssertEqual(preview.tableParseCount, 1)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        preview.selectionDidChange()
        let updated = try paragraph(view, containing: "Lens")
        let newTable = try XCTUnwrap(updated.attribute(.attachment, at: 0, effectiveRange: nil) as? LivePreviewTableSection)
        XCTAssertFalse(newTable === table)
        XCTAssertEqual(preview.tableParseCount, 2)
        view.setSelectedRange((view.string as NSString).range(of: "35 mm"))
        preview.selectionDidChange()
        preview.selectionDidChange(focused: false)
        let cached = try paragraph(view, containing: "Lens")
        XCTAssertTrue(cached.attribute(.attachment, at: 0, effectiveRange: nil) as? LivePreviewTableSection === newTable)
        XCTAssertEqual(preview.tableParseCount, 2)
        XCTAssertEqual(view.string, sample.replacingOccurrences(of: "20 mm", with: String(repeating: "x", count: 12) + "20 mm"))
    }

    func testTableReservesItsHeightBeforeTextKitAsksForDrawingBounds() throws {
        let (view, preview) = makeView(sample)
        defer { preview.detach() }
        let storage = try XCTUnwrap(view.textContentStorage)
        let source = sample as NSString
        let header = source.paragraphRange(for: source.range(of: "Lens"))
        let paragraph = try XCTUnwrap(preview.textContentStorage(storage, textParagraphWith: header)?.attributedString)
        let section = try XCTUnwrap(paragraph.attribute(.attachment, at: 0, effectiveRange: nil) as? LivePreviewTableSection)
        XCTAssertGreaterThan(section.bounds.height, 60)
        XCTAssertEqual(section.bounds.size, section.image?.size)
        let grid = try XCTUnwrap(preview.glyphRect(at: header.location))
        let after = try XCTUnwrap(preview.glyphRect(at: source.range(of: "After").location))
        XCTAssertGreaterThanOrEqual(after.minY, grid.maxY)
        XCTAssertEqual(view.string, sample)
    }

    func testClickMapsToCellWithUnicodeAndOptionalPipes() throws {
        let source = "Sky\n\nPlace | Notes | ISO\n:-- | :---: | --:\n🌌 北 \\| 海 | *Late* | 2400\nRidge | Sun | 400"
        let (view, preview) = makeView(source)
        defer { preview.detach() }
        let header = try paragraph(view, containing: "Place")
        XCTAssertTrue(header.string.hasPrefix("\u{fffc}"))
        let frame = try XCTUnwrap(preview.glyphRect(at: (source as NSString).range(of: "Place").location))
        XCTAssertGreaterThan(frame.width, 500)
        XCTAssertTrue(preview.handleClick(at: NSPoint(x: frame.maxX - 25, y: frame.midY)))
        preview.selectionDidChange()
        XCTAssertEqual(view.selectedRange().location, (source as NSString).range(of: "2400").location)
        XCTAssertEqual(try paragraph(view, containing: "Place").string, "Place | Notes | ISO\n")
        XCTAssertTrue(try paragraph(view, containing: "Ridge").string.hasSuffix("400"))
        view.setSelectedRange(NSRange(location: (source as NSString).length, length: 0))
        preview.selectionDidChange()
        XCTAssertTrue(try paragraph(view, containing: "Place").string.hasPrefix("Place"))
        XCTAssertEqual(view.string, source)
    }

    func testMalformedAndFencedTablesStayReadable() throws {
        for block in [
            "A | B\nnot | a table",
            "A | B\n--- | --- | ---\n1 | 2",
            "| A | B |\n| --- | --- |\n| 1 | 2 | 3 |",
            "    | A | B |\n    | --- | --- |\n    | 1 | 2 |",
            "```md\n| A | B |\n| --- | --- |\n| 1 | 2 |\n```"
        ] {
            let (view, preview) = makeView("Start\n\n" + block + "\n\nFinish")
            defer { preview.detach() }
            XCTAssertTrue(try paragraph(view, containing: "A | B").string.contains("A | B"), String(block.prefix(50)))
            XCTAssertTrue(try paragraph(view, containing: "Finish").string.contains("Finish"))
        }
    }

    func testLargeTableRevealsEveryRowAndMapsTheLastCellAfterUnicode() throws {
        let source = "Start\n\n| Stop | Notes | ISO |\n| :--- | --- | ---: |\n"
            + (1...512).map { "| Ridge \($0) 🌌 | 北 \\| 海 by moonlight | \(1000 + $0) |\n" }.joined()
            + "\nEnd"
        let (view, preview) = makeView(source)
        defer { preview.detach() }
        let header = try paragraph(view, containing: "Stop")
        XCTAssertTrue(header.string.hasPrefix("\u{fffc}"))
        let table = try XCTUnwrap(header.attribute(.attachment, at: 0, effectiveRange: nil) as? LivePreviewTableSection)
        XCTAssertEqual(table.image?.cacheMode, .never)
        let last = (source as NSString).range(of: "| Ridge 512").location
        let section = try XCTUnwrap(preview.glyphRect(at: last))
        XCTAssertGreaterThan(section.width, 500)
        XCTAssertTrue(preview.handleClick(at: NSPoint(x: section.maxX - 20, y: section.midY)))
        let cell = (source as NSString).range(of: "1512")
        XCTAssertEqual(view.selectedRange().location, cell.location)
        XCTAssertEqual(try paragraph(view, containing: "Stop").string, "| Stop | Notes | ISO |\n")
        XCTAssertTrue(try paragraph(view, containing: "Ridge 211").string.contains("北 \\| 海"))
        view.insertText("3200", replacementRange: cell)
        preview.selectionDidChange()
        XCTAssertEqual(preview.tableParseCount, 1)
        view.setSelectedRange(.init())
        preview.selectionDidChange()
        XCTAssertTrue(try paragraph(view, containing: "Stop").string.hasPrefix("\u{fffc}"))
        XCTAssertEqual(preview.tableParseCount, 2)
        XCTAssertEqual(view.string, source.replacingOccurrences(of: "1512", with: "3200"))
    }

    func testRebuildParsesOnlyChangedBodyLinesAndRevalidatesTheGrid() throws {
        let text = "Place | ISO\r\n--- | ---:\r\nCafé | 800\r\nHill | 1200\r\nMoon | 1600"
        let original = try XCTUnwrap(LivePreviewTable(source: text, theme: theme))
        XCTAssertEqual(original.parsedBodyRowCount, 3)
        let edit = text.replacingOccurrences(of: "Café", with: "Cafe\u{301}")
            .replacingOccurrences(of: "Moon", with: "**Moon** 🌙")
        let updated = try XCTUnwrap(LivePreviewTable(source: edit, theme: theme, previous: original))
        XCTAssertEqual(updated.parsedBodyRowCount, 2)
        let changedAlignment = edit.replacingOccurrences(of: "---:", with: ":---:")
        let realigned = try XCTUnwrap(LivePreviewTable(source: changedAlignment, theme: theme, previous: updated))
        XCTAssertEqual(realigned.parsedBodyRowCount, 3)
        let extended = try XCTUnwrap(LivePreviewTable(source: edit + "\r\nLake | 200", theme: theme, previous: updated))
        XCTAssertEqual(extended.parsedBodyRowCount, 4)
        XCTAssertNil(LivePreviewTable(source: edit + " | hidden", theme: theme, previous: updated))
        XCTAssertNil(LivePreviewTable(source: edit.replacingOccurrences(of: "---:", with: "bad"), theme: theme, previous: updated))
    }

    func testSectionCanRedrawAfterItsBitmapIsEvictedOrResized() throws {
        let cache = NSCache<NSImage, NSImage>()
        let table = try XCTUnwrap(LivePreviewTable(source: "A | B\n--- | ---\nOne | Two", theme: theme, bitmapCache: cache))
        let section = try XCTUnwrap(table.section(at: 0))
        let storage = NSTextContentStorage()
        let location = storage.documentRange.location
        func draw(_ width: CGFloat) throws -> NSImage {
            let bounds = section.attachmentBounds(for: [:], location: location, textContainer: nil,
                                                  proposedLineFragment: CGRect(x: 0, y: 0, width: width, height: 20), position: .zero)
            return try XCTUnwrap(section.image(for: bounds, attributes: [:], location: location, textContainer: nil))
        }
        let first = try draw(600)
        XCTAssertFalse(first === section.image)
        XCTAssertEqual(section.image?.cacheMode, .never)
        XCTAssertTrue(try draw(600) === first)
        cache.removeAllObjects()
        let redrawn = try draw(600)
        XCTAssertFalse(redrawn === first)
        XCTAssertEqual(redrawn.size, first.size)
        XCTAssertLessThan(try draw(360).size.width, first.size.width)
    }

    func testEditingWidthAndUnicodePreservesLaterCellHitsAcrossSections() throws {
        let source = "Start\n\n| Place | Notes | ISO |\n| --- | --- | ---: |\n"
            + (1...12).map { "| Hill \($0) | Moonrise at the quiet shore | \(1000 + $0) |\n" }.joined()
            + "\nEnd"
        let (view, preview) = makeView(source, width: 430)
        defer { preview.detach() }
        _ = try paragraph(view, containing: "Place")
        let start = (source as NSString).range(of: "| Place").location
        let initial = try XCTUnwrap(preview.glyphRect(at: start))
        var value = "Hill 1 "
        for replacement in ["🌌 A long and winding trail to the summit ", "Pine "] {
            let edit = (view.string as NSString).range(of: value)
            view.setSelectedRange(edit)
            preview.selectionDidChange()
            view.insertText(replacement, replacementRange: edit)
            preview.selectionDidChange()
            view.setSelectedRange(.init())
            preview.selectionDidChange()
            value = replacement
            _ = try paragraph(view, containing: "Place")
            let grid = try XCTUnwrap(preview.glyphRect(at: start))
            if replacement == "Pine " {
                XCTAssertEqual(grid.height, initial.height)
            } else {
                XCTAssertGreaterThan(grid.height, initial.height)
            }
            let text = view.string as NSString
            let next = try XCTUnwrap(preview.glyphRect(at: text.range(of: "| Hill 8").location))
            XCTAssertTrue(preview.handleClick(at: NSPoint(x: next.maxX - 15, y: next.maxY - 16)))
            XCTAssertEqual(view.selectedRange().location, text.range(of: "1012").location)
        }
    }

    func testWideTableAndLongCellStillUseOneDisplayBlock() throws {
        let wide = "A" + String(repeating: " | B", count: 15) + "\n---" + String(repeating: " | ---", count: 15)
            + "\n1" + String(repeating: " | 2", count: 15)
        let long = "A | B\n--- | ---\n1 | " + String(repeating: "abc ", count: 9000)
        for block in [wide, long] {
            let (view, preview) = makeView("Start\n\n" + block + "\n\nFinish")
            defer { preview.detach() }
            XCTAssertTrue(try paragraph(view, containing: "A | B").string.hasPrefix("\u{fffc}"))
            XCTAssertFalse(try paragraph(view, containing: "1 | ").string.contains("|"))
            view.setSelectedRange((view.string as NSString).range(of: "1 | "))
            preview.selectionDidChange()
            XCTAssertTrue(try paragraph(view, containing: "A | B").string.contains("A | B"))
            XCTAssertTrue(try paragraph(view, containing: "1 | ").string.contains("1 | "))
        }
    }

    func testWideTableSplitsDrawingAndStillMapsTheLastColumn() throws {
        let header = "| Name |" + String(repeating: " N |", count: 30) + " ISO |\n"
        let separator = "|" + String(repeating: " --- |", count: 32) + "\n"
        let values = String(repeating: " 8 |", count: 30)
        let source = "Start\n\n" + header + separator
            + (1...5).map { "| \($0) |" + values + " \(1000 + $0) |\n" }.joined()
            + "\nEnd"
        let (view, preview) = makeView(source)
        defer { preview.detach() }
        XCTAssertTrue(try paragraph(view, containing: "Name").string.hasPrefix("\u{fffc}"))
        XCTAssertTrue(try paragraph(view, containing: "| 4 |").string.hasPrefix("\u{fffc}"))
        let start = (source as NSString).range(of: "| 4 |").location
        let section = try XCTUnwrap(preview.glyphRect(at: start))
        XCTAssertTrue(preview.handleClick(at: NSPoint(x: section.maxX - 4, y: section.maxY - 16)))
        XCTAssertEqual(view.selectedRange().location, (source as NSString).range(of: "1005").location)
        XCTAssertEqual(try paragraph(view, containing: "Name").string, header)
        XCTAssertEqual(view.string, source)
    }

    func testWrappedCellsReflowOnResizeAndHitTestingTracksTheNewRowBoundaries() throws {
        let source = """
        Start

        | Stop | Notes | ISO |
        | --- | --- | ---: |
        | **Waterfalls** | The first rays of morning light reached the ridge above the shore. | 640 |
        | Lagoon | A *bright* moon, `ISO 2000`. | 2000 |
        | 里山 | 北の空と星 🌠 | 1000 |

        After
        """
        let (view, preview) = makeView(source, width: 380)
        defer { preview.detach() }
        let start = (source as NSString).range(of: "| Stop").location
        func grid() throws -> NSRect {
            let header = try paragraph(view, containing: "Stop")
            let style = try XCTUnwrap(header.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            let rect = try XCTUnwrap(preview.glyphRect(at: start))
            XCTAssertEqual(style.minimumLineHeight, rect.height, accuracy: 1)
            return rect
        }
        let narrow = try grid()
        let after = (source as NSString).range(of: "After").location
        let narrowEnd = try XCTUnwrap(preview.glyphRect(at: after))
        XCTAssertGreaterThanOrEqual(narrowEnd.minY, narrow.maxY)
        view.setFrameSize(NSSize(width: 600, height: 820))
        let wide = try grid()
        let expandedEnd = try XCTUnwrap(preview.glyphRect(at: after))
        XCTAssertGreaterThan(narrow.height, wide.height)
        XCTAssertLessThan(narrow.width, wide.width)
        XCTAssertEqual(narrowEnd.minY - expandedEnd.minY, narrow.height - wide.height, accuracy: 1)
        view.setFrameSize(NSSize(width: 380, height: 820))
        XCTAssertEqual(try grid().height, narrow.height, accuracy: 1)
        XCTAssertTrue(preview.handleClick(at: NSPoint(x: narrow.maxX - 15, y: narrow.maxY - 16)))
        XCTAssertEqual(view.selectedRange().location, (source as NSString).range(of: "1000").location)
        XCTAssertEqual(preview.tableParseCount, 1)
    }

    func testEditingDelimiterAndAddingRowsKeepsRawSourceUntilExit() throws {
        let (view, preview) = makeView(sample)
        defer { preview.detach() }
        let separator = (sample as NSString).range(of: ":---:")
        view.setSelectedRange(separator)
        preview.selectionDidChange()
        view.insertText("broken", replacementRange: separator)
        preview.selectionDidChange()
        XCTAssertTrue(try paragraph(view, containing: "20 mm").string.contains("**20 mm**"))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        preview.selectionDidChange()
        XCTAssertTrue(try paragraph(view, containing: "Lens").string.contains("| Lens"))
        view.setSelectedRange((view.string as NSString).range(of: "broken"))
        preview.selectionDidChange()
        view.insertText(":---:", replacementRange: view.selectedRange())
        preview.selectionDidChange()
        let end = NSMaxRange((view.string as NSString).range(of: "2000 |"))
        view.setSelectedRange(NSRange(location: end, length: 0))
        preview.selectionDidChange()
        view.insertText("\n| 50 mm | 4 sec | 3200 |", replacementRange: view.selectedRange())
        preview.selectionDidChange()
        XCTAssertTrue(try paragraph(view, containing: "Lens").string.contains("| Lens"))
        XCTAssertTrue(try paragraph(view, containing: "3200").string.contains("| 50 mm"))
        view.setSelectedRange((view.string as NSString).range(of: "After"))
        preview.selectionDidChange()
        XCTAssertTrue(try paragraph(view, containing: "Lens").string.hasPrefix("\u{fffc}"))
        XCTAssertFalse(try paragraph(view, containing: "3200").string.contains("|"))
        preview.detach()
        XCTAssertTrue(try paragraph(view, containing: "3200").string.contains("| 50 mm"))
    }

    private var tallTable: String {
        "Start\n\n| Stop | ISO |\n| :--- | ---: |\n"
            + (1...96).map { "| Ridge \($0) | \(1000 + $0) |\n" }.joined()
            + "\nAfter the last stop\n" + String(repeating: "\nAnother stop.\n", count: 50)
    }

    func testTableReservesEverySectionWhenAttachmentsDoNotContributeToLineHeight() throws {
        let source = tallTable as NSString
        let (view, preview) = makeView(source as String)
        let storage = try XCTUnwrap(view.textContentStorage)
        let rendered = NSMutableAttributedString(attributedString: try XCTUnwrap(view.textStorage))
        var sections: [(offset: Int, height: CGFloat)] = []
        var offset = source.range(of: "| Stop").location
        let end = source.range(of: "\n\nAfter").location
        while offset < end {
            let range = source.paragraphRange(for: NSRange(location: offset, length: 0))
            let line = try XCTUnwrap(preview.textContentStorage(storage, textParagraphWith: range)?.attributedString)
            if let section = line.attribute(.attachment, at: 0, effectiveRange: nil) as? LivePreviewTableSection {
                sections.append((offset, section.bounds.height))
            }
            rendered.replaceCharacters(in: range, with: line)
            offset = NSMaxRange(range)
        }
        preview.detach()
        XCTAssertGreaterThan(sections.count, 1)

        // Model the macOS 27.0.1 layout pass. Preserve the actual paragraph
        // styles, fonts and UTF-16 offsets, but omit the images' ascent.
        let all = NSRange(location: 0, length: rendered.length)
        rendered.removeAttribute(.attachment, range: all)
        rendered.mutableString.replaceOccurrences(of: "\u{fffc}", with: "\u{2060}", range: all)
        view.textStorage?.setAttributedString(rendered)
        let manager = try XCTUnwrap(view.textLayoutManager)
        manager.ensureLayout(for: storage.documentRange)
        var previousBottom: CGFloat?
        for section in sections {
            let location = try XCTUnwrap(storage.location(storage.documentRange.location, offsetBy: section.offset))
            let fragment = try XCTUnwrap(manager.textLayoutFragment(for: location))
            let baseline = try XCTUnwrap(fragment.textLineFragments.first).glyphOrigin.y
            let bottom = view.textContainerOrigin.y + fragment.layoutFragmentFrame.minY + baseline
            XCTAssertEqual(baseline, section.height, accuracy: 1)
            if let previousBottom {
                XCTAssertEqual(bottom - section.height, previousBottom, accuracy: 1)
            }
            previousBottom = bottom
        }
    }

    func testMovingBelowTallTableKeepsDestinationInViewport() throws {
        let source = tallTable
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 480),
                            styleMask: .borderless, backing: .buffered, defer: false)
        let scroll = NSScrollView()
        panel.contentView = scroll
        let (view, preview) = makeView(source)
        defer { preview.detach() }
        view.frame = scroll.bounds
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = view
        panel.makeFirstResponder(view)
        func layout() {
            scroll.layoutSubtreeIfNeeded()
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        }
        layout()
        // Lay out the test fixture up to the last section before positioning
        // the viewport. Offscreen fragments otherwise use estimated heights.
        let manager = try XCTUnwrap(view.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
        let last = (source as NSString).range(of: "| Ridge 96").location
        let grid = try XCTUnwrap(preview.glyphRect(at: last))
        XCTAssertGreaterThan(grid.minY, view.visibleRect.height * 3)
        view.scrollRangeToVisible(NSRange(location: last, length: 1))
        layout()
        view.scroll(NSPoint(x: 0, y: grid.maxY - 300))
        layout()
        XCTAssertTrue(view.visibleRect.intersects(grid))
        XCTAssertTrue(preview.handleClick(at: NSPoint(x: grid.maxX - 24, y: grid.maxY - 16)))
        layout()
        let cell = (source as NSString).range(of: "1096").location
        XCTAssertEqual(view.selectedRange().location, cell)
        XCTAssertTrue(view.visibleRect.intersects(try XCTUnwrap(preview.glyphRect(at: cell))))
        let after = (source as NSString).range(of: "After").location
        let before = try XCTUnwrap(preview.glyphRect(at: after)).midY - view.visibleRect.minY
        XCTAssertTrue((0...view.visibleRect.height).contains(before))
        view.setSelectedRange(NSRange(location: after, length: 0))
        preview.selectionDidChange()
        layout()
        let destination = try XCTUnwrap(preview.glyphRect(at: after))
        XCTAssertTrue(view.visibleRect.intersects(destination))
        XCTAssertEqual(destination.midY - view.visibleRect.minY, before, accuracy: destination.height)
    }

    func testTypingBesideGridSkipsInvalidationUntilABoundaryChanges() throws {
        let table = "| Name | Value |\n|---|---|\n| First | 1 |\n"
        for label in ["Before", "After"] {
            let text = NSMutableString(string: "Before\n" + table + "After")
            let tables = LivePreviewTables(theme: theme)
            let caret = NSMaxRange(text.range(of: label))
            tables.select(caret, in: text)
            text.insert("!", at: caret)
            XCTAssertNil(tables.didEdit(text, range: NSRange(location: caret, length: 1), delta: 1))
            text.deleteCharacters(in: NSRange(location: caret, length: 1))
            XCTAssertNil(tables.didEdit(text, range: NSRange(location: caret, length: 0), delta: -1))
            text.insert("|", at: caret)
            let affected = try XCTUnwrap(tables.didEdit(text, range: NSRange(location: caret, length: 1), delta: 1))
            XCTAssertTrue(NSLocationInRange(text.range(of: "First").location, affected))
        }
    }

    func testRemovingTheLastPipeOrSplittingARowRefreshesTheGrid() {
        let text = NSMutableString(string: "A | B\n---|---\n1 | 2\nCaption")
        let tables = LivePreviewTables(theme: theme)
        tables.select(text.range(of: "Caption").location, in: text)
        let delimiter = text.range(of: "---|").location + 3
        text.deleteCharacters(in: NSRange(location: delimiter, length: 1))
        XCTAssertNotNil(tables.didEdit(text, range: NSRange(location: delimiter, length: 0), delta: -1))
        text.insert("\n", at: delimiter)
        XCTAssertNotNil(tables.didEdit(text, range: NSRange(location: delimiter, length: 1), delta: 1))
    }

    func testEditsOutsideSelectionRefreshOnlyAffectedPreviews() async throws {
        let source = sample + "\n\n" + sample.replacingOccurrences(of: "Lens", with: "Other")
        let (view, preview) = makeView(source)
        defer { preview.detach() }
        func attachment(_ title: String) throws -> LivePreviewTableSection? {
            try paragraph(view, containing: title).attribute(.attachment, at: 0, effectiveRange: nil) as? LivePreviewTableSection
        }
        let first = try XCTUnwrap(attachment("Lens"))
        let other = try XCTUnwrap(attachment("Other"))
        let storage = try XCTUnwrap(view.textStorage)
        storage.replaceCharacters(in: (view.string as NSString).range(of: "1600"), with: "3200")
        await Task.yield()
        let changed = try XCTUnwrap(attachment("Lens"))
        XCTAssertFalse(first === changed)
        XCTAssertTrue(try attachment("Other") === other)
        storage.replaceCharacters(in: (view.string as NSString).range(of: ":---:"), with: "broken")
        await Task.yield()
        XCTAssertNil(try attachment("Lens"))
        XCTAssertTrue(try paragraph(view, containing: "3200").string.contains("3200"))
        storage.replaceCharacters(in: (view.string as NSString).range(of: "broken"), with: ":---:")
        await Task.yield()
        XCTAssertTrue(try attachment("Lens") === changed)
        storage.replaceCharacters(in: NSRange(location: 0, length: 0), with: "🌊\n")
        await Task.yield()
        XCTAssertTrue(try attachment("Lens") === changed)
        XCTAssertTrue(try attachment("Other") === other)
        XCTAssertEqual(preview.tableParseCount, 3)
    }
}
