import AppKit
import CoreGraphics
import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkRendering
import SwiftUI
import WebKit
import XCTest

@MainActor
final class AccessibilityAndKeyboardTests: XCTestCase {
    // MARK: - Helpers

    private actor ImmediateMermaidRenderer: MermaidSnapshotRendering {
        nonisolated let rendererVersion = "a11y-test-mermaid-v1"
        private let result: Result<MermaidSnapshot, MermaidFailureReason>

        init(result: Result<MermaidSnapshot, MermaidFailureReason>) {
            self.result = result
        }

        func render(
            source: String,
            theme: MermaidThemeStyle,
            targetWidth: CGFloat,
            scale: CGFloat
        ) async -> Result<MermaidSnapshot, MermaidFailureReason> {
            result
        }
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = try makeTempDirectory(prefix: prefix)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func waitUntil(
        timeout: TimeInterval = 3.0,
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await condition()
    }

    private func makeReaderView(
        documentID: DocumentID?,
        documentURL: URL?,
        rendered: RenderedMarkdownDocument? = nil,
        sourceText: String? = "Sample paragraph.",
        sourceRevision: String? = "rev-1",
        isSourceMode: Bool = true,
        theme: ResolvedThemeSnapshot,
        service: MermaidSnapshotService? = nil
    ) -> SelectableReaderView {
        SelectableReaderView(
            documentID: documentID,
            documentURL: documentURL,
            renderedDocument: rendered,
            sourceText: sourceText,
            sourceRevision: sourceRevision,
            documentFormat: .markdown,
            isSourceMode: isSourceMode,
            themeSnapshot: theme,
            findMatches: [],
            activeFindMatchIndex: 0,
            findRevision: 0,
            scrollTarget: nil,
            scrollRequestRevision: 0,
            mermaidSnapshotService: service,
            onContentWidthChange: { _ in },
            onReadingPositionChange: { _, _ in },
            onLinkTap: { _ in }
        )
    }

    // MARK: - 1. SelectableReaderView Appearance, VoiceOver Labels & Narrow/Wide Insets

    func testButtonAndWarningContrastInBuiltInAndMidToneCustomPalettes() {
        for theme in ThemeCatalog.builtInThemes {
            let colors = ThemeCatalog.resolveColors(for: theme)
            XCTAssertGreaterThanOrEqual(colors.accent.contrastRatio(with: colors.accent.contrastingText), 4.5, theme.name)
            for surface in [colors.readerBackground, colors.sidebarBackground, colors.windowBackground] {
                XCTAssertGreaterThanOrEqual(surface.contrastRatio(with: surface.warningText), 4.5, theme.name)
            }
        }
        for tone in stride(from: 0.0, through: 1.0, by: 0.01) {
            let color = HexColor(red: tone, green: tone, blue: tone)
            XCTAssertGreaterThanOrEqual(color.contrastRatio(with: color.contrastingText), 4.5)
            XCTAssertGreaterThanOrEqual(color.contrastRatio(with: color.warningText), 4.5)
        }
    }

    func testSelectableReaderTracksLightDarkAppearanceVoiceOverLabelAndNarrowWideInsets() throws {
        let light = AppearancePreferences.default.snapshot(for: .light)
        let dark = AppearancePreferences.default.snapshot(for: .dark)
        let docID = DocumentID(libraryID: UUID(), relativePath: "plans/rollout.md")
        let docURL = URL(fileURLWithPath: "/tmp/plans/rollout.md")

        let initialView = makeReaderView(
            documentID: docID,
            documentURL: docURL,
            isSourceMode: false,
            theme: light
        )
        let coordinator = initialView.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        defer { SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator) }

        let textView = try XCTUnwrap(coordinator.textView)

        scrollView.frame = NSRect(x: 0, y: 0, width: 920, height: 600)
        coordinator.applyViewUpdate(initialView)
        XCTAssertEqual(scrollView.appearance?.name, .aqua)
        XCTAssertEqual(textView.appearance?.name, .aqua)
        XCTAssertEqual(textView.accessibilityRole(), .textArea)
        XCTAssertEqual(textView.accessibilityLabel(), "Document reader: rollout.md")
        XCTAssertGreaterThanOrEqual(textView.textContainerInset.width, 28)

        // Switch to Dark mode and Source view: NSAppearance and accessibility label update immediately.
        let darkSourceView = makeReaderView(
            documentID: docID,
            documentURL: docURL,
            isSourceMode: true,
            theme: dark
        )
        coordinator.applyViewUpdate(darkSourceView)
        XCTAssertEqual(scrollView.appearance?.name, .darkAqua)
        XCTAssertEqual(textView.appearance?.name, .darkAqua)
        XCTAssertEqual(textView.accessibilityLabel(), "Source view: rollout.md")

        // Narrow pane (e.g., 920pt window with Review inspector open) shrinks horizontal padding
        // smoothly and keeps effective text width accurate rather than over-reporting 280pt.
        scrollView.frame = NSRect(x: 0, y: 0, width: 220, height: 500)
        coordinator.updateColumnInsets()
        XCTAssertEqual(textView.textContainerInset.width, 14, accuracy: 0.5)

        let narrowMetrics = SelectableReaderView.Coordinator.columnMetrics(
            viewportWidth: 220,
            desiredColumnWidth: 720
        )
        XCTAssertEqual(narrowMetrics.horizontalPadding, 14)
        XCTAssertEqual(narrowMetrics.effectiveTextWidth, 192)

        let midMetrics = SelectableReaderView.Coordinator.columnMetrics(
            viewportWidth: 350,
            desiredColumnWidth: 720
        )
        XCTAssertEqual(midMetrics.horizontalPadding, 21)
        XCTAssertEqual(midMetrics.effectiveTextWidth, 308)

        let wideMetrics = SelectableReaderView.Coordinator.columnMetrics(
            viewportWidth: 960,
            desiredColumnWidth: 720
        )
        XCTAssertEqual(wideMetrics.horizontalPadding, 120)
        XCTAssertEqual(wideMetrics.effectiveTextWidth, 720)
    }

    private func axRole(of element: Any) -> String? {
        if let proto = element as? any NSAccessibilityProtocol,
           let role = proto.accessibilityRole() {
            return role.rawValue
        }
        let object = element as AnyObject
        let selector = NSSelectorFromString("accessibilityAttributeValue:")
        guard object.responds(to: selector) else { return nil }
        return object.perform(selector, with: NSAccessibility.Attribute.role.rawValue)?
            .takeUnretainedValue() as? String
    }

    /// Follows accessibility parents up from a hit, stopping at the reader's text.
    private func reachesOverlay(_ hit: Any, overlay: NSView, before textView: NSView) -> Bool {
        var element: Any? = hit
        for _ in 0..<50 {
            guard let current = element, (current as AnyObject) !== textView else { return false }
            if (current as AnyObject) === overlay { return true }
            element = (current as? any NSAccessibilityProtocol)?.accessibilityParent()
        }
        return false
    }

    private func makeCustomDarkSurfaceLightTaggedSnapshot() -> ResolvedThemeSnapshot {
        let dark = AppearancePreferences.default.snapshot(for: .dark)
        let customTheme = ThemeDefinition(
            id: "custom-midnight-light-tagged",
            name: "Custom Dark Surface",
            appearance: .light,
            group: .custom,
            basePaletteID: dark.theme.id
        )
        return ResolvedThemeSnapshot(
            theme: customTheme,
            colors: dark.colors,
            useExtendedPalette: false,
            typography: dark.typography
        )
    }

    // MARK: - 2. Mermaid Overlay + Mixed Image Attachment AX Hierarchy & Stale Action Guards

