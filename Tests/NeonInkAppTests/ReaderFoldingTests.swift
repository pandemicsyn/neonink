import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import PDFKit
import SwiftUI
import XCTest

@MainActor
final class ReaderFoldingTests: XCTestCase, AppStoreFactoryTestSupport {
    private func mount(_ scroll: NSScrollView) -> NSWindow {
        let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        scroll.layoutSubtreeIfNeeded()
        return window
    }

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
        let window = mount(scroll)
        defer { window.contentView = nil }
        c.applyViewUpdate(view())
        let text = try XCTUnwrap(c.textView)
        let generation = controller.documentGeneration
        let button = try XCTUnwrap(text.foldButtons[regions[0].id])
        XCTAssertTrue(button.isAccessibilityExpanded())
        let image = try XCTUnwrap(button.image)
        let title = try XCTUnwrap(button.toolTip)
        c.updateFoldButtons(scrolling: true)
        XCTAssertTrue(button.image === image)
        XCTAssertEqual(button.accessibilityLabel(), title)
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
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        func passageCommands() throws -> [String] {
            let commands = ["Private Highlight", "Private Note…", "Shared Comment…", "Research Selection…"]
            return try XCTUnwrap(text.menu(for: event)).items.map(\.title).filter(commands.contains)
        }
        XCTAssertEqual(try passageCommands(), ["Private Highlight", "Private Note…", "Shared Comment…", "Research Selection…"])
        text.setSelectedRange(NSRange(location: 0, length: 10))
        let crossing = try await c.capturePassageSnapshot(expectedGeneration: generation).get()
        XCTAssertNil(crossing.selectionRange)
        XCTAssertEqual(try passageCommands(), [])
        let highlights = try await c.applyHighlights([.init(id: "x", utf16Range: other)], expectedGeneration: generation).get()
        XCTAssertEqual(highlights.appliedCount, 1)
        XCTAssertNotNil(c.layoutManager?.temporaryAttribute(.underlineStyle, atCharacterIndex: 6, effectiveRange: nil))
        c.applyViewUpdate(view(.range(match), revision: 1))
        XCTAssertTrue(text.string.contains("secret"))
        XCTAssertEqual(state.closed, Set(regions.dropFirst(2).map(\.id)))
        XCTAssertEqual(c.currentFindMatches, [match])
        // The end of a body belongs to the next heading.
        let start = try XCTUnwrap(c.projection.controls.first)
        XCTAssertEqual(start.id, regions[0].id)
        let end = NSMaxRange(start.fold.body)
        XCTAssertGreaterThan(end, NSMaxRange(match))
        c.performFold(.all)
        for boundary in [NSRange(location: end, length: 0), NSRange(location: end, length: 1)] {
            c.reveal(boundary)
            XCTAssertEqual(state.closed, Set(regions.map(\.id)), "\(boundary)")
        }
        c.reveal(NSRange(location: end - 1, length: 1))
        XCTAssertFalse(state.closed.contains(regions[0].id))
        XCTAssertTrue(state.closed.isSuperset(of: regions.dropFirst(2).map(\.id)))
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
        let window = mount(scroll)
        defer { window.contentView = nil }
        c.applyViewUpdate(parent)
        let text = try XCTUnwrap(c.textView)
        c.applyScrollTarget(.headingSlug("two"))
        await mainQueueTurn()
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
        XCTAssertEqual(text.string, doc.attributedString.string)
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
        let file = MarkdownWindow(target: target, document: loaded, store: store, owner: MarkdownWindows())
        let host = NSHostingView(rootView: MarkdownFileView(file: file))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 420), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        let full = doc.attributedString.string as NSString
        func shows(_ check: (String) -> Bool) -> Bool {
            host.layoutSubtreeIfNeeded()
            return firstSubview(of: NeonInkTextView.self, in: host).map { check($0.string) } == true
        }
        // The mounted view supplies the text to search.
        try await waitFor({ shows { $0 == doc.attributedString.string } && file.folds.model != nil }, message: "The note never rendered.")
        XCTAssertEqual(file.readerFind.searchableText(), doc.attributedString.string)
        file.find()
        file.readerFind.updateQuery("target")
        XCTAssertEqual(file.readerFind.matches.count, 2)
        let steps: [(action: NSTextFinder.Action, options: NSString.CompareOptions, passage: String)] = [
            (.nextMatch, .backwards, "second target"), (.previousMatch, [], "first target")
        ]
        for (action, options, passage) in steps {
            // Finish the previous jump, or it could open the sections folded here.
            try await waitFor({
                host.layoutSubtreeIfNeeded()
                return firstSubview(of: NeonInkTextView.self, in: host)?.reader?.lastScrollRequestRevision == file.revision
            }, message: "The reader never followed the last match.")
            await mainQueueTurn()
            file.folds.foldAll()
            try await waitFor({ shows { !$0.contains("target") } }, message: "The sections never folded.")
            file.find(action)
            XCTAssertEqual(file.destination, .range(full.range(of: "target", options: options)))
            try await waitFor({ shows { $0.contains(passage) } }, message: "Find never revealed “\(passage)”.")
        }
    }

    func testHostingTracksLateModelAndSavedFolds() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "# Title\n\nbody"
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 420), styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.contentView = nil }
        func reader(_ view: NSView) -> NeonInkTextView? {
            if let text = view as? NeonInkTextView { return text }
            for child in view.subviews { if let text = reader(child) { return text } }
            return nil
        }
        func check(_ view: some View, state: MarkdownFoldState, expected: String) async throws {
            let host = NSHostingView(rootView: view)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertNil(state.model)
            if view is SelectableReaderView { state.readerReady(loaded) }
            for _ in 0..<100 {
                try await Task.sleep(for: .milliseconds(10))
                host.layoutSubtreeIfNeeded()
                if let text = reader(host), text.string == expected, text.foldButtons.count == 1 { return }
            }
            XCTFail("Expected \(expected), got \(reader(host)?.string ?? "missing"), controls \(reader(host)?.foldButtons.count ?? -1)")
        }
        for saved in [false, true] {
            let state = MarkdownFoldState()
            if saved {
                state.refresh(loaded)
                await state.pending?.value
                state.foldAll()
            }
            state.refresh(loaded, waitForRender: true)
            let view = SelectableReaderView(documentID: loaded.id, renderedDocument: doc, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: AppearancePreferences.default.snapshot(for: .light), foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
            try await check(view, state: state, expected: saved ? "Title" : "Title\nbody")
        }
        let (store, _, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"))
        defer { store.shutdownMonitoring() }
        let files = MarkdownWindows()
        let file = MarkdownWindow(target: try MarkdownTarget.standalone(loaded.fileURL), document: loaded, store: store, owner: files)
        @MainActor func menu() -> FoldMenu { FoldMenu(store: store, front: files.key) }
        XCTAssertFalse(menu().current || menu().all || menu().unfold)
        files.key = file
        XCTAssertFalse(menu().current || menu().all || menu().unfold)
        let host = NSHostingView(rootView: MarkdownFileView(file: file))
        window.contentView = host
        for _ in 0..<100 {
            host.layoutSubtreeIfNeeded()
            if menu().all && menu().current { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(reader(host)?.string, "Title\nbody")
        XCTAssertTrue(menu().current && menu().all && !menu().unfold)
        menu().perform(.all)
        XCTAssertTrue(menu().current && !menu().all && menu().unfold)
        files.key = nil
        XCTAssertFalse(menu().current || menu().all || menu().unfold)
        files.key = file
        menu().perform(.none)
        XCTAssertTrue(file.folds.closed.isEmpty)
        await file.edit()
        XCTAssertFalse(menu().current || menu().all || menu().unfold)
        _ = await file.session.close()
        window.contentView = nil
    }

    func testNavigationAndDeferredPublication() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = "# A\n\none target\n\n# B\n\ntwo target\n\n# C\n\n[three](https://example.org)\n\n```swift\nlet n = 1\n```"
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        let library = LibraryRecord(id: loaded.id.libraryID, displayName: "Fixture", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let state = MarkdownFoldState(store: store)
        state.refresh(loaded)
        await state.pending?.value
        state.foldAll()
        let all = state.closed
        let controller = PassageSelectionController()
        let full = doc.attributedString.string as NSString
        let one = full.range(of: "one"), two = full.range(of: "two")
        var link = ""
        var positions: [Int] = []
        func view(_ target: AppStore.ScrollTarget? = nil, _ revision: Int = 0) -> SelectableReaderView {
            SelectableReaderView(documentID: loaded.id, renderedDocument: doc, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: AppearancePreferences.default.snapshot(for: .light), foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: target, scrollRequestRevision: revision, passageSelectionController: controller, onContentWidthChange: { _ in }, onReadingPositionChange: { offset, _ in positions.append(offset) }, onLinkTap: { link = $0 })
        }
        let c = view().makeCoordinator()
        let scroll = c.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
        let window = mount(scroll)
        defer { window.contentView = nil }
        c.applyRepresentableUpdate(view())
        let text = try XCTUnwrap(c.textView)
        let printable = try XCTUnwrap(autoreleasepool { text.printableReader() })
        XCTAssertEqual(printable.string, doc.attributedString.string)
        XCTAssertEqual(printable.textContainer?.containerSize.width, text.textContainer?.containerSize.width)
        XCTAssertGreaterThan(try XCTUnwrap(printable.layoutManager).numberOfGlyphs, 0)
        let pdf = try XCTUnwrap(PDFDocument(data: printable.dataWithPDF(inside: printable.bounds)))
        XCTAssertTrue(pdf.string?.contains("one target") == true, pdf.string ?? "no text")
        XCTAssertEqual((printable.layoutManager as? NeonInkLayoutManager)?.codeBlockRanges, doc.codeBlockRanges)
        for action in [SelectableReaderView.Coordinator.FoldAction.none, .all] {
            c.performFold(action)
            await mainQueueTurn()
            c.flushReadingPosition()
        }
        XCTAssertEqual(positions.count, 2)
        for (index, action) in [SelectableReaderView.Coordinator.FoldAction.all, .none, .current].enumerated() {
            c.performFold(.all)
            c.applyRepresentableUpdate(view(.range(one), 100 + index))
            XCTAssertTrue(text.string.contains("one target"))
            XCTAssertEqual(state.closed, all)
            if action == .current {
                let id = try XCTUnwrap(state.model?.regions.first?.id)
                let button = try XCTUnwrap(text.foldButtons[id])
                _ = button.sendAction(button.action, to: button.target)
            } else { c.performFold(action) }
            await mainQueueTurn()
            let expected = action == .none ? Set<MarkdownFoldID>() : all
            XCTAssertEqual(state.closed, expected)
            XCTAssertEqual(store.closedFolds(for: loaded.id), expected)
            XCTAssertEqual(text.string.contains("one target"), action == .none)
            if action == .none {
                let clean = try XCTUnwrap(text.printableReader())
                XCTAssertTrue(clean.subviews.isEmpty)
                XCTAssertEqual(clean.string, doc.attributedString.string)
            }
        }
        let history = ReaderHistory()
        let a = NavigationEntry(documentID: loaded.id, anchor: doc.makeReadingAnchor(atCharacterOffset: one.location, scrollFraction: 0), mode: .read, revision: loaded.contentRevision, selection: two)
        let b = NavigationEntry(documentID: loaded.id, anchor: doc.makeReadingAnchor(atCharacterOffset: two.location, scrollFraction: 0), mode: .read, revision: loaded.contentRevision, selection: one)
        history.record(a)
        for (index, direction) in [DocumentOpenRequest.Direction.back, .forward].enumerated() {
            c.performFold(.all)
            let entry = try XCTUnwrap(history.destination(direction, steps: 1))
            XCTAssertTrue(history.commit(direction, entry: entry, steps: 1, current: index == 0 ? b : a))
            controller.returningSelection = entry
            c.applyRepresentableUpdate(view(.anchor(try XCTUnwrap(entry.anchor)), index + 1))
            XCTAssertEqual(state.closed, all)
            XCTAssertEqual(text.selectedRange(), entry.selection)
            XCTAssertTrue(text.string.contains("one") && text.string.contains("two"))
            await mainQueueTurn()
            XCTAssertEqual(state.closed.count, 1)
        }
        c.performFold(.all)
        let find = ReaderFindStore()
        find.searchableText = { doc.attributedString.string }
        find.updateQuery("target")
        for index in 0..<2 {
            c.applyRepresentableUpdate(view(find.scroll.target, index + 3))
            await mainQueueTurn()
            XCTAssertEqual(state.closed.count, 2 - index)
            XCTAssertEqual(find.currentIndex, index)
            find.next()
        }
        c.performFold(.all)
        c.applyRepresentableUpdate(view(.range(full.range(of: "three")), 5))
        await mainQueueTurn()
        let location = (text.string as NSString).range(of: "three").location
        let url = try XCTUnwrap(text.textStorage?.attribute(.link, at: location, effectiveRange: nil))
        text.clicked(onLink: url, at: location)
        XCTAssertEqual(link, "https://example.org")
        XCTAssertEqual(controller.linkIndex, full.range(of: "three").location)
        c.performFold(.all)
        c.applyRepresentableUpdate(view(.range(one), 6))
        let second = view().makeCoordinator()
        let nextScroll = second.makeScrollView()
        window.contentView = nextScroll
        second.applyRepresentableUpdate(view())
        c.releaseReader()
        await mainQueueTurn()
        XCTAssertTrue(state.reader === second)
        XCTAssertEqual(state.closed, all)
        second.applyRepresentableUpdate(view(.range(two), 7))
        let different = DocumentID(libraryID: loaded.id.libraryID, relativePath: "different.md")
        store.saveClosedFolds(all, for: different)
        state.update(different, source: source, dialect: .init(), editing: false)
        XCTAssertEqual(state.closed, all)
        await state.pending?.value
        await mainQueueTurn()
        XCTAssertEqual(state.closed, all)
    }

    func testButtonsClearLineStartsAndListMarkers() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var prefs = AppearancePreferences.default
        prefs.typography.measure = .comfortable
        let theme = prefs.snapshot(for: .light)
        let source = "# Heading\n\n- parent\n  - nested\n    - child\n\n> # Quote\n> body\n\n# مرحبا\n\nbody\n\n# 2026 مرحبا\n\n- שלום\n  - child\n\n# עולם ABC\n\nbody"
        XCTAssertEqual(FoldButton.symbol(collapsed: true, rtl: true), "chevron.left.circle.fill")
        XCTAssertEqual(FoldButton.symbol(collapsed: true, rtl: false), "chevron.right.circle.fill")
        for width: CGFloat in [280, 1200] {
            let (loaded, doc) = try await renderMarkdown(source, in: root, theme: theme, width: min(width - 52, theme.typography.layoutWidth))
            let state = MarkdownFoldState()
            state.refresh(loaded)
            await state.pending?.value
            let parent = SelectableReaderView(documentID: loaded.id, renderedDocument: doc, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
            let c = parent.makeCoordinator()
            let scroll = c.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: width, height: 800)
            let window = mount(scroll)
            defer { window.contentView = nil }
            c.applyViewUpdate(parent)
            let text = try XCTUnwrap(c.textView)
            let lm = try XCTUnwrap(c.layoutManager)
            XCTAssertEqual(text.foldButtons.count, 8)
            for (control, range) in c.buttonLocations {
                let button = try XCTUnwrap(text.foldButtons[control.id])
                let line = (text.string as NSString).lineRange(for: range)
                let glyph = lm.glyphIndexForCharacter(at: line.location)
                let start = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minX + lm.location(forGlyphAt: glyph).x + text.textContainerOrigin.x
                XCTAssertGreaterThanOrEqual(button.frame.width, 22)
                XCTAssertGreaterThanOrEqual(button.frame.minX, 0)
                if range.location < (text.string as NSString).range(of: "مرحبا").location {
                    XCTAssertEqual(start - button.frame.maxX, 4, accuracy: 1)
                } else {
                    let lineText = (text.string as NSString).substring(with: line).trimmingCharacters(in: .newlines)
                    let glyphs = lm.glyphRange(forCharacterRange: NSRange(location: line.location, length: lineText.utf16.count), actualCharacterRange: nil)
                    let bounds = lm.boundingRect(forGlyphRange: glyphs, in: try XCTUnwrap(text.textContainer)).offsetBy(dx: text.textContainerOrigin.x, dy: text.textContainerOrigin.y)
                    let edge = try XCTUnwrap(c.edges(of: glyphs)).upperBound + text.textContainerOrigin.x
                    XCTAssertEqual(edge, try rightmostInk(of: text, in: bounds), accuracy: 4, lineText)
                    XCTAssertEqual(button.frame.minX - edge, 4, accuracy: 1, lineText)
                    XCTAssertGreaterThanOrEqual(button.frame.minX, edge + 3, "\(lineText) \(bounds) \(button.frame)")
                    XCTAssertLessThanOrEqual(button.frame.maxX, text.bounds.maxX + 1)
                }
            }
        }
    }

    /// The last drawn pixel on a line, without its controls.
    private func rightmostInk(of text: NeonInkTextView, in line: NSRect) throws -> CGFloat {
        text.foldButtons.values.forEach { $0.isHidden = true }
        defer { text.foldButtons.values.forEach { $0.isHidden = false } }
        let image = try XCTUnwrap(text.bitmapImageRepForCachingDisplay(in: text.bounds))
        text.cacheDisplay(in: text.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / text.bounds.width
        let background = try XCTUnwrap(image.colorAt(x: image.pixelsWide - 1, y: Int(line.midY * scale))?.usingColorSpace(.sRGB))
        for x in stride(from: image.pixelsWide - 2, through: 0, by: -1) {
            for y in Int(line.minY * scale)..<min(image.pixelsHigh, Int(line.maxY * scale)) {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                let difference = abs(color.redComponent - background.redComponent) + abs(color.greenComponent - background.greenComponent)
                    + abs(color.blueComponent - background.blueComponent)
                if difference > 0.5 { return CGFloat(x + 1) / scale }
            }
        }
        return 0
    }

    func testReadingWhileSavedFoldsArePending() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let body = String(repeating: "An ordinary paragraph.\n\n", count: 40)
        let source = "# First\n\nsaved\n\n" + body + "# Second\n\nreading\n\n" + body + "# Third\n\n" + body
        let (loaded, doc) = try await renderMarkdown(source, in: root)
        let full = doc.attributedString.string as NSString
        let saved = full.range(of: "saved"), reading = full.range(of: "reading")
        let anchor = doc.makeReadingAnchor(atCharacterOffset: saved.location, scrollFraction: 0)
        enum Scenario { case restore, early, jumped, leave, cancelled, empty }
        for scenario in [Scenario.restore, .early, .jumped, .leave, .cancelled, .empty] {
            let state = MarkdownFoldState()
            state.refresh(loaded)
            await state.pending?.value
            state.foldAll()
            state.update(loaded.id, source: scenario == .empty ? "plain" : source, dialect: .init(), editing: true)
            var reports: [Int] = []
            let controller = PassageSelectionController()
            var target = AppStore.ScrollTarget.anchor(anchor)
            func makeView() -> SelectableReaderView {
                SelectableReaderView(documentID: loaded.id, renderedDocument: doc, sourceText: source, sourceRevision: loaded.contentRevision, documentFormat: .markdown, isSourceMode: false, themeSnapshot: AppearancePreferences.default.snapshot(for: .light), foldState: state, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: target, scrollRequestRevision: 1, passageSelectionController: controller, onContentWidthChange: { _ in }, onReadingPositionChange: { offset, _ in reports.append(offset) }, onJump: { offset, _ in target = .characterOffset(offset) }, onLinkTap: { _ in })
            }
            let view = makeView()
            let c = view.makeCoordinator()
            let scroll = c.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: 540, height: 320)
            let window = mount(scroll)
            defer { window.contentView = nil }
            c.applyRepresentableUpdate(view)
            if scenario == .cancelled {
                let pending = try XCTUnwrap(state.pending)
                pending.cancel()
                await pending.value
            }
            await mainQueueTurn()
            let text = try XCTUnwrap(c.textView)
            let lm = try XCTUnwrap(c.layoutManager)
            func y(_ offset: Int) -> CGFloat {
                lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: offset), effectiveRange: nil).minY + text.textContainerOrigin.y
            }
            lm.ensureLayout(for: try XCTUnwrap(text.textContainer))
            c.schedulePositionReport()
            c.flushReadingPosition()
            XCTAssertTrue(reports.isEmpty)
            switch scenario {
            case .leave:
                SelectableReaderView.dismantleNSView(scroll, coordinator: c)
                state.refresh(nil)
                XCTAssertTrue(reports.isEmpty)
                continue
            case .early:
                // Scrolling away gives up the selection Back was about to restore.
                controller.returningSelection = NavigationEntry(documentID: loaded.id, anchor: anchor, mode: .read, revision: loaded.contentRevision, selection: saved)
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y(reading.location) - 18))
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                c.flushReadingPosition()
                XCTAssertFalse(reports.isEmpty)
                text.setSelectedRange(reading)
            case .jumped:
                NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
                _ = await controller.jump(to: reading)
            default: break
            }
            await state.pending?.value
            c.applyRepresentableUpdate(makeView())
            await mainQueueTurn()
            await mainQueueTurn()
            switch scenario {
            case .early:
                let location = (text.string as NSString).range(of: "reading")
                XCTAssertEqual(text.selectedRange(), location)
                XCTAssertFalse(text.string.contains("saved"))
                XCTAssertNil(controller.returningSelection)
                if location.location != NSNotFound { XCTAssertEqual(y(location.location) - text.visibleRect.minY, 18, accuracy: 1) }
            case .jumped:
                let location = (text.string as NSString).range(of: "reading")
                XCTAssertNotEqual(location.location, NSNotFound)
                XCTAssertFalse(text.string.contains("saved"))
                if location.location != NSNotFound { XCTAssertTrue(text.visibleRect.contains(NSPoint(x: 20, y: y(location.location) + 1))) }
            case .restore:
                XCTAssertTrue(text.string.contains("saved"))
                XCTAssertFalse(text.string.contains("reading"))
                XCTAssertTrue(text.visibleRect.contains(NSPoint(x: 20, y: y(saved.location))))
            default:
                XCTAssertEqual(text.string, doc.attributedString.string)
                c.schedulePositionReport()
                c.flushReadingPosition()
                XCTAssertFalse(reports.isEmpty)
            }
        }
    }
}
