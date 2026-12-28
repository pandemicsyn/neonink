import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import XCTest

/// Where fold controls and folded sections are drawn. None of this may change the note.
@MainActor
final class FoldLayoutTests: XCTestCase, AppStoreFactoryTestSupport {
    private let id = DocumentID(libraryID: UUID(), relativePath: "Note.md")

    private func theme(size: Double = 16) -> ResolvedThemeSnapshot {
        var preferences = AppearancePreferences.default
        preferences.typography.fontSize = size
        return preferences.snapshot(for: .light)
    }

    private func live(_ text: String, width: CGFloat = 420, size: Double = 16) async throws -> MarkdownSourceTextView {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.frame = CGRect(x: 0, y: 0, width: width, height: 5_000)
        view.textContainerInset = NSSize(width: 28, height: 20)
        view.replaceDocumentTextWithoutUndo(text, selection: .init(), clearUndoStack: true)
        let root = FileManager.default.temporaryDirectory
        view.setPresentation(.init(fileURL: root.appendingPathComponent("Note.md"), libraryRoot: root), theme: theme(size: size))
        let state = MarkdownFoldState()
        state.update(id, source: text, dialect: .init(), editing: true)
        await state.pending?.value
        let folding = LiveFolding(view: view, state: state, documentID: id) { _ in }
        view.folding = folding
        folding.sync()
        layout(view)
        return view
    }

    private func layout(_ view: MarkdownSourceTextView) {
        if let manager = view.textLayoutManager { manager.ensureLayout(for: manager.documentRange) }
        view.folding?.updateButtons()
    }

