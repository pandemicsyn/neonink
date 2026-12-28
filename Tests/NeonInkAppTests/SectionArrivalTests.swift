import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkRendering
import XCTest

@MainActor
final class SectionArrivalTests: XCTestCase, AppStoreFactoryTestSupport {
    @MainActor private final class Reader {
        let coordinator: SelectableReaderView.Coordinator
        let state: MarkdownFoldState
        let window: NSWindow
        let text: NeonInkTextView
        private(set) var document: RenderedMarkdownDocument
        let controller = PassageSelectionController()
        let render: @MainActor (CGFloat) async throws -> RenderedMarkdownDocument
        let make: (RenderedMarkdownDocument, AppStore.ScrollTarget?, Int, PassageSelectionController) -> SelectableReaderView
        private var revision = 0

        init(_ make: @escaping (RenderedMarkdownDocument, AppStore.ScrollTarget?, Int, PassageSelectionController) -> SelectableReaderView,
             render: @escaping @MainActor (CGFloat) async throws -> RenderedMarkdownDocument,
             state: MarkdownFoldState, document: RenderedMarkdownDocument, width: CGFloat, height: CGFloat) throws {
            self.make = make
            self.render = render
            self.state = state
            self.document = document
            coordinator = make(document, nil, 0, controller).makeCoordinator()
            let scroll = coordinator.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: width, height: height)
            window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = scroll
            scroll.layoutSubtreeIfNeeded()
            coordinator.applyViewUpdate(make(document, nil, 0, controller))
            text = try XCTUnwrap(coordinator.textView)
        }

        func go(_ target: AppStore.ScrollTarget) async {
            revision += 1
            coordinator.applyViewUpdate(make(document, target, revision, controller))
            await mainQueueTurn()
        }

        /// A new width renders the same note again and restores its anchor.
        func resize(to width: CGFloat, restoring anchor: ReadingAnchor) async throws {
            window.setContentSize(NSSize(width: width, height: window.frame.height))
            window.contentView?.layoutSubtreeIfNeeded()
            let next = try await render(width - 56)
            XCTAssertFalse(next.attributedString === document.attributedString)
            document = next
            await go(.anchor(anchor))
        }

