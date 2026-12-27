import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor final class ReaderProjectionTests: XCTestCase {
    func testStructure() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let expected = ["Start\nEnd", "Same\nSame\nNext", "• parent\n• after", "1. first\n2. last", "• Title\n• end", "Nothing\nNext", "Start\nEnd"]
        for (index, source) in [
            "# Start\n\nintro\n\n## Child\n\ninside\n\n# End\n\nlast",
            "> # Same\n> one\n> # Same\n> two\n\nNext",
            "- parent\n  - child\n    - grandchild\n- after",
            "1. first\n\n   extra\n\n   - child\n\n   after child\n\n2. last",
            "- # Title\n  - child\n- end",
            "# Nothing\n# Next\n\nbody",
            "# Start\n\n> # Title\n> body\n\n# End\n\nlast"
        ].enumerated() {
            let (loaded, doc) = try await renderMarkdown(source, in: root)
            let baseline = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: AppearancePreferences.default.snapshot(for: .light), contentWidth: 680, recordFolds: false)
            XCTAssertTrue(doc.attributedString.isEqual(to: baseline.attributedString))
            let model = try await MarkdownFolds.parse(source)
            let map = ReaderProjection(doc, model: model, closed: Set(model.regions.map(\.id)))
            let result = map.display(doc)
            XCTAssertEqual(result.attributedString.string, expected[index])
            if index == 1 {
                XCTAssertEqual(doc.headings.map { $0.range.location }, [0, 11])
            }
            let mismatch = try await MarkdownFolds.parse("- item\n  - nested\n\n# Heading\nbody")
            XCTAssertTrue(ReaderProjection(doc, model: mismatch, closed: Set(mismatch.regions.map(\.id))).controls.isEmpty)
            XCTAssertEqual(map.controls.count, model.regions.count)
            XCTAssertFalse(map.controls.isEmpty)
            XCTAssertFalse(result.attributedString.string.contains("\n\n"))
            let unfolded = ReaderProjection(doc, model: model, closed: []).display(doc)
            XCTAssertTrue(unfolded.attributedString === doc.attributedString)
        }
    }

    func testRichJoins() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .calibratedRGB, bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("Map.png"))
        let rich = "| A | B |\n| --- | --- |\n| x | y |\n\n```swift\nlet a = 1\n```\n\n![[Map.png]]\n\n$z$\n\n```mermaid\ngraph TD\n A-->B\n```"
        let source = "# Start\n\n[secret](https://example.org)\n\n" + rich + "\n\n# Finish\n\n" + rich + "\n\n[after](https://example.com)"
        let (loaded, _) = try await renderMarkdown(source, in: root)
        let library = LibraryRecord(id: loaded.id.libraryID, displayName: "Test", rootPath: root.path)
        let images = WikiImages(WikiLibrary(library: library, source: loaded.id))
        let ast = try XCTUnwrap(loaded.parsedDocument)
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let doc = await MarkdownDocumentRenderer.render(document: ast, outline: loaded.outline, snapshot: theme, contentWidth: 680, images: images)
        let baseline = await MarkdownDocumentRenderer.render(document: ast, outline: loaded.outline, snapshot: theme, contentWidth: 680, images: images, recordFolds: false)
        XCTAssertEqual(doc.attributedString.string, baseline.attributedString.string)
        XCTAssertEqual(doc.blocks, baseline.blocks)
        XCTAssertEqual(doc.mermaidDiagrams, baseline.mermaidDiagrams)
        XCTAssertEqual(doc.codeBlockRanges, baseline.codeBlockRanges)
        let model = try await MarkdownFolds.parse(source)
        let map = ReaderProjection(doc, model: model, closed: [model.regions[0].id])
        let shown = map.display(doc)
        XCTAssertEqual(shown.mermaidDiagrams.count, 1)
        XCTAssertEqual(shown.mermaidDiagrams.first?.index, 1)
        XCTAssertTrue(shown.attributedString.string.hasPrefix("Start\nFinish\n"))
        let join = try XCTUnwrap(shown.headings.last).range.location
        XCTAssertNil(map.selection(NSRange(location: 0, length: join + 1)))
        XCTAssertEqual(map.selection(NSRange(location: 0, length: join)), NSRange(location: 0, length: join))
        XCTAssertEqual(map.selection(shown.headings[1].range), doc.headings[1].range)
        let suffix = doc.headings[1].range.location
        XCTAssertTrue(shown.attributedString.attributedSubstring(from: NSRange(location: join, length: shown.attributedString.length - join)).isEqual(to: doc.attributedString.attributedSubstring(from: NSRange(location: suffix, length: doc.attributedString.length - suffix))))
        let parent = SelectableReaderView(renderedDocument: shown, sourceText: source, sourceRevision: nil, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        let c = parent.makeCoordinator()
        let s = c.makeScrollView()
        s.frame = NSRect(x: 0, y: 0, width: 760, height: 240)
        let w = NSWindow(contentRect: s.frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.contentView = s
        defer { w.contentView = nil }
        s.layoutSubtreeIfNeeded()
        c.applyViewUpdate(parent)
        let v = try XCTUnwrap(c.textView), lm = try XCTUnwrap(c.layoutManager)
        lm.ensureLayout(for: try XCTUnwrap(v.textContainer))
        let titles = (v.accessibilityChildren() ?? []).compactMap { ($0 as? NSAccessibilityProtocol)?.accessibilityTitle() }
        XCTAssertTrue(doc.hasEmbeddedFiles)
        XCTAssertTrue(titles.contains("after"))
        XCTAssertTrue(titles.contains { $0.contains("Map.png") })
        let table = try XCTUnwrap(shown.blocks.first { $0.kind == .table })
        let style = try XCTUnwrap(v.textStorage?.attribute(.paragraphStyle, at: table.range.location, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertTrue(style.textBlocks.first is NSTextTableBlock)
        XCTAssertFalse(titles.contains("secret"))
        XCTAssertFalse(v.string.contains("secret"))
        XCTAssertEqual(v.accessibilityString(for: NSRange(location: 0, length: join + 6)), "Start\nFinish")
        v.setSelectedRange(NSRange(location: 0, length: join + 6))
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        XCTAssertTrue(v.writeSelection(to: pb, types: v.writablePasteboardTypes))
        XCTAssertEqual(pb.string(forType: .string), "Start\nFinish")
    }
}
