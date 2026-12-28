import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import WebKit
import XCTest

@MainActor
final class PassageSelectionBridgeTests: XCTestCase, BoolWaitUntilTestSupport {
    // MARK: - Helpers

    private func makeThemeSnapshot() -> ResolvedThemeSnapshot {
        AppearancePreferences.default.snapshot(for: .light)
    }

    private func makeSelectableReaderView(
        documentID: DocumentID? = nil,
        documentURL: URL? = nil,
        renderedDocument: RenderedMarkdownDocument?,
        sourceText: String?,
        sourceRevision: String?,
        documentFormat: DocumentFormat = .markdown,
        isSourceMode: Bool = false,
        themeSnapshot: ResolvedThemeSnapshot? = nil,
        findMatches: [NSRange] = [],
        activeFindMatchIndex: Int = 0,
        findRevision: Int = 0,
        controller: PassageSelectionController?
    ) -> SelectableReaderView {
        SelectableReaderView(
            documentID: documentID,
            documentURL: documentURL,
            renderedDocument: renderedDocument,
            sourceText: sourceText,
            sourceRevision: sourceRevision,
            documentFormat: documentFormat,
            isSourceMode: isSourceMode,
            themeSnapshot: themeSnapshot ?? makeThemeSnapshot(),
            findMatches: findMatches,
            activeFindMatchIndex: activeFindMatchIndex,
            findRevision: findRevision,
            scrollTarget: nil,
            scrollRequestRevision: 0,
            passageSelectionController: controller,
            onContentWidthChange: { _ in },
            onReadingPositionChange: { _, _ in },
            onLinkTap: { _ in }
        )
    }

    private func makeSelectableReaderHarness(
        documentID: DocumentID? = nil,
        documentURL: URL? = nil,
        renderedDocument: RenderedMarkdownDocument?,
        sourceText: String?,
        sourceRevision: String?,
        documentFormat: DocumentFormat = .markdown,
        isSourceMode: Bool = false,
        themeSnapshot: ResolvedThemeSnapshot? = nil,
        findMatches: [NSRange] = [],
        activeFindMatchIndex: Int = 0,
        findRevision: Int = 0,
        controller: PassageSelectionController?
    ) -> (view: SelectableReaderView, coordinator: SelectableReaderView.Coordinator, scrollView: NSScrollView) {
        let view = makeSelectableReaderView(
            documentID: documentID,
            documentURL: documentURL,
            renderedDocument: renderedDocument,
            sourceText: sourceText,
            sourceRevision: sourceRevision,
            documentFormat: documentFormat,
            isSourceMode: isSourceMode,
            themeSnapshot: themeSnapshot,
            findMatches: findMatches,
            activeFindMatchIndex: activeFindMatchIndex,
            findRevision: findRevision,
            controller: controller
        )
        let coordinator = view.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(view)
        return (view, coordinator, scrollView)
    }

