import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class ReaderFoldingTests: XCTestCase, AppStoreFactoryTestSupport {
    func testProjectionAtReaderBoundary() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "# Start\n\nfirst\n\n## Nested\n\nsecret\n\n# Other\n\n- parent\n  - nested item\n\n# End\n\nlast"
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        let state = MarkdownFoldState()
        state.refresh(loaded)
        await state.pending?.value
        let regions = try XCTUnwrap(state.model?.regions)
        guard regions.count == 5 else { return XCTFail() }
        let controller = PassageSelectionController()
        let full = doc.attributedString.string as NSString
        let match = full.range(of: "secret")
        func view(_ target: AppStore.ScrollTarget? = nil, revision: Int = 0, raw: Bool = false) -> SelectableReaderView {
            SelectableReaderView(documentID: loaded.id, documentURL: loaded.fileURL, renderedDocument: doc,
                                 sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown,
                                 isSourceMode: raw, themeSnapshot: AppearancePreferences.default.snapshot(for: .light), foldState: state,
                                 findMatches: [match], activeFindMatchIndex: 0, findRevision: 1, scrollTarget: target, scrollRequestRevision: revision,
                                 passageSelectionController: controller, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        }
        let c = view().makeCoordinator()
        let scroll = c.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 350, height: 400)
        let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        defer { window.contentView = nil }
        scroll.layoutSubtreeIfNeeded()
        c.applyViewUpdate(view())
        let text = try XCTUnwrap(c.textView)
        let generation = controller.documentGeneration
        let button = try XCTUnwrap(text.foldButtons[regions[0].id])
        XCTAssertTrue(button.isAccessibilityExpanded())
        button.performClick(nil)
        XCTAssertFalse(button.isAccessibilityExpanded())
        XCTAssertFalse(text.string.contains("secret"))
        XCTAssertEqual(c.currentFindMatches.first?.length, 0)
        c.performFold(.all)
        XCTAssertEqual(text.string, "Start\nOther\nEnd")
        XCTAssertEqual(text.printableReader()?.string, doc.attributedString.string)
        let other = full.range(of: "Other")
        text.setSelectedRange((text.string as NSString).range(of: "Other"))
        let snapshot = try await c.capturePassageSnapshot(expectedGeneration: generation).get()
        XCTAssertEqual(snapshot.selectionRange, other)
        XCTAssertEqual(snapshot.visibleText, doc.attributedString.string)
        text.setSelectedRange(NSRange(location: 0, length: 10))
        let crossing = try await c.capturePassageSnapshot(expectedGeneration: generation).get()
        XCTAssertNil(crossing.selectionRange)
        let highlights = try await c.applyHighlights([.init(id: "x", utf16Range: other)], expectedGeneration: generation).get()
        XCTAssertEqual(highlights.appliedCount, 1)
        XCTAssertNotNil(c.layoutManager?.temporaryAttribute(.underlineStyle, atCharacterIndex: 6, effectiveRange: nil))
        c.applyViewUpdate(view(.range(match), revision: 1))
        XCTAssertTrue(text.string.contains("secret"))
        XCTAssertEqual(state.closed, Set(regions.dropFirst(2).map(\.id)))
        XCTAssertEqual(c.currentFindMatches, [match])
        c.performFold(.all)
        c.applyViewUpdate(view(.headingID(doc.headings[1].id), revision: 2))
        XCTAssertTrue(text.string.contains("Nested"))
        XCTAssertFalse(text.string.contains("secret"))
        c.performFold(.all)
        c.applyViewUpdate(view(.headingSlug("nested"), revision: 3))
        XCTAssertTrue(text.string.contains("Nested"))
        let jump = try await c.jump(to: full.range(of: "nested item"), expectedGeneration: generation).get()
        XCTAssertTrue(jump.didScroll)
        XCTAssertTrue(text.string.contains("nested item"))
        c.performFold(.all)
        let anchor = doc.makeReadingAnchor(atCharacterOffset: match.location, scrollFraction: 0.3)
        c.applyViewUpdate(view(.anchor(anchor), revision: 4))
        XCTAssertTrue(text.string.contains("secret"))
        c.performFold(.none)
        XCTAssertEqual(text.string, doc.attributedString.string)
        XCTAssertEqual(controller.documentGeneration, generation)
        c.performFold(.all)
        c.applyViewUpdate(view(raw: true))
        XCTAssertEqual(text.string, source)
        XCTAssertTrue(text.foldButtons.isEmpty)
    }

    func testToggleKeepsTheClickedHeadingInPlaceAndSavedFoldsWaitForParsing() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let body = String(repeating: "A paragraph in this section.\n\n", count: 40)
        let source = "# One\n\n" + body + "# Two\n\n" + body + "# Three\n\n" + body
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        let state = MarkdownFoldState()
        state.refresh(loaded)
        await state.pending?.value
        let id = try XCTUnwrap(state.model?.regions[1].id)
        let parent = SelectableReaderView(documentID: loaded.id, renderedDocument: doc, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: AppearancePreferences.default.snapshot(for: .light), foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        let c = parent.makeCoordinator()
        let scroll = c.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 540, height: 350)
        let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        defer { window.contentView = nil }
        scroll.layoutSubtreeIfNeeded()
        c.applyViewUpdate(parent)
        let text = try XCTUnwrap(c.textView)
        c.applyScrollTarget(.headingSlug("two"))
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        c.updateFoldButtons()
        let button = try XCTUnwrap(text.foldButtons[id])
        let y = button.frame.minY - text.visibleRect.minY
        button.performClick(nil)
        XCTAssertTrue(state.closed.contains(id))
        XCTAssertEqual(button.frame.minY - text.visibleRect.minY, y, accuracy: 1)
        c.performFold(.current)
        XCTAssertTrue(state.closed.isEmpty)
        XCTAssertEqual(button.frame.minY - text.visibleRect.minY, y, accuracy: 1)
        state.foldAll()
        state.refresh(loaded)
        c.applyViewUpdate(parent)
        XCTAssertTrue(text.string.isEmpty)
        await state.pending?.value
        c.applyViewUpdate(parent)
        XCTAssertEqual(text.string, "One\nTwo\nThree")
    }

    func testStandaloneFindUsesFullRenderedCoordinates() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "# Heading\n\nfirst target\n\n# Later\n\nsecond target"
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        let target = try MarkdownTarget.standalone(loaded.fileURL)
        let (store, _, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"))
        defer { store.shutdownMonitoring() }
        let window = MarkdownWindow(target: target, document: loaded, store: store, owner: MarkdownWindows())
        window.folds.readerReady(loaded)
        await window.folds.pending?.value
        window.folds.foldAll()
        window.readerFind.searchableText = { doc.attributedString.string }
        window.find()
        window.readerFind.updateQuery("target")
        XCTAssertEqual(window.readerFind.matches.count, 2)
        window.find(.nextMatch)
        XCTAssertEqual(window.destination, .range((doc.attributedString.string as NSString).range(of: "target", options: .backwards)))
        window.find(.previousMatch)
        XCTAssertEqual(window.destination, .range((doc.attributedString.string as NSString).range(of: "target")))
    }
}
