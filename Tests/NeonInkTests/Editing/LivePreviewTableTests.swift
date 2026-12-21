import AppKit
@testable import NeonInkCore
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
        let (view, preview) = makeView(source)
        defer { preview.detach() }
        let start = (source as NSString).range(of: "| Stop").location
        _ = try paragraph(view, containing: "Stop")
        let wide = try XCTUnwrap(preview.glyphRect(at: start))
        view.setFrameSize(NSSize(width: 380, height: 820))
        _ = try paragraph(view, containing: "Stop")
        let narrow = try XCTUnwrap(preview.glyphRect(at: start))
        XCTAssertGreaterThan(narrow.height, wide.height)
        XCTAssertLessThan(narrow.width, wide.width)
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

    func testMovingBelowTallTableKeepsDestinationInViewport() throws {
        let source = "Start\n\n| Stop | ISO |\n| :--- | ---: |\n"
            + (1...96).map { "| Ridge \($0) | \(1000 + $0) |\n" }.joined()
            + "\nAfter the last stop\n" + String(repeating: "\nAnother stop.\n", count: 50)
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
