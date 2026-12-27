import AppKit
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class LivePreviewModelLinkTests: XCTestCase {
    private let theme = AppearancePreferences.default.snapshot(for: .light)

    private func display(_ line: String, document: String? = "Trips/Iceland.md", reveal: Bool = false) -> NSAttributedString? {
        let storage = NSTextStorage(string: line, attributes: MarkdownLivePreview.bodyAttributes(for: theme))
        let markup = LivePreviewMarkup(theme: theme, document: document)
        let shown = markup.paragraph(line, range: NSRange(location: 0, length: storage.length), storage: storage, reveal: reveal)
        XCTAssertEqual(storage.string, line)
        return shown?.attributedString
    }

    private func cubes(_ text: NSAttributedString?) -> [Int] {
        guard let text else { return [] }
        return (0..<text.length).filter { text.attribute(.attachment, at: $0, effectiveRange: nil) is ModelLinkIcon }
    }

    func testCubeReplacesTheHiddenBracketWithoutMovingText() throws {
        let line = "🌋 See [**Ridge** model.stl](attachments/Ridge%20model.STL \"Relief\") first\n"
        let shown = try XCTUnwrap(display(line))
        let bracket = (line as NSString).range(of: "[").location
        XCTAssertEqual(cubes(shown), [bracket])
        XCTAssertEqual(shown.length, line.utf16.count)
        for word in ["🌋", "Ridge", "model.stl", "first"] {
            XCTAssertEqual((shown.string as NSString).range(of: word), (line as NSString).range(of: word))
        }
        XCTAssertNotNil(shown.attribute(.toolTip, at: bracket, effectiveRange: nil))
        let icon = try XCTUnwrap(shown.attribute(.attachment, at: bracket, effectiveRange: nil) as? ModelLinkIcon)
        let font = try XCTUnwrap(MarkdownLivePreview.bodyAttributes(for: theme)[.font] as? NSFont)
        XCTAssertGreaterThan(icon.bounds.width, 0)
        XCTAssertLessThanOrEqual(icon.bounds.maxY, font.ascender)
        XCTAssertGreaterThanOrEqual(icon.bounds.minY, font.descender)

        // The insertion point shows the Markdown as written.
        let revealed = try XCTUnwrap(display(line, reveal: true))
        XCTAssertEqual(revealed.string, line)
        XCTAssertTrue(cubes(revealed).isEmpty)
    }

    func testOnlyLocalModelsInLibraryNotesGetACube() {
        for line in ["[Guide](Guide.md)", "[Site](https://example.org/Ridge.stl)", "[Site](//example.org/Ridge.stl)",
                     "[File](file:///tmp/Ridge.stl)", "[Away](../../Ridge.stl)", "[Notes](Ridge.stl.md)", "`[Ridge](Ridge.stl)`",
                     "![Ridge](Ridge.stl)", "[[Ridge.stl]]", "#stl [note](#stl)"] {
            XCTAssertTrue(cubes(display(line)).isEmpty, line)
        }
        for line in ["[Ridge](Ridge.stl)", "- [ ] [Ridge](../Ridge.stl)", "## [Ridge](/Models/Ridge.stl)", "**[Ridge](Ridge.stl#part)**"] {
            XCTAssertEqual(cubes(display(line)), [(line as NSString).range(of: "[Ridge").location], line)
            XCTAssertTrue(cubes(display(line, document: nil)).isEmpty, "An unsaved or standalone note can’t open \(line)")
        }
        XCTAssertEqual(cubes(display("[A](A.stl) and [B](B.stl)")), [0, 15])
    }

    private func editor(_ text: String) throws -> (MarkdownLivePreview, NSTextView, NSWindow) {
        let root = URL(fileURLWithPath: "/private/tmp/neonink-missing-" + UUID().uuidString)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "Trips/Iceland.md"))
        let view = NSTextView(usingTextLayoutManager: true)
        view.frame = NSRect(x: 0, y: 0, width: 640, height: 400)
        view.textContainer?.lineFragmentPadding = 0
        view.string = text
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        let preview = MarkdownLivePreview(document: .init(fileURL: root.appendingPathComponent("Trips/Iceland.md"), libraryRoot: root, wiki: context), theme: theme)
        view.textStorage?.setAttributes(MarkdownLivePreview.bodyAttributes(for: theme), range: NSRange(location: 0, length: text.utf16.count))
        preview.attach(to: view)
        view.textLayoutManager?.ensureLayout(for: try XCTUnwrap(view.textLayoutManager).documentRange)
        // Drawing lays out the viewport before anyone can point at it.
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        return (preview, view, window)
    }

    func testTouchingLinksAnswerForTheirOwnCubes() throws {
        let text = "Start\n[A](A.stl)[B](B.stl)\nEnd"
        let (preview, _, window) = try editor(text)
        defer { preview.detach(); window.close() }
        for name in ["A", "B"] {
            let cube = try XCTUnwrap(preview.glyphRect(at: (text as NSString).range(of: "[" + name).location))
            XCTAssertGreaterThan(cube.width, 4)
            for x in [cube.minX + 1, cube.midX, cube.maxX - 1] {
                XCTAssertEqual(preview.modelLink(at: NSPoint(x: x, y: cube.midY))?.name, name + ".stl", "\(name) \(x - cube.minX)")
            }
        }
    }

    func testRenderedTableDoesNotOfferAModelPreview() throws {
        let text = "[Ridge](Ridge.stl) | Notes\n--- | ---\n[Peak](Peak.stl) | B\n\nEnd"
        let (preview, view, window) = try editor(text)
        defer { preview.detach(); window.close() }
        view.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
        preview.selectionDidChange()
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        let table = try XCTUnwrap(preview.glyphRect(at: 0))
        XCTAssertGreaterThan(table.height, 30, "The table must be rendered")
        for x in stride(from: table.minX + 4, to: table.maxX, by: 12) {
            for y in stride(from: table.minY + 2, to: table.maxY, by: 6) {
                XCTAssertNil(preview.modelLink(at: NSPoint(x: x, y: y)), "\(x) \(y)")
            }
        }
    }

    func testCubeAndLabelOpenTheModelWithoutReadingTheFile() throws {
        let checked = ICloudDrive(metadata: { url in
            XCTFail("Drawing or clicking a link inspected \(url.lastPathComponent)")
            return ICloudMetadata(isUbiquitous: true, availability: .cloudOnly)
        }, startDownload: { _ in XCTFail("A link must never start a download") })
        try ICloudDrive.$current.withValue(checked) {
            // Start of a line, middle of a line and beside a plain link.
            let text = "[Ridge](Ridge.stl)\nSee [Peak](Peak.stl) or [web](https://example.org/a.stl)\nEnd"
            let (preview, view, window) = try editor(text)
            defer { preview.detach(); window.close() }
            let source = text as NSString
            for name in ["Ridge", "Peak"] {
                let bracket = source.range(of: "[" + name).location
                for offset in [bracket, bracket + 1, bracket + 3] {
                    let rect = try XCTUnwrap(preview.glyphRect(at: offset))
                    XCTAssertGreaterThan(rect.width, 2, "\(name) \(offset - bracket)")
                    let point = NSPoint(x: rect.midX, y: rect.midY)
                    XCTAssertEqual(preview.modelLink(at: point)?.name, name + ".stl")
                    var opened: String?
                    XCTAssertTrue(preview.handleClick(at: point, openLink: { opened = $0 }))
                    XCTAssertEqual(opened, name + ".stl")
                    // An ordinary click still places the insertion point.
                    XCTAssertFalse(preview.handleClick(at: point))
                }
            }
            for offset in [source.range(of: "See").location, source.range(of: "web").location + 1] {
                let rect = try XCTUnwrap(preview.glyphRect(at: offset))
                XCTAssertNil(preview.modelLink(at: NSPoint(x: rect.midX, y: rect.midY)))
            }
            let end = try XCTUnwrap(preview.glyphRect(at: 3))
            XCTAssertNil(preview.modelLink(at: NSPoint(x: 600, y: end.midY)), "The empty margin isn’t part of the link")
            XCTAssertNil(preview.modelLink(at: NSPoint(x: end.midX, y: 380)))

            for (offset, name) in [(0, "Ridge.stl"), (18, "Ridge.stl"), (24, "Peak.stl"), (20, nil), (text.utf16.count, nil)] as [(Int, String?)] {
                view.setSelectedRange(NSRange(location: offset, length: 0))
                XCTAssertEqual(preview.selectedModel?.name, name, "\(offset)")
            }
            view.setSelectedRange(NSRange(location: 1, length: 3))
            XCTAssertNil(preview.selectedModel)
            XCTAssertEqual(view.string, text)
        }
    }
}