    func testFindNavigationTouchesOnlyTwoBackgroundsAndPreservesPassageUnderline() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (loaded, rendered) = try await renderMarkdown("one two three", in: root)
        let text = rendered.attributedString.string as NSString
        let matches = ["one", "two", "three"].map { text.range(of: $0) }
        let controller = PassageSelectionController()
        let theme = makeThemeSnapshot()
        func view(_ index: Int, theme: ResolvedThemeSnapshot) -> SelectableReaderView {
            SelectableReaderView(
                renderedDocument: rendered, sourceText: loaded.sourceText, sourceRevision: loaded.contentRevision,
                documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme,
                findMatches: matches, activeFindMatchIndex: index, findRevision: 1,
                scrollTarget: nil, scrollRequestRevision: 0, passageSelectionController: controller,
                onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in }
            )
        }
        let initial = view(0, theme: theme)
        let coordinator = initial.makeCoordinator()
        let scroll = coordinator.makeScrollView()
        defer { withExtendedLifetime(scroll) {} }
        coordinator.applyViewUpdate(initial)
        let layout = try XCTUnwrap(coordinator.layoutManager)
        _ = await controller.setHighlights([
            PassageHighlight(id: "note", utf16Range: matches[0], role: .privateNote)
        ])
        func fill(_ index: Int) -> NSColor? {
            layout.temporaryAttribute(.backgroundColor, atCharacterIndex: matches[index].location, effectiveRange: nil) as? NSColor
        }
        // A full repaint would overwrite this unrelated temporary background.
        layout.addTemporaryAttribute(.backgroundColor, value: NSColor.magenta, forCharacterRange: matches[2])
        coordinator.applyViewUpdate(view(1, theme: theme))
        XCTAssertEqual(fill(0), theme.colors.accent.nsColor.withAlphaComponent(0.22))
        XCTAssertEqual(fill(1), theme.colors.accent.nsColor.withAlphaComponent(0.55))
        XCTAssertEqual(fill(2), .magenta)
        XCTAssertNotNil(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: matches[0].location, effectiveRange: nil))

        let dark = AppearancePreferences.default.snapshot(for: .dark)
        coordinator.applyViewUpdate(view(0, theme: dark))
        XCTAssertEqual(fill(0), dark.colors.accent.nsColor.withAlphaComponent(0.55))
        XCTAssertEqual(fill(2), dark.colors.accent.nsColor.withAlphaComponent(0.22))
    }

    func testBacklinkHighlightKeepsLinkAndClearsBeforeFind() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (loaded, rendered) = try await renderMarkdown("[first](note.md) [second](note.md)", in: root)
        let range = (rendered.attributedString.string as NSString).range(of: "second")
        XCTAssertNotEqual(range.location, NSNotFound)
        for scheme in [ThemeAppearance.light, .dark] {
            let snapshot = AppearancePreferences.default.snapshot(for: scheme)
            func view(_ revision: Int, matches: [NSRange], backlink: Bool) -> SelectableReaderView {
                SelectableReaderView(
                    renderedDocument: rendered, sourceText: loaded.sourceText, sourceRevision: loaded.contentRevision,
                    documentFormat: .markdown, isSourceMode: false, themeSnapshot: snapshot,
                    findMatches: matches, activeFindMatchIndex: 0, findRevision: revision,
                    isBacklinkHighlight: backlink, scrollTarget: nil, scrollRequestRevision: 0,
                    onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in }
                )
            }
            let active = view(1, matches: [range], backlink: true)
            let coordinator = active.makeCoordinator()
            let scroll = coordinator.makeScrollView()
            defer { withExtendedLifetime(scroll) {} }
            coordinator.applyViewUpdate(active)
            let layout = try XCTUnwrap(coordinator.layoutManager)
            func temporary(_ key: NSAttributedString.Key) -> NSColor? {
                layout.temporaryAttribute(key, atCharacterIndex: range.location, effectiveRange: nil) as? NSColor
            }
            let ink = HexColor(nsColor: try XCTUnwrap(temporary(.foregroundColor)))
            let fill = HexColor(nsColor: try XCTUnwrap(temporary(.backgroundColor)))
            let page = snapshot.colors.readerBackground
            let background = HexColor(
                red: fill.red * fill.alpha + page.red * (1 - fill.alpha),
                green: fill.green * fill.alpha + page.green * (1 - fill.alpha),
                blue: fill.blue * fill.alpha + page.blue * (1 - fill.alpha)
            )
            XCTAssertGreaterThanOrEqual(ink.contrastRatio(with: background), 4.5)
            XCTAssertNil(layout.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil))
            XCTAssertNotNil(layout.textStorage?.attribute(.link, at: range.location, effectiveRange: nil))
            XCTAssertEqual(coordinator.textView?.linkTextAttributes?[.underlineStyle] as? Int, NSUnderlineStyle.single.rawValue)
            coordinator.applyViewUpdate(view(2, matches: [range], backlink: false))
            XCTAssertNil(temporary(.foregroundColor))
            XCTAssertEqual(temporary(.backgroundColor), snapshot.colors.accent.nsColor.withAlphaComponent(0.55))
            coordinator.applyViewUpdate(view(3, matches: [], backlink: false))
            XCTAssertNil(temporary(.backgroundColor))
            XCTAssertNil(temporary(.foregroundColor))
        }
    }

    private func flushMainActorTasks() async {
        for _ in 0..<4 {
            await Task.yield()
        }
    }

    // MARK: - Markdown NSTextView Selection, Focus Loss, Highlights & Jump

    func testMarkdownSelectionPreservedAcrossFocusLossAndOnDemandRetrieval() async throws {
        let root = try makeTempDirectory(prefix: "PassageMarkdownFocus")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = """
        # Migration Plan

        ## Rollback

        Use **blue-green** deployment with 🚀 canary verification and café telemetry before switching traffic.
        """
        let (loaded, rendered) = try await renderMarkdown(markdown, in: root)
        let controller = PassageSelectionController()

        var observedEvents: [PassageBridgeEvent] = []
        let handlerID = controller.addEventHandler { observedEvents.append($0) }
        defer { controller.removeEventHandler(handlerID) }

        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            controller: controller
        )
        let textView = try XCTUnwrap(coordinator.textView)
        XCTAssertTrue(controller.isReady)
        XCTAssertEqual(controller.activeSurface, .renderedMarkdown)

        // Host scrollView alongside an NSTextField inside a real NSWindow to test focus transfer.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 420))
        scrollView.frame = NSRect(x: 0, y: 40, width: 760, height: 380)
        let swiftUIComposerField = NSTextField(frame: NSRect(x: 10, y: 8, width: 300, height: 24))
        container.addSubview(scrollView)
        container.addSubview(swiftUIComposerField)
        window.contentView = container
        window.makeFirstResponder(textView)

        let fullVisibleText = rendered.attributedString.string
        let nsVisible = fullVisibleText as NSString
        let targetPhrase = "🚀 canary verification and café telemetry"
        let targetRange = nsVisible.range(of: targetPhrase)
        XCTAssertNotEqual(targetRange.location, NSNotFound)

        textView.setSelectedRange(targetRange)

        XCTAssertTrue(controller.hasActionableSelection)
        XCTAssertEqual(controller.selectionSummary.utf16Range, targetRange)
        XCTAssertEqual(controller.selectionSummary.previewText, targetPhrase)
        XCTAssertEqual(controller.selectionSummary.source, .live)

        // Move focus to another control (simulating clicking a SwiftUI button or comment composer field).
        XCTAssertTrue(window.makeFirstResponder(swiftUIComposerField))

        XCTAssertTrue(
            controller.hasActionableSelection,
            "Selection must remain actionable when a SwiftUI/AppKit control takes focus."
        )
        XCTAssertEqual(controller.selectionSummary.source, .preservedAcrossFocusLoss)
        XCTAssertTrue(controller.requestSelectionAction(.sharedComment))

        // On-demand retrieval returns exact visible document text and exact UTF-16 range.
        let snapshotResult = await controller.capturePassageSnapshot()
        guard case .success(let snapshot) = snapshotResult else {
            return XCTFail("Expected passage snapshot, got \(snapshotResult)")
        }
        XCTAssertEqual(snapshot.surface, .renderedMarkdown)
        XCTAssertEqual(snapshot.visibleText, fullVisibleText)
        XCTAssertEqual(snapshot.selectionRange, targetRange)
        XCTAssertEqual(snapshot.selectedText, targetPhrase)
        XCTAssertEqual(snapshot.selectionSource, .preservedAcrossFocusLoss)
        XCTAssertEqual(
            (snapshot.visibleText as NSString).substring(with: try XCTUnwrap(snapshot.selectionRange)),
            targetPhrase
        )

        // Explicit click inside the focused reader clears selection.
        XCTAssertTrue(window.makeFirstResponder(textView))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(controller.hasActionableSelection)
        XCTAssertEqual(controller.selectionSummary.source, .none)
        XCTAssertTrue(observedEvents.contains {
            if case .selectionCleared = $0 { return true }
            return false
        })
    }

    func testMarkdownHighlightsCoexistWithFindAndSupportJumpAndReset() async throws {
        let root = try makeTempDirectory(prefix: "PassageMarkdownHighlights")
        defer { try? FileManager.default.removeItem(at: root) }

        var bodyLines = ["# Long Document", ""]
        for i in 1...45 {
            bodyLines.append("Paragraph \(i): steady telemetry checkpoint \(i) verified for rollout.")
            bodyLines.append("")
        }
        let markdownV1 = bodyLines.joined(separator: "\n")
        let markdownV2 = "# Replaced Document\n\nCompletely new revision text.\n"

        let (loaded1, rendered1) = try await renderMarkdown(markdownV1, in: root, name: "v1.md")
        let (loaded2, rendered2) = try await renderMarkdown(markdownV2, in: root, name: "v2.md")

        let controller = PassageSelectionController()
        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            renderedDocument: rendered1,
            sourceText: loaded1.sourceText,
            sourceRevision: loaded1.contentRevision,
            controller: controller
        )
        defer { withExtendedLifetime((coordinator, scrollView)) {} }
        let layoutManager = try XCTUnwrap(coordinator.layoutManager)
        let textView = try XCTUnwrap(coordinator.textView)
        let ns1 = rendered1.attributedString.string as NSString

        let privateRange = ns1.range(of: "checkpoint 2 verified")
        let sharedRange = ns1.range(of: "checkpoint 38 verified")
        let findRange = ns1.range(of: "steady telemetry")
        XCTAssertNotEqual(privateRange.location, NSNotFound)
        XCTAssertNotEqual(sharedRange.location, NSNotFound)
        XCTAssertNotEqual(findRange.location, NSNotFound)

        let hlResult = await controller.setHighlights([
            PassageHighlight(id: "note-1", utf16Range: privateRange, role: .privateNote, isEmphasized: false),
            PassageHighlight(id: "comment-1", utf16Range: sharedRange, role: .sharedComment, isEmphasized: true),
            PassageHighlight(id: "oob", utf16Range: NSRange(location: ns1.length + 50, length: 10), role: .sharedComment)
        ])
        guard case .success(let applied) = hlResult else {
            return XCTFail("Expected highlight apply success, got \(hlResult)")
        }
        XCTAssertEqual(applied.mode, .textLayoutAttributes)
        XCTAssertEqual(applied.appliedCount, 2)
        XCTAssertEqual(applied.skippedOutOfBoundsCount, 1)
        XCTAssertFalse(applied.lastHighlightApplied)

        // Update Find highlights and confirm passage highlights survive on layoutManager.
        let findUpdatedView = makeSelectableReaderView(
            renderedDocument: rendered1,
            sourceText: loaded1.sourceText,
            sourceRevision: loaded1.contentRevision,
            findMatches: [findRange],
            findRevision: 1,
            controller: controller
        )
        coordinator.applyViewUpdate(findUpdatedView)

        let privateTempBg = layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: privateRange.location, effectiveRange: nil)
        let privateTempUnderline = layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: privateRange.location, effectiveRange: nil)
        let findTempBg = layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: findRange.location, effectiveRange: nil)
        XCTAssertNotNil(privateTempBg, "Passage highlight background must survive Find updates.")
        XCTAssertNotNil(privateTempUnderline, "Passage highlight underline must survive Find updates.")
        XCTAssertNotNil(findTempBg, "Find highlight must still be applied.")

        // Jump to distant paragraph 38 and verify scrollView moved downward.
        let initialScrollY = scrollView.contentView.bounds.origin.y
        let navResult = await controller.highlightAndJump(to: sharedRange, role: .jumpTarget, emphasize: true)
        guard case .success(let nav) = navResult else {
            return XCTFail("Expected highlightAndJump success, got \(navResult)")
        }
        XCTAssertTrue(nav.didScroll)
        XCTAssertEqual(nav.resolvedRange, sharedRange)
        XCTAssertEqual(nav.highlightMode, .textLayoutAttributes)
        XCTAssertGreaterThan(scrollView.contentView.bounds.origin.y, initialScrollY)

        // Out-of-bounds jump reports clear failure state.
        let oobJump = await controller.jump(to: NSRange(location: ns1.length + 100, length: 5))
        guard case .failure(.rangeOutOfBounds) = oobJump else {
            return XCTFail("Expected rangeOutOfBounds, got \(oobJump)")
        }

        // Document replacement resets generation, selection, and highlights.
        textView.setSelectedRange(privateRange)
        XCTAssertTrue(controller.hasActionableSelection)
        let genBeforeReplace = controller.documentGeneration

        let replacedView = makeSelectableReaderView(
            renderedDocument: rendered2,
            sourceText: loaded2.sourceText,
            sourceRevision: loaded2.contentRevision,
            findRevision: 1,
            controller: controller
        )
        coordinator.applyViewUpdate(replacedView)

        XCTAssertGreaterThan(controller.documentGeneration, genBeforeReplace)
        XCTAssertFalse(controller.hasActionableSelection)
        XCTAssertTrue(controller.activeHighlights.isEmpty)
    }

    // MARK: - Post-Edit Jump to Corresponding Rendered Paragraph

    func testPostEditJumpsToSecondSetextTitleAndBodyDespiteLongHiddenLink() async throws {
        let root = try makeTempDirectory(prefix: "SetextJump")
        defer { try? FileManager.default.removeItem(at: root) }
        for underline in ["====", "----"] {
            let section = "Plan\n\(underline)\n\nCheck rollout\n\n"
            let source = section + section + "[Z](https://example.org/\(String(repeating: "a", count: 3000)))"
            let (_, rendered) = try await renderMarkdown(source, in: root, name: "plan-\(underline).md")
            for text in ["Plan", "Check rollout"] {
                let offset = (source as NSString).range(of: text, options: .backwards).location
                let visible = rendered.attributedString.string as NSString
                let expected = visible.range(of: text, options: .backwards)
                XCTAssertNotEqual(expected.location, visible.range(of: text).location)
                let target = PassageParagraphJumpTarget(sourceText: source, sourceUTF16Offset: offset + 1)
                let result = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
                XCTAssertEqual(result.strategy, .exactInSection)
                XCTAssertTrue(NSLocationInRange(expected.location, result.utf16Range), "\(text) with \(underline)")
            }
        }
    }

    func testPostEditJumpFromEverySetextTitleLineAndUnderline() async throws {
        let root = try makeTempDirectory(prefix: "SetextLines")
        defer { try? FileManager.default.removeItem(at: root) }
        for (index, title) in ["Rollout\nPlan\n====", "Plan\n----"].enumerated() {
            let section = title + "\n\nCheck rollout\n\n"
            let source = section + section + "```\n----\n====\n```\n\n[Z](https://example.org/\(String(repeating: "a", count: 3000)))"
            let (_, rendered) = try await renderMarkdown(source, in: root, name: "case-\(index).md")
            XCTAssertEqual(rendered.headings.count, 2)
            let heading = try XCTUnwrap(rendered.headings.last)
            var offset = section.utf16.count
            for line in title.split(separator: "\n") {
                offset += line.utf16.count
                let target = PassageParagraphJumpTarget(sourceText: source, sourceUTF16Offset: offset)
                let result = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
                XCTAssertEqual(result.utf16Range, heading.range, "Caret at end of \(line)")
                XCTAssertEqual(result.strategy, .exactInSection)
                offset += 1
            }
        }
    }

    func testPostEditJumpInsideContainerFenceBeforeDedentedRule() async throws {
        let root = try makeTempDirectory(prefix: "ContainerJump")
        defer { try? FileManager.default.removeItem(at: root) }
        let literal = "keep **literal** [link](https://example.org)"
        for (index, prefix) in ["> ```\n> ", "- ```\n  "].enumerated() {
            let source = "keep literal link\n\n" + prefix + literal + "\n---\n"
            let (_, rendered) = try await renderMarkdown(source, in: root, name: "case-\(index).md")
            let expected = (rendered.attributedString.string as NSString).range(of: literal)
            XCTAssertNotEqual(expected.location, NSNotFound)
            let offset = (source as NSString).range(of: literal).location
            let target = PassageParagraphJumpTarget(sourceText: source, sourceUTF16Offset: offset + 2)
            let result = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
            XCTAssertEqual(result.strategy, .exactInDocument)
            XCTAssertTrue(NSLocationInRange(expected.location, result.utf16Range), prefix)
        }
    }

    func testDuplicateHeadingBreaksTiesForNormalizedAndFuzzyMatches() async throws {
        let root = try makeTempDirectory(prefix: "DuplicateHeading")
        defer { try? FileManager.default.removeItem(at: root) }
        let body = "Check the rollout – verify all health probes"
        let source = "# X\n\n\(body)\n\n# X\n\n\(body)\n\n[Z](https://example.org/\(String(repeating: "a", count: 3000)))"
        let (_, rendered) = try await renderMarkdown(source, in: root)
        let expected = (rendered.attributedString.string as NSString).range(of: body, options: .backwards)
        XCTAssertNotEqual(expected.location, NSNotFound)
        let cases: [(String, PassageParagraphResolution.Strategy)] = [
            (body.replacingOccurrences(of: "–", with: "-"), .normalizedInSection),
            (body.replacingOccurrences(of: "health", with: "service"), .fuzzyBlockInSection)
        ]
        for (edited, strategy) in cases {
            let text = source.replacingOccurrences(of: body, with: edited)
            let offset = (text as NSString).range(of: edited, options: .backwards).location
            let target = PassageParagraphJumpTarget(sourceText: text, sourceUTF16Offset: offset)
            let result = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
            XCTAssertEqual(result.strategy, strategy)
            XCTAssertTrue(NSLocationInRange(expected.location, result.utf16Range))
        }
    }

    func testCloserOverlappingMatchBeforeCaretWins() throws {
        // Distinct blocks expose which of the two overlapping starts was selected.
        let blocks = ["aXb", "aXba"].enumerated().map { index, text in
            RenderedBlock(index: index, range: NSRange(location: index * 3, length: text.utf16.count),
                          kind: .paragraph, plainTextSnippet: text)
        }
        let rendered = RenderedMarkdownDocument(attributedString: NSAttributedString(string: "aXbaXba"),
                                                blocks: blocks, headings: [], codeBlockRanges: [], blockquoteRanges: [])
        for (offset, index) in [(1, 0), (2, 1)] {
            let target = PassageParagraphJumpTarget(paragraphText: "aXba", fallbackScrollFraction: Double(offset) / 6)
            let result = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
            XCTAssertEqual(result.strategy, .exactInDocument)
            XCTAssertEqual(result.blockIndex, index)
        }
    }

    func testPostEditJumpsRespectOccurrenceLiteralCodeAndBalancedLinks() async throws {
        let root = try makeTempDirectory(prefix: "PassageLiteralJump")
        defer { try? FileManager.default.removeItem(at: root) }
        let repeated = Array(repeating: "Same", count: 100).joined(separator: "\n\n")
        let hidden = String(repeating: "a", count: 3000)
        let cases = [
            ("# X\n\n" + repeated, "Same", "Same"),
            (repeated, "Same", "Same"),
            ("# X\n\nSame\n\n# X\n\nSame\n\n[Z](https://example.org/\(hidden))", "Same", "Same"),
            ("# X\n\nMove file\n\n```\n**Move** `file`\n```", "**Move**", "**Move** `file`"),
            ("# X\n\nMove file\n\n~~~~\n~~~\n\n**Move** `file`\n~~~~", "**Move**", "**Move** `file`"),
            ("# X\n\nSee label)\n\nSee [label](https://example.org/Foo_(bar))", "Foo_", "See label")
        ]
        for (index, entry) in cases.enumerated() {
            let (source, needle, expected) = entry
            let (_, rendered) = try await renderMarkdown(source, in: root, name: "case-\(index).md")
            let offset = (source as NSString).range(of: needle, options: .backwards).location
            let wanted = (rendered.attributedString.string as NSString).range(of: expected, options: .backwards)
            XCTAssertNotEqual(wanted.location, NSNotFound)
            let target = PassageParagraphJumpTarget(sourceText: source, sourceUTF16Offset: offset + 1)
            let result = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
            XCTAssertTrue(NSLocationInRange(wanted.location, result.utf16Range), "Case \(index)")
            XCTAssertEqual(result.strategy, index == 1 ? .exactInDocument : .exactInSection)
        }
        for marker in ["", "!"] {
            XCTAssertEqual(PassageParagraphResolver.stripMarkdownSyntax("See \(marker)[label](a(b(c))d)"), "See label")
            XCTAssertEqual(PassageParagraphResolver.stripMarkdownSyntax("See \(marker)[label](a\\)b)"), "See label")
        }
    }

    func testPostEditJumpToCorrespondingRenderedParagraphDisambiguatesRepeatedSections() async throws {
        let root = try makeTempDirectory(prefix: "PassageParagraphJump")
        defer { try? FileManager.default.removeItem(at: root) }

        let editedMarkdown = """
        # Deployment Runbook

        ## Staging

        Verify health probes before shifting traffic.

        Use **canary** checks with `verify.sh` and [runbook](docs/runbook.md) to validate latency.

        ## Production

        Verify health probes before shifting traffic.

        Use **canary** checks with `verify.sh` and [runbook](docs/runbook.md) to validate latency.
        """
        let (loaded, rendered) = try await renderMarkdown(editedMarkdown, in: root)
        let nsSource = editedMarkdown as NSString

        // Place editor cursor inside the SECOND occurrence under "## Production".
        let productionHeading = nsSource.range(of: "## Production")
        let targetInProd = nsSource.range(
            of: "Use **canary** checks",
            options: [],
            range: NSRange(location: productionHeading.location, length: nsSource.length - productionHeading.location)
        )
        XCTAssertNotEqual(targetInProd.location, NSNotFound)

        let target = PassageParagraphJumpTarget(
            sourceText: editedMarkdown,
            sourceUTF16Offset: targetInProd.location + 8,
            highlightRole: .jumpTarget,
            clearHighlightAfterSeconds: nil
        )

        // Direct resolver verification.
        let resolution = try XCTUnwrap(PassageParagraphResolver.resolve(target: target, in: rendered))
        let renderedNS = rendered.attributedString.string as NSString
        let prodRenderedHeading = renderedNS.range(of: "Production")
        XCTAssertNotEqual(prodRenderedHeading.location, NSNotFound)
        XCTAssertGreaterThan(
            resolution.utf16Range.location,
            prodRenderedHeading.location,
            "Resolver must pick the Production paragraph rather than the identical Staging paragraph."
        )
        let landedText = renderedNS.substring(with: resolution.utf16Range)
        XCTAssertTrue(landedText.contains("Use canary checks with verify.sh and runbook"))

        // Scheduled post-edit jump fires automatically once rendered Markdown transitions from preparing -> ready.
        let controller = PassageSelectionController()
        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            renderedDocument: nil,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            controller: controller
        )
        defer { withExtendedLifetime((coordinator, scrollView)) {} }
        XCTAssertFalse(controller.isReady)

        controller.scheduleJumpToRenderedParagraph(target, expectedRevision: loaded.contentRevision)

        let readyView = makeSelectableReaderView(
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            controller: controller
        )
        coordinator.applyViewUpdate(readyView)

        let completed = await waitUntil(timeout: 3.0) {
            controller.lastNavigationResult != nil
        }
        XCTAssertTrue(completed, "Scheduled post-edit paragraph jump should run once rendered Markdown is ready.")
        XCTAssertEqual(controller.lastNavigationResult?.resolvedRange, resolution.utf16Range)
        XCTAssertEqual(controller.transientHighlight?.utf16Range, resolution.utf16Range)
    }

    // MARK: - Live Isolated HTML WKWebView + WKContentWorld Tests

    func testIsolatedHTMLBridgeSelectionFocusPreservationHighlightsJumpAndScriptBlocking() async throws {
        let workspace = try makeTempDirectory(prefix: "PassageHTMLRealWK")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("RuleStore", isDirectory: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        var longSpacerParagraphs = ""
        for i in 1...25 {
            longSpacerParagraphs += "<p>Benchmark row \(i): steady throughput measurement.</p>\n"
        }

        let report1HTML = """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8">
          <style>
            body { font-family: -apple-system, sans-serif; line-height: 1.6; }
            .secret { display: none; }
          </style>
        </head>
        <body>
          <h1>Benchmark Report</h1>
          <p id="status">Script inactive</p>
          <p id="long-preview">\(String(repeating: "a", count: 239))🚀 after</p>
          <p id="intro">Rollout step <strong>one</strong> with 🚀 emoji and café metrics.</p>
          <p class="secret">HIDDEN_SHOULD_NOT_APPEAR</p>
          <table>
            <tr><th>Metric</th><th>Value</th></tr>
            <tr><td>Latency</td><td>12ms</td></tr>
          </table>
          \(longSpacerParagraphs)
          <p id="target">Final rollback checklist verified.</p>
          <script>
            document.getElementById('status').textContent = 'SCRIPT_EXECUTED';
          </script>
        </body>
        </html>
        """

        let report2HTML = """
        <!doctype html>
        <html>
        <head><meta charset="utf-8"></head>
        <body>
          <h1>Second Report</h1>
          <p id="doc2">Fresh isolated HTML content.</p>
        </body>
        </html>
        """

        let report1URL = try writeUTF8(report1HTML, to: "reports/bench1.html", in: libraryRoot)
        let report2URL = try writeUTF8(report2HTML, to: "reports/bench2.html", in: libraryRoot)
        let report1HashBefore = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: report1URL))

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let config = HTMLIsolation.makeIsolatedWebViewConfiguration()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 680, height: 320), configuration: config)

        let previewController = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-passage-test-rules",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )
        let selectionController = PassageSelectionController()
        let htmlBridge = PassageHTMLWebViewBridge(themeColors: makeThemeSnapshot().colors)

        previewController.attach(webView: webView)
        htmlBridge.attach(
            webView: webView,
            selectionController: selectionController,
            themeColors: makeThemeSnapshot().colors
        )
        previewController.onDocumentNavigationDidFinish = { url, revision in
            htmlBridge.handleDocumentNavigationDidFinish(documentURL: url, contentRevision: revision)
        }
        previewController.onStateChange = { state in
            if case .failed(let failure) = state {
                htmlBridge.handlePreviewFailure(reason: failure.message)
            }
        }

        // Load report 1 and wait for isolated WKContentWorld bridge to become ready.
        htmlBridge.handleDocumentWillLoad(documentURL: report1URL, contentRevision: "rev-1", retryNonce: 0)
        previewController.load(documentURL: report1URL, libraryRootURL: libraryRoot, contentRevision: "rev-1")

        let report1Ready = await waitUntil(timeout: 10.0) {
            selectionController.isReady && selectionController.activeDocumentIdentity?.contentRevision == "rev-1"
        }
        XCTAssertTrue(report1Ready, "Isolated HTML bridge should become ready after navigation finishes.")
        XCTAssertEqual(selectionController.activeSurface, .isolatedHTML)

        // 1. Verify page scripts remained completely blocked.
        let statusText = try await webView.evaluateJavaScript(
            "document.getElementById('status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(statusText, "Script inactive", "Page <script> must not run when JavaScript is off.")
        XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)

        // 2. On-demand visible document text excludes <script>, <style>, and display:none elements.
        let visibleResult = await selectionController.captureVisibleDocumentText()
        guard case .success(let visibleSnap) = visibleResult else {
            return XCTFail("Expected visible text capture success, got \(visibleResult)")
        }
        XCTAssertTrue(visibleSnap.visibleText.contains("Benchmark Report"))
        XCTAssertTrue(visibleSnap.visibleText.contains("Rollout step one with 🚀 emoji and café metrics."))
        XCTAssertTrue(visibleSnap.visibleText.contains("Latency\t12ms"))
        XCTAssertFalse(visibleSnap.visibleText.contains("HIDDEN_SHOULD_NOT_APPEAR"))
        XCTAssertFalse(visibleSnap.visibleText.contains("SCRIPT_EXECUTED"))

        // 3. Create a live DOM selection spanning inline <strong>, emoji 🚀, and accented café.
        func selectParagraph(_ id: String) async throws {
            _ = try await webView.callAsyncJavaScript(
                """
                const intro = document.getElementById(elementID);
                const range = document.createRange();
                range.selectNodeContents(intro);
                const sel = window.getSelection();
                sel.removeAllRanges();
                sel.addRange(range);
                document.dispatchEvent(new Event('selectionchange'));
                document.dispatchEvent(new Event('mouseup'));
                """,
                arguments: ["elementID": id],
                in: nil,
                contentWorld: htmlBridge.contentWorld
            )
        }
        try await selectParagraph("long-preview")
        let previewReady = await waitUntil(timeout: 3.0) {
            selectionController.selectionSummary.previewText == String(repeating: "a", count: 239)
        }
        XCTAssertTrue(previewReady)
        try await selectParagraph("intro")
        let selectionNotified = await waitUntil(timeout: 3.0) {
            selectionController.hasActionableSelection && selectionController.selectionSummary.previewText.contains("Rollout step one")
        }
        XCTAssertTrue(selectionNotified, "Isolated WKContentWorld message handler should deliver lightweight selection state.")
        XCTAssertNil(
            selectionController.selectionSummary.utf16Range,
            "HTML selectionchange must stay lightweight without computing full-doc UTF-16 ranges on every drag tick."
        )
        XCTAssertTrue(selectionController.selectionSummary.previewText.contains("Rollout step one"))

        // On-demand snapshot computes exact UTF-16 NSRange matching visibleText.
        let snapResult = await selectionController.capturePassageSnapshot()
        guard case .success(let snap) = snapResult else {
            return XCTFail("Expected HTML snapshot success, got \(snapResult)")
        }
        let expectedIntro = "Rollout step one with 🚀 emoji and café metrics."
        let selectedRange = try XCTUnwrap(snap.selectionRange)
        XCTAssertEqual(snap.selectedText, expectedIntro)
        XCTAssertEqual((snap.visibleText as NSString).substring(with: selectedRange), expectedIntro)
        XCTAssertEqual(snap.selectionSource, .live)

        // 4. Simulate SwiftUI control taking focus (document.hasFocus() is false in headless WKWebView)
        //    and DOM selection collapsing -> preserved Range must still resolve on demand!
        _ = try await webView.callAsyncJavaScript(
            """
            window.getSelection().removeAllRanges();
            document.dispatchEvent(new Event('selectionchange'));
            document.dispatchEvent(new Event('mouseup'));
            """,
            arguments: [:],
            in: nil,
            contentWorld: htmlBridge.contentWorld
        )

        let preservedNotified = await waitUntil(timeout: 3.0) {
            selectionController.selectionSummary.source == .preservedAcrossFocusLoss
        }
        XCTAssertTrue(preservedNotified, "Blur/focus-loss must preserve the last non-empty HTML DOM selection.")
        XCTAssertTrue(selectionController.hasActionableSelection)

        let preservedSnapResult = await selectionController.capturePassageSnapshot()
        guard case .success(let preservedSnap) = preservedSnapResult else {
            return XCTFail("Expected preserved snapshot success, got \(preservedSnapResult)")
        }
        XCTAssertEqual(preservedSnap.selectionRange, selectedRange)
        XCTAssertEqual(preservedSnap.selectedText, expectedIntro)
        XCTAssertEqual(preservedSnap.selectionSource, .preservedAcrossFocusLoss)

        // 5. Apply non-mutating highlights and jump to distant target paragraph.
        let nsVisible1 = visibleSnap.visibleText as NSString
        let targetRange = nsVisible1.range(of: "Final rollback checklist verified.")
        XCTAssertNotEqual(targetRange.location, NSNotFound)

        let valid = PassageHighlight(id: "intro", utf16Range: selectedRange, role: .privateNote)
        let missing = PassageHighlight(id: "missing", utf16Range: NSRange(location: nsVisible1.length + 10, length: 3), role: .jumpTarget)
        for marks in [[valid, missing], [missing, valid]] {
            let result = try await selectionController.setHighlights(marks).get()
            XCTAssertEqual(result.appliedCount, 1)
            XCTAssertEqual(result.skippedOutOfBoundsCount, 1)
            XCTAssertEqual(result.lastHighlightApplied, marks.last == valid)
        }

        let hlResult = await selectionController.setHighlights([
            PassageHighlight(id: "html-note", utf16Range: selectedRange, role: .privateNote, isEmphasized: false),
            PassageHighlight(id: "html-comment", utf16Range: targetRange, role: .sharedComment, isEmphasized: true)
        ])
        guard case .success(let appliedHL) = hlResult else {
            return XCTFail("Expected HTML highlights success, got \(hlResult)")
        }
        XCTAssertEqual(appliedHL.appliedCount, 2)
        XCTAssertEqual(appliedHL.skippedOutOfBoundsCount, 0)
        XCTAssertTrue(appliedHL.mode == .cssCustomHighlight || appliedHL.mode == .overlayRects)

        let jumpResult = await selectionController.highlightAndJump(to: targetRange, role: .jumpTarget, emphasize: true)
        guard case .success(let nav) = jumpResult else {
            return XCTFail("Expected HTML jump success, got \(jumpResult)")
        }
        XCTAssertTrue(nav.didScroll)
        XCTAssertEqual(nav.resolvedRange, targetRange)

        // Visible text and source file bytes must be 100% unmutated after highlighting & jumping.
        let afterVisible = await selectionController.captureVisibleDocumentText()
        guard case .success(let visibleAfterHL) = afterVisible else {
            return XCTFail("Expected post-highlight visible text capture, got \(afterVisible)")
        }
        XCTAssertEqual(visibleAfterHL.visibleText, visibleSnap.visibleText, "Highlights must never mutate visible text.")
        XCTAssertEqual(
            DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: report1URL)),
            report1HashBefore,
            "HTML file on disk must never be mutated."
        )

        // 6. Document replacement resets generation, clears selection & highlights, and loads report 2.
        let gen1 = selectionController.documentGeneration
        htmlBridge.handleDocumentWillLoad(documentURL: report2URL, contentRevision: "rev-2", retryNonce: 0)
        previewController.load(documentURL: report2URL, libraryRootURL: libraryRoot, contentRevision: "rev-2")

        XCTAssertGreaterThan(selectionController.documentGeneration, gen1)
        XCTAssertFalse(selectionController.hasActionableSelection)
        XCTAssertTrue(selectionController.activeHighlights.isEmpty)

        let report2Ready = await waitUntil(timeout: 10.0) {
            selectionController.isReady && selectionController.activeDocumentIdentity?.contentRevision == "rev-2"
        }
        XCTAssertTrue(report2Ready)

        let visible2Result = await selectionController.captureVisibleDocumentText()
        guard case .success(let visible2) = visible2Result else {
            return XCTFail("Expected report 2 visible text, got \(visible2Result)")
        }
        XCTAssertTrue(visible2.visibleText.contains("Fresh isolated HTML content."))
        XCTAssertFalse(visible2.visibleText.contains("Benchmark Report"))

        // 7. Markdown-only paragraph jump reports clear unsupported failure on HTML surface.
        let unsupportedJump = await selectionController.jumpToRenderedParagraph(
            PassageParagraphJumpTarget(paragraphText: "Fresh isolated HTML content.")
        )
        guard case .failure(.unsupportedInCurrentSurface(_, .isolatedHTML)) = unsupportedJump else {
            return XCTFail("Expected unsupportedInCurrentSurface on isolatedHTML, got \(unsupportedJump)")
        }

        htmlBridge.invalidate()
        previewController.invalidate()
    }

    // MARK: - Failure States, Fail-Closed HTML & Late Callback Rejection

    func testFailClosedHTMLPreviewPropagatesUsefulFailureState() async throws {
        let workspace = try makeTempDirectory(prefix: "PassageHTMLFailClosed")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let reportURL = try writeUTF8("<html><body><p>Private Report</p></body></html>", to: "report.html", in: libraryRoot)

        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 400),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let previewController = IsolatedHTMLPreviewController(
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { nil })
        )
        let selectionController = PassageSelectionController()
        let htmlBridge = PassageHTMLWebViewBridge(themeColors: makeThemeSnapshot().colors)

        previewController.attach(webView: webView)
        htmlBridge.attach(
            webView: webView,
            selectionController: selectionController,
            themeColors: makeThemeSnapshot().colors
        )
        previewController.onStateChange = { state in
            if case .failed(let failure) = state {
                htmlBridge.handlePreviewFailure(reason: failure.message)
            }
        }

        htmlBridge.handleDocumentWillLoad(documentURL: reportURL, contentRevision: "rev-fail", retryNonce: 0)
        previewController.load(documentURL: reportURL, libraryRootURL: libraryRoot, contentRevision: "rev-fail")

        XCTAssertFalse(selectionController.isReady)
        guard case .failed(.surfaceNotReady(.isolatedHTML, let reason)) = selectionController.status else {
            return XCTFail("Expected .failed(.surfaceNotReady(.isolatedHTML, ...)), got \(selectionController.status)")
        }
        XCTAssertTrue(reason.contains("content rule store"))

        let captureResult = await selectionController.capturePassageSnapshot()
        guard case .failure(.surfaceNotReady(.isolatedHTML, _)) = captureResult else {
            return XCTFail("Expected surfaceNotReady failure, got \(captureResult)")
        }

        htmlBridge.invalidate()
        previewController.invalidate()
    }

    func testLateAsyncCallbacksRejectedAfterDocumentReplacementAndMalformedPayloadHandled() async {
        let controller = PassageSelectionController()
        let adapter = DelayedMockSurfaceAdapter()
        let doc1 = PassageDocumentIdentity(surface: .isolatedHTML, contentRevision: "rev-1", contentToken: "doc-1")
        let doc2 = PassageDocumentIdentity(surface: .isolatedHTML, contentRevision: "rev-2", contentToken: "doc-2")

        let gen1 = controller.attachAdapter(adapter, identity: doc1, isReady: true)

        // Start an async capture for doc1 that will suspend until we manually resume it.
        let inFlightTask = Task { @MainActor in
            await controller.capturePassageSnapshot()
        }

        let received = await waitUntil(timeout: 2.0) { adapter.pendingSnapshotContinuation != nil }
        XCTAssertTrue(received)

        // Replace document BEFORE the in-flight callback resolves.
        let gen2 = controller.beginDocumentReplacement(from: adapter, identity: doc2)
        controller.adapterDidBecomeReady(adapter, generation: gen2, identity: doc2)
        XCTAssertGreaterThan(gen2, gen1)

        // Stale selection update from gen1 must be silently ignored.
        controller.adapterDidUpdateSelection(
            adapter,
            generation: gen1,
            utf16Range: NSRange(location: 0, length: 5),
            previewText: "Stale",
            source: .live
        )
        XCTAssertFalse(controller.hasActionableSelection)

        // Now resolve the delayed doc1 capture callback -> must be rejected as stale!
        let staleSnap = PassageDocumentSnapshot(
            surface: .isolatedHTML,
            documentGeneration: gen1,
            contentRevision: "rev-1",
            visibleText: "Old doc text",
            selectionRange: NSRange(location: 0, length: 3),
            selectedText: "Old",
            selectionSource: .live
        )
        adapter.resumePendingSnapshot(with: .success(staleSnap))

        let outcome = await inFlightTask.value
        guard case .failure(.staleDocumentGeneration(let expected, let current)) = outcome else {
            return XCTFail("Expected staleDocumentGeneration rejection, got \(outcome)")
        }
        XCTAssertEqual(expected, gen1)
        XCTAssertEqual(current, gen2)
        XCTAssertNil(controller.lastFailure, "Rejected stale callbacks must not pollute the newer document's failure state.")

        // Also test PassageHTMLWebViewBridge malformed payload handling via injected ScriptRunner.
        let failingBridge = PassageHTMLWebViewBridge(
            themeColors: makeThemeSnapshot().colors,
            scriptRunner: { script, _, _ in
                if script.contains("activate(") {
                    return ["ok": true]
                }
                return "unexpected-non-dictionary-payload"
            }
        )
        let webView = WKWebView(frame: .zero, configuration: HTMLIsolation.makeIsolatedWebViewConfiguration())
        let failureController = PassageSelectionController()
        failingBridge.attach(
            webView: webView,
            selectionController: failureController,
            themeColors: makeThemeSnapshot().colors
        )
        let fakeURL = URL(fileURLWithPath: "/tmp/synthetic-report.html")
        failingBridge.handleDocumentWillLoad(documentURL: fakeURL, contentRevision: "rev-bad", retryNonce: 0)
        failingBridge.handleDocumentNavigationDidFinish(documentURL: fakeURL, contentRevision: "rev-bad")

        let ready = await waitUntil(timeout: 2.0) { failureController.isReady }
        XCTAssertTrue(ready)

        let badPayloadResult = await failureController.capturePassageSnapshot()
        guard case .failure(.invalidBridgePayload) = badPayloadResult else {
            return XCTFail("Expected invalidBridgePayload failure, got \(badPayloadResult)")
        }
        XCTAssertNotNil(failureController.lastFailure)
        XCTAssertFalse(failureController.lastFailure?.userFacingMessage.isEmpty ?? true)

        failingBridge.invalidate()
    }

    func testDirectControllerOperationsCoverCoreWorkflow() async throws {
        let root = try makeTempDirectory(prefix: "PassageDirectOps")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = "# Title\n\nTarget paragraph for direct controller operations.\n"
        let (loaded, rendered) = try await renderMarkdown(markdown, in: root)
        let controller = PassageSelectionController()
        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            controller: controller
        )
        defer { withExtendedLifetime((coordinator, scrollView)) {} }
        let textView = try XCTUnwrap(coordinator.textView)
        let nsText = rendered.attributedString.string as NSString
        let targetRange = nsText.range(of: "Target paragraph")

        textView.setSelectedRange(targetRange)

        let captureRes = await controller.capturePassageSnapshot()
        guard case .success(let snap) = captureRes else {
            return XCTFail("Expected snapshot result, got \(captureRes)")
        }
        XCTAssertEqual(snap.selectedText, "Target paragraph")

        let visibleRes = await controller.captureVisibleDocumentText()
        guard case .success(let vis) = visibleRes else {
            return XCTFail("Expected visibleText result, got \(visibleRes)")
        }
        XCTAssertEqual(vis.visibleText, rendered.attributedString.string)

        let hlRes = await controller.setHighlights([
            PassageHighlight(id: "direct-hl", utf16Range: targetRange, role: .privateNote)
        ])
        guard case .success(let hl) = hlRes else {
            return XCTFail("Expected highlights result, got \(hlRes)")
        }
        XCTAssertEqual(hl.appliedCount, 1)

        await controller.clearSelection()
        XCTAssertFalse(controller.hasActionableSelection)

        let clearHLRes = await controller.setHighlights([])
        guard case .success(let cleared) = clearHLRes else {
            return XCTFail("Expected cleared highlights result, got \(clearHLRes)")
        }
        XCTAssertEqual(cleared.appliedCount, 0)
    }

    // MARK: - Regression Tests: Identity, Reflow, Detach, Focus & Async Reconciliation

    func testSameByteDocumentSwitchClearsHighlightsAndSelectionWhileThemeReflowPreserves() async throws {
        let root = try makeTempDirectory(prefix: "PassageSameBytesSwitch")
        defer { try? FileManager.default.removeItem(at: root) }

        let identicalMarkdown = """
        # Shared Content

        Private rollout note target paragraph with exact matching bytes.
        """
        _ = try writeUTF8(identicalMarkdown, to: "a.md", in: root)
        _ = try writeUTF8(identicalMarkdown, to: "b.md", in: root)

        let library = LibraryRecord(displayName: "SameBytesLib", rootPath: root.path)
        let docIDA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docIDB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let loadedA = try DocumentLoader.load(documentID: docIDA, in: library)
        let loadedB = try DocumentLoader.load(documentID: docIDB, in: library)
        XCTAssertEqual(loadedA.contentRevision, loadedB.contentRevision)

        let lightTheme = AppearancePreferences.default.snapshot(for: .light)
        let darkTheme = AppearancePreferences.default.snapshot(for: .dark)
        let renderedALight = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loadedA.parsedDocument),
            outline: loadedA.outline,
            snapshot: lightTheme,
            contentWidth: 680
        )
        let renderedADark = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loadedA.parsedDocument),
            outline: loadedA.outline,
            snapshot: darkTheme,
            contentWidth: 680
        )
        let renderedB = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loadedB.parsedDocument),
            outline: loadedB.outline,
            snapshot: darkTheme,
            contentWidth: 680
        )

        let controller = PassageSelectionController()
        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            renderedDocument: renderedALight,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            themeSnapshot: lightTheme,
            controller: controller
        )
        defer { withExtendedLifetime((coordinator, scrollView)) {} }
        let textView = try XCTUnwrap(coordinator.textView)
        let layoutManager = try XCTUnwrap(coordinator.layoutManager)
        XCTAssertEqual(
            controller.activeDocumentIdentity?.documentURL,
            loadedA.fileURL.standardizedFileURL
        )

        let nsText = renderedALight.attributedString.string as NSString
        let targetRange = nsText.range(of: "Private rollout note target")
        XCTAssertNotEqual(targetRange.location, NSNotFound)

        _ = await controller.setHighlights([
            PassageHighlight(id: "private-a", utf16Range: targetRange, role: .privateNote, isEmphasized: true)
        ])
        textView.setSelectedRange(targetRange)
        let genOnA = controller.documentGeneration
        XCTAssertTrue(controller.hasActionableSelection)
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: targetRange.location, effectiveRange: nil)
        )

        // 1. Theme reflow on the exact same document preserves generation, highlights, and selection.
        let reflowedViewA = makeSelectableReaderView(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            renderedDocument: renderedADark,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            themeSnapshot: darkTheme,
            controller: controller
        )
        coordinator.applyViewUpdate(reflowedViewA)

        XCTAssertEqual(controller.documentGeneration, genOnA, "Theme reflow on a.md must preserve generation.")
        XCTAssertEqual(controller.persistentHighlights.count, 1, "Theme reflow on a.md must preserve highlights.")
        XCTAssertTrue(controller.hasActionableSelection, "Theme reflow on a.md must preserve selection.")
        XCTAssertEqual(textView.selectedRange(), targetRange)
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: targetRange.location, effectiveRange: nil),
            "Theme reflow must repaint existing passage highlights."
        )

        // 2. Switching to b.md with identical bytes clears private highlights, selection, and updates identity.
        let viewB = makeSelectableReaderView(
            documentID: loadedB.id,
            documentURL: loadedB.fileURL,
            renderedDocument: renderedB,
            sourceText: loadedB.sourceText,
            sourceRevision: loadedB.contentRevision,
            themeSnapshot: darkTheme,
            controller: controller
        )
        coordinator.applyViewUpdate(viewB)

        XCTAssertGreaterThan(controller.documentGeneration, genOnA)
        XCTAssertEqual(
            controller.activeDocumentIdentity?.documentURL,
            loadedB.fileURL.standardizedFileURL
        )
        XCTAssertTrue(controller.activeHighlights.isEmpty)
        XCTAssertFalse(controller.hasActionableSelection)
        XCTAssertEqual(textView.selectedRange().length, 0)
        XCTAssertNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: targetRange.location, effectiveRange: nil),
            "Switching from a.md to same-byte b.md must clear old private highlight attributes."
        )

        // 3. Same-byte switch in source mode also clears highlights while source-mode theme reflow preserves.
        let sourceViewA = makeSelectableReaderView(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            renderedDocument: nil,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            isSourceMode: true,
            themeSnapshot: lightTheme,
            controller: controller
        )
        coordinator.applyViewUpdate(sourceViewA)
        let sourceRange = (loadedA.sourceText as NSString).range(of: "Private rollout note target")
        XCTAssertNotEqual(sourceRange.location, NSNotFound)
        _ = await controller.setHighlights([
            PassageHighlight(id: "private-src", utf16Range: sourceRange, role: .privateNote)
        ])
        textView.setSelectedRange(sourceRange)
        let genSourceA = controller.documentGeneration

        let sourceReflowA = makeSelectableReaderView(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            renderedDocument: nil,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            isSourceMode: true,
            themeSnapshot: darkTheme,
            controller: controller
        )
        coordinator.applyViewUpdate(sourceReflowA)
        XCTAssertEqual(controller.documentGeneration, genSourceA)
        XCTAssertEqual(controller.persistentHighlights.count, 1)
        XCTAssertTrue(controller.hasActionableSelection)

        let sourceViewB = makeSelectableReaderView(
            documentID: loadedB.id,
            documentURL: loadedB.fileURL,
            renderedDocument: nil,
            sourceText: loadedB.sourceText,
            sourceRevision: loadedB.contentRevision,
            isSourceMode: true,
            themeSnapshot: darkTheme,
            controller: controller
        )
        coordinator.applyViewUpdate(sourceViewB)
        XCTAssertGreaterThan(controller.documentGeneration, genSourceA)
        XCTAssertTrue(controller.activeHighlights.isEmpty)
        XCTAssertFalse(controller.hasActionableSelection)
        XCTAssertNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: sourceRange.location, effectiveRange: nil)
        )
    }

    func testPendingParagraphJumpEnforcesDocumentURLMatching() async throws {
        let root = try makeTempDirectory(prefix: "PassagePendingJumpMatch")
        defer { try? FileManager.default.removeItem(at: root) }

        let identicalMarkdown = """
        # Plan

        ## Rollback

        Verify canary telemetry before promoting traffic.
        """
        _ = try writeUTF8(identicalMarkdown, to: "a.md", in: root)
        _ = try writeUTF8(identicalMarkdown, to: "b.md", in: root)

        let library = LibraryRecord(displayName: "JumpMatchLib", rootPath: root.path)
        let loadedA = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "a.md"),
            in: library
        )
        let loadedB = try DocumentLoader.load(
            documentID: DocumentID(libraryID: library.id, relativePath: "b.md"),
            in: library
        )
        XCTAssertEqual(loadedA.contentRevision, loadedB.contentRevision)
        let renderedA = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loadedA.parsedDocument),
            outline: loadedA.outline,
            snapshot: makeThemeSnapshot(),
            contentWidth: 680
        )
        let renderedB = await MarkdownDocumentRenderer.render(
            document: try XCTUnwrap(loadedB.parsedDocument),
            outline: loadedB.outline,
            snapshot: makeThemeSnapshot(),
            contentWidth: 680
        )

        let targetOffset = (identicalMarkdown as NSString).range(of: "Verify canary telemetry").location
        let target = PassageParagraphJumpTarget(
            sourceText: identicalMarkdown,
            sourceUTF16Offset: targetOffset,
            highlightRole: .jumpTarget,
            clearHighlightAfterSeconds: nil
        )
        let renderedANS = renderedA.attributedString.string as NSString

        // 1. Scheduled jump for a.md must NOT fire on same-byte b.md and must be cancelled.
        let controller = PassageSelectionController()
        controller.scheduleJumpToRenderedParagraph(
            target,
            expectedRevision: loadedA.contentRevision,
            expectedDocumentURL: loadedA.fileURL
        )

        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            documentID: loadedB.id,
            documentURL: loadedB.fileURL,
            renderedDocument: renderedB,
            sourceText: loadedB.sourceText,
            sourceRevision: loadedB.contentRevision,
            controller: controller
        )
        defer { withExtendedLifetime((coordinator, scrollView)) {} }
        XCTAssertEqual(coordinator.currentDocumentIdentity?.documentURL, loadedB.fileURL.standardizedFileURL)
        await flushMainActorTasks()
        XCTAssertNil(controller.lastNavigationResult, "Jump scoped to a.md must not fire on same-byte b.md.")

        // Even if a.md is later opened, the cancelled jump must not unexpectedly fire.
        let viewA = makeSelectableReaderView(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            renderedDocument: renderedA,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            controller: controller
        )
        coordinator.applyViewUpdate(viewA)
        XCTAssertEqual(coordinator.currentDocumentIdentity?.documentURL, loadedA.fileURL.standardizedFileURL)
        await flushMainActorTasks()
        XCTAssertNil(controller.lastNavigationResult)

        // 2. Jump scoped to BOTH revision and URL must NOT fire or be consumed on a URL-less
        //    intermediate frame even when revision matches, and must fire once the matching view attaches.
        let revAndURLController = PassageSelectionController()
        revAndURLController.scheduleJumpToRenderedParagraph(
            target,
            expectedRevision: loadedA.contentRevision,
            expectedDocumentURL: loadedA.fileURL
        )

        let (_, intermediateCoordinator, intermediateScrollView) = makeSelectableReaderHarness(
            documentID: nil,
            documentURL: nil,
            renderedDocument: renderedA,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            controller: revAndURLController
        )
        defer { withExtendedLifetime((intermediateCoordinator, intermediateScrollView)) {} }
        XCTAssertTrue(revAndURLController.isReady)
        XCTAssertEqual(revAndURLController.activeDocumentIdentity?.contentRevision, loadedA.contentRevision)
        XCTAssertNil(revAndURLController.activeDocumentIdentity?.documentURL)
        await flushMainActorTasks()
        XCTAssertNil(
            revAndURLController.lastNavigationResult,
            "URL-scoped jump must not fire or be consumed on a URL-less adapter even when revision matches."
        )

        intermediateCoordinator.detachFromPassageController()
        let (_, productionCoordinator, productionScrollView) = makeSelectableReaderHarness(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            renderedDocument: renderedA,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            controller: revAndURLController
        )
        defer { withExtendedLifetime((productionCoordinator, productionScrollView)) {} }
        let didFireOnProduction = await waitUntil(timeout: 2.0) { revAndURLController.lastNavigationResult != nil }
        XCTAssertTrue(didFireOnProduction)
        XCTAssertEqual(productionCoordinator.currentDocumentIdentity?.documentURL, loadedA.fileURL.standardizedFileURL)
        let productionNav = try XCTUnwrap(revAndURLController.lastNavigationResult)
        XCTAssertTrue(renderedANS.substring(with: productionNav.resolvedRange).contains("Verify canary telemetry"))

        // 3. URL-only pending jump must not fire on an adapter with documentURL == nil, then fires on matching URL.
        let urlOnlyController = PassageSelectionController()
        urlOnlyController.scheduleJumpToRenderedParagraph(
            target,
            expectedRevision: nil,
            expectedDocumentURL: loadedA.fileURL
        )

        let (_, urlOnlyCoordinator, urlOnlyScrollView) = makeSelectableReaderHarness(
            documentID: nil,
            documentURL: nil,
            renderedDocument: renderedA,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            controller: urlOnlyController
        )
        defer { withExtendedLifetime((urlOnlyCoordinator, urlOnlyScrollView)) {} }
        XCTAssertTrue(urlOnlyController.isReady)
        XCTAssertNil(urlOnlyCoordinator.currentDocumentIdentity?.documentURL)
        await flushMainActorTasks()
        XCTAssertNil(urlOnlyController.lastNavigationResult, "URL-scoped jump must not fire when adapter has no URL.")

        let matchingViewA = makeSelectableReaderView(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            renderedDocument: renderedA,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            controller: urlOnlyController
        )
        urlOnlyCoordinator.applyViewUpdate(matchingViewA)
        let didFire = await waitUntil(timeout: 2.0) { urlOnlyController.lastNavigationResult != nil }
        XCTAssertTrue(didFire)
        XCTAssertEqual(urlOnlyCoordinator.currentDocumentIdentity?.documentURL, loadedA.fileURL.standardizedFileURL)
        let urlOnlyNav = try XCTUnwrap(urlOnlyController.lastNavigationResult)
        XCTAssertTrue(renderedANS.substring(with: urlOnlyNav.resolvedRange).contains("Verify canary telemetry"))
    }

    func testDetachReappliesTemporaryHighlightsAndRetainsFind() async throws {
        let root = try makeTempDirectory(prefix: "PassageDetachFind")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = """
        # Detach Test

        Private highlighted passage sits near a searchable telemetry keyword.
        """
        let (loaded, rendered) = try await renderMarkdown(markdown, in: root)
        let nsText = rendered.attributedString.string as NSString
        let passageRange = nsText.range(of: "Private highlighted passage")
        let findRange = nsText.range(of: "telemetry keyword")
        XCTAssertNotEqual(passageRange.location, NSNotFound)
        XCTAssertNotEqual(findRange.location, NSNotFound)

        let controller = PassageSelectionController()
        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            findMatches: [findRange],
            findRevision: 1,
            controller: controller
        )
        defer { withExtendedLifetime((coordinator, scrollView)) {} }
        let layoutManager = try XCTUnwrap(coordinator.layoutManager)

        _ = await controller.setHighlights([
            PassageHighlight(id: "note-detach", utf16Range: passageRange, role: .privateNote)
        ])
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: passageRange.location, effectiveRange: nil)
        )
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: passageRange.location, effectiveRange: nil)
        )
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: findRange.location, effectiveRange: nil)
        )

        // Detaching via controller nil update clears passage highlight attributes while retaining Find.
        let detachedView = makeSelectableReaderView(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            findMatches: [findRange],
            findRevision: 1,
            controller: nil
        )
        coordinator.applyViewUpdate(detachedView)

        XCTAssertNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: passageRange.location, effectiveRange: nil),
            "Detaching controller must clear passage highlight background."
        )
        XCTAssertNil(
            layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: passageRange.location, effectiveRange: nil),
            "Detaching controller must clear passage highlight underline."
        )
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: findRange.location, effectiveRange: nil),
            "Detaching controller must retain active Find highlights."
        )

        // Re-attach, apply highlight again, and test explicit detachFromPassageController().
        let reattachedView = makeSelectableReaderView(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            findMatches: [findRange],
            findRevision: 1,
            controller: controller
        )
        coordinator.applyViewUpdate(reattachedView)
        _ = await controller.setHighlights([
            PassageHighlight(id: "note-detach-2", utf16Range: passageRange, role: .sharedComment)
        ])
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: passageRange.location, effectiveRange: nil)
        )

        coordinator.detachFromPassageController()

        XCTAssertNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: passageRange.location, effectiveRange: nil)
        )
        XCTAssertNotNil(
            layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: findRange.location, effectiveRange: nil)
        )
    }

    func testPreservedSelectionClearsWhenFirstResponderWithEmptySelectionWhilePreservingFocusLoss() async throws {
        let root = try makeTempDirectory(prefix: "PassageFirstResponderEmpty")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = "# Focus\n\nSelectable inspector paragraph for focus restoration testing.\n"
        let (loaded, rendered) = try await renderMarkdown(markdown, in: root)
        let controller = PassageSelectionController()
        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            controller: controller
        )
        let textView = try XCTUnwrap(coordinator.textView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 420))
        scrollView.frame = NSRect(x: 0, y: 40, width: 760, height: 380)
        let inspectorField = NSTextField(frame: NSRect(x: 10, y: 8, width: 300, height: 24))
        container.addSubview(scrollView)
        container.addSubview(inspectorField)
        window.contentView = container
        XCTAssertTrue(window.makeFirstResponder(textView))

        let nsVisible = rendered.attributedString.string as NSString
        let targetRange = nsVisible.range(of: "Selectable inspector paragraph")
        XCTAssertNotEqual(targetRange.location, NSNotFound)

        textView.setSelectedRange(targetRange)
        XCTAssertEqual(controller.selectionSummary.source, .live)

        // Move focus to inspector field and collapse live selection while unfocused: preserved selection survives.
        XCTAssertTrue(window.makeFirstResponder(inspectorField))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(controller.hasActionableSelection)
        XCTAssertEqual(controller.selectionSummary.source, .preservedAcrossFocusLoss)

        let unfocusedSnap = await controller.capturePassageSnapshot()
        guard case .success(let preservedSnap) = unfocusedSnap else {
            return XCTFail("Expected preserved snapshot while unfocused, got \(unfocusedSnap)")
        }
        XCTAssertEqual(preservedSnap.selectionRange, targetRange)
        XCTAssertEqual(preservedSnap.selectionSource, .preservedAcrossFocusLoss)

        // Return first responder to textView while selection is empty: preserved selection must clear immediately.
        XCTAssertTrue(window.makeFirstResponder(textView))
        XCTAssertFalse(controller.hasActionableSelection)
        XCTAssertEqual(controller.selectionSummary.source, .none)

        let refocusedSnap = await controller.capturePassageSnapshot()
        guard case .success(let emptySnap) = refocusedSnap else {
            return XCTFail("Expected empty snapshot after refocus, got \(refocusedSnap)")
        }
        XCTAssertNil(emptySnap.selectionRange)
        XCTAssertEqual(emptySnap.selectionSource, .none)
        _ = (coordinator, window)
    }

    func testFailedOutOfRangeHighlightAndJumpAndStaleAsyncHighlightReconciliation() async throws {
        let root = try makeTempDirectory(prefix: "PassageOutOfRangeAndAsync")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = "# Bounds\n\nShort document body.\n"
        let (loaded, rendered) = try await renderMarkdown(markdown, in: root)
        let nsText = rendered.attributedString.string as NSString
        let validRange = nsText.range(of: "Short document")

        let controller = PassageSelectionController()
        let (_, coordinator, scrollView) = makeSelectableReaderHarness(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            controller: controller
        )
        defer { withExtendedLifetime((coordinator, scrollView)) {} }

        let persistent = PassageHighlight(id: "keep", utf16Range: validRange, role: .privateNote)
        _ = await controller.setHighlights([persistent])

        // 1. Out-of-range highlightAndJump must fail without leaving a transient highlight active.
        let oobRange = NSRange(location: nsText.length + 250, length: 12)
        let oobOutcome = await controller.highlightAndJump(to: oobRange, role: .jumpTarget, emphasize: true)
        guard case .failure(.rangeOutOfBounds) = oobOutcome else {
            return XCTFail("Expected rangeOutOfBounds failure, got \(oobOutcome)")
        }
        XCTAssertNil(controller.transientHighlight, "Failed out-of-range highlightAndJump must not leave transient active.")
        XCTAssertEqual(controller.activeHighlights, [persistent])
        XCTAssertEqual(coordinator.currentDocumentIdentity?.documentURL, loaded.fileURL.standardizedFileURL)

        // 2. Stale async setHighlights completion on the same generation reconciles the surface back to authoritative state.
        let mockController = PassageSelectionController()
        let mockAdapter = DelayedMockSurfaceAdapter()
        let docIdentity = PassageDocumentIdentity(
            surface: .isolatedHTML,
            documentURL: loaded.fileURL,
            contentRevision: loaded.contentRevision,
            contentToken: "mock-reconcile"
        )
        let gen = mockController.attachAdapter(mockAdapter, identity: docIdentity, isReady: true)

        let hlA = PassageHighlight(id: "hl-a", utf16Range: NSRange(location: 0, length: 4), role: .privateNote)
        let hlB = PassageHighlight(id: "hl-b", utf16Range: NSRange(location: 5, length: 5), role: .sharedComment)

        mockAdapter.suspendNextApplyHighlights = true
        let staleApplyTask = Task { @MainActor in
            await mockController.setHighlights([hlA])
        }
        let suspendedFirst = await waitUntil(timeout: 2.0) { !mockAdapter.pendingHighlightRequests.isEmpty }
        XCTAssertTrue(suspendedFirst)

        // Newer highlight write completes immediately while the older one is still in flight.
        let newerResult = await mockController.setHighlights([hlB])
        guard case .success(let newerApplied) = newerResult else {
            return XCTFail("Expected newer setHighlights success, got \(newerResult)")
        }
        XCTAssertEqual(newerApplied.appliedCount, 1)
        XCTAssertEqual(mockAdapter.lastAppliedHighlights, [hlB])

        // Older apply now finishes out of order (overwriting mockAdapter with [hlA]): controller must reconcile to [hlB].
        mockAdapter.resumeNextPendingHighlight(generation: gen)
        let staleOutcome = await staleApplyTask.value
        guard case .failure(.staleDocumentGeneration) = staleOutcome else {
            return XCTFail("Expected superseded highlight write to return staleDocumentGeneration, got \(staleOutcome)")
        }
        XCTAssertNil(mockController.lastFailure, "Superseded async highlight must not pollute lastFailure.")
        XCTAssertEqual(mockController.persistentHighlights, [hlB])
        XCTAssertEqual(mockAdapter.lastAppliedHighlights, [hlB], "Surface must be reconciled to authoritative [hlB].")

        // 3. Stale transient highlight write during highlightAndJump superseded by setHighlights([]) reconciles to [].
        mockAdapter.suspendNextApplyHighlights = true
        let jumpTask = Task { @MainActor in
            await mockController.highlightAndJump(
                to: NSRange(location: 0, length: 4),
                role: .jumpTarget,
                emphasize: true
            )
        }
        let suspendedTransient = await waitUntil(timeout: 2.0) { !mockAdapter.pendingHighlightRequests.isEmpty }
        XCTAssertTrue(suspendedTransient)

        let clearRes = await mockController.setHighlights([])
        guard case .success = clearRes else {
            return XCTFail("Expected setHighlights([]) success, got \(clearRes)")
        }
        XCTAssertTrue(mockController.activeHighlights.isEmpty)

        mockAdapter.resumeNextPendingHighlight(generation: gen)
        let staleJumpOutcome = await jumpTask.value
        guard case .failure(.staleDocumentGeneration) = staleJumpOutcome else {
            return XCTFail("Expected superseded highlightAndJump to return staleDocumentGeneration, got \(staleJumpOutcome)")
        }
        XCTAssertNil(mockController.transientHighlight)
        XCTAssertTrue(mockController.activeHighlights.isEmpty)
        XCTAssertTrue(mockAdapter.lastAppliedHighlights.isEmpty, "Surface must reconcile back to cleared highlights.")
    }

    func testParagraphResolverHandlesFencedHeadingsBlankLinesAndSourceCaretWithoutFullSplit() async throws {
        let root = try makeTempDirectory(prefix: "PassageResolverTrim")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = """
        # Runbook

        ```markdown
        ## Rollback
        Fake fenced heading should not affect heading occurrence index.
        ```

        ## Rollback

        Shared checklist text for both sections.

        ## Rollback

        Shared checklist text for both sections.
        """
        let (_, rendered) = try await renderMarkdown(markdown, in: root)
        let nsSource = markdown as NSString
        let renderedNS = rendered.attributedString.string as NSString

        // Locate the SECOND real "## Rollback" (ignoring the fenced fake one).
        let firstRealHeading = nsSource.range(
            of: "## Rollback",
            options: [],
            range: NSRange(
                location: nsSource.range(of: "```\n\n").location,
                length: nsSource.length - nsSource.range(of: "```\n\n").location
            )
        )
        let secondRealHeading = nsSource.range(
            of: "## Rollback",
            options: [],
            range: NSRange(
                location: NSMaxRange(firstRealHeading),
                length: nsSource.length - NSMaxRange(firstRealHeading)
            )
        )
        XCTAssertNotEqual(secondRealHeading.location, NSNotFound)

        let rollbackHeadings = rendered.headings.filter { $0.outline.title == "Rollback" }
        XCTAssertEqual(rollbackHeadings.count, 2)

        // 1. Cursor directly on the second real heading lands on the second rendered Rollback heading.
        let headingResolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: markdown, sourceUTF16Offset: secondRealHeading.location + 3),
                in: rendered
            )
        )
        XCTAssertEqual(headingResolution.strategy, .exactInSection)
        XCTAssertEqual(headingResolution.utf16Range.location, rollbackHeadings[1].range.location)

        // 2. Cursor on the blank line immediately before the second paragraph resolves inside the second section.
        let blankLineOffset = NSMaxRange(secondRealHeading) + 1
        let blankLineResolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: markdown, sourceUTF16Offset: blankLineOffset),
                in: rendered
            )
        )
        XCTAssertGreaterThan(blankLineResolution.utf16Range.location, rollbackHeadings[1].range.location)
        let landedParagraph = renderedNS.substring(with: blankLineResolution.utf16Range)
        XCTAssertTrue(landedParagraph.contains("Shared checklist text for both sections."))

        // 3. Source-mode caret jump resolves to the exact line content range without full-document line split.
        let sourceCaretResolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: markdown, sourceUTF16Offset: secondRealHeading.location + 2),
                inSourceText: markdown,
                format: .markdown
            )
        )
        XCTAssertEqual(sourceCaretResolution.strategy, .exactInDocument)
        XCTAssertEqual(nsSource.substring(with: sourceCaretResolution.utf16Range), "## Rollback")
    }

    func testSelectionPreviewRejectsNegativeLengths() {
        XCTAssertEqual(PassageSelectionSummary.preview(in: "abc", range: NSRange(location: 2, length: -1)), "")
    }

    func testSelectionPreviewEndsBeforeComposedCharactersAcrossTheLimit() {
        let controller = PassageSelectionController()
        let adapter = DelayedMockSurfaceAdapter()
        let generation = controller.attachAdapter(adapter, isReady: true)
        let prefix = String(repeating: "a", count: PassageSelectionSummary.maxPreviewUTF16Length - 1)
        for cluster in ["🚀", "e" + String(repeating: "\u{301}", count: 300)] {
            let text = prefix + cluster + "after"
            let range = NSRange(location: 3, length: text.utf16.count)
            XCTAssertEqual(PassageSelectionSummary.preview(in: ("abc" + text) as NSString, range: range), prefix)
            controller.adapterDidUpdateSelection(adapter, generation: generation, utf16Range: range, previewText: text, source: .live)
            XCTAssertEqual(controller.selectionSummary.previewText, prefix)
            XCTAssertEqual(controller.selectionSummary.utf16Range, range)
        }
    }

    func testOnlyAnAppliedJumpSurvivesPartialHighlightSuccess() async throws {
        let controller = PassageSelectionController()
        let adapter = DelayedMockSurfaceAdapter()
        _ = controller.attachAdapter(adapter, isReady: true)
        let first = NSRange(location: 0, length: 4)
        let last = NSRange(location: 20, length: 5)
        let persistent = PassageHighlight(id: "keep", utf16Range: first, role: .privateNote)
        _ = try await controller.setHighlights([persistent]).get()
        // The adapter accepts navigation, then loses one range before paint.
        adapter.missingAtPaint = last
        _ = try await controller.highlightAndJump(to: last, clearAfterSeconds: 60).get()
        XCTAssertNil(controller.transientHighlight)
        XCTAssertFalse(controller.hasPendingHighlightClear)
        XCTAssertEqual(controller.activeHighlights, [persistent])
        adapter.missingAtPaint = first
        _ = try await controller.highlightAndJump(to: last, clearAfterSeconds: 60).get()
        XCTAssertEqual(controller.transientHighlight?.utf16Range, last)
        XCTAssertTrue(controller.hasPendingHighlightClear)
    }

    func testPreviousJumpExpiryCannotInvalidateSuspendedHTMLHighlight() async throws {
        let controller = PassageSelectionController()
        let adapter = DelayedMockSurfaceAdapter()
        let generation = controller.attachAdapter(adapter, isReady: true)
        let first = NSRange(location: 1, length: 3)
        let second = NSRange(location: 9, length: 4)
        let persistent = PassageHighlight(id: "keep", utf16Range: first, role: .privateNote)
        _ = await controller.setHighlights([persistent])
        _ = try await controller.highlightAndJump(to: first, clearAfterSeconds: 0.08).get()
        adapter.suspendNextApplyHighlights = true
        let jump = Task { await controller.highlightAndJump(to: second) }
        let suspended = await waitUntil { !adapter.pendingHighlightRequests.isEmpty }
        XCTAssertTrue(suspended)
        try await Task.sleep(for: .milliseconds(160))
        adapter.resumeNextPendingHighlight(generation: generation)
        _ = try await jump.value.get()
        XCTAssertEqual(controller.transientHighlight?.utf16Range, second)
        XCTAssertEqual(adapter.lastAppliedHighlights, controller.activeHighlights)

        adapter.suspendNextApplyHighlights = true
        let failed = Task { await controller.highlightAndJump(to: first) }
        let waiting = await waitUntil { !adapter.pendingHighlightRequests.isEmpty }
        guard waiting else { return XCTFail("Expected a pending highlight") }
        adapter.suspendNextApplyHighlights = true
        let latest = Task { await controller.highlightAndJump(to: second) }
        let bothWaiting = await waitUntil { adapter.pendingHighlightRequests.count == 2 }
        guard bothWaiting else { return XCTFail("Expected overlapping jumps") }
        adapter.pendingHighlightRequests.removeFirst().continuation.resume(returning: .failure(.webKitEvaluationFailed(reason: "test")))
        guard case .failure(.staleDocumentGeneration) = await failed.value else { return XCTFail("Expected stale jump") }
        XCTAssertEqual(adapter.lastAppliedHighlights.last?.utf16Range, second, "Stale cleanup must not repaint over the newer jump")
        adapter.pendingHighlightRequests.removeFirst().continuation.resume(returning: .failure(.webKitEvaluationFailed(reason: "test")))
        guard case .failure(.webKitEvaluationFailed) = await latest.value else { return XCTFail("Expected failure") }
        XCTAssertNil(controller.transientHighlight)
        XCTAssertEqual(adapter.lastAppliedHighlights, [persistent])
    }

    func testTransientJumpHighlightExpiresEvenWhenSetHighlightsRunsDuringTimer() async throws {
        let controller = PassageSelectionController()
        let adapter = DelayedMockSurfaceAdapter()
        let identity = PassageDocumentIdentity(
            surface: .renderedMarkdown,
            documentURL: URL(fileURLWithPath: "/tmp/transient-expiry.md"),
            contentRevision: "rev-1",
            contentToken: "transient-expiry"
        )
        adapter.surfaceKind = .renderedMarkdown
        _ = controller.attachAdapter(adapter, identity: identity, isReady: true)

        let jumpRange = NSRange(location: 0, length: 12)
        let persistentA = PassageHighlight(id: "note-a", utf16Range: NSRange(location: 15, length: 8), role: .privateNote)
        let persistentB = PassageHighlight(
            id: "comment-b",
            utf16Range: NSRange(location: 30, length: 10),
            role: .sharedComment,
            isEmphasized: true
        )

        // 1. Trigger a timed jump highlight, then immediately re-sync persistent highlights
        //    (reproducing DocumentReviewController.performNavigateToAnnotation's queued setHighlights).
        let navResult = await controller.highlightAndJump(
            to: jumpRange,
            role: .sharedComment,
            emphasize: true,
            clearAfterSeconds: 0.08
        )
        guard case .success = navResult else {
            return XCTFail("Expected highlightAndJump success, got \(navResult)")
        }
        XCTAssertNotNil(controller.transientHighlight)

        let sync1 = await controller.setHighlights([persistentA])
        guard case .success = sync1 else {
            return XCTFail("Expected setHighlights([persistentA]) success, got \(sync1)")
        }
        let sync2 = await controller.setHighlights([persistentA, persistentB])
        guard case .success = sync2 else {
            return XCTFail("Expected setHighlights([persistentA, persistentB]) success, got \(sync2)")
        }

        // Transient highlight stays visible during the timer alongside updated persistent highlights.
        XCTAssertNotNil(controller.transientHighlight)
        XCTAssertEqual(controller.activeHighlights.count, 3)
        XCTAssertEqual(adapter.lastAppliedHighlights.count, 3)

        let expired = await waitUntil(timeout: 2.0) {
            controller.transientHighlight == nil && adapter.lastAppliedHighlights == [persistentA, persistentB]
        }
        XCTAssertTrue(
            expired,
            "Transient jump highlight must expire even when setHighlights ran during the timer window."
        )
        XCTAssertEqual(controller.persistentHighlights, [persistentA, persistentB])
        XCTAssertEqual(controller.activeHighlights, [persistentA, persistentB])

        // 2. Replacing a timed jump with an untimed jump invalidates the older timer so it cannot clear the new one.
        let timedNav = await controller.highlightAndJump(
            to: NSRange(location: 0, length: 5),
            role: .jumpTarget,
            emphasize: true,
            clearAfterSeconds: 0.05
        )
        guard case .success = timedNav else {
            return XCTFail("Expected first timed highlightAndJump success, got \(timedNav)")
        }
        let replacementRange = NSRange(location: 10, length: 6)
        let replacementNav = await controller.highlightAndJump(
            to: replacementRange,
            role: .jumpTarget,
            emphasize: true,
            clearAfterSeconds: nil
        )
        guard case .success = replacementNav else {
            return XCTFail("Expected replacement highlightAndJump success, got \(replacementNav)")
        }

        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(
            controller.transientHighlight?.utf16Range,
            replacementRange,
            "An earlier expired timer must never clear a newer transient highlight."
        )
    }

    func testStripMarkdownSyntaxPreservesIdentifiersInlineCodeAndOperators() async throws {
        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax("Set `max_retries` to `2 * 3`"),
            "Set max_retries to 2 * 3"
        )
        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax("Configure snake_case_name and 2 * 3 in **production**"),
            "Configure snake_case_name and 2 * 3 in production"
        )
        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax(
                "Check [`max_retries`](docs/config.md), `__init__`, and `**not_bold**`"
            ),
            "Check max_retries, __init__, and **not_bold**"
        )
        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax("Use *blue-green*, _canary_, and ~~legacy~~ with 2**3 + 4**5"),
            "Use blue-green, canary, and legacy with 2**3 + 4**5"
        )
        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax("Run `` `**literal**` `` here"),
            "Run `**literal**` here"
        )

        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax("Check A \\| B, `a || b` and `a \\| b`"),
            "Check A | B, a || b and a \\| b"
        )
        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax("| Test | Expression |\n| --- | --- |\n| A \\| B | `a \\|\\| b` |"),
            "Test Expression A | B a || b"
        )

        XCTAssertEqual(
            PassageParagraphResolver.stripMarkdownSyntax("Use A | B with `x \\| y`\n\n| A | B |\n| --- | --- |\n| C | `x \\| y` |"),
            "Use A | B with x \\| y A B C x | y"
        )

        let root = try makeTempDirectory(prefix: "PassageIdentifiers")
        defer { try? FileManager.default.removeItem(at: root) }

        let markdown = """
        # Rollout Guide

        ## Configure max_retries

        First section placeholder.

        ## Configure max_retries

        Set `max_retries` and snake_case_name to 2 * 3 before rollout.
        """
        let (_, rendered) = try await renderMarkdown(markdown, in: root)
        let nsSource = markdown as NSString
        let renderedNS = rendered.attributedString.string as NSString

        let firstHeading = nsSource.range(of: "## Configure max_retries")
        let secondHeading = nsSource.range(
            of: "## Configure max_retries",
            options: [],
            range: NSRange(location: NSMaxRange(firstHeading), length: nsSource.length - NSMaxRange(firstHeading))
        )
        XCTAssertNotEqual(secondHeading.location, NSNotFound)

        let retryHeadings = rendered.headings.filter { $0.outline.title == "Configure max_retries" }
        XCTAssertEqual(retryHeadings.count, 2)

        // 1. Heading with underscore identifier matches rendered heading and preserves occurrence index.
        let headingResolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: markdown, sourceUTF16Offset: secondHeading.location + 4),
                in: rendered
            )
        )
        XCTAssertEqual(headingResolution.strategy, .exactInSection)
        XCTAssertEqual(headingResolution.confidence, 1.0)
        XCTAssertEqual(headingResolution.utf16Range.location, retryHeadings[1].range.location)

        // 2. Paragraph with inline code, snake_case identifier, and multiplication operator matches exactly.
        let bodyOffset = nsSource.range(of: "Set `max_retries`").location
        let bodyResolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: markdown, sourceUTF16Offset: bodyOffset + 5),
                in: rendered
            )
        )
        XCTAssertEqual(bodyResolution.strategy, .exactInSection)
        XCTAssertGreaterThan(bodyResolution.utf16Range.location, retryHeadings[1].range.location)
        let landedText = renderedNS.substring(with: bodyResolution.utf16Range)
        XCTAssertTrue(landedText.contains("Set max_retries and snake_case_name to 2 * 3 before rollout."))
    }

    func testHeadingLineShortcutDoesNotJumpToParentHeadingOnAncestorPrefixMatch() async throws {
        let root = try makeTempDirectory(prefix: "PassageHeadingPrefix")
        defer { try? FileManager.default.removeItem(at: root) }

        let renderedMarkdown = """
        # Release

        ## Plan

        Overview paragraph under Plan.

        ### Rollback

        Step one for rollback verification.
        """
        let (_, rendered) = try await renderMarkdown(renderedMarkdown, in: root)
        let planHeading = try XCTUnwrap(rendered.headings.first { $0.outline.title == "Plan" })
        let rollbackHeading = try XCTUnwrap(rendered.headings.first { $0.outline.title == "Rollback" })

        // 1. Source heading uses single-asterisk emphasis ("### *Rollback*"), so SourceHeadingExtractor
        //    yields path ["Release", "Plan", "*Rollback*"] which only matches "## Plan" via ancestor prefix.
        //    Resolver must NOT short-circuit to "## Plan" with confidence 1.0; it must land on "### Rollback".
        let emphasizedSource = """
        # Release

        ## Plan

        Overview paragraph under Plan.

        ### *Rollback*

        Step one for rollback verification.
        """
        let emphasizedOffset = (emphasizedSource as NSString).range(of: "### *Rollback*").location
        let emphasizedResolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: emphasizedSource, sourceUTF16Offset: emphasizedOffset + 5),
                in: rendered
            )
        )
        XCTAssertEqual(
            emphasizedResolution.utf16Range.location,
            rollbackHeading.range.location,
            "Cursor on ### *Rollback* must land on Rollback rather than short-circuiting to parent ## Plan."
        )
        XCTAssertNotEqual(emphasizedResolution.utf16Range.location, planHeading.range.location)

        // 2. Source heading completely absent in rendered doc falls back to parent with .headingFallback (not 1.0 exact).
        let missingChildSource = """
        # Release

        ## Plan

        Overview paragraph under Plan.

        ### Deleted Subsection XYZ
        """
        let missingOffset = (missingChildSource as NSString).range(of: "### Deleted Subsection XYZ").location
        let missingResolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: missingChildSource, sourceUTF16Offset: missingOffset + 4),
                in: rendered
            )
        )
        XCTAssertEqual(missingResolution.strategy, .headingFallback)
        XCTAssertLessThan(missingResolution.confidence, 1.0)
        XCTAssertEqual(missingResolution.utf16Range.location, planHeading.range.location)
    }

    func testParagraphResolverBlockMatchReportsTrueBlockIndexAcrossPasses() async throws {
        let root = try makeTempDirectory(prefix: "PassageBlockCacheIndex")
        defer { try? FileManager.default.removeItem(at: root) }

        let renderedMarkdown = """
        # Architecture

        ## Intro

        Introductory context paragraph before the target section.

        ## Storage

        First storage paragraph with baseline metrics.

        ### Replication

        Checkpoints flush WAL segments — verify quorum acks before failover.
        """
        let (_, rendered) = try await renderMarkdown(renderedMarkdown, in: root)
        let renderedNS = rendered.attributedString.string as NSString

        // Source uses ASCII hyphen and slightly edited phrasing under parent "## Storage" (no "### Replication" heading
        // in the edited source yet), forcing section -> subtree normalized/fuzzy resolution using the block cache.
        let editedSource = """
        # Architecture

        ## Storage

        Checkpoints flush WAL segments - verify quorum acks before failover.
        """
        let editedOffset = (editedSource as NSString).range(of: "Checkpoints flush").location
        let resolution = try XCTUnwrap(
            PassageParagraphResolver.resolve(
                target: PassageParagraphJumpTarget(sourceText: editedSource, sourceUTF16Offset: editedOffset + 3),
                in: rendered
            )
        )
        XCTAssertTrue(
            resolution.strategy == .normalizedInSection || resolution.strategy == .fuzzyBlockInSection,
            "Expected normalized or fuzzy section/subtree resolution, got \(resolution.strategy)"
        )
        let landedBlockIndex = try XCTUnwrap(resolution.blockIndex)
        XCTAssertTrue(rendered.blocks.indices.contains(landedBlockIndex))
        XCTAssertEqual(rendered.blocks[landedBlockIndex].range, resolution.utf16Range)
        XCTAssertTrue(renderedNS.substring(with: resolution.utf16Range).contains("verify quorum acks before failover"))
    }
}