    func testMermaidReaderExposesMountedOverlayAndCustomActionsOnDocumentReaderTextView() async throws {
        let root = try makeTempDir(prefix: "MermaidA11y")
        let mdA = "# Architecture\n\nIntro paragraph.\n\n```mermaid\nflowchart LR\n    A --> B\n```\n\nClosing paragraph.\n"
        let mdB = "# Second Doc\n\nDifferent prose.\n\n```mermaid\nflowchart TD\n    X --> Y\n```\n\nEnd prose.\n"
        try Data(mdA.utf8).write(to: root.appendingPathComponent("arch.md"), options: .atomic)
        try Data(mdB.utf8).write(to: root.appendingPathComponent("second.md"), options: .atomic)
        let lib = LibraryRecord(displayName: "Docs", rootPath: root.path)
        let light = AppearancePreferences.default.snapshot(for: .light)
        func load(_ name: String) throws -> LoadedDocument {
            try DocumentLoader.load(documentID: DocumentID(libraryID: lib.id, relativePath: name), in: lib)
        }
        func render(_ loaded: LoadedDocument) async throws -> RenderedMarkdownDocument {
            await MarkdownDocumentRenderer.render(
                document: try XCTUnwrap(loaded.parsedDocument), outline: loaded.outline, snapshot: light, contentWidth: 680
            )
        }
        let loadedA = try load("arch.md")
        let loadedB = try load("second.md")
        let renderedA = try await render(loadedA)
        let renderedB = try await render(loadedB)

        let snapshot = try makeSnapshot(width: 400, height: 200)
        let service = MermaidSnapshotService(
            renderer: ImmediateMermaidRenderer(result: .success(snapshot)),
            configuration: MermaidSnapshotConfiguration(maxDiskEntries: 0, maxDiskBytes: 0)
        )
        let viewA = makeReaderView(
            documentID: loadedA.id,
            documentURL: loadedA.fileURL,
            rendered: renderedA,
            sourceText: loadedA.sourceText,
            sourceRevision: loadedA.contentRevision,
            isSourceMode: false,
            theme: light,
            service: service
        )
        let coordinator = viewA.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        scrollView.frame = NSRect(x: 0, y: 0, width: 760, height: 480)
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()
        defer {
            SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator)
            window.contentView = nil
            window.close()
        }

        coordinator.applyViewUpdate(viewA)
        let controller = try XCTUnwrap(coordinator.mermaidController)
        // Never touch the clipboard of whoever runs the tests.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        controller.pasteboard = board
        let didRenderA = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(didRenderA)

        let textView = try XCTUnwrap(coordinator.textView)
        let storage = try XCTUnwrap(textView.textStorage)

        // Append a real ordinary image attachment cell (informal AXImage proxy) alongside the mounted
        // Mermaid card so we verify mixed attachment + overlay AX hierarchy without losing children.
        let ordinaryImage = try makeSnapshot(width: 48, height: 48, scale: 1.0).makeNSImage()
        let imageAttachment = NSTextAttachment()
        let imageCell = NSTextAttachmentCell(imageCell: ordinaryImage)
        imageCell.attachment = imageAttachment
        imageAttachment.attachmentCell = imageCell
        storage.append(NSAttributedString(string: "\n"))
        storage.append(NSAttributedString(attachment: imageAttachment))
        coordinator.layoutManager?.ensureLayout(for: try XCTUnwrap(textView.textContainer))
        let settledAfterAppend = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(settledAfterAppend)

        let overlay = try XCTUnwrap(controller.slot(for: "mermaid-0")?.overlayView)
        overlay.layoutSubtreeIfNeeded()
        XCTAssertEqual(overlay.accessibilityRole(), .group)
        XCTAssertEqual(overlay.accessibilityLabel(), "Mermaid diagram 1")
        XCTAssertFalse(overlay.subviews.isEmpty, "Hosted Mermaid card should mount visible controls")
        XCTAssertEqual(overlay.rootView.diagramID, "mermaid-0")
        XCTAssertNotNil(overlay.rootView.state.renderedImage)
        XCTAssertFalse(overlay.rootView.showsSourceOverride)

        // Real unignored AX hierarchy must include BOTH the ordinary AXImage proxy AND the hosted
        // Mermaid AXGroup overlay, while excluding AXUnknown placeholder cells (verified via informal AXRole).
        let rawChildren = textView.accessibilityChildren() ?? []
        let unignored = NSAccessibility.unignoredChildren(from: rawChildren)
        let unignoredRoles = unignored.compactMap { axRole(of: $0) }
        XCTAssertTrue(unignored.contains { ($0 as AnyObject) === overlay })
        XCTAssertTrue(
            unignoredRoles.contains(NSAccessibility.Role.image.rawValue),
            "Ordinary image attachment proxy must remain exposed alongside Mermaid overlays; saw \(unignoredRoles)"
        )
        XCTAssertFalse(
            unignoredRoles.contains(NSAccessibility.Role.unknown.rawValue),
            "Mermaid placeholder cells must be ignored instead of surfacing AXUnknown; saw \(unignoredRoles)"
        )

        // Normal text selection stays intact alongside mounted overlays and attachments.
        let proseRange = (textView.string as NSString).range(of: "Intro paragraph.")
        XCTAssertNotEqual(proseRange.location, NSNotFound)
        textView.setSelectedRange(proseRange)
        XCTAssertEqual(textView.selectedRange(), proseRange)

        // Hit-testing over the overlay routes to the diagram overlay instead of stopping at AXTextArea.
        let overlayMidInWindow = textView.convert(
            NSPoint(x: overlay.frame.midX, y: overlay.frame.midY),
            to: nil
        )
        let overlayMidOnScreen = window.convertPoint(toScreen: overlayMidInWindow)
        let hitResult = try XCTUnwrap(textView.accessibilityHitTest(overlayMidOnScreen))
        XCTAssertTrue(
            reachesOverlay(hitResult, overlay: overlay, before: textView)
                || (overlay.accessibilityHitTest(overlayMidOnScreen) as? NSObject)?.isEqual(hitResult) == true,
            "The hit must be the diagram or one of its controls, not \(hitResult)"
        )

        // Custom actions on the Document reader text view reach Source toggle, Copy, and Zoom.
        let actionsDocA = textView.accessibilityCustomActions() ?? []
        let actionNames = actionsDocA.map(\.name)
        XCTAssertTrue(actionNames.contains("Show Mermaid diagram 1 source"))
        XCTAssertTrue(actionNames.contains("Zoom Mermaid diagram 1"))
        XCTAssertTrue(actionNames.contains("Copy Mermaid diagram 1 source"))

        let showSourceDocA = try XCTUnwrap(actionsDocA.first { $0.name == "Show Mermaid diagram 1 source" })
        let zoomDocA = try XCTUnwrap(actionsDocA.first { $0.name == "Zoom Mermaid diagram 1" })
        let copyDocA = try XCTUnwrap(actionsDocA.first { $0.name == "Copy Mermaid diagram 1 source" })

