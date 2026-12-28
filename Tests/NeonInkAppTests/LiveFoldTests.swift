import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import XCTest

@MainActor
final class LiveFoldTests: XCTestCase {
    func testLiveParagraphsCollapseAndRestoreWithoutChangingSource() async throws {
        let source = "# Header\nsecret\n## Inner\n- parent\n  - child\n\n| a | b |\n| - | - |\n| c | d |\n\n![alt](test.png)\n\n```swift\nlet x = 1\n```\n# Later\nend"
        let model = try await MarkdownFolds.parse(source)
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let filter = LiveFoldFilter(view)
        view.foldFilter = filter
        view.frame = CGRect(x: 0, y: 0, width: 550, height: 400)
        view.textContainer?.containerSize = CGSize(width: 550, height: 10000000)
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 550, height: 85))
        scroll.documentView = view
        view.string = source
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!.write(to: root.appendingPathComponent("test.png"))
        view.setPresentation(.init(fileURL: root.appendingPathComponent("probe.md"), libraryRoot: root),
                             theme: AppearancePreferences.default.snapshot(for: .light))
        view.applyThemeSnapshot(AppearancePreferences.default.snapshot(for: .light))
        let content = try XCTUnwrap(view.textContentStorage)
        let layout = try XCTUnwrap(view.textLayoutManager)
        layout.ensureLayout(for: content.documentRange)
        for _ in 0..<100 where view.livePreview!.isLoadingImages { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(view.livePreview!.isLoadingImages)
        layout.ensureLayout(for: content.documentRange)
        let imageLocation = (source as NSString).range(of: "![alt](test.png)").location
        func displayedImage() throws -> NSImage? {
            let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: imageLocation))
            let paragraph = layout.textLayoutFragment(for: location)?.textElement as? NSTextParagraph
            return (paragraph?.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image
        }
        XCTAssertEqual(try displayedImage()?.size, CGSize(width: 1, height: 1), "Measure the note with its image shown")
        let openHeight = layout.usageBoundsForTextContainer.height
        for ids in [[], [model.regions[0].id], [model.regions[2].id], model.regions.map(\.id), [model.regions.last!.id], []] {
            filter.install(model.regions.filter { ids.contains($0.id) }.map(LiveFoldFilter.Body.init))

            layout.ensureLayout(for: content.documentRange)
            var offsets = [Int]()
            layout.enumerateTextLayoutFragments(from: nil, options: [.ensuresLayout]) { fragment in
                offsets.append(content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location))
                return true
            }
            let target = (source as NSString).range(of: "# Later")
            view.setSelectedRange(target)
            view.scrollRangeToVisible(target)
            XCTAssertEqual(view.selectedRange(), target)
            XCTAssertTrue(offsets.contains(target.location))
            XCTAssertFalse(offsets.contains { p in filter.hidden.contains { $0.contains(p) } })
            if ids.count == model.regions.count {
                XCTAssertEqual(offsets, [0, target.location])
                XCTAssertLessThan(layout.usageBoundsForTextContainer.height, openHeight * 0.5)
            }
            if ids.isEmpty {
                XCTAssertEqual(offsets.count, 17)
                XCTAssertEqual(layout.usageBoundsForTextContainer.height, openHeight, accuracy: 1)
            } else {
                XCTAssertLessThan(layout.usageBoundsForTextContainer.height, openHeight)
            }
            XCTAssertEqual(view.string, source)
            XCTAssertFalse(view.isContinuousSpellCheckingEnabled)
            if ids.count == 1 && ids.first == model.regions.first?.id {
                view.setSelectedRange(NSRange(location: NSMaxRange(target), length: 0))
                view.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0), replacementRange: view.selectedRange())
                XCTAssertTrue(view.hasMarkedText())
                view.insertText("", replacementRange: view.markedRange())
                XCTAssertEqual(view.string, source)
            }
        }
        XCTAssertEqual(try displayedImage()?.size, CGSize(width: 1, height: 1))
    }
}