        var button: ShowSectionButton? { text.subviews.lazy.compactMap { $0 as? ShowSectionButton }.first }
    }

    private func makeLiveFolding(_ view: MarkdownSourceTextView, source: String) async -> (folding: LiveFolding, state: MarkdownFoldState) {
        let root = FileManager.default.temporaryDirectory
        view.setPresentation(.init(fileURL: root.appendingPathComponent("Note.md"), libraryRoot: root), theme: AppearancePreferences.default.snapshot(for: .light))
        let id = DocumentID(libraryID: UUID(), relativePath: "Note.md")
        let state = MarkdownFoldState()
        state.update(id, source: source, dialect: .init(), editing: true)
        await state.pending?.value
        let folding = LiveFolding(view: view, state: state, documentID: id) { _ in }
        view.folding = folding
        folding.sync()
        return (folding, state)
    }

    private let body = String(repeating: "A paragraph in this section.\n\n", count: 30)

    private func withReader(_ source: String, width: CGFloat = 640, height: CGFloat = 400, check: @MainActor (Reader) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let (loaded, doc) = try await renderMarkdown(source, in: root, theme: theme, width: width - 56)
        let state = MarkdownFoldState()
        state.refresh(loaded)
        await state.pending?.value
        let parsed = try XCTUnwrap(loaded.parsedDocument)
        let reader = try Reader({ document, target, revision, controller in
            SelectableReaderView(documentID: loaded.id, renderedDocument: document, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: target, scrollRequestRevision: revision, passageSelectionController: controller, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        }, render: { width in
            await MarkdownDocumentRenderer.render(document: parsed, outline: loaded.outline, snapshot: theme, contentWidth: width)
        }, state: state, document: doc, width: width, height: height)
        defer { reader.window.contentView = nil }
        try await check(reader)
    }

    func testFoldedDestinationOffersToOpenAndReturnOpensIt() async throws {
        try await withReader("# Start\n\n" + body + "# Car notes\n\nsecret\n\n# End\n\n" + body) { reader in
            reader.state.foldAll()
            let folds = reader.state.closed
            reader.window.makeFirstResponder(reader.text)
            await reader.go(.headingSlug("car-notes"))
            let button = try XCTUnwrap(reader.button)
            XCTAssertEqual(reader.state.closed, folds, "Arriving never opens a saved fold")
            XCTAssertFalse(reader.text.string.contains("secret"))
            XCTAssertTrue(reader.coordinator.arrival?.cue.isHighlighted == true)
            XCTAssertEqual(button.accessibilityLabel(), "Show Section, Car notes")
            XCTAssertTrue(reader.text.accessibilityChildren()?.contains { $0 as AnyObject === button } == true)
            XCTAssertTrue(reader.window.firstResponder === button)
            let line = try XCTUnwrap(reader.coordinator.lineY((reader.document.attributedString.string as NSString).range(of: "Car notes").location))
            XCTAssertLessThan(abs(button.frame.minY - line), 40)

            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: reader.window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
            button.keyDown(with: key)
            XCTAssertTrue(reader.text.string.contains("secret"))
            XCTAssertEqual(reader.state.closed.count, folds.count - 1)
            XCTAssertNil(reader.button)
            XCTAssertTrue(reader.window.firstResponder === reader.text)

            await reader.go(.headingSlug("car-notes"))
            XCTAssertNil(reader.button, "An open section needs no button")
            XCTAssertTrue(reader.coordinator.arrival?.cue.isHighlighted == true)
        }
    }

    func testFoldingParentRemovesHiddenChildOfferAndFocus() async throws {
        try await withReader("# Parent\n\nIntro\n\n## Child\n\nSecret\n\n# Next\n\nMore") { reader in
            let child = try XCTUnwrap(reader.state.model?.regions.first { $0.kind == .heading(level: 2) })
            reader.state.close([child.id])
            reader.window.makeFirstResponder(reader.text)
            await reader.go(.headingSlug("child"))
            let button = try XCTUnwrap(reader.button)
            let cue = try XCTUnwrap(reader.coordinator.arrival?.cue)
            XCTAssertTrue(reader.window.firstResponder === button)
            reader.coordinator.performFold(.all)
            await mainQueueTurn()
            XCTAssertFalse(reader.text.string.contains("Child"))
            XCTAssertTrue(reader.state.closed.contains(child.id))
            XCTAssertNil(reader.coordinator.arrival)
            XCTAssertFalse(cue.isHighlighted)
            XCTAssertNil(reader.button)
            XCTAssertTrue(reader.window.firstResponder === reader.text)
        }
    }

    func testFoldingBeforePlacementCancelsUnseenChildOffer() async throws {
        try await withReader("# Parent\n\n" + body + "## Child\n\nSecret\n\n# Next\n\nMore") { reader in
            let regions = try XCTUnwrap(reader.state.model?.regions)
            let child = try XCTUnwrap(regions.first { $0.kind == .heading(level: 2) })
            let parent = try XCTUnwrap(regions.first { $0.kind == .heading(level: 1) })
            reader.state.close([child.id])
            let request = reader.make(reader.document, .headingSlug("child"), 1, reader.controller)
            reader.coordinator.applyViewUpdate(request)
            XCTAssertEqual(reader.coordinator.arrival?.seen, false)
            // Fold before the queued placement gets a turn on the main queue.
            reader.coordinator.performFold(.all)
            await mainQueueTurn()
            XCTAssertNil(reader.coordinator.arrival)
            reader.state.open([parent.id])
            reader.coordinator.applyViewUpdate(request)
            XCTAssertTrue(reader.text.string.contains("Child"))
            XCTAssertTrue(reader.state.closed.contains(child.id))
            XCTAssertNil(reader.coordinator.arrival)
            XCTAssertNil(reader.button)
        }
    }

    func testOtherNavigationRemovesTheOffer() async throws {
        try await withReader("# Start\n\nlink\n\n# Car notes\n\nsecret\n\n# End\n\nlast") { reader in
            reader.state.foldAll()
            let start = reader.document.makeReadingAnchor(atCharacterOffset: 0, scrollFraction: 0)
            await reader.go(.headingSlug("car-notes"))
            XCTAssertNotNil(reader.button)
            try await reader.resize(to: 500, restoring: start)
            XCTAssertNotNil(reader.button, "The heading is still on screen after the new render.")
            let documentID = try XCTUnwrap(reader.coordinator.parent.documentID)
            reader.controller.returningSelection = NavigationEntry(documentID: documentID, anchor: start, mode: .read, revision: reader.coordinator.parent.sourceRevision, selection: NSRange(location: 0, length: 0))
            await reader.go(.anchor(start))
            XCTAssertNil(reader.button, "Back returns without the offer")
            XCTAssertNil(reader.coordinator.arrival)
            await reader.go(.headingSlug("car-notes"))
            XCTAssertNotNil(reader.button)
            await reader.go(.characterOffset(0))
            XCTAssertNil(reader.button)
        }
    }

    func testFocusStaysWithAnotherControl() async throws {
        try await withReader("# Start\n\ntext\n\n# Car notes\n\nsecret") { reader in
            reader.state.foldAll()
            let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 22))
            reader.window.contentView?.addSubview(field)
            XCTAssertTrue(reader.window.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor())
            XCTAssertTrue(reader.window.firstResponder === editor)
            await reader.go(.headingSlug("car-notes"))
            XCTAssertNotNil(reader.button)
            XCTAssertTrue(reader.window.firstResponder === editor)
        }
    }

    func testNarrowAndRightToLeftHeadingsKeepTheButtonClear() async throws {
        for (title, width) in [("A much longer destination heading for a narrow window", CGFloat(300)), ("Short", 300), ("שלום עולם", 640), ("שלום", 300)] {
            try await withReader("# Start\n\ntext\n\n# \(title)\n\nsecret\n\n# End\n\nlast", width: width) { reader in
                reader.state.foldAll()
                let id = try XCTUnwrap(reader.document.headings.first { $0.outline.title == title }?.id)
                await reader.go(.headingID(id))
                let button = try XCTUnwrap(reader.button, title)
                XCTAssertTrue(reader.text.bounds.contains(button.frame), "\(title) \(button.frame) \(reader.text.bounds)")
                let manager = try XCTUnwrap(reader.coordinator.layoutManager), container = try XCTUnwrap(reader.text.textContainer)
                let origin = reader.text.textContainerOrigin
                for needle in [title, "End"] {
                    let glyphs = manager.glyphRange(forCharacterRange: (reader.text.string as NSString).range(of: needle), actualCharacterRange: nil)
                    manager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, line, _ in
                        let text = manager.boundingRect(forGlyphRange: NSIntersectionRange(line, glyphs), in: container).offsetBy(dx: origin.x, dy: origin.y)
                        // Line boxes include leading, so allow a small vertical overlap.
                        XCTAssertFalse(text.insetBy(dx: 0, dy: 6).intersects(button.frame), "\(title): \(needle) \(text) \(button.frame)")
                    }
                }
                let destination = try XCTUnwrap(reader.document.headings.first { $0.id == id }).range
                let control = try XCTUnwrap(reader.coordinator.projection.controls.first { NSIntersectionRange($0.fold.label, destination).length > 0 })
                XCTAssertNotNil(reader.text.foldButtons[control.id], title)
                for fold in reader.text.foldButtons.values { XCTAssertFalse(fold.frame.intersects(button.frame), title) }
                let before = reader.text.string
                button.performClick(nil)
                XCTAssertTrue(reader.text.string.contains("secret"))
                XCTAssertNotEqual(reader.text.string, before)
                XCTAssertNil(reader.button)
            }
        }
    }

    func testEscapeReturnsTheReservedSpaceInRead() async throws {
        try await withReader("# Start\n\ntext\n\n# A much longer destination heading for a narrow window\n\nsecret\n\n# End\n\nlast", width: 300, height: 700) { reader in
            reader.state.foldAll()
            reader.coordinator.applyViewUpdate(reader.make(reader.document, nil, 0, reader.controller))
            let end = (reader.document.attributedString.string as NSString).range(of: "End").location
            let normal = try XCTUnwrap(reader.coordinator.lineY(end))
            await reader.go(.headingID(reader.document.headings[1].id))
            XCTAssertGreaterThan(try XCTUnwrap(reader.coordinator.lineY(end)), normal + 20)
            let button = try XCTUnwrap(reader.button)
            let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: reader.window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            button.keyDown(with: key)
            XCTAssertNil(reader.button)
            XCTAssertEqual(try XCTUnwrap(reader.coordinator.lineY(end)), normal, accuracy: 0.5)
            XCTAssertFalse(reader.text.string.contains("secret"))
        }
    }

    func testLiveReturnsTheReservedSpace() async throws {
        let title = "# A much longer destination heading for a narrow window"
        for (others, action) in [(false, "open"), (true, "open"), (true, "dismiss"), (true, "edit"), (true, "widen")] {
            let source = "# Start\n\ntext\n\n\(title)\n\nsecret\n\n# End\n\nlast"
            let view = MarkdownSourceTextView.makeTextKit2Editor()
            view.frame = CGRect(x: 0, y: 0, width: 300, height: 900)
            view.textContainerInset = NSSize(width: 28, height: 20)
            view.replaceDocumentTextWithoutUndo(source, selection: .init(), clearUndoStack: true)
            let (folding, _) = await makeLiveFolding(view, source: source)
            let heading = (source as NSString).range(of: title).location
            func settle() async throws {
                for _ in 0..<5 {
                    let layout = try XCTUnwrap(view.textLayoutManager)
                    layout.ensureLayout(for: layout.documentRange)
                    folding.updateButtons()
                    await mainQueueTurn()
                }
            }
            func spacing() throws -> CGFloat {
                let content = try XCTUnwrap(view.textContentStorage), layout = try XCTUnwrap(view.textLayoutManager)
                let offset = (view.string as NSString).range(of: title).location
                let location = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: offset))
                let paragraph = try XCTUnwrap(layout.textLayoutFragment(for: location)?.textElement as? NSTextParagraph)
                return (paragraph.attributedString.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)?.paragraphSpacing ?? 0
            }
            view.setSelectedRange(NSRange(location: heading, length: 0))
            if others { folding.performFold(.all) } else { folding.performFold(.current) }
            folding.arrive(at: heading)
            try await settle()
            let button = try XCTUnwrap(folding.arrivalButton)
            XCTAssertEqual(try spacing(), SectionArrivalCue.reservedHeight, action)
            switch action {
            case "open": button.performClick(nil)
            case "dismiss": button.onDismiss?()
            case "edit": view.insertText("x", replacementRange: NSRange(location: 0, length: 0))
            default: view.setFrameSize(NSSize(width: 1_400, height: 900))
            }
            try await settle()
            XCTAssertEqual(try spacing(), 0, "\(action), other folds: \(others)")
            XCTAssertEqual(folding.arrivalButton != nil, action == "widen")
        }
    }

    func testLiveOffersTheSameActionWithoutTakingFocusOrChangingTheNote() async throws {
        let source = "# Start\n\ntext\n\n# A much longer destination heading for a narrow window\n\nsecret\n\n# End\n\nlast"
        for width in [CGFloat(300), 900] {
            let view = MarkdownSourceTextView.makeTextKit2Editor()
            view.frame = CGRect(x: 0, y: 0, width: width, height: 700)
            view.textContainerInset = NSSize(width: 28, height: 20)
            view.replaceDocumentTextWithoutUndo(source, selection: .init(), clearUndoStack: true)
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = view
            defer { window.contentView = nil }
            let (folding, state) = await makeLiveFolding(view, source: source)
            folding.performFold(.all)
            let folds = state.closed
            window.makeFirstResponder(view)
            let heading = (source as NSString).range(of: "# A much").location
            view.setSelectedRange(NSRange(location: heading, length: 0))
            func settle() async throws {
                for _ in 0..<4 {
                    let layout = try XCTUnwrap(view.textLayoutManager)
                    layout.ensureLayout(for: layout.documentRange)
                    folding.updateButtons()
                    await mainQueueTurn()
                }
            }
            folding.arrive(at: heading)
            try await settle()
            let button = try XCTUnwrap(folding.arrivalButton)
            XCTAssertEqual(state.closed, folds)
            XCTAssertTrue(window.firstResponder === view)
            XCTAssertTrue(view.accessibilityChildren()?.contains { $0 as AnyObject === button } == true)
            XCTAssertEqual(view.foldFilter?.reservedLabel != nil, width == 300)
            let layout = try XCTUnwrap(view.textLayoutManager), content = try XCTUnwrap(view.textContentStorage)
            let next = try XCTUnwrap(content.location(content.documentRange.location, offsetBy: (source as NSString).range(of: "# End").location))
            let end = try XCTUnwrap(layout.textLayoutFragment(for: next))
            let line = try XCTUnwrap(end.textLineFragments.first)
            XCTAssertLessThanOrEqual(button.frame.maxY, view.textContainerOrigin.y + end.layoutFragmentFrame.minY + line.typographicBounds.minY + 8)
            XCTAssertTrue(view.bounds.contains(button.frame))
            button.performClick(nil)
            try await settle()
            XCTAssertEqual(state.closed.count, folds.count - 1)
            XCTAssertNil(folding.arrivalButton)
            folding.arrive(at: heading)
            try await settle()
            XCTAssertNil(folding.arrivalButton)
            XCTAssertEqual(view.string, source)
            view.insertText("x", replacementRange: NSRange(location: 0, length: 0))
            try await settle()
            XCTAssertFalse(view.subviews.contains { $0 is ShowSectionButton })
        }
    }
}