// MARK: - Delayed Mock Adapter for Deterministic Stale-Callback Testing

@MainActor
private final class DelayedMockSurfaceAdapter: PassageSurfaceAdapter {
    struct PendingHighlightRequest {
        let highlights: [PassageHighlight]
        let continuation: CheckedContinuation<Result<PassageHighlightResult, PassageBridgeFailure>, Never>
    }

    var surfaceKind: PassageSurfaceKind = .isolatedHTML
    var pendingSnapshotContinuation: CheckedContinuation<Result<PassageDocumentSnapshot, PassageBridgeFailure>, Never>?
    var missingAtPaint: NSRange?
    var suspendNextApplyHighlights = false
    var pendingHighlightRequests: [PendingHighlightRequest] = []
    var lastAppliedHighlights: [PassageHighlight] = []

    func capturePassageSnapshot(
        expectedGeneration: UInt64
    ) async -> Result<PassageDocumentSnapshot, PassageBridgeFailure> {
        await withCheckedContinuation { continuation in
            pendingSnapshotContinuation = continuation
        }
    }

    func resumePendingSnapshot(with result: Result<PassageDocumentSnapshot, PassageBridgeFailure>) {
        let cont = pendingSnapshotContinuation
        pendingSnapshotContinuation = nil
        cont?.resume(returning: result)
    }