extension LiveFoldTests {
    func testAccessibleTextAndSelectionUseVisibleOffsetsDuringComposition() throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let filter = LiveFoldFilter(view)
        view.foldFilter = filter
        let scroll = NSScrollView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        view.frame = scroll.bounds
        scroll.documentView = view
        let window = NSWindow(contentRect: scroll.bounds, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = scroll
        defer { window.contentView = nil }
        let source = "hidden1\n# Visible🍎\n[hidden2](https://example.org)\n![hidden3](no.png)\n# End\nhidden4"
        let ns = source as NSString
        let root = FileManager.default.temporaryDirectory
        view.string = source
        view.setPresentation(.init(fileURL: root.appendingPathComponent("probe.md"), libraryRoot: root),
                             theme: AppearancePreferences.default.snapshot(for: .light))
        view.applyThemeSnapshot(AppearancePreferences.default.snapshot(for: .light))
        let spans = ["hidden1", "hidden2", "hidden3", "hidden4"].map { Range<Int>(ns.paragraphRange(for: ns.range(of: $0)))! }
        let merged = spans[1].lowerBound..<spans[2].upperBound
        for hidden in [[spans[0]], [merged], [spans[3]], [spans[0], merged, spans[3]]] {
            filter.install(hidden.map(LiveFoldFilter.Body.init(range:)))
            view.textLayoutManager!.ensureLayout(for: view.textContentStorage!.documentRange)
            let map = LiveFoldMap(hidden)
            let expected = NSMutableString(string: source)
            for span in hidden.reversed() { expected.deleteCharacters(in: NSRange(span)) }
            let all = NSRange(location: 0, length: expected.length)
            XCTAssertEqual(view.accessibilityValue(), expected as String)
            XCTAssertEqual(view.accessibilityNumberOfCharacters(), expected.length)
            XCTAssertEqual(view.accessibilityString(for: all), expected as String)
            XCTAssertEqual(view.accessibilityAttributedString(for: all)?.string, expected as String)
            for i in 0...expected.length { XCTAssertEqual(map.visible(map.full(i)), i) }
            for i in 0..<expected.length {
                let line = view.accessibilityLine(for: i)
                XCTAssertEqual(view.accessibilityRange(forLine: line), expected.lineRange(for: NSRange(location: i, length: 0)))
                XCTAssertEqual(view.accessibilityRange(for: i), expected.rangeOfComposedCharacterSequence(at: i))
                XCTAssertTrue(NSLocationInRange(i, view.accessibilityStyleRange(for: i)))
            }
            let apple = expected.range(of: "🍎")
            view.setAccessibilitySelectedTextRange(apple)
            XCTAssertEqual(view.selectedRange(), ns.range(of: "🍎"))
            XCTAssertEqual(view.accessibilitySelectedText(), "🍎")
            XCTAssertEqual(view.accessibilitySelectedTextRange(), apple)
            let selections = [NSValue(range: expected.range(of: "End"))]
            view.setAccessibilitySelectedTextRanges(selections)
            XCTAssertEqual(view.accessibilitySelectedTextRanges(), selections)
            let frame = view.accessibilityFrame(for: apple)
            let point = view.accessibilityRange(for: NSPoint(x: frame.midX, y: frame.midY))
            XCTAssertEqual(point, apple)
            XCTAssertEqual(view.accessibilityVisibleCharacterRange(), all)
            XCTAssertTrue(view.accessibilityChildren()?.isEmpty != false)
            XCTAssertEqual(view.accessibilityInsertionPointLineNumber(), view.accessibilityLine(for: expected.range(of: "End").location))
            let rtf = try XCTUnwrap(view.accessibilityRTF(for: all))
            XCTAssertEqual(NSAttributedString(rtf: rtf, documentAttributes: nil)?.string, expected as String)
            view.setAccessibilityValue("replacement")
            XCTAssertEqual(view.string, source)
            view.setMarkedText("字", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: ns.range(of: "End").location, length: 0))
            XCTAssertTrue(view.hasMarkedText())
            expected.insert("字", at: expected.range(of: "End").location)
            XCTAssertEqual(view.accessibilityValue(), expected as String)
            XCTAssertEqual(view.accessibilitySelectedTextRange().location, expected.range(of: "字").location + 1)
            view.insertText("", replacementRange: view.markedRange())
            XCTAssertEqual(view.string, source)
        }
    }
}

extension LiveFoldTests {
    func testNativeUndoRedoAndFindTargetsRevealHiddenText() {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let undo = UndoManager()
        view.fallbackUndoManager = undo
        let source = "# A\nfirst\n# B\nsecond"
        view.replaceDocumentTextWithoutUndo(source, selection: .init(), clearUndoStack: true)
        let root = FileManager.default.temporaryDirectory
        view.setPresentation(.init(fileURL: root.appendingPathComponent("test.md"), libraryRoot: root),
                             theme: AppearancePreferences.default.snapshot(for: .light))
        let filter = LiveFoldFilter(view)
        view.foldFilter = filter
        let body = LiveFoldFilter.Body(range: 4..<10)
        let match = (source as NSString).range(of: "first")
        filter.install([body])
        XCTAssertEqual(filter.hidden, [4..<10])
        XCTAssertFalse(undo.canUndo)
        XCTAssertEqual(Array(view.string.utf8), Array(source.utf8))
        // NSTextFinderClient requests the match through selectedRanges and scrollRangeToVisible.
        view.selectedRanges = [NSValue(range: match)]
        XCTAssertTrue(filter.hidden.isEmpty)
        view.setSelectedRange(.init(location: 0, length: 0))
        filter.install([body])
        XCTAssertEqual(filter.hidden, [4..<10])
        view.scrollRangeToVisible(match)
        XCTAssertTrue(filter.hidden.isEmpty)
        XCTAssertTrue(view.textContentStorage?.delegate === view.livePreview)
        view.insertText("FIRST", replacementRange: match)
        view.breakUndoCoalescing()
        view.setSelectedRange(.init(location: 0, length: 0))
        filter.install([body])
        XCTAssertEqual(filter.hidden, [4..<10])
        undo.undo()
        XCTAssertTrue(filter.hidden.isEmpty)
        XCTAssertEqual(view.string, source)
        view.setSelectedRange(.init(location: 0, length: 0))
        filter.install([body])
        XCTAssertEqual(filter.hidden, [4..<10])
        undo.redo()
        XCTAssertTrue(filter.hidden.isEmpty)
        XCTAssertEqual(view.string, source.replacingOccurrences(of: "first", with: "FIRST"))
    }
}

extension LiveFoldTests {
    func testBudgetCountsTheUnionOfHiddenParagraphsOnly() {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.string = String(repeating: "x\n", count: 65536)
        let filter = LiveFoldFilter(view)
        // The documented limit is 3,000 lines. Each line here is two UTF-16 units.
        let end = 2 * 3000
        XCTAssertTrue(filter.fits([.init(range: 0..<end), .init(range: 2..<end)]))
        XCTAssertTrue(filter.fits([.init(range: 120000..<120020)]))
        XCTAssertFalse(filter.fits([.init(range: 0..<end), .init(range: 120000..<120002)]))
        XCTAssertFalse(filter.fits([.init(range: 0..<(end + 2))]))
    }
}