    /// The capitals of the first drawn line, in the view’s coordinates.
    private func capitals(_ view: MarkdownSourceTextView, _ needle: String) throws -> (middle: CGFloat, top: CGFloat, fragment: NSRect, lines: Int) {
        let manager = try XCTUnwrap(view.textLayoutManager), content = try XCTUnwrap(view.textContentStorage)
        let offset = (view.string as NSString).range(of: needle).location
        let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: offset))
        let fragment = try XCTUnwrap(manager.textLayoutFragment(for: location))
        let line = try XCTUnwrap(fragment.textLineFragments.first)
        let at = (line.attributedString.string as NSString).range(of: needle).location
        let font = try XCTUnwrap(line.attributedString.attribute(.font, at: at, effectiveRange: nil) as? NSFont)
        let baseline = view.textContainerOrigin.y + fragment.layoutFragmentFrame.minY + line.typographicBounds.minY + line.glyphOrigin.y
        return (baseline - font.capHeight / 2, baseline - font.capHeight, fragment.layoutFragmentFrame, fragment.textLineFragments.filter { $0.characterRange.length > 0 }.count)
    }

    func testLiveArrowPointsAtTheFirstLineAtEverySize() async throws {
        for size in [16.0, 24] {
            let source = (1...6).map { String(repeating: "#", count: $0) + " Level\($0) heading with enough words to wrap at this width\n\nbody\n" }.joined(separator: "\n") + "\n- Item\n  - child\n"
            let view = try await live(source, width: 340, size: size)
            let container = NSView(frame: view.frame)
            container.addSubview(view)
            let folding = try XCTUnwrap(view.folding)
            let regions = try XCTUnwrap(folding.state.model?.regions)
            XCTAssertEqual(regions.count, 7)
            for region in regions {
                let needle = region.kind == .listItem ? "Item" : "Level\(regions.firstIndex { $0.id == region.id }! + 1)"
                let button = try XCTUnwrap(folding.buttons[region.id])
                let line = try capitals(view, needle)
                if needle == "Level1" { XCTAssertGreaterThan(line.lines, 1) }
                XCTAssertEqual(button.frame.midY, line.middle, accuracy: 1.5, "\(needle) at \(size)")
                XCTAssertGreaterThanOrEqual(button.frame.width, 26)
                XCTAssertGreaterThanOrEqual(button.frame.height, 20)
                XCTAssertGreaterThanOrEqual(button.frame.minX, 0)
                XCTAssertLessThanOrEqual(button.frame.maxX, view.textContainerOrigin.x)
                // Clicks near the edge belong to the button, so the caret stays put.
                let caret = view.selectedRange()
                for point in [NSPoint(x: button.frame.minX + 1, y: button.frame.minY + 1), NSPoint(x: button.frame.maxX - 1, y: button.frame.maxY - 1)] {
                    XCTAssertTrue(container.hitTest(view.convert(point, to: container)) === button, "\(needle) \(point) \(button.frame) \(String(describing: container.hitTest(view.convert(point, to: container))))")
                }
                button.performClick(nil)
                XCTAssertEqual(view.foldFilter?.bodies.map(\.id), [region.id], "\(needle) must fold its own section")
                XCTAssertEqual(view.selectedRange(), caret)
                button.performClick(nil)
                XCTAssertTrue(view.foldFilter?.bodies.isEmpty != false, "\(needle) must open again")
                layout(view)
            }
            XCTAssertEqual(view.string, source)
        }
    }

    func testLiveArrowMirrorsBesideRightToLeftText() async throws {
        let view = try await live("# שלום עולם\n\nbody\n")
        let button = try XCTUnwrap(view.folding?.buttons.values.first)
        XCTAssertEqual(button.frame.midY, try capitals(view, "שלום").middle, accuracy: 1.5)
        XCTAssertGreaterThan(button.frame.minX, view.bounds.midX)
        XCTAssertLessThanOrEqual(button.frame.maxX, view.bounds.maxX)
    }

    func testReadArrowPointsAtTheFirstLineInBothDirections() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "# A heading with enough words to wrap at this width\n\nbody\n\n## Second\n\nbody\n\n- parent\n  - child\n\n# שלום עולם\n\nbody"
        for (width, size) in [(CGFloat(320), 16.0), (720, 24)] {
            let theme = theme(size: size)
            let (loaded, doc) = try await renderMarkdown(source, in: root, theme: theme, width: width - 56)
            let state = MarkdownFoldState()
            state.refresh(loaded)
            await state.pending?.value
            let parent = SelectableReaderView(documentID: loaded.id, renderedDocument: doc, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
            let c = parent.makeCoordinator()
            let scroll = c.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: width, height: 1_200)
            let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = scroll
            defer { window.contentView = nil }
            scroll.layoutSubtreeIfNeeded()
            c.applyViewUpdate(parent)
            let text = try XCTUnwrap(c.textView), manager = try XCTUnwrap(c.layoutManager)
            XCTAssertEqual(text.foldButtons.count, 4)
            for (control, range) in c.buttonLocations {
                let button = try XCTUnwrap(text.foldButtons[control.id])
                let glyph = manager.glyphIndexForCharacter(at: range.location)
                let font = try XCTUnwrap(text.textStorage?.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont)
                let baseline = manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + manager.location(forGlyphAt: glyph).y + text.textContainerOrigin.y
                XCTAssertEqual(button.frame.midY, baseline - font.capHeight / 2, accuracy: 1.5)
                XCTAssertGreaterThanOrEqual(button.frame.height, 28)
            }
            let last = try XCTUnwrap(c.buttonLocations.last)
            let button = try XCTUnwrap(text.foldButtons[last.control.id])
            let glyphs = manager.glyphRange(forCharacterRange: (text.string as NSString).range(of: "שלום עולם"), actualCharacterRange: nil)
            // Core Text gives the drawn width without AppKit’s extra room.
            let title = try XCTUnwrap(text.textStorage).attributedSubstring(from: (text.string as NSString).range(of: "שלום עולם"))
            let left = (glyphs.location..<NSMaxRange(glyphs)).map { manager.location(forGlyphAt: $0).x }.min() ?? 0
            let edge = left + CTLineGetTypographicBounds(CTLineCreateWithAttributedString(title), nil, nil, nil)
            XCTAssertEqual(button.frame.minX - text.textContainerOrigin.x - edge, 4, accuracy: 2)
        }
    }

    func testFoldedListKeepsTheNextHeadingApart() async throws {
        let source = "## Before\n\n- Cabin bag\n    - Passport\n    - Charger\n\n## At the dock\n\ntext\n"
        for (width, size) in [(CGFloat(300), 16.0), (720, 16), (420, 26)] {
            let view = try await live(source, width: width, size: size)
            let folding = try XCTUnwrap(view.folding)
            let list = try XCTUnwrap(folding.state.model?.regions.first { $0.kind == .listItem })
            let normal = try capitals(view, "At the dock")
            folding.toggle(list.id)
            layout(view)
            let gap = try capitals(view, "At the dock").top - capitals(view, "Cabin bag").top
            let heading = try capitals(view, "At the dock")
            XCTAssertGreaterThan(gap, size * 2.6, "\(width) \(size)")
            XCTAssertLessThan(heading.middle, normal.middle)
            let id = try XCTUnwrap(folding.state.model?.regions.last?.id)
            XCTAssertEqual(try XCTUnwrap(folding.buttons[id]).frame.midY, heading.middle, accuracy: 1.5)
            XCTAssertEqual(view.accessibilityValue(), "## Before\n\n- Cabin bag\n## At the dock\n\ntext\n")
            XCTAssertEqual(view.string, source)
            XCTAssertFalse(view.undoManager?.canUndo == true)
            folding.toggle(list.id)
            layout(view)
            XCTAssertEqual(try capitals(view, "At the dock").middle, normal.middle, accuracy: 0.5)
        }
    }

    func testSpacingDependsOnWhatFollowsTheFold() async throws {
        func gap(_ source: String, fold: String, to next: String) async throws -> CGFloat {
            let view = try await live(source)
            let folding = try XCTUnwrap(view.folding)
            let offset = (source as NSString).range(of: fold).location
            let region = try XCTUnwrap(folding.state.model?.regions.last { $0.label.utf16.contains(offset) })
            folding.toggle(region.id)
            layout(view)
            let from = try capitals(view, fold).fragment
            XCTAssertEqual(view.string, source)
            return try capitals(view, next).top - from.maxY
        }
        let sibling = try await gap("## One\n\nbody\n\n## Two\n\nbody\n", fold: "One", to: "Two")
        let parent = try await gap("### One\n\nbody\n\n## Two\n\nbody\n", fold: "One", to: "Two")
        XCTAssertGreaterThan(parent, sibling + 4)
        let item = try await gap("- One\n  - child\n- Two\n", fold: "One", to: "Two")
        let plain = try await gap("- Zero\n- One\n  - child\n- Two\n", fold: "One", to: "Two")
        XCTAssertEqual(item, plain, accuracy: 0.5)
        let paragraph = try await gap("- One\n  - child\n\nTwo\n", fold: "One", to: "Two")
        XCTAssertGreaterThan(paragraph, item + 4)
    }

    func testFoldingTheSectionAroundAFoldedListUpdatesTheSpacing() async throws {
        let source = "## One\n\n- Item\n  - child\n\n## Two\n\nbody\n"
        func position(first: Bool) async throws -> CGFloat {
            let view = try await live(source)
            let folding = try XCTUnwrap(view.folding)
            let regions = try XCTUnwrap(folding.state.model?.regions)
            if first {
                folding.toggle(try XCTUnwrap(regions.first { $0.kind == .listItem }).id)
                layout(view)
            }
            folding.toggle(regions[0].id)
            layout(view)
            return try capitals(view, "Two").middle
        }
        let nested = try await position(first: true), direct = try await position(first: false)
        XCTAssertEqual(nested, direct, accuracy: 0.5)
    }

    func testEditingAnOpenedBodyRemovesTheFoldedSpacing() async throws {
        let source = "- One\n  - child\n\n## Two\n\nbody\n"
        let view = try await live(source)
        let folding = try XCTUnwrap(view.folding)
        let normal = try capitals(view, "Two").middle
        folding.toggle(try XCTUnwrap(folding.state.model?.regions.first?.id))
        layout(view)
        let child = (source as NSString).range(of: "child")
        view.textStorage?.replaceCharacters(in: child, with: "other")
        for _ in 0..<3 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(20))
        layout(view)
        XCTAssertTrue(view.foldFilter?.hidden.isEmpty != false)
        XCTAssertEqual(try capitals(view, "Two").middle, normal, accuracy: 0.5)
    }
}