        XCTAssertTrue(showSourceDocA.handler?() == true)
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.isShowingDiagram, false)

        // Repeating the now-ineligible "Show source" action while already in source mode must return false.
        XCTAssertEqual(showSourceDocA.handler?(), false)

        let actionsAfterToggle = textView.accessibilityCustomActions() ?? []
        let showDiagramDocA = try XCTUnwrap(actionsAfterToggle.first { $0.name == "Show rendered Mermaid diagram 1" })
        XCTAssertTrue(showDiagramDocA.handler?() == true)
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.isShowingDiagram, true)

        XCTAssertTrue(zoomDocA.handler?() == true)
        XCTAssertEqual(controller.zoomWindowController?.activeDiagramID, "mermaid-0")
        controller.closeZoomWindow()

        XCTAssertEqual(copyDocA.handler?(), true)
        XCTAssertEqual(
            board.string(forType: .string)?.trimmingCharacters(in: .newlines), "flowchart LR\n    A --> B"
        )
        board.clearContents()
        let cleared = board.changeCount

        // Switch to Document B, which reuses diagram ID "mermaid-0". Stale actions from Doc A must
        // return false and must NOT mutate Document B's diagram.
        let viewB = makeReaderView(
            documentID: loadedB.id,
            documentURL: loadedB.fileURL,
            rendered: renderedB,
            sourceText: loadedB.sourceText,
            sourceRevision: loadedB.contentRevision,
            isSourceMode: false,
            theme: light,
            service: service
        )
        coordinator.applyViewUpdate(viewB)
        let didRenderB = await waitUntil {
            controller.slot(for: "mermaid-0")?.isShowingDiagram == true
                && controller.slot(for: "mermaid-0")?.descriptor.source.contains("X --> Y") == true
        }
        XCTAssertTrue(didRenderB)

        XCTAssertEqual(showSourceDocA.handler?(), false)
        XCTAssertEqual(zoomDocA.handler?(), false)
        XCTAssertEqual(copyDocA.handler?(), false)
        XCTAssertNil(board.string(forType: .string))
        XCTAssertEqual(board.changeCount, cleared, "A stale Copy leaves the clipboard alone")
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.isShowingDiagram, true)
        XCTAssertNil(controller.zoomWindowController)

        let actionsDocB = textView.accessibilityCustomActions() ?? []
        let showSourceDocB = try XCTUnwrap(actionsDocB.first { $0.name == "Show Mermaid diagram 1 source" })

        // Switching to source mode removes the card; previously captured Doc B actions must return false.
        coordinator.applyViewUpdate(makeReaderView(
            documentID: loadedB.id,
            documentURL: loadedB.fileURL,
            rendered: nil,
            sourceText: loadedB.sourceText,
            sourceRevision: loadedB.contentRevision,
            isSourceMode: true,
            theme: light,
            service: service
        ))
        XCTAssertTrue(textView.accessibleOverlayViews.isEmpty)
        XCTAssertNil(textView.accessibilityCustomActions())
        XCTAssertEqual(showSourceDocB.handler?(), false)

        // Custom light-tagged theme with dark readerBackground uses isDarkSurface (.darkAqua).
        let customDarkSurface = makeCustomDarkSurfaceLightTaggedSnapshot()
        coordinator.applyViewUpdate(makeReaderView(
            documentID: loadedB.id,
            documentURL: loadedB.fileURL,
            rendered: nil,
            sourceText: loadedB.sourceText,
            sourceRevision: loadedB.contentRevision,
            isSourceMode: true,
            theme: customDarkSurface,
            service: service
        ))
        XCTAssertEqual(scrollView.appearance?.name, .darkAqua)
        XCTAssertEqual(textView.appearance?.name, .darkAqua)
    }

    /// The reader test proves this card is mounted. This proves its header offers each action.
    func testMermaidCardOffersZoomAndCopyInItsHeader() async throws {
        let image = try makeSnapshot(width: 400, height: 200).makeNSImage()
        for width in [640, 260] as [CGFloat] {
            let card = MermaidDiagramCardView(
                controller: nil, diagramID: "mermaid-0", diagramNumber: 1, state: .rendered(image),
                showsSourceOverride: false, theme: AppearancePreferences.default.snapshot(for: .light)
            )
            publishAccessibility()
            let window = hiddenWindow(card, size: CGSize(width: width, height: 240))
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            for label in ["Zoom Mermaid diagram", "Copy Mermaid source"] {
                let found = await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return self.accessibleButtons(label, in: host).count == 1
                }
                let frames = accessibleButtons(label, in: host)
                XCTAssertTrue(found, "\(label) at \(width): \(frames)")
                guard let frame = frames.first else { continue }
                let card = try screenFrame(of: host)
                XCTAssertGreaterThan(frame.width, 0)
                XCTAssertTrue(card.insetBy(dx: -1, dy: -1).contains(frame), "\(label) at \(width)")
                XCTAssertGreaterThan(frame.midY, card.maxY - MermaidReaderController.headerBarHeight, "\(label) sits in the header")
            }
        }
    }

    // MARK: - 3. Mermaid Zoom Window Canvas Accessibility, Focus Ring, Light/Dark & Resizing

    func testFitShowsEntireTallDiagramAtMinimumWindowSize() throws {
        let zoom = MermaidDiagramZoomWindowController()
        defer { zoom.close() }
        let window = try XCTUnwrap(zoom.window)
        window.setContentSize(NSSize(width: 480, height: 340))
        let image = NSImage(size: NSSize(width: 300, height: 2000))
        zoom.configure(diagramID: "tall", title: "Tall", source: "graph TD", image: image,
                       themeSnapshot: AppearancePreferences.default.snapshot(for: .light), initiallyShowSource: false)
        let content = try XCTUnwrap(window.contentView)
        content.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(firstSubview(of: NSScrollView.self, in: content))
        let canvas = try XCTUnwrap(scroll.documentView)
        zoom.fitDiagramToWindow()
        XCTAssertEqual(canvas.frame.size, image.size)
        XCTAssertTrue(scroll.contentView.bounds.contains(canvas.frame))
        zoom.resetActualSize()
        XCTAssertEqual(zoom.currentMagnification, 1, accuracy: 0.01)
    }

    func testMermaidZoomWindowCanvasAccessibilityFocusRingAndResponsiveResizing() throws {
        let light = AppearancePreferences.default.snapshot(for: .light)
        let customDarkSurface = makeCustomDarkSurfaceLightTaggedSnapshot()
        let image = try makeSnapshot(width: 480, height: 280).makeNSImage()

        let zoom = MermaidDiagramZoomWindowController()
        defer { zoom.close() }

        zoom.configure(
            diagramID: "mermaid-0",
            title: "Mermaid Diagram 1",
            source: "flowchart LR\n    A --> B",
            image: image,
            themeSnapshot: light,
            initiallyShowSource: false
        )

        let window = try XCTUnwrap(zoom.window)
        let contentView = try XCTUnwrap(window.contentView)
        contentView.layoutSubtreeIfNeeded()

        XCTAssertEqual(window.appearance?.name, .aqua)
        XCTAssertEqual(contentView.appearance?.name, .aqua)

        let scrollView = try XCTUnwrap(firstSubview(of: NSScrollView.self, in: contentView))
        let canvas = try XCTUnwrap(scrollView.documentView as? NSImageView)

        XCTAssertEqual(scrollView.appearance?.name, .aqua)
        XCTAssertTrue(canvas.acceptsFirstResponder)
        XCTAssertEqual(canvas.focusRingType, .default)
        XCTAssertEqual(canvas.accessibilityRole(), .image)
        XCTAssertEqual(canvas.accessibilityLabel(), "Mermaid Diagram 1")
        XCTAssertNotNil(canvas.accessibilityHelp())

        zoom.resetActualSize()
        XCTAssertEqual(canvas.accessibilityValue() as? String, "100% zoom")
        XCTAssertTrue(canvas.accessibilityPerformIncrement())
        XCTAssertGreaterThan(zoom.currentMagnification, 1.0)
        XCTAssertEqual(
            canvas.accessibilityValue() as? String,
            "\(Int((zoom.currentMagnification * 100).rounded()))% zoom"
        )
        XCTAssertTrue(canvas.accessibilityPerformDecrement())
        XCTAssertEqual(zoom.currentMagnification, 1.0, accuracy: 0.05)

        let customActions = canvas.accessibilityCustomActions() ?? []
        let names = Set(customActions.map(\.name))
        XCTAssertTrue(names.isSuperset(of: [
            "Pan left", "Pan right", "Pan up", "Pan down",
            "Zoom in", "Zoom out", "Fit to window", "Actual size",
            "Toggle source", "Copy source"
        ]))

        let zoomInAction = try XCTUnwrap(customActions.first { $0.name == "Zoom in" })
        let toggleSource = try XCTUnwrap(customActions.first { $0.name == "Toggle source" })

        XCTAssertTrue(window.makeFirstResponder(canvas))
        XCTAssertTrue(window.firstResponder === canvas)

        // Entering Source mode hides the scroll view, clears canvas focus, rejects canvas zoom actions,
        // and leaves Cmd+C unhandled so source text copy works normally.
        XCTAssertTrue(toggleSource.handler?() == true)
        XCTAssertTrue(zoom.isShowingSource)
        XCTAssertTrue(scrollView.isHidden)
        XCTAssertFalse(window.firstResponder === canvas)
        XCTAssertFalse(canvas.accessibilityPerformIncrement())
        for action in customActions where !["Toggle source", "Copy source"].contains(action.name) {
            XCTAssertEqual(action.handler?(), false, action.name)
        }
        let cmdC = try makeKeyEvent(keyCode: 8, characters: "c", modifiers: .command)
        XCTAssertFalse(zoom.handleKeyEvent(cmdC))

        // Leaving Source mode unhides the scroll view BEFORE returning first responder to canvas.
        XCTAssertTrue(toggleSource.handler?() == true)
        XCTAssertFalse(zoom.isShowingSource)
        XCTAssertFalse(scrollView.isHidden)
        XCTAssertTrue(window.firstResponder === canvas)

        // Custom light-tagged dark surface switches window, host, and scrollView to darkAqua.
        zoom.applyTheme(customDarkSurface)
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        XCTAssertEqual(contentView.appearance?.name, .darkAqua)
        XCTAssertEqual(scrollView.appearance?.name, .darkAqua)

        // Minimum narrow size (480x340) and wide size (1040x720) both lay out cleanly with a single
        // toolbar button tree (no duplicate ViewThatFits shortcuts).
        XCTAssertEqual(window.minSize, NSSize(width: 480, height: 340))
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: false)
        contentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(contentView.bounds.width, 480, accuracy: 1.0)
        XCTAssertGreaterThan(scrollView.bounds.height, 200)
        zoom.fitDiagramToWindow()
        zoom.panBy(dx: 48, dy: -48)
        XCTAssertEqual(scrollView.contentView.bounds.midX, canvas.frame.midX, accuracy: 1)
        XCTAssertEqual(scrollView.contentView.bounds.midY, canvas.frame.midY, accuracy: 1)

        // Once the diagram overflows, the VoiceOver actions really move it.
        zoom.setMagnification(6)
        let clip = scrollView.contentView
        XCTAssertGreaterThan(canvas.frame.width, clip.bounds.width + 58)
        XCTAssertGreaterThan(canvas.frame.height, clip.bounds.height + 58)
        clip.scroll(to: NSPoint(x: canvas.frame.minX + 10, y: canvas.frame.maxY - clip.bounds.height - 10))
        let start = clip.bounds.origin
        for name in ["Pan right", "Pan down"] {
            let action = try XCTUnwrap(customActions.first { $0.name == name })
            XCTAssertEqual(action.handler?(), true, name)
        }
        XCTAssertEqual(clip.bounds.origin.x, start.x + 48, accuracy: 1)
        XCTAssertEqual(clip.bounds.origin.y, start.y - 48, accuracy: 1)

        window.setContentSize(NSSize(width: 1040, height: 720))
        contentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(contentView.bounds.width, 1040, accuracy: 1.0)

        // Reconfiguring to a new diagram or closing invalidates earlier cached custom actions.
        zoom.configure(
            diagramID: "mermaid-1",
            title: "Mermaid Diagram 2",
            source: "flowchart TD\n    C --> D",
            image: image,
            themeSnapshot: customDarkSurface,
            initiallyShowSource: false
        )
        XCTAssertEqual(zoomInAction.handler?(), false)
        XCTAssertEqual(toggleSource.handler?(), false)

        let secondActions = canvas.accessibilityCustomActions() ?? []
        let secondZoomIn = try XCTUnwrap(secondActions.first { $0.name == "Zoom in" })
        window.close()
        XCTAssertNil(zoom.activeDiagramID)
        XCTAssertFalse(canvas.accessibilityPerformIncrement())
        XCTAssertEqual(secondZoomIn.handler?(), false)

        // Reusing the window must never reactivate actions for the old diagram.
        zoom.configure(
            diagramID: "mermaid-2", title: "Diagram 3", source: "flowchart TD\n    E --> F",
            image: image, themeSnapshot: light, initiallyShowSource: false
        )
        XCTAssertTrue(canvas.accessibilityPerformIncrement())
        XCTAssertEqual(secondZoomIn.handler?(), false)
        let thirdZoomIn = try XCTUnwrap(canvas.accessibilityCustomActions()?.first { $0.name == "Zoom in" })
        zoom.dismissOrExitFullScreen()
        XCTAssertNil(zoom.activeDiagramID)
        XCTAssertEqual(thirdZoomIn.handler?(), false)
    }

    func testMermaidZoomToolbarShowsEachActionOnceAndShrinksWhenNarrow() async throws {
        let zoom = MermaidDiagramZoomWindowController()
        defer { zoom.close() }
        zoom.configure(
            diagramID: "mermaid-0", title: "Mermaid Diagram 1", source: "flowchart LR\n    A --> B",
            image: try makeSnapshot(width: 480, height: 280).makeNSImage(),
            themeSnapshot: AppearancePreferences.default.snapshot(for: .light), initiallyShowSource: false
        )
        let window = try XCTUnwrap(zoom.window), content = try XCTUnwrap(window.contentView)
        window.alphaValue = 0
        window.orderBack(nil)

        publishAccessibility()

        let labels = ["Copy Mermaid source", "Toggle full screen"]
        func check(_ size: NSSize, narrowerThan limit: CGFloat) async throws -> CGFloat {
            window.setContentSize(size)
            let settled = await waitUntil {
                content.layoutSubtreeIfNeeded()
                let frames = labels.map { self.accessibleButtons($0, in: content) }
                return frames.allSatisfy { $0.count == 1 } && (frames[0].first?.width ?? .infinity) < limit
            }
            let bounds = try screenFrame(of: content).insetBy(dx: -1, dy: -1)
            for label in labels {
                let frames = accessibleButtons(label, in: content)
                XCTAssertTrue(settled, "\(label) at \(size.width): \(frames)")
                XCTAssertTrue(frames.allSatisfy { $0.width > 0 && bounds.contains($0) }, "\(label) at \(size.width): \(frames)")
            }
            return accessibleButtons(labels[0], in: content).first?.width ?? 0
        }
        let wide = try await check(NSSize(width: 1040, height: 720), narrowerThan: .infinity)
        // The narrow toolbar drops its button titles.
        _ = try await check(NSSize(width: 480, height: 340), narrowerThan: wide)
    }

    // MARK: - 4. Isolated HTML Preview Appearance, AX Container & Highlight Overlay Transparency

    func testIsolatedHTMLPreviewSyncsAppearanceAndAccessibilityAcrossLightDarkAndScriptSetting() async throws {
        let suite = "app.neonink.tests.a11y.html.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = try makeTempDir(prefix: "HTMLA11y")
        defer { defaults.removePersistentDomain(forName: suite) }

        let reportURL = root.appendingPathComponent("benchmark.html")
        let html = "<!doctype html><title>Bench</title><main><h1>Benchmark</h1><p>Latency summary</p></main>"
        try Data(html.utf8).write(to: reportURL, options: .atomic)

        let light = AppearancePreferences.default.snapshot(for: .light)
        let dark = AppearancePreferences.default.snapshot(for: .dark)
        let passageController = PassageSelectionController()

        var finishedGeneration: UInt64?
        var previewState = IsolatedHTMLPreviewState.idle

        func makePreview(theme: ResolvedThemeSnapshot) -> some View {
            IsolatedHTMLPreviewView(
                documentURL: reportURL,
                libraryRootURL: root,
                contentRevision: "rev-1",
                themeSnapshot: theme,
                passageSelectionController: passageController,
                onBlockedNavigation: { _ in },
                onViewSource: {},
                onStateChange: { previewState = $0 },
                onDocumentNavigationDidFinish: { url, revision in
                    XCTAssertEqual(url, reportURL)
                    XCTAssertEqual(revision, "rev-1")
                    finishedGeneration = passageController.documentGeneration
                }
            )
            .defaultAppStorage(defaults)
        }

        let host = NSHostingView(rootView: makePreview(theme: light))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        host.frame = NSRect(x: 0, y: 0, width: 420, height: 480)
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }

        // Both policies load the same revision. Require a fresh navigation and bridge
        // activation before inspecting the mounted page, independent of WKWebView.title updates.
        func loadedPage(
            replacing previous: IsolatedHTMLWebView? = nil,
            line: UInt = #line
        ) async throws -> IsolatedHTMLWebView {
            var page: IsolatedHTMLWebView?
            var content: [String]?
            var scriptError: Error?
            let completed = await waitUntil(timeout: 20) {
                host.layoutSubtreeIfNeeded()
                if case .failed = previewState { return true }
                if page != nil { return content != nil || scriptError != nil }
                guard finishedGeneration == passageController.documentGeneration, passageController.isReady,
                      let current = self.firstSubview(of: IsolatedHTMLWebView.self, in: host),
                      current !== previous, !current.isLoading else { return false }
                page = current
                Task { @MainActor in
                    do {
                        let script = "[document.title, document.querySelector('main')?.textContent]"
                        content = try await current.evaluateJavaScript(script) as? [String] ?? []
                    } catch {
                        scriptError = error
                    }
                }
                return false
            }
            let current = firstSubview(of: IsolatedHTMLWebView.self, in: host)
            if let scriptError { throw scriptError }
            let loaded = try XCTUnwrap(
                completed && content != nil ? page : nil,
                "Expected benchmark.html, state=\(previewState), finishedGeneration=\(String(describing: finishedGeneration)), "
                    + "readingDOM=\(page != nil), "
                    + "bridge=\(passageController.status), url=\(current?.url?.absoluteString ?? "none"), "
                    + "loading=\(current?.isLoading ?? false), reused=\(previous != nil && current === previous)",
                line: line
            )
            XCTAssertEqual(content, ["Bench", "BenchmarkLatency summary"], line: line)
            return loaded
        }

        let webView = try await loadedPage()

        // Apply an active highlight so PassageHTMLHighlightOverlayView mounts above IsolatedHTMLWebView.
        let highlightRange = NSRange(location: 0, length: 9)
        if case .failure(let error) = await passageController.setHighlights([
            PassageHighlight(id: "h1", utf16Range: highlightRange, role: .privateNote)
        ]) {
            XCTFail("Expected highlight to apply on loaded HTML report: \(error)")
        }

        let container = try XCTUnwrap(webView.superview)
        let overlay = try XCTUnwrap(firstSubview(of: PassageHTMLHighlightOverlayView.self, in: container))

        // Container exposes IsolatedHTMLWebView as its sole unignored AX element;
        // the sibling highlight overlay stays completely transparent to AX.
        XCTAssertFalse(container.isAccessibilityElement())
        XCTAssertFalse(overlay.isAccessibilityElement())
        XCTAssertTrue((overlay.accessibilityChildren() ?? []).isEmpty)
        let unignoredChildren = NSAccessibility.unignoredChildren(from: container.accessibilityChildren() ?? [])
        XCTAssertEqual(unignoredChildren.count, 1)
        XCTAssertTrue((unignoredChildren.first as AnyObject?) === webView)

        XCTAssertEqual(container.appearance?.name, .aqua)
        XCTAssertEqual(webView.appearance?.name, .aqua)
        XCTAssertTrue(webView.isAccessibilityElement())
        XCTAssertEqual(webView.accessibilityRole(), .group)
        XCTAssertEqual(webView.accessibilityLabel(), "Isolated HTML preview: benchmark.html")
        XCTAssertEqual(webView.accessibilityValue() as? String, "JavaScript On")

        finishedGeneration = nil
        defaults.set(false, forKey: HTMLPreviewPreferences.javaScriptEnabledKey)
        host.rootView = makePreview(theme: dark)

        let updatedWebView = try await loadedPage(replacing: webView)
        let updatedContainer = try XCTUnwrap(updatedWebView.superview)
        let updatedUnignored = NSAccessibility.unignoredChildren(
            from: updatedContainer.accessibilityChildren() ?? []
        )
        XCTAssertEqual(updatedUnignored.count, 1)
        XCTAssertTrue((updatedUnignored.first as AnyObject?) === updatedWebView)
        XCTAssertEqual(updatedContainer.appearance?.name, .darkAqua)
        XCTAssertEqual(updatedWebView.appearance?.name, .darkAqua)
        XCTAssertEqual(updatedWebView.accessibilityLabel(), "Isolated HTML preview: benchmark.html")
        XCTAssertEqual(updatedWebView.accessibilityValue() as? String, "JavaScript Off")
    }

    // MARK: - 5. Navigate Commands & Keyboard Usability Across Reader -> Review

    func testCompactInspectorRestoresOnlyTheSidebarItHid() {
        var columns = WorkspaceColumns()
        columns.visibility = .all
        columns.reserveInspectorSpace(true)
        XCTAssertEqual(columns.visibility, .doubleColumn)
        columns.reserveInspectorSpace(true, creating: true)
        XCTAssertEqual(columns.visibility, .all)
        columns.reserveInspectorSpace(true, creating: false)
        XCTAssertEqual(columns.visibility, .doubleColumn)
        columns.reserveInspectorSpace(false)
        XCTAssertEqual(columns.visibility, .all)
        columns.visibility = .doubleColumn
        columns.reserveInspectorSpace(true)
        columns.reserveInspectorSpace(false)
        XCTAssertEqual(columns.visibility, .doubleColumn)
        columns.visibility = .all
        columns.reserveInspectorSpace(true)
        columns.visibility = .detailOnly
        columns.reserveInspectorSpace(true, creating: true)
        XCTAssertEqual(columns.visibility, .all)
        columns.reserveInspectorSpace(false)
        XCTAssertEqual(columns.visibility, .detailOnly)
    }

    func testDocumentKeyboardSelectionFollowsFilteredRowsAndPreservesIdentityWhenReordered() {
        let library = UUID()
        let documents = ["Alpha.md", "Beta.md", "Gamma.md"].map { name in
            DocumentItem(id: DocumentID(libraryID: library, relativePath: name), title: name,
                         fileName: name, relativePath: name, directoryPath: "", format: .markdown,
                         fileSize: 0, modifiedAt: nil)
        }
        let highlighted = documents[1].id
        let down = DocumentListView.arrowIndex(in: documents, from: documents[0].id, key: .downArrow, modifiers: [.numericPad])
        XCTAssertEqual(down, 1)
        XCTAssertEqual(DocumentListView.arrowIndex(in: documents, from: documents[1].id, key: .downArrow, modifiers: [.numericPad]), 2)
        XCTAssertNil(DocumentListView.arrowIndex(in: documents, from: documents[1].id, key: .downArrow, modifiers: [.option, .numericPad]))
        XCTAssertEqual(DocumentListView.selection(in: documents, preferred: nil), documents[0].id)
        XCTAssertEqual(DocumentListView.selection(in: documents, preferred: nil, movingBy: 1), highlighted)
        XCTAssertEqual(DocumentListView.selection(in: documents, preferred: nil, movingBy: -1), documents[2].id)
        XCTAssertEqual(DocumentListView.selection(in: [documents[0], documents[2], documents[1]], preferred: highlighted), highlighted)
        XCTAssertEqual(DocumentListView.selection(in: [documents[0]], preferred: highlighted), documents[0].id)
        XCTAssertNil(DocumentListView.selection(in: [], preferred: highlighted))

        let open = documents[0].id
        XCTAssertEqual(DocumentListView.accessibilitySelection(highlighted: highlighted, open: open), highlighted)
        XCTAssertEqual(DocumentListView.accessibilitySelection(highlighted: nil, open: open), open)
    }

    func testDocumentKeyboardSelectionAnnouncesOnlyMovementAndDisambiguatesResults() {
        let id = DocumentID(libraryID: UUID(), relativePath: "Docs/README.md")
        let item = DocumentItem(id: id, title: "Setup", fileName: "README.md", relativePath: "Docs/README.md",
                                directoryPath: "Docs", format: .markdown, fileSize: 0, modifiedAt: nil)
        XCTAssertNil(DocumentListView.selectionAnnouncement(
            for: item, from: 0, to: 0, count: 1, libraryName: "Work", isDuplicate: false, isAllLibraries: false
        ))
        XCTAssertEqual(DocumentListView.selectionAnnouncement(
            for: item, from: 0, to: 1, count: 3, libraryName: "Work", isDuplicate: false, isAllLibraries: false
        ), "Setup, README.md, 2 of 3")
        XCTAssertEqual(DocumentListView.selectionAnnouncement(
            for: item, from: 0, to: 2, count: 3, libraryName: "Work", isDuplicate: true, isAllLibraries: true
        ), "Setup, Docs/README.md, in Work, 3 of 3")
        XCTAssertEqual(DocumentListView.selectionAnnouncement(
            for: item, from: 0, to: 2, count: 3, libraryName: "Work", isDuplicate: true, isAllLibraries: false
        ), "Setup, Docs/README.md, in Work, 3 of 3")
        XCTAssertEqual(DocumentListView.selectionAnnouncement(
            for: item, from: 0, to: 2, count: 3, libraryName: "Work", isDuplicate: false, isAllLibraries: true
        ), "Setup, README.md, in Work, 3 of 3")
    }

    /// Focus a real child button so that a bubbling Return cannot open the selected row.
    private struct PaneKeyFixture: View {
        let pane: WorkspaceMiddlePane
        let focusButton: Bool
        let onButtonFocus: (Bool) -> Void
        let onOpen: (Int) -> Void
        @State private var selection = DocumentListSelection<Int>()
        @FocusState private var buttonFocused: Bool

        var body: some View {
            VStack {
                Button("Mark reviewed") {}
                    .buttonStyle(.plain)
                    .focusable()
                    .focused($buttonFocused)
            }
            .modifier(DocumentListKeyHandler(pane: pane, rows: [0, 1, 2], selection: selection) { index in
                onOpen(index)
                return true
            })
            .onChange(of: focusButton) { _, requested in
                if requested { buttonFocused = true }
            }
            .onChange(of: buttonFocused) { _, focused in onButtonFocus(focused) }
        }
    }

    func testFileCommandsFollowArrowsAcrossScreens() async throws {
        let base = try makeTempDir(prefix: "ArrowNavigation").resolvingSymlinksInPath()
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for i in 1...25 { try Data("Trip".utf8).write(to: root.appendingPathComponent("Trip \(i).md")) }
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let persistence = PersistenceStore(fileURL: base.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .allLibraries, currentDocument: nil, appearance: .default))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let initial = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        let rows = store.visibleDocuments
        guard rows.count == 25 else { return XCTFail("Incomplete library") }
        // Start below the first screen. The next row may be outside the lazy stack.
        store.currentDocumentID = rows[16].id
        let coordinator = AppSceneCoordinator()
        let host = NSHostingView(rootView: DocumentListView(store: store).environment(coordinator))
        let window = mountFocused(host, size: CGSize(width: 340, height: 320))
        defer { window.close() }
        coordinator.requestedPaneFocus = .documents
        let ready = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return coordinator.requestedPaneFocus == nil
        }
        XCTAssertTrue(ready)
        for delta in [1, -1] {
            for index in delta == 1 ? Array(17...24) : Array((0...23).reversed()) {
                try window.sendPaneKey(delta == 1 ? "\u{f701}" : "\u{f700}", delta == 1 ? 125 : 126, modifiers: [.numericPad, .function])
                let focused = await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return store.focusedLibraryItem?.id == rows[index].id
                }
                guard focused else {
                    return XCTFail("Expected \(rows[index].id.relativePath), focused \(store.focusedLibraryItem?.id.relativePath ?? "nothing")")
                }
            }
        }
        try window.sendPaneKey("\r", 36, modifiers: .shift)
        XCTAssertFalse(store.hasPendingReaderOpen)
        try window.sendPaneKey(" ", 49, modifiers: .option)
        XCTAssertFalse(store.hasPendingReaderOpen)
        XCTAssertEqual(store.currentDocumentID, rows[16].id)
        for (key, code) in [("\r", UInt16(36)), (" ", UInt16(49))] {
            try window.sendPaneKey(key, code, modifiers: [.capsLock, .shift])
            XCTAssertFalse(store.hasPendingReaderOpen)
            try window.sendPaneKey(key, code, modifiers: .capsLock)
            XCTAssertTrue(store.hasPendingReaderOpen)
            store.clearActiveDocument()
            XCTAssertFalse(store.hasPendingReaderOpen)
        }
        try window.sendPaneKey("\r", 36)
        let opened = await waitUntil { store.currentDocumentID == rows[0].id }
        XCTAssertTrue(opened)
    }

    func testPaneKeysRespectChildControlsAndRepeatedFocusRequests() async throws {
        for pane in [WorkspaceMiddlePane.reviewInbox, .recentlyChanged] {
            let coordinator = AppSceneCoordinator()
            var opened: [Int] = []
            var buttonFocused = false
            func fixture(_ focusButton: Bool) -> some View {
                PaneKeyFixture(
                    pane: pane, focusButton: focusButton,
                    onButtonFocus: { buttonFocused = $0 }, onOpen: { opened.append($0) }
                ).environment(coordinator)
            }
            let host = NSHostingView(rootView: fixture(false))
            let window = mountFocused(host, size: CGSize(width: 300, height: 220))
            defer { window.close() }
            func focusList() async {
                coordinator.requestedPaneFocus = pane
                let focused = await waitUntil {
                    host.layoutSubtreeIfNeeded()
                    return coordinator.requestedPaneFocus == nil && !buttonFocused
                }
                XCTAssertTrue(focused)
            }
            await focusList()
            try window.sendPaneKey("\u{f701}", 125, modifiers: [.numericPad, .function])
            try window.sendPaneKey("\r", 36)
            XCTAssertEqual(opened, [1])

            host.rootView = fixture(true)
            let childHasFocus = await waitUntil {
                host.layoutSubtreeIfNeeded()
                return buttonFocused
            }
            XCTAssertTrue(childHasFocus)
            try window.sendPaneKey("\u{f701}", 125)
            try window.sendPaneKey("\r", 36)
            XCTAssertEqual(opened, [1])

            await focusList()
            try window.sendPaneKey("\u{f700}", 126, modifiers: .option)
            try window.sendPaneKey("\r", 36, modifiers: .shift)
            try window.sendPaneKey("\r", 36)
            XCTAssertEqual(opened, [1, 1])
        }
    }

    func testNavigateCommandsExitDistractionFreeAndDoNotClashWithEditorShortcuts() throws {
        let dir = try makeTempDir(prefix: "NavCommandsA11y")
        let persistence = PersistenceStore(fileURL: dir.appendingPathComponent("state.json"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)

        store.isDistractionFree = true
        store.showOutline = false
        NeonInkCommands.performToggleInspectorCommand(on: store)
        XCTAssertFalse(store.isDistractionFree)
        XCTAssertTrue(store.showOutline)

        NeonInkCommands.performToggleInspectorCommand(on: store)
        XCTAssertFalse(store.showOutline)

        store.isDistractionFree = true
        NeonInkCommands.performShowBacklinksCommand(on: store)
        XCTAssertFalse(store.isDistractionFree)
        XCTAssertTrue(store.showOutline)
        XCTAssertEqual(store.selectedInspectorTab, .backlinks)

        store.hideInspector()
        XCTAssertFalse(store.showOutline)
        store.isDistractionFree = true
        NeonInkCommands.performShowReviewCommand(on: store)
        XCTAssertFalse(store.isDistractionFree)
        XCTAssertTrue(store.showOutline)
        XCTAssertEqual(store.selectedInspectorTab, .review)

        let coordinator = AppSceneCoordinator()
        for pane in [WorkspaceMiddlePane.reviewInbox, .recentlyChanged, .documents, .search] {
            store.isDistractionFree = true
            coordinator.showPane(pane, in: store)
            XCTAssertFalse(store.isDistractionFree)
            XCTAssertEqual(store.middlePane, pane)
            XCTAssertEqual(coordinator.requestedPaneFocus, pane)
        }

        // New Shift+Cmd+L (Documents) and Shift+Cmd+R (Recently Changed) must not clash with editor shortcuts.
        XCTAssertNil(
            EditorShortcutMatcher.match(
                charactersIgnoringModifiers: "l",
                keyCode: 37,
                modifiers: [.command, .shift]
            )
        )
        XCTAssertNil(
            EditorShortcutMatcher.match(
                charactersIgnoringModifiers: "r",
                keyCode: 15,
                modifiers: [.command, .shift]
            )
        )
    }

    // MARK: - 6. Review Inspector Escape Dismissal & Draft Preservation

    func testReviewEscapeDismissesConfirmationsAndUnmodifiedInlineEditorsWithoutLosingDrafts() {
        let docID = "lib:plan.md"
        let noteID = UUID()
        let threadID = UUID()
        let noteTarget = ReviewAnnotationTarget(id: noteID, kind: .privateNote)
        let note = ReviewPrivateNoteItem(
            id: noteID,
            quote: "Rollback step",
            body: "Initial text",
            timestampLabel: "Just now"
        )
        let selection = ReviewSelectionContext(
            selectionID: "sel-1",
            documentID: docID,
            revision: ReviewRevisionToken(revision: "abc123", revisionGeneration: 1),
            quote: "Rollback step"
        )

        var store = ReviewInspectorDraftStore()
        store.openComposer(for: docID, selection: selection)
        store.beginEditingNote(note, documentID: docID)
        store.openReply(for: threadID, documentID: docID)
        store.requestDeleteConfirmation(target: noteTarget, documentID: docID)

        // 1. Delete confirmation dismisses first.
        XCTAssertEqual(store.dismissOnEscape(for: docID), .deleteConfirmation)
        XCTAssertNil(store.bucket(for: docID).pendingDelete)

        // 2. Reattach strip dismisses ahead of open inline editors.
        store.beginReattach(target: noteTarget, documentID: docID)
        XCTAssertEqual(store.dismissOnEscape(for: docID), .reattach)
        XCTAssertNil(store.bucket(for: docID).activeReattach)

        // Dirty focus must not fall through to any of the empty editors.
        store.updateReplyBody("Draft", threadID: threadID, documentID: docID)
        let beforeEscape = store.bucket(for: docID)
        XCTAssertNil(store.dismissOnEscape(for: docID, focusedEditor: .threadReply(threadID)))
        XCTAssertEqual(store.bucket(for: docID), beforeEscape)
        store.updateReplyBody("", threadID: threadID, documentID: docID)
        store.updateComposerBody("Draft", for: docID)
        XCTAssertEqual(store.dismissOnEscape(for: docID, focusedEditor: .composer), .editor)
        XCTAssertFalse(store.bucket(for: docID).composer.isExpanded)
        XCTAssertEqual(store.bucket(for: docID).composer.body, "Draft")
        store.resumeComposer(for: docID)
        XCTAssertNotNil(store.bucket(for: docID).noteEdits[noteID])
        XCTAssertNotNil(store.bucket(for: docID).replies[threadID])
        store.updateComposerBody("", for: docID)

        // 3. Focused unmodified note edit dismisses cleanly.
        XCTAssertEqual(
            store.dismissOnEscape(for: docID, focusedEditor: .privateNoteEdit(noteID)),
            .editor
        )
        XCTAssertNil(store.bucket(for: docID).noteEdits[noteID])

        // 4. Focused empty reply dismisses cleanly.
        XCTAssertEqual(
            store.dismissOnEscape(for: docID, focusedEditor: .threadReply(threadID)),
            .editor
        )
        XCTAssertNil(store.bucket(for: docID).replies[threadID])

        // 5. Empty composer dismisses cleanly.
        XCTAssertEqual(store.dismissOnEscape(for: docID), .editor)
        XCTAssertFalse(store.bucket(for: docID).composer.isExpanded)

        // 6. Unsent edits, replies, and composer drafts are NEVER discarded by Escape.
        store.openComposer(for: docID, selection: selection)
        store.updateComposerBody("Unsent feedback", for: docID)
        store.beginEditingNote(note, documentID: docID)
        store.updateNoteEditBody("Edited text", noteID: noteID, documentID: docID)
        store.openReply(for: threadID, documentID: docID)
        store.updateReplyBody("Unsent reply", threadID: threadID, documentID: docID)

        for editor in [ReviewEditorFocus.privateNoteEdit(noteID), .threadReply(threadID)] {
            XCTAssertNil(store.dismissOnEscape(for: docID, focusedEditor: editor))
        }
        XCTAssertEqual(store.dismissOnEscape(for: docID, focusedEditor: .composer), .editor)
        XCTAssertFalse(store.bucket(for: docID).composer.isExpanded)
        XCTAssertEqual(store.bucket(for: docID).composer.body, "Unsent feedback")
        XCTAssertEqual(store.bucket(for: docID).noteEdits[noteID]?.body, "Edited text")
        XCTAssertEqual(store.bucket(for: docID).replies[threadID]?.body, "Unsent reply")
    }

    // MARK: - 7. DocumentChangesView Light/Dark, Narrow/Wide & Diff Line Accessibility

    func testDocumentChangesViewLayoutAndVoiceOverLineDescriptionsAcrossLightDarkAndNarrowWide() async throws {
        let light = AppearancePreferences.default.snapshot(for: .light)
        let dark = AppearancePreferences.default.snapshot(for: .dark)
        let prior = "# Migration\n\nStep 1: backup.\nStep 2: cutover.\n"
        let current = "# Migration\n\nStep 1: backup.\nStep 2: verify rollback.\nStep 3: cutover.\n"

        let added = DiffLine(
            id: "a1",
            kind: .added,
            priorLineNumber: nil,
            currentLineNumber: 4,
            text: "Step 2: verify rollback.",
            displayText: "Step 2: verify rollback."
        )
        let removed = DiffLine(
            id: "r1",
            kind: .removed,
            priorLineNumber: 4,
            currentLineNumber: nil,
            text: "Step 2: cutover.",
            displayText: "Step 2: cutover."
        )
        let blank = DiffLine(
            id: "c1",
            kind: .context,
            priorLineNumber: 2,
            currentLineNumber: 2,
            text: "",
            displayText: ""
        )

        XCTAssertEqual(
            DocumentChangesView.accessibilityDescription(for: added, lineNumber: 4),
            "Added, line 4: Step 2: verify rollback."
        )
        XCTAssertEqual(
            DocumentChangesView.accessibilityDescription(for: removed, lineNumber: 4),
            "Removed, line 4: Step 2: cutover."
        )
        XCTAssertEqual(
            DocumentChangesView.accessibilityDescription(for: blank, lineNumber: 2),
            "Unchanged, line 2, blank line"
        )

        func makeChangesView(theme: ResolvedThemeSnapshot) -> DocumentChangesView {
            DocumentChangesView(
                title: "Migration Plan",
                relativePath: "plans/migration.md",
                format: .markdown,
                priorText: prior,
                currentText: current,
                priorLabel: "Baseline (a1b2c3d)",
                currentLabel: "Current (9f8e7d6)",
                themeSnapshot: theme,
                onJumpToCurrentLine: { _, _ in },
                onClose: {}
            )
        }

        let host = NSHostingView(rootView: makeChangesView(theme: light))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 480),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }

        // Bitmaps need an ordered window. Keep it invisible.
        window.alphaValue = 0
        window.orderBack(nil)

        // Side-by-side cells have different fills on either side of the middle. Unified rows have one.
        func splitHeight() throws -> CGFloat {
            host.layoutSubtreeIfNeeded()
            let image = try bitmap(of: host)
            let scale = CGFloat(image.pixelsWide) / host.bounds.width
            let left = Int((host.bounds.midX - 20) * scale), right = Int((host.bounds.midX + 15) * scale)
            let rows = (0..<image.pixelsHigh).filter { row in
                guard let a = image.colorAt(x: left, y: row), let b = image.colorAt(x: right, y: row) else { return false }
                return abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent)
                    + abs(a.blueComponent - b.blueComponent) > 0.05
            }
            return CGFloat(rows.count) / scale
        }

        // Keep a user's Split choice while the sheet changes size and appearance.
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 480)
        host.layoutSubtreeIfNeeded()
        let narrowPicker = try XCTUnwrap(firstSubview(of: NSSegmentedControl.self, in: host))
        XCTAssertEqual(narrowPicker.selectedSegment, 0)
        narrowPicker.selectedSegment = 1
        XCTAssertTrue(narrowPicker.sendAction(narrowPicker.action, to: narrowPicker.target))
        host.layoutSubtreeIfNeeded()

        host.rootView = makeChangesView(theme: dark)
        window.setContentSize(NSSize(width: 960, height: 680))
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 680)
        host.layoutSubtreeIfNeeded()
        let widePicker = try XCTUnwrap(firstSubview(of: NSSegmentedControl.self, in: host))
        XCTAssertEqual(widePicker.selectedSegment, 1)
        XCTAssertEqual(host.bounds.width, 960, accuracy: 1.0)
        var measuringError: Error?
        var split: CGFloat = 0
        // The column labels alone are shorter than one row of code.
        let showsColumns = await waitUntil {
            do { split = try splitHeight() } catch { measuringError = error }
            return measuringError != nil || split >= 18
        }
        if let measuringError { throw measuringError }
        XCTAssertTrue(showsColumns, "Split showed \(split) points of side-by-side cells")
        widePicker.selectedSegment = 0
        XCTAssertTrue(widePicker.sendAction(widePicker.action, to: widePicker.target))
        var unified = split
        let showsOneColumn = await waitUntil {
            do { unified = try splitHeight() } catch { measuringError = error }
            return measuringError != nil || unified <= split - 18
        }
        if let measuringError { throw measuringError }
        XCTAssertTrue(showsOneColumn, "Unified kept \(unified) of \(split) points of side-by-side cells")
    }

    // MARK: - 8. Hosted Reader + Review Workspace Narrow/Wide & Light/Dark Layout

    func testHostedReaderContainerWithReviewInspectorAdaptsAcrossLightDarkAndNarrowWide() async throws {
        let root = try makeTempDir(prefix: "ReaderReviewA11y")
        let libDir = root.appendingPathComponent("Notes", isDirectory: true)
        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
        try Data("# Rollout\n\nVerify rollback steps before cutover.\n".utf8)
            .write(to: libDir.appendingPathComponent("plan.md"), options: .atomic)

        let lib = LibraryRecord(displayName: "Notes", rootPath: libDir.path)
        let docID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        let persistence = PersistenceStore(fileURL: appSupport.appendingPathComponent("state.json"))
        try persistence.save(
            AppStateSnapshot(
                libraries: [lib],
                selectedSidebar: .library(lib.id),
                currentDocument: nil,
                appearance: .default
            )
        )
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: lib).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)

        store.appearance.mode = .light
        store.showOutline = true
        store.selectedInspectorTab = .review
        store.openDocument(docID, recordHistory: false, userInitiated: true)
        for _ in 0..<4 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            if store.loadTask == nil || (store.loadTask == load && store.renderTask == render) {
                break
            }
        }
        store.openFind()

        let draftSession = ReviewInspectorDraftSession()
        let host = NSHostingView(
            rootView: ReaderContainerView(store: store, reviewDraftSession: draftSession)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 490, height: 600),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        host.frame = NSRect(x: 0, y: 0, width: 490, height: 600)
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }

        let mountedTextView = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return self.firstSubview(of: NeonInkTextView.self, in: host) != nil
        }
        XCTAssertTrue(mountedTextView)

        let textView = try XCTUnwrap(firstSubview(of: NeonInkTextView.self, in: host))
        XCTAssertEqual(textView.appearance?.name, .aqua)
        XCTAssertEqual(textView.accessibilityLabel(), "Document reader: plan.md")
        XCTAssertLessThanOrEqual(textView.textContainerInset.width, 28)

        // Finds the inspector's own picker and requires it beside the page, not over it.
        func checkInspector(beside textView: NSView, line: UInt = #line) throws -> CGFloat {
            let page = try XCTUnwrap(textView.enclosingScrollView, line: line)
            let pageFrame = page.convert(page.bounds, to: host)
            let picker = try XCTUnwrap(subviews(of: NSSegmentedControl.self, in: host).first {
                $0.segmentCount == ReaderInspectorTab.allCases.count && $0.label(forSegment: 2) == "Review"
            }, "The inspector is missing", line: line)
            let pickerFrame = picker.convert(picker.bounds, to: host)
            XCTAssertEqual(picker.selectedSegment, 2, line: line)
            XCTAssertFalse(picker.isHiddenOrHasHiddenAncestor, line: line)
            XCTAssertGreaterThanOrEqual(pickerFrame.minX, pageFrame.maxX, line: line)
            XCTAssertLessThanOrEqual(pickerFrame.maxX, host.bounds.maxX, line: line)
            return pageFrame.width
        }
        let narrowPage = try checkInspector(beside: textView)

        store.appearance.mode = .dark
        window.setContentSize(NSSize(width: 1120, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 1120, height: 760)
        let switchedDark = await waitUntil {
            host.layoutSubtreeIfNeeded()
            let current = self.firstSubview(of: NeonInkTextView.self, in: host)
            return current?.appearance?.name == .darkAqua && (current?.enclosingScrollView?.frame.width ?? 0) > narrowPage
        }
        XCTAssertTrue(switchedDark)
        let wideTextView = try XCTUnwrap(firstSubview(of: NeonInkTextView.self, in: host))
        XCTAssertEqual(wideTextView.appearance?.name, .darkAqua)
        XCTAssertGreaterThan(try checkInspector(beside: wideTextView), narrowPage)
    }
}

extension NSWindow {
    func sendPaneKey(_ character: String, _ keyCode: UInt16, modifiers: NSEvent.ModifierFlags = []) throws {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            let event = try XCTUnwrap(NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber, context: nil,
                characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode
            ))
            sendEvent(event)
        }
        contentView?.layoutSubtreeIfNeeded()
    }
}
