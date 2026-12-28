import AppKit
import CoreGraphics
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class MermaidReaderIntegrationTests: XCTestCase, BoolWaitUntilTestSupport, AppStoreFactoryTestSupport {
    func testJumpToMatchInLongDocumentShowsTheRequestedLine() async throws {
        let manual = (1...4200).map { number in
            "## Sequence \(number)\n\nThe sea mist rolled in at dawn. Frame \(String(format: "%04d", number)) shows the light returning over the bay.\n\n"
        }.joined()
        var position: Int?
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Field manual\n\n\(manual)## Golden hour\n\nThe last violet afterglow.",
            frame: NSRect(x: 0, y: 0, width: 760, height: 800),
            onPosition: { offset, _ in position = offset }, service: makeService(renderer: FakeRenderer())
        )
        let layout = try XCTUnwrap(coordinator.layoutManager)
        let view = try XCTUnwrap(coordinator.textView)
        let container = try XCTUnwrap(view.textContainer)
        XCTAssertTrue(layout.allowsNonContiguousLayout)
        for phrase in ["violet afterglow", "Frame 3600 shows"] {
            let match = (rendered.attributedString.string as NSString).range(of: phrase)
            XCTAssertNotEqual(match.location, NSNotFound)
            position = nil
            coordinator.applyScrollTarget(.range(match))
            let settled = await waitUntil { position != nil }
            XCTAssertTrue(settled)
            for width in [760, 647, 932] {
                scroll.frame.size.width = CGFloat(width)
                scroll.layoutSubtreeIfNeeded()
                coordinator.flushReadingPosition()
                let visible = scroll.contentView.bounds.offsetBy(dx: -view.textContainerOrigin.x, dy: -view.textContainerOrigin.y)
                let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
                let characters = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
                XCTAssertEqual(NSIntersectionRange(match, characters), match, "\(phrase) outside \(characters) at width \(width)")
                XCTAssertEqual(position, match.location)
            }
        }
    }

    func testHeadingJumpFollowsLateDiagramEvenWhenInitiallyClamped() async throws {
        let renderer = FakeRenderer()
        var position: Int?
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Plan\n\n## Exposure\n\n```mermaid\nflowchart TD\n    A --> B\n```\n\n## Compare the frames\n\nFrame 17.",
            onPosition: { offset, _ in position = offset }, service: makeService(renderer: renderer)
        )
        let heading = try XCTUnwrap(rendered.headings.last)
        coordinator.applyScrollTarget(.headingID(heading.id))
        let jumped = await waitUntil { position != nil }
        XCTAssertTrue(jumped)
        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        let request = await renderer.requests.first
        await renderer.complete(try XCTUnwrap(request).id, with: .success(try makeSnapshot(width: 440, height: 600)))
        let expanded = await waitUntil { coordinator.mermaidController?.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(expanded)
        coordinator.flushReadingPosition()
        let view = try XCTUnwrap(coordinator.textView)
        let layout = try XCTUnwrap(coordinator.layoutManager)
        let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: heading.range.location), effectiveRange: nil)
        XCTAssertGreaterThanOrEqual(line.minY + view.textContainerOrigin.y, scroll.contentView.bounds.minY)
        XCTAssertLessThanOrEqual(line.maxY + view.textContainerOrigin.y, scroll.contentView.bounds.maxY)
        XCTAssertEqual(rendered.activeHeading(atCharacterOffset: try XCTUnwrap(position))?.id, heading.id)
    }

    func testHistoryRestoresTheLineBelowADiagramBeforeItFinishesRendering() async throws {
        let renderer = FakeRenderer()
        let (_, loaded, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Plan\n\n```mermaid\nflowchart TD\n    A --> B\n```\n\n## Compare the frames\n\nFrame 17.",
            service: makeService(renderer: renderer)
        )
        let view = try XCTUnwrap(coordinator.textView)
        let heading = try XCTUnwrap(rendered.headings.last)
        var saved = rendered.makeReadingAnchor(atCharacterOffset: heading.range.location, scrollFraction: 1)
        saved.viewport = .init(revision: loaded.contentRevision, length: rendered.attributedString.length, lineY: 320)
        // History also remembers the old clip rect. Its origin is beyond the placeholder.
        let oldRect = view.visibleRect.offsetBy(dx: 0, dy: 500)
        coordinator.applyScrollTarget(.anchor(saved), viewport: oldRect)
        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        let placed = await waitUntil { !coordinator.isApplyingProgrammaticUpdate }
        XCTAssertTrue(placed)
        let request = await renderer.requests.first
        await renderer.complete(try XCTUnwrap(request).id, with: .success(try makeSnapshot(width: 440, height: 600)))
        let expanded = await waitUntil { coordinator.mermaidController?.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(expanded)
        XCTAssertEqual(scroll.contentView.bounds.maxY, view.frame.height, accuracy: 1)
        XCTAssertFalse(coordinator.hasPendingPositionReport)
    }

    func testHistoryRecordsThePendingJumpAndRestoresTheActiveHeading() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = LibraryRecord(displayName: "Notes", rootPath: workspace.appendingPathComponent("Notes").path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let prose = String(repeating: "Along the shore.\n\n", count: 30)
        _ = try writeUTF8("# Plan\n\n\(prose)## Setup\n\n\(prose)## Finish\n\nFrame 17.", to: id.relativePath, in: library.rootURL)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.openDocument(id, targetSlug: "plan")
        await flushDocumentWork(store)
        let loaded = try XCTUnwrap(store.loadedDocument)
        let rendered = try XCTUnwrap(store.renderedDocument)
        let setup = try XCTUnwrap(rendered.heading(forSlug: "setup"))
        let finish = try XCTUnwrap(rendered.heading(forSlug: "finish"))
        let reader = makeView(loaded: loaded, rendered: rendered, passage: store.passageSelection,
                              onPosition: store.reportReadingPosition, service: makeService(renderer: FakeRenderer()))
        let coordinator = reader.makeCoordinator()
        let scroll = coordinator.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 760, height: 480)
        coordinator.applyViewUpdate(reader)
        coordinator.applyScrollTarget(.headingID(setup.id))
        let jumped = await waitUntil { coordinator.hasPendingPositionReport }
        XCTAssertTrue(jumped)
        store.followHeading("finish")
        coordinator.applyScrollTarget(try XCTUnwrap(store.pendingScrollTarget))
        let arrived = await waitUntil { store.currentLiveAnchor.characterOffset == finish.range.location }
        XCTAssertTrue(arrived)
        store.goBack()
        XCTAssertEqual(store.activeHeadingID, setup.id)
        XCTAssertEqual(store.currentLiveAnchor.characterOffset, setup.range.location)
        store.goForward()
        XCTAssertEqual(store.activeHeadingID, finish.id)
        XCTAssertEqual(store.currentLiveAnchor.characterOffset, finish.range.location)
    }

    func testChangingInspectorWidthKeepsTheSelectedHeadingUntilScrolling() async throws {
        // Paragraphs of many lengths, so some always wrap differently once the inspector opens.
        let prose = (1...35).map { String(repeating: "Along the shore ", count: 4 + $0 / 2) + "\n\n" }.joined()
        var position: Int?
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Log\n\n\(prose)## Setup\n\nFirst visit.\n\n## Setup\n\nSecond visit.",
            onPosition: { offset, _ in position = offset }, service: makeService(renderer: FakeRenderer())
        )
        let second = try XCTUnwrap(rendered.headings.last)
        coordinator.applyScrollTarget(.headingID(second.id))
        let arrived = await waitUntil { position == second.range.location }
        XCTAssertTrue(arrived)
        let view = try XCTUnwrap(coordinator.textView)
        let layout = try XCTUnwrap(coordinator.layoutManager)
        func assertHeadingOnScreen(_ step: String) {
            let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: second.range.location), effectiveRange: nil)
                .offsetBy(dx: 0, dy: view.textContainerOrigin.y)
            // The clip origin can sit a fraction of a point past the line.
            XCTAssertGreaterThanOrEqual(line.minY, scroll.contentView.bounds.minY - 1, step)
            XCTAssertLessThanOrEqual(line.maxY, scroll.contentView.bounds.maxY + 1, step)
        }
        assertHeadingOnScreen("jump")
        let height = view.frame.height
        scroll.frame.size.width -= 200
        scroll.layoutSubtreeIfNeeded()
        coordinator.flushReadingPosition()
        XCTAssertEqual(position, second.range.location)
        XCTAssertGreaterThan(view.frame.height, height + 100, "The narrower column must wrap the prose again.")
        assertHeadingOnScreen("resize")
        // Simulate AppKit snapping the clip origin to the pixel grid.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY - 0.25))
        coordinator.flushReadingPosition()
        XCTAssertEqual(position, second.range.location)
        assertHeadingOnScreen("fractional scroll")
        scroll.contentView.scroll(to: .zero)
        coordinator.flushReadingPosition()
        XCTAssertEqual(rendered.activeHeading(atCharacterOffset: try XCTUnwrap(position))?.id, rendered.headings.first?.id)
    }

    func testManualScrollBeforeThePositionReportCancelsTheDiagramJump() async throws {
        let renderer = FakeRenderer()
        let prose = String(repeating: "Along the shore.\n\n", count: 10)
        var position: Int?
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Plan\n\n\(prose)```mermaid\nflowchart TD\n    A --> B\n```\n\n## Compare the frames\n\nFrame 17.",
            onPosition: { offset, _ in position = offset }, service: makeService(renderer: renderer)
        )
        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        let request = await renderer.requests.first
        coordinator.applyScrollTarget(.headingSlug("compare-the-frames"))
        let jumped = await waitUntil { coordinator.hasPendingPositionReport && scroll.contentView.bounds.minY > 0 }
        XCTAssertTrue(jumped)
        scroll.contentView.scroll(to: .zero)
        await renderer.complete(try XCTUnwrap(request).id, with: .success(try makeSnapshot(width: 440, height: 600)))
        let expanded = await waitUntil { coordinator.mermaidController?.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(expanded)
        coordinator.flushReadingPosition()
        XCTAssertEqual(scroll.contentView.bounds.minY, 0)
        XCTAssertEqual(rendered.activeHeading(atCharacterOffset: try XCTUnwrap(position))?.id, rendered.headings.first?.id)
    }

    func testOutlineJumpReportsSelectedNumberedHeading() async throws {
        let prose = String(repeating: "Along the shore.\n\n", count: 35)
        var position = 0
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Foo\n\n\(prose)# Foo\n\nSecond visit.\n\n# Foo-1\n\n\(prose)",
            onPosition: { offset, _ in position = offset }, service: makeService(renderer: FakeRenderer())
        )
        let third = try XCTUnwrap(rendered.headings.last)
        coordinator.applyScrollTarget(.headingID(third.id))
        let arrived = await waitUntil { scroll.contentView.bounds.minY > 0 && rendered.activeHeading(atCharacterOffset: position)?.id == third.id }
        XCTAssertTrue(arrived)
    }

    func testFlushCancelsDeferredJumpAndScrollReports() async throws {
        var reports = 0
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: String(repeating: "Along the shore.\n\n", count: 80),
            onPosition: { _, _ in reports += 1 }, service: makeService(renderer: FakeRenderer())
        )
        coordinator.applyScrollTarget(.characterOffset(rendered.attributedString.length - 1))
        let scheduled = await waitUntil { coordinator.hasPendingPositionReport }
        XCTAssertTrue(scheduled)
        reports = 0
        coordinator.flushReadingPosition()
        XCTAssertFalse(coordinator.hasPendingPositionReport)
        XCTAssertEqual(reports, 1)
        scroll.contentView.scroll(to: .zero)
        coordinator.flushReadingPosition()
        XCTAssertEqual(reports, 2)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(reports, 2)
    }

    private actor FakeRenderer: MermaidSnapshotRendering {
        nonisolated let rendererVersion = "test-mermaid-v1"

        struct Request: Sendable {
            let id: UUID
            let source: String
            let theme: MermaidThemeStyle
            let targetWidth: CGFloat
            let scale: CGFloat
        }

        private var immediateResult: Result<MermaidSnapshot, MermaidFailureReason>?
        private var honorCancellation: Bool
        private(set) var requests: [Request] = []
        private(set) var maxConcurrency = 0
        private var active = 0
        private var pending: [UUID: CheckedContinuation<Result<MermaidSnapshot, MermaidFailureReason>, Never>] = [:]

        init(
            immediate: Result<MermaidSnapshot, MermaidFailureReason>? = nil,
            honorCancellation: Bool = true
        ) {
            self.immediateResult = immediate
            self.honorCancellation = honorCancellation
        }

        func setImmediate(_ result: Result<MermaidSnapshot, MermaidFailureReason>?) {
            immediateResult = result
        }

        func complete(_ id: UUID, with result: Result<MermaidSnapshot, MermaidFailureReason>) {
            pending.removeValue(forKey: id)?.resume(returning: result)
        }

        private func cancel(_ id: UUID) {
            guard honorCancellation else { return }
            pending.removeValue(forKey: id)?.resume(returning: .failure(.renderFailed("Cancelled")))
        }

        func render(
            source: String,
            theme: MermaidThemeStyle,
            targetWidth: CGFloat,
            scale: CGFloat
        ) async -> Result<MermaidSnapshot, MermaidFailureReason> {
            let id = UUID()
            requests.append(Request(id: id, source: source, theme: theme, targetWidth: targetWidth, scale: scale))
            active += 1
            maxConcurrency = max(maxConcurrency, active)
            defer { active -= 1 }
            if let immediateResult { return immediateResult }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { cont in
                    if honorCancellation && Task.isCancelled {
                        cont.resume(returning: .failure(.renderFailed("Cancelled")))
                    } else {
                        pending[id] = cont
                    }
                }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
    }

    private func makeService(renderer: FakeRenderer) -> MermaidSnapshotService {
        MermaidSnapshotService(
            renderer: renderer,
            configuration: MermaidSnapshotConfiguration(maxDiskEntries: 0, maxDiskBytes: 0)
        )
    }

    private func makeView(
        loaded: LoadedDocument,
        rendered: RenderedMarkdownDocument?,
        isSourceMode: Bool = false,
        theme: ResolvedThemeSnapshot = AppearancePreferences.default.snapshot(for: .light),
        findMatches: [NSRange] = [],
        findRevision: Int = 0,
        passage: PassageSelectionController? = nil,
        onPosition: @escaping (Int, Double) -> Void = { _, _ in },
        service: MermaidSnapshotService
    ) -> SelectableReaderView {
        SelectableReaderView(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            renderedDocument: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            documentFormat: loaded.format,
            isSourceMode: isSourceMode,
            themeSnapshot: theme,
            findMatches: findMatches,
            activeFindMatchIndex: 0,
            findRevision: findRevision,
            scrollTarget: nil,
            scrollRequestRevision: 0,
            passageSelectionController: passage,
            mermaidSnapshotService: service,
            onContentWidthChange: { _ in },
            onReadingPositionChange: onPosition,
            onLinkTap: { _ in }
        )
    }

    private func openReader(
        markdown: String,
        theme: ResolvedThemeSnapshot = AppearancePreferences.default.snapshot(for: .light),
        width: CGFloat = 680,
        frame: NSRect = NSRect(x: 0, y: 0, width: 760, height: 480),
        passage: PassageSelectionController? = nil,
        onPosition: @escaping (Int, Double) -> Void = { _, _ in },
        service: MermaidSnapshotService
    ) async throws -> (URL, LoadedDocument, RenderedMarkdownDocument, SelectableReaderView.Coordinator, NSScrollView) {
        let root = try makeTempDirectory(prefix: "MermaidTests")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let (loaded, rendered) = try await renderMarkdown(markdown, in: root, theme: theme, width: width)
        let view = makeView(loaded: loaded, rendered: rendered, theme: theme, passage: passage, onPosition: onPosition, service: service)
        let coordinator = view.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = frame
        coordinator.applyViewUpdate(view)
        return (root, loaded, rendered, coordinator, scrollView)
    }

    func testReaderSnapshotsStayWithTheSelectedStateDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("Demo/state.json")
        let demo = MermaidReaderController.defaultService(for: state)
        let other = MermaidReaderController.defaultService(for: root.appendingPathComponent("Other/state.json"))
        XCTAssertTrue(demo === MermaidReaderController.defaultService(for: state))
        XCTAssertFalse(demo === other)

        let request = MermaidSnapshotRequest(source: "graph LR; A-->B", theme: .lightDefault, targetWidth: 400)
        let disk = MermaidSnapshotDiskCache(cacheDirectoryURL: root.appendingPathComponent("Demo/Caches/Mermaid"))
        try await disk.store(makeSnapshot(width: 400, height: 210), for: demo.cacheKey(for: request))
        let otherDisk = MermaidSnapshotDiskCache(cacheDirectoryURL: root.appendingPathComponent("Other/Caches/Mermaid"))
        try await otherDisk.store(makeSnapshot(width: 400, height: 260), for: other.cacheKey(for: request))
        guard case .snapshot(let first, fromCache: true) = await demo.snapshot(for: request) else {
            return XCTFail("Expected the isolated reader to use the snapshot beside its own state file.")
        }
        XCTAssertEqual(first.intrinsicSize, CGSize(width: 400, height: 210))
        XCTAssertNil(other.cachedSnapshot(for: request))
        guard case .snapshot(let second, fromCache: true) = await other.snapshot(for: request) else {
            return XCTFail("Expected the other reader to use the snapshot beside its own state file.")
        }
        XCTAssertEqual(second.intrinsicSize, CGSize(width: 400, height: 260))
    }

    func testOrdinaryDocumentHasZeroMermaidOverhead() async throws {
        let renderer = FakeRenderer()
        let service = makeService(renderer: renderer)
        let (_, _, rendered, coordinator, scrollView) = try await openReader(
            markdown: "# Plain\n\nProse.\n\n```swift\nlet x = 1\n```\n",
            service: service
        )
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }
        XCTAssertTrue(rendered.mermaidDiagrams.isEmpty)
        XCTAssertNil(coordinator.mermaidController)
        await Task.yield()
        let requests = await renderer.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testProseFirstStableOffsetsSelectionFindAndSourceToggle() async throws {
        let md = "# Architecture\n\nLeading prose.\n\n```mermaid\nflowchart LR\n    A --> B\n```\n\nTrailing searchable anchor token.\n"
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let renderer = FakeRenderer()
        let service = makeService(renderer: renderer)
        let passage = PassageSelectionController()
        let (_, loaded, rendered, coordinator, scrollView) = try await openReader(
            markdown: md, theme: theme, passage: passage, service: service
        )
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }

        let textView = try XCTUnwrap(coordinator.textView)
        let initialText = textView.string
        let anchorRange = (initialText as NSString).range(of: "searchable anchor token")
        XCTAssertNotEqual(anchorRange.location, NSNotFound)
        XCTAssertTrue(initialText.contains("flowchart LR"))
        let immediateCount = await renderer.requests.count
        XCTAssertEqual(immediateCount, 0)

        coordinator.applyViewUpdate(makeView(
            loaded: loaded, rendered: rendered, theme: theme, findMatches: [anchorRange], findRevision: 1, passage: passage, service: service
        ))
        textView.setSelectedRange(anchorRange)
        let highlights = try await passage.setHighlights([PassageHighlight(id: "h1", utf16Range: anchorRange, role: .privateNote, isEmphasized: true)]).get()
        XCTAssertEqual(highlights.appliedCount, 1)
        XCTAssertEqual(highlights.skippedOutOfBoundsCount, 0)
        let layout = try XCTUnwrap(coordinator.layoutManager)
        func assertDecorations(_ step: String) {
            for index in [anchorRange.location, NSMaxRange(anchorRange) - 1] {
                let fill = layout.temporaryAttribute(.backgroundColor, atCharacterIndex: index, effectiveRange: nil) as? NSColor
                XCTAssertEqual(fill, theme.colors.accent.nsColor.withAlphaComponent(0.55), "\(step): active Find result at \(index)")
                let underline = layout.temporaryAttribute(.underlineStyle, atCharacterIndex: index, effectiveRange: nil) as? Int
                XCTAssertEqual(underline, NSUnderlineStyle.single.rawValue, "\(step): private note at \(index)")
            }
        }
        assertDecorations("before the diagram")

        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        let firstReq = await renderer.requests.first
        let req = try XCTUnwrap(firstReq)
        XCTAssertEqual(req.theme, MermaidThemeStyle(snapshot: theme))
        XCTAssertGreaterThanOrEqual(req.targetWidth, MermaidReaderController.minRequestWidth)
        XCTAssertLessThanOrEqual(req.targetWidth, MermaidReaderController.maxRequestWidth)
        XCTAssertGreaterThanOrEqual(req.scale, MermaidReaderController.minRequestScale)
        XCTAssertLessThanOrEqual(req.scale, MermaidReaderController.maxRequestScale)

        await renderer.complete(req.id, with: .success(try makeSnapshot(width: 400, height: 210)))

        let controller = try XCTUnwrap(coordinator.mermaidController)
        let renderedOK = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(renderedOK)
        XCTAssertEqual(textView.string, initialText)
        XCTAssertEqual((textView.string as NSString).range(of: "searchable anchor token"), anchorRange)
        XCTAssertEqual(textView.selectedRange(), anchorRange)
        assertDecorations("after the diagram expands")

        controller.toggleSourceVisibility(for: "mermaid-0")
        assertDecorations("after showing the source")
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.isShowingDiagram, false)
        XCTAssertEqual(textView.string, initialText)
        let diagram = try XCTUnwrap(rendered.mermaidDiagrams.first)
        let attachment = textView.textStorage?.attribute(.attachment, at: diagram.attachmentRange.location, effectiveRange: nil) as? MermaidPlaceholderAttachment
        XCTAssertEqual(attachment?.bounds, .zero)
    }

    func testOversizedDiagramKeepsSourceWithoutRetry() async throws {
        let service = MermaidSnapshotService(renderer: FakeRenderer(immediate: .failure(.timedOut)),
                                             configuration: .init(maxSourceBytes: 8, maxDiskEntries: 0))
        let (_, _, _, coordinator, scroll) = try await openReader(markdown: "```mermaid\ngraph TD\nA --> B\n```", service: service)
        defer { SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator) }
        let controller = try XCTUnwrap(coordinator.mermaidController)
        let id = "mermaid-0"
        try await waitFor { controller.slot(for: id)?.state.isFailed == true }
        let text = try XCTUnwrap(coordinator.textView)
        XCTAssertTrue(text.isSelectable && text.string.contains("A --> B"))
        let actions = try XCTUnwrap(text.accessibleOverlayActions?()).map(\.name)
        XCTAssertTrue(actions.contains { $0.hasPrefix("Copy") })
        XCTAssertFalse(actions.contains { $0.hasPrefix("Retry") })
        XCTAssertFalse(controller.performOverlayAccessibilityAction(.retry, for: id, expectedGeneration: controller.generation))
        controller.retryDiagram(for: id)
        guard case .sourceTooLarge = controller.slot(for: id)?.state.failureReason else { return XCTFail("Unexpected retry") }
        XCTAssertTrue(MermaidDiagramRenderState.failed(.timedOut).canRetry)
    }

    func testEmptyAndInvalidFallbackWithoutExtraBlankSpaceAndRetry() async throws {
        let renderer = FakeRenderer(immediate: .failure(.renderFailed("Syntax error")))
        let service = makeService(renderer: renderer)
        let md = "# Fallback\n\n```mermaid\n   \n```\n\n```mermaid\ngraph TD\n    A -- broken -->\n```\n"
        let (_, _, rendered, coordinator, scrollView) = try await openReader(markdown: md, service: service)
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }

        // Empty mermaid block stays a compact code block with no placeholder spacer.
        XCTAssertEqual(rendered.mermaidDiagrams.count, 1)
        let diagram = try XCTUnwrap(rendered.mermaidDiagrams.first)
        XCTAssertTrue(diagram.source.contains("A -- broken -->"))
        let original = try XCTUnwrap(rendered.attributedString.attribute(
            .attachment, at: diagram.attachmentRange.location, effectiveRange: nil
        ) as? MermaidPlaceholderAttachment)
        let reservedBounds = original.bounds
        XCTAssertGreaterThan(reservedBounds.height, 0)

        let controller = try XCTUnwrap(coordinator.mermaidController)
        let didFail = await waitUntil { controller.slot(for: "mermaid-0")?.state.isFailed == true }
        XCTAssertTrue(didFail)
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.isShowingDiagram, false)

        let textView = try XCTUnwrap(coordinator.textView)
        XCTAssertTrue(textView.string.contains("A -- broken -->"))
        let attachment = textView.textStorage?.attribute(
            .attachment, at: diagram.attachmentRange.location, effectiveRange: nil
        ) as? MermaidPlaceholderAttachment
        XCTAssertEqual(attachment?.bounds, .zero)
        XCTAssertFalse(original === attachment)
        XCTAssertEqual(original.bounds, reservedBounds)

        await renderer.setImmediate(.success(try makeSnapshot(width: 320, height: 180)))
        controller.retryDiagram(for: "mermaid-0")
        let recovered = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(recovered)
        let updated = textView.textStorage?.attribute(
            .attachment, at: diagram.attachmentRange.location, effectiveRange: nil
        ) as? MermaidPlaceholderAttachment
        XCTAssertGreaterThan(updated?.bounds.height ?? 0, 0)
        XCTAssertEqual(original.bounds, reservedBounds)
    }

    func testOffscreenFailureStaysCollapsedAfterSameDocumentReflow() async throws {
        let source = "```mermaid\ngraph LR\n A -- broken -->\n```\n\n" + String(repeating: "Surrounding prose.\n\n", count: 140)
        let renderer = FakeRenderer(immediate: .failure(.renderFailed("Syntax error")))
        let service = makeService(renderer: renderer)
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let (root, loaded, _, coordinator, scrollView) = try await openReader(markdown: source, service: service)
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }
        let controller = try XCTUnwrap(coordinator.mermaidController)
        let textView = try XCTUnwrap(coordinator.textView)
        let failed = await waitUntil { controller.slots.first?.state.isFailed == true }
        XCTAssertTrue(failed)
        let container = try XCTUnwrap(textView.textContainer)
        coordinator.layoutManager?.ensureLayout(for: container)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: textView.bounds.height / 2))
        controller.handleViewportChanged()
        XCTAssertNil(controller.slots.first?.overlayView)

        let (_, fresh) = try await renderMarkdown(source, in: root, theme: theme)
        coordinator.applyViewUpdate(makeView(loaded: loaded, rendered: fresh, service: service))
        XCTAssertNil(controller.slots.first?.overlayView)
        scrollView.contentView.scroll(to: .zero)
        controller.handleViewportChanged()
        XCTAssertNotNil(controller.slots.first?.overlayView)
        let index = try XCTUnwrap(fresh.mermaidDiagrams.first).attachmentRange.location
        let attachment = textView.textStorage?.attribute(.attachment, at: index, effectiveRange: nil) as? MermaidPlaceholderAttachment
        XCTAssertEqual(attachment?.bounds, .zero)
        let calls = await renderer.requests
        XCTAssertEqual(calls.count, 1)
    }

    func testShowInDocumentBringsDistantDiagramIntoTheReaderViewport() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = LibraryRecord(displayName: "Notes", rootPath: workspace.appendingPathComponent("Notes").path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let prose = String(repeating: "Check the exposure.\n\n", count: 100)
        _ = try writeUTF8(prose + "```mermaid\ngraph LR\nA --> B\n```\n\n" + prose, to: id.relativePath, in: library.rootURL)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.openDocument(id)
        await flushDocumentWork(store)
        let first = try XCTUnwrap(store.renderedDocument?.mermaidDiagrams.first)
        let origin = DiagramWindowOrigin(document: id, revision: store.currentDocumentRevision, diagramID: first.id,
                                         ordinal: 1, source: first.source, section: nil)
        // Return while the workspace still has an unconsumed default Live intent.
        await store.showDiagramInDocument(origin)
        await store.presentDefaultMarkdownMode()
        await store.sourceEditor.waitForEditorOpen()
        XCTAssertEqual(store.sourceEditor.mode, .read)
        XCTAssertFalse(store.showSourceView)
        let reader = makeView(loaded: try XCTUnwrap(store.loadedDocument), rendered: store.renderedDocument,
                              passage: store.passageSelection, service: makeService(renderer: FakeRenderer()))
        let coordinator = reader.makeCoordinator()
        let scroll = coordinator.makeScrollView()
        defer { SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator) }
        scroll.frame = NSRect(x: 0, y: 0, width: 760, height: 480)
        coordinator.applyViewUpdate(reader)
        let text = try XCTUnwrap(coordinator.textView)
        let layout = try XCTUnwrap(coordinator.layoutManager)
        let container = try XCTUnwrap(text.textContainer)
        func diagramIsVisible() -> Bool {
            let rect = scroll.contentView.bounds.offsetBy(dx: -text.textContainerOrigin.x, dy: -text.textContainerOrigin.y)
            let glyphs = layout.glyphRange(forBoundingRect: rect, in: container)
            let visible = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
            return NSIntersectionRange(visible, first.attachmentRange).length > 0
        }
        XCTAssertFalse(diagramIsVisible())
        coordinator.applyScrollTarget(try XCTUnwrap(store.pendingScrollTarget))
        XCTAssertTrue(diagramIsVisible())
    }

    func testLargeDocumentJumpIntoLowerHalfOfLongDiagramMountsIt() async throws {
        let prose = String(repeating: "An ordinary paragraph of introductory text. ", count: 3_100)
        let lines = String(repeating: "    %% Description of a node in the graph.\n", count: 220)
        let source = prose + "\n\n```mermaid\ngraph TD\n" + lines + "    A --> B\n```\n\n" + prose
        let renderer = FakeRenderer()
        let service = makeService(renderer: renderer)
        let (_, _, rendered, coordinator, scrollView) = try await openReader(markdown: source, service: service)
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }
        let controller = try XCTUnwrap(coordinator.mermaidController)
        let textView = try XCTUnwrap(coordinator.textView)
        let manager = try XCTUnwrap(coordinator.layoutManager)
        XCTAssertTrue(manager.allowsNonContiguousLayout)
        let diagram = try XCTUnwrap(rendered.mermaidDiagrams.first)
        XCTAssertGreaterThan(diagram.range.location, 131_072)
        let target = NSRange(location: NSMaxRange(diagram.sourceRange) - 100, length: 10)
        textView.scrollRangeToVisible(target)
        controller.handleViewportChanged()
        XCTAssertNotNil(controller.slots.first?.overlayView)
        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
    }

    private func diagrams(_ count: Int, separatedBy gap: String) -> String {
        (0..<count).map { "```mermaid\nflowchart LR\n    N\($0)A --> N\($0)B\n```" }.joined(separator: "\n\n\(gap)\n\n")
    }

    private func loadingDiagrams(in controller: MermaidReaderController) -> [String] {
        controller.slots.filter { if case .loading = $0.state { true } else { false } }.map(\.descriptor.id)
    }

    /// Diagram positions in the text view, before any of them has rendered.
    private func diagramRects(_ rendered: RenderedMarkdownDocument, in coordinator: SelectableReaderView.Coordinator) throws -> [NSRect] {
        let view = try XCTUnwrap(coordinator.textView)
        let layout = try XCTUnwrap(coordinator.layoutManager)
        let container = try XCTUnwrap(view.textContainer)
        layout.ensureLayout(for: container)
        return rendered.mermaidDiagrams.map {
            layout.boundingRect(forGlyphRange: layout.glyphRange(forCharacterRange: $0.range, actualCharacterRange: nil), in: container)
                .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
        }
    }

    func testDenseDiagramsBoundTheControllersOwnWork() async throws {
        let renderer = FakeRenderer()
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: diagrams(40, separatedBy: "Next."), frame: NSRect(x: 0, y: 0, width: 760, height: 3_000), service: makeService(renderer: renderer)
        )
        defer { SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator) }
        let controller = try XCTUnwrap(coordinator.mermaidController)
        let rects = try diagramRects(rendered, in: coordinator)
        let visible = scroll.contentView.bounds
        // More diagrams qualify than the reader may render or mount at once.
        XCTAssertGreaterThan(rects.filter { $0.intersects(visible) }.count, MermaidReaderController.maxConcurrentRenders)
        XCTAssertGreaterThan(rects.filter { $0.intersects(visible.insetBy(dx: 0, dy: -4_500)) }.count, MermaidReaderController.maxMountedOverlays)
        controller.handleViewportChanged()
        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        // The service runs one job at a time, so count what the reader submitted.
        XCTAssertEqual(loadingDiagrams(in: controller).count, 2)
        XCTAssertEqual(controller.slots.filter { $0.overlayView != nil }.count, 12)
        let last = try XCTUnwrap(controller.slots.last)
        XCTAssertNil(last.overlayView)
        guard case .pending = last.state else { return XCTFail("A distant diagram must wait.") }
    }

    func testNearbyDiagramWaitsUntilItIsVisible() async throws {
        let filler = Array(repeating: "Filler prose below the diagrams.", count: 80).joined(separator: "\n\n")
        let renderer = FakeRenderer()
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: diagrams(2, separatedBy: "One.\n\nTwo.\n\nThree.") + "\n\n" + filler,
            frame: NSRect(x: 0, y: 0, width: 760, height: 120), service: makeService(renderer: renderer)
        )
        defer { SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator) }
        let controller = try XCTUnwrap(coordinator.mermaidController)
        let rects = try diagramRects(rendered, in: coordinator)
        guard rects.count == 2 else { return XCTFail("Expected both diagrams, not \(rects.count)") }
        // End the viewport just above the second diagram.
        // Start from the top first, because resizing already tells the reader what is visible.
        scroll.contentView.scroll(to: .zero)
        scroll.frame.size.height = rects[1].minY - 30
        scroll.layoutSubtreeIfNeeded()
        XCTAssertLessThan(scroll.contentView.bounds.maxY, rects[1].minY - 10, "The second diagram must start out of view.")
        controller.handleViewportChanged()
        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        await mainQueueTurn()
        XCTAssertEqual(loadingDiagrams(in: controller), ["mermaid-0"], "A visible render leaves no room for prefetching.")

        scroll.contentView.scroll(to: NSPoint(x: 0, y: rects[1].minY - 10))
        controller.handleViewportChanged()
        XCTAssertTrue(loadingDiagrams(in: controller).contains("mermaid-1"))
        let requests = await renderer.requests
        let first = try XCTUnwrap(requests.first)
        XCTAssertTrue(first.source.contains("N0A"))
        await renderer.complete(first.id, with: .success(try makeSnapshot(width: 360, height: 180)))
        let advanced = await waitUntil { await renderer.requests.count == 2 }
        XCTAssertTrue(advanced)
        let next = await renderer.requests.last
        XCTAssertTrue(next?.source.contains("N1A") == true)
    }

    func testVisibleFirstPrioritizationBoundedResourcesAndMemoryCacheHit() async throws {
        let filler = Array(repeating: "Filler prose separating diagrams vertically.", count: 16).joined(separator: "\n\n")
        let md = (0..<18).map { "## S\($0)\n\n```mermaid\nflowchart LR\n    N\($0)A --> N\($0)B\n```\n\n\(filler)" }.joined(separator: "\n\n")
        let light = AppearancePreferences.default.snapshot(for: .light)
        let dark = AppearancePreferences.default.snapshot(for: .dark)
        let renderer = FakeRenderer()
        let service = makeService(renderer: renderer)
        let (root, loaded, rendered, coordinator, scrollView) = try await openReader(
            markdown: md, theme: light, frame: NSRect(x: 0, y: 0, width: 760, height: 340), service: service
        )
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }

        XCTAssertEqual(rendered.mermaidDiagrams.count, 18)
        let controller = try XCTUnwrap(coordinator.mermaidController)
        XCTAssertLessThanOrEqual(controller.slots.filter { $0.overlayView != nil }.count, MermaidReaderController.maxMountedOverlays)

        let started = await waitUntil { await renderer.requests.count >= 1 }
        XCTAssertTrue(started)
        try? await Task.sleep(nanoseconds: 30_000_000)

        let requests = await renderer.requests
        let maxConc = await renderer.maxConcurrency
        XCTAssertLessThanOrEqual(maxConc, MermaidReaderController.maxConcurrentRenders)
        XCTAssertTrue(requests.first?.source.contains("N0A") == true)
        XCTAssertFalse(requests.contains { $0.source.contains("N17A") })

        let firstReq = try XCTUnwrap(requests.first)
        await renderer.complete(firstReq.id, with: .success(try makeSnapshot(width: 360, height: 180)))
        let firstDone = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(firstDone)

        // A distant card must not pin its image after the shared cache evicts it.
        let textView = try XCTUnwrap(coordinator.textView)
        let manager = try XCTUnwrap(coordinator.layoutManager)
        manager.ensureLayout(for: try XCTUnwrap(textView.textContainer))
        let originalOrigin = scrollView.contentView.bounds.origin
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: textView.bounds.height / 2))
        controller.handleViewportChanged()
        XCTAssertNil(controller.slot(for: "mermaid-0")?.state.renderedImage)
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.lastRenderedSize, CGSize(width: 360, height: 180))
        scrollView.contentView.scroll(to: originalOrigin)
        controller.handleViewportChanged()
        XCTAssertTrue(controller.slot(for: "mermaid-0")?.isShowingDiagram == true)

        // Switching Light -> Dark -> Light reuses the memory cache synchronously for diagram 0 without re-rendering it.
        let (_, renderedDark) = try await renderMarkdown(md, in: root, theme: dark, width: 680)
        coordinator.applyViewUpdate(makeView(loaded: loaded, rendered: renderedDark, theme: dark, service: service))
        func shownSize() -> CGSize? { controller.slot(for: "mermaid-0").flatMap { $0.isShowingDiagram ? $0.state.renderedImage?.size : nil } }
        XCTAssertNil(shownSize(), "The light image must not stay in a dark reader.")
        let isDark = { (request: FakeRenderer.Request) in request.source.contains("N0A") && request.theme == MermaidThemeStyle(snapshot: dark) }
        let darkStarted = await waitUntil { await renderer.requests.contains(where: isDark) }
        XCTAssertTrue(darkStarted)
        let darkRequest = await renderer.requests.first(where: isDark)
        await renderer.complete(try XCTUnwrap(darkRequest).id, with: .success(try makeSnapshot(width: 300, height: 150)))
        let darkShown = await waitUntil { shownSize() == CGSize(width: 300, height: 150) }
        XCTAssertTrue(darkShown)
        let countBeforeReturn = await renderer.requests.filter { $0.source.contains("N0A") && $0.theme == MermaidThemeStyle(snapshot: light) }.count
        XCTAssertEqual(countBeforeReturn, 1)

        let (_, renderedLightAgain) = try await renderMarkdown(md, in: root, theme: light, width: 680)
        coordinator.applyViewUpdate(makeView(loaded: loaded, rendered: renderedLightAgain, theme: light, service: service))
        let cachedBack = await waitUntil { shownSize() == CGSize(width: 360, height: 180) }
        XCTAssertTrue(cachedBack)
        let lightCountAfterReturn = await renderer.requests.filter { $0.source.contains("N0A") && $0.theme == MermaidThemeStyle(snapshot: light) }.count
        XCTAssertEqual(lightCountAfterReturn, 1)
    }

    func testReflowPreservesOverlayIdentityPreciseThemeWidthLimitsAndRejectsStaleResults() async throws {
        // Width and scale clamping stays within MermaidSnapshotService limits.
        let tiny = MermaidReaderController.clampedRequestMetrics(rawWidth: 40, rawScale: 0.25)
        XCTAssertEqual(tiny.width, 120)
        XCTAssertEqual(tiny.scalePercent, 100)
        let huge = MermaidReaderController.clampedRequestMetrics(rawWidth: 10_000, rawScale: 2.0)
        XCTAssertEqual(huge.width, 2_048)
        XCTAssertEqual(huge.scalePercent, 200)
        let invalid = MermaidReaderController.clampedRequestMetrics(rawWidth: .nan, rawScale: .infinity)
        XCTAssertGreaterThanOrEqual(invalid.width, 120)
        XCTAssertEqual(invalid.scalePercent, 200)
        XCTAssertLessThanOrEqual(invalid.width * invalid.scalePercent, 100 * MermaidSnapshotConfiguration.maxPixelDimension)

        let md = "# Reflow\n\n```mermaid\nsequenceDiagram\n    Reader->>Cache: Lookup\n```\n"
        let light = AppearancePreferences.default.snapshot(for: .light)
        let dark = AppearancePreferences.default.snapshot(for: .dark)
        let renderer = FakeRenderer(honorCancellation: false)
        let service = makeService(renderer: renderer)
        let (root, loaded, _, coordinator, scrollView) = try await openReader(
            markdown: md, theme: light, width: 680, service: service
        )
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }

        let controller = try XCTUnwrap(coordinator.mermaidController)
        let overlay = try XCTUnwrap(controller.slot(for: "mermaid-0")?.overlayView)
        let firstStarted = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(firstStarted)
        let firstReq = await renderer.requests.first
        let staleReq = try XCTUnwrap(firstReq)
        XCTAssertEqual(staleReq.theme, MermaidThemeStyle(snapshot: light))

        let (_, renderedDark) = try await renderMarkdown(md, in: root, theme: dark, width: 560)
        coordinator.applyViewUpdate(makeView(loaded: loaded, rendered: renderedDark, theme: dark, service: service))
        XCTAssertTrue(controller.slot(for: "mermaid-0")?.overlayView === overlay)

        // Completing the stale Light render must not display stale output or fail the Dark slot; it drains the Dark render next.
        await renderer.complete(staleReq.id, with: .success(try makeSnapshot(width: 200, height: 100)))
        let secondStarted = await waitUntil { await renderer.requests.count == 2 }
        XCTAssertTrue(secondStarted)
        XCTAssertNil(controller.slot(for: "mermaid-0")?.state.renderedImage)
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.state.isFailed, false)

        let lastReq = await renderer.requests.last
        let darkReq = try XCTUnwrap(lastReq)
        XCTAssertEqual(darkReq.theme, MermaidThemeStyle(snapshot: dark))
        await renderer.complete(darkReq.id, with: .success(try makeSnapshot(width: 360, height: 190)))
        let darkOK = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(darkOK)

        let genBefore = controller.generation
        let container = try XCTUnwrap(coordinator.textView?.textContainer)
        container.widthTracksTextView = false
        container.size.width += 4
        controller.handleViewportChanged()
        coordinator.applyViewUpdate(makeView(loaded: loaded, rendered: renderedDark, theme: dark, findRevision: 1, service: service))
        XCTAssertEqual(controller.generation, genBefore, "A four-point resize followed by Find should reuse the diagram")
        XCTAssertTrue(controller.slots.first?.isShowingDiagram == true)
        coordinator.applyViewUpdate(makeView(loaded: loaded, rendered: nil, isSourceMode: true, theme: dark, service: service))
        XCTAssertTrue(controller.slots.isEmpty)
        XCTAssertNil(coordinator.mermaidController)
        XCTAssertGreaterThan(controller.generation, genBefore)
    }

    func testEditedNoteRejectsOldViewportEvenWhenLengthMatches() async throws {
        let prose = String(repeating: "Along the shore.\n\n", count: 35)
        let (_, _, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Start\n\n\(prose)## Finish\n\nEnd", service: makeService(renderer: FakeRenderer())
        )
        var anchor = rendered.makeReadingAnchor(atCharacterOffset: 0, scrollFraction: 1)
        // A same-length edit moved Start from the bottom to the top.
        anchor.characterOffset = rendered.attributedString.length - 1
        anchor.viewport = .init(revision: "before-edit", length: rendered.attributedString.length, lineY: 10)
        coordinator.applyScrollTarget(.characterOffset(anchor.characterOffset))
        let atEnd = await waitUntil { scroll.contentView.bounds.minY > 0 }
        XCTAssertTrue(atEnd)
        coordinator.applyScrollTarget(.anchor(anchor))
        let remapped = await waitUntil { scroll.contentView.bounds.minY == 0 }
        XCTAssertTrue(remapped)
    }

    func testRestoredViewportSurvivesLateDiagramAndYieldsToNewNavigation() async throws {
        let renderer = FakeRenderer()
        var reports: [Double] = []
        let prose = String(repeating: "The shore was quiet.\n\n", count: 8)
        let (_, loaded, rendered, coordinator, scroll) = try await openReader(
            markdown: "# Top\n\n\(prose)## Exposure\n\n```mermaid\nflowchart LR\n    A --> B\n```\n\nEnd",
            frame: NSRect(x: 0, y: 0, width: 760, height: 460), onPosition: { _, fraction in reports.append(fraction) }, service: makeService(renderer: renderer)
        )
        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        let request = await renderer.requests.first
        let heading = try XCTUnwrap(rendered.headings.last)
        var anchor = rendered.makeReadingAnchor(atCharacterOffset: heading.range.location, scrollFraction: 0.5)
        anchor.viewport = .init(revision: loaded.contentRevision, length: rendered.attributedString.length, lineY: 36)
        coordinator.applyScrollTarget(.anchor(anchor))
        let applied = await waitUntil { !coordinator.isApplyingProgrammaticUpdate }
        XCTAssertTrue(applied)
        let initial = scroll.contentView.bounds.minY
        coordinator.flushReadingPosition()
        try await Task.sleep(for: .milliseconds(160))
        XCTAssertTrue(reports.isEmpty, "Never save the temporary position of the placeholder")
        await renderer.complete(try XCTUnwrap(request).id, with: .success(try makeSnapshot(width: 440, height: 600)))
        let expanded = await waitUntil { coordinator.mermaidController?.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(expanded)
        let view = try XCTUnwrap(coordinator.textView)
        let layout = try XCTUnwrap(coordinator.layoutManager)
        let line = layout.lineFragmentRect(forGlyphAt: layout.glyphIndexForCharacter(at: heading.range.location), effectiveRange: nil)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, initial + 20)
        XCTAssertEqual(line.minY + view.textContainerOrigin.y - scroll.contentView.bounds.minY, 36, accuracy: 1)
        anchor.scrollFraction = 1
        coordinator.applyScrollTarget(.anchor(anchor))
        let atEnd = await waitUntil { abs(scroll.contentView.bounds.maxY - view.frame.height) < 1 }
        XCTAssertTrue(atEnd)
        coordinator.mermaidController?.toggleSourceVisibility(for: "mermaid-0")
        coordinator.mermaidController?.toggleSourceVisibility(for: "mermaid-0")
        XCTAssertEqual(scroll.contentView.bounds.maxY, view.frame.height, accuracy: 1)
        coordinator.applyScrollTarget(.anchor(anchor))
        coordinator.applyScrollTarget(.characterOffset(0))
        let returned = await waitUntil { scroll.contentView.bounds.minY == 0 }
        XCTAssertTrue(returned)
    }

    func testScrollAnchorPreservedAndZoomWindowSafety() async throws {
        let prose = Array(repeating: "Anchor prose below the diagram that must stay stationary.", count: 16).joined(separator: "\n\n")
        let renderer = FakeRenderer()
        let service = makeService(renderer: renderer)
        let (_, _, _, coordinator, scrollView) = try await openReader(
            markdown: "# Top\n\n```mermaid\nflowchart LR\n    A --> B\n```\n\n\(prose)\n",
            frame: NSRect(x: 0, y: 0, width: 760, height: 260),
            service: service
        )

        let started = await waitUntil { await renderer.requests.count == 1 }
        XCTAssertTrue(started)
        let firstReq = await renderer.requests.first
        let req = try XCTUnwrap(firstReq)

        let (textView, lm) = (try XCTUnwrap(coordinator.textView), try XCTUnwrap(coordinator.layoutManager))
        let container = try XCTUnwrap(textView.textContainer)
        let anchorRange = (textView.string as NSString).range(of: "Anchor prose below the diagram")
        lm.ensureLayout(for: container)
        let anchorY = {
            lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: anchorRange, actualCharacterRange: nil), in: container).minY
                + textView.textContainerOrigin.y
        }
        let yBefore = anchorY()
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, yBefore - 12)))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        let screenOffsetBefore = yBefore - scrollView.contentView.bounds.minY

        await renderer.complete(req.id, with: .success(try makeSnapshot(width: 600, height: 440)))
        let controller = try XCTUnwrap(coordinator.mermaidController)
        let renderedOK = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(renderedOK)
        XCTAssertGreaterThan(anchorY(), yBefore + 80, "A tall snapshot must actually expand the diagram space in TextKit")
        XCTAssertEqual(anchorY() - scrollView.contentView.bounds.minY, screenOffsetBefore, accuracy: 2.0)

        controller.openZoomViewer(for: "mermaid-0")
        let zoom = try XCTUnwrap(controller.zoomWindowController)
        XCTAssertEqual(zoom.activeDiagramID, "mermaid-0")
        XCTAssertEqual(zoom.window?.title, "Top")
        XCTAssertEqual(zoom.window?.subtitle, "note.md · Diagram 1")
        XCTAssertEqual(zoom.window?.appearance?.name, .aqua)

        zoom.applyTheme(AppearancePreferences.default.snapshot(for: .dark))
        XCTAssertEqual(zoom.window?.appearance?.name, .darkAqua)

        zoom.resetActualSize()
        XCTAssertEqual(zoom.currentMagnification, 1.0, accuracy: 0.01)

        // Diagram-mode shortcuts accept bare/Cmd zoom and bare arrows, but ignore Cmd+Arrow.
        XCTAssertTrue(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 123, characters: "", modifiers: [.numericPad, .function])))
        XCTAssertFalse(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 123, characters: "", modifiers: [.command, .numericPad, .function])))
        XCTAssertTrue(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 24, characters: "=", modifiers: [.command])))
        let zoomed = zoom.currentMagnification
        XCTAssertGreaterThan(zoomed, 1.0)
        for invalid in [CGFloat.nan, 0] {
            zoom.setMagnification(invalid)
            XCTAssertEqual(zoom.currentMagnification, zoomed, accuracy: 0.001, "\(invalid) must leave the zoom unchanged.")
        }
        XCTAssertTrue(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 27, characters: "-", modifiers: [.command])))
        XCTAssertEqual(zoom.currentMagnification, 1.0, accuracy: 0.05)
        XCTAssertTrue(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 24, characters: "=")))
        XCTAssertGreaterThan(zoom.currentMagnification, 1.0)
        XCTAssertTrue(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 27, characters: "-")))
        XCTAssertEqual(zoom.currentMagnification, 1.0, accuracy: 0.05)

        // Source mode must not hijack Cmd+C, arrows, or zoom keys.
        zoom.toggleSourceView()
        XCTAssertTrue(zoom.isShowingSource)
        XCTAssertFalse(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 8, characters: "c", modifiers: [.command])))
        XCTAssertFalse(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 24, characters: "=", modifiers: [])))
        XCTAssertFalse(zoom.handleKeyEvent(try makeKeyEvent(keyCode: 124, characters: "", modifiers: [])))
        zoom.toggleSourceView()
        XCTAssertFalse(zoom.isShowingSource)

        SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator)
        XCTAssertNil(coordinator.mermaidController)
    }
}