    func resumeNextPendingHighlight(generation: UInt64) {
        guard !pendingHighlightRequests.isEmpty else { return }
        let request = pendingHighlightRequests.removeFirst()
        lastAppliedHighlights = request.highlights
        request.continuation.resume(
            returning: .success(
                PassageHighlightResult(
                    documentGeneration: generation,
                    appliedCount: request.highlights.count,
                    skippedOutOfBoundsCount: 0,
                    mode: .cssCustomHighlight
                )
            )
        )
    }

    func captureVisibleDocumentText(
        expectedGeneration: UInt64
    ) async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure> {
        .success(PassageVisibleTextSnapshot(surface: surfaceKind, documentGeneration: expectedGeneration, visibleText: ""))
    }

    func applyHighlights(
        _ highlights: [PassageHighlight],
        expectedGeneration: UInt64
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        if suspendNextApplyHighlights {
            suspendNextApplyHighlights = false
            return await withCheckedContinuation { continuation in
                pendingHighlightRequests.append(
                    PendingHighlightRequest(highlights: highlights, continuation: continuation)
                )
            }
        }
        lastAppliedHighlights = highlights.filter { $0.utf16Range != missingAtPaint }
        return .success(
            PassageHighlightResult(
                documentGeneration: expectedGeneration,
                appliedCount: lastAppliedHighlights.count,
                skippedOutOfBoundsCount: highlights.count - lastAppliedHighlights.count,
                mode: .cssCustomHighlight,
                lastHighlightApplied: highlights.last.map { $0.utf16Range != missingAtPaint } ?? false
            )
        )
    }

    func jump(
        to range: NSRange,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        .success(
            PassageNavigationResult(
                documentGeneration: expectedGeneration,
                surface: surfaceKind,
                resolvedRange: range,
                didScroll: true
            )
        )
    }

    func jumpToRenderedParagraph(
        _ target: PassageParagraphJumpTarget,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        .failure(.unsupportedInCurrentSurface(operation: "Jump", surface: surfaceKind))
    }

    func clearSelection(expectedGeneration: UInt64) async {}
}
