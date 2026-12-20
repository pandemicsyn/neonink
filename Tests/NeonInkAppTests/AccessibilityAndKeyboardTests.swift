import AppKit
import CoreGraphics
import Foundation
@testable import NeonInk
import NeonInkCore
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

    private func makeSnapshot(width: Int = 360, height: Int = 180, scale: CGFloat = 2.0) throws -> MermaidSnapshot {
        let pxW = max(1, Int((CGFloat(width) * scale).rounded()))
        let pxH = max(1, Int((CGFloat(height) * scale).rounded()))
        var bytes = [UInt8](repeating: 210, count: pxW * pxH * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &bytes,
            width: pxW,
            height: pxH,
            bitsPerComponent: 8,
            bytesPerRow: pxW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cgImage = try XCTUnwrap(ctx.makeImage())
        return try XCTUnwrap(
            MermaidSnapshot(cgImage: cgImage, intrinsicSize: CGSize(width: width, height: height), scale: scale)
        )
    }

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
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

    private func firstSubview<T: NSView>(of type: T.Type, in root: NSView) -> T? {
        if let match = root as? T { return match }
        for child in root.subviews {
            if let found = firstSubview(of: type, in: child) {
                return found
            }
        }
        return nil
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

        // Light mode appearance and rendered-mode VoiceOver label.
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

    // MARK: - 2. Mermaid Overlay Reachability in AXTextArea Accessibility Tree

    func testMermaidReaderExposesMountedOverlayAndCustomActionsOnDocumentReaderTextView() async throws {
        let root = try makeTempDir(prefix: "MermaidA11y")
        let md = "# Architecture\n\nIntro paragraph.\n\n```mermaid\nflowchart LR\n    A --> B\n```\n\nClosing paragraph.\n"
        try Data(md.utf8).write(to: root.appendingPathComponent("arch.md"), options: .atomic)
        let lib = LibraryRecord(displayName: "Docs", rootPath: root.path)
        let loaded = try DocumentLoader.load(
            documentID: DocumentID(libraryID: lib.id, relativePath: "arch.md"),
            in: lib
        )
        let parsed = try XCTUnwrap(loaded.parsedDocument)
        let light = AppearancePreferences.default.snapshot(for: .light)
        let rendered = await MarkdownDocumentRenderer.render(
            document: parsed,
            outline: loaded.outline,
            snapshot: light,
            contentWidth: 680
        )

        let snapshot = try makeSnapshot(width: 400, height: 200)
        let service = MermaidSnapshotService(
            renderer: ImmediateMermaidRenderer(result: .success(snapshot)),
            configuration: MermaidSnapshotConfiguration(maxDiskEntries: 0, maxDiskBytes: 0)
        )
        let view = makeReaderView(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            rendered: rendered,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            isSourceMode: false,
            theme: light,
            service: service
        )
        let coordinator = view.makeCoordinator()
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
        defer {
            SelectableReaderView.dismantleNSView(scrollView, coordinator: coordinator)
            window.contentView = nil
            window.close()
        }

        coordinator.applyViewUpdate(view)
        let controller = try XCTUnwrap(coordinator.mermaidController)
        let didRender = await waitUntil { controller.slot(for: "mermaid-0")?.isShowingDiagram == true }
        XCTAssertTrue(didRender)

        let textView = try XCTUnwrap(coordinator.textView)
        let overlay = try XCTUnwrap(controller.slot(for: "mermaid-0")?.overlayView)
        XCTAssertEqual(overlay.accessibilityLabel(), "Mermaid diagram 1")

        // AXTextArea must expose the mounted Mermaid overlay in both children lists and filter out
        // unlabeled AXUnknown spacer proxies.
        let axChildren = textView.accessibilityChildren() ?? []
        XCTAssertTrue(axChildren.contains { ($0 as AnyObject) === overlay })
        let unlabeledUnknowns = axChildren.filter { element in
            guard let proto = element as? any NSAccessibilityProtocol else { return false }
            return proto.accessibilityRole() == .unknown
                && (proto.accessibilityLabel()?.isEmpty ?? true)
                && (proto.accessibilityTitle()?.isEmpty ?? true)
        }
        XCTAssertTrue(unlabeledUnknowns.isEmpty)

        let navChildren = textView.accessibilityChildrenInNavigationOrder() ?? []
        XCTAssertTrue(navChildren.contains { ($0 as AnyObject) === overlay })

        // Hit-testing over the overlay routes to the diagram overlay instead of stopping at AXTextArea.
        let overlayMidInWindow = textView.convert(
            NSPoint(x: overlay.frame.midX, y: overlay.frame.midY),
            to: nil
        )
        let overlayMidOnScreen = window.convertPoint(toScreen: overlayMidInWindow)
        let hitResult = textView.accessibilityHitTest(overlayMidOnScreen)
        XCTAssertFalse((hitResult as AnyObject?) === textView)
        XCTAssertNotNil(hitResult)

        // Custom actions on the Document reader text view reach Source toggle, Copy, and Zoom.
        let actions = textView.accessibilityCustomActions() ?? []
        let actionNames = actions.map(\.name)
        XCTAssertTrue(actionNames.contains("Show Mermaid diagram 1 source"))
        XCTAssertTrue(actionNames.contains("Zoom Mermaid diagram 1"))
        XCTAssertTrue(actionNames.contains("Copy Mermaid diagram 1 source"))

        let toggleAction = try XCTUnwrap(actions.first { $0.name == "Show Mermaid diagram 1 source" })
        XCTAssertTrue(toggleAction.handler?() == true)
        XCTAssertEqual(controller.slot(for: "mermaid-0")?.isShowingDiagram, false)

        let actionsAfterToggle = textView.accessibilityCustomActions() ?? []
        XCTAssertTrue(actionsAfterToggle.map(\.name).contains("Show rendered Mermaid diagram 1"))

        let zoomAction = try XCTUnwrap(actionsAfterToggle.first { $0.name == "Zoom Mermaid diagram 1" })
        XCTAssertTrue(zoomAction.handler?() == true)
        XCTAssertEqual(controller.zoomWindowController?.activeDiagramID, "mermaid-0")
        controller.closeZoomWindow()

        // Switching to source mode clears overlay accessibility entries cleanly.
        coordinator.applyViewUpdate(makeReaderView(
            documentID: loaded.id,
            documentURL: loaded.fileURL,
            rendered: nil,
            sourceText: loaded.sourceText,
            sourceRevision: loaded.contentRevision,
            isSourceMode: true,
            theme: light,
            service: service
        ))
        XCTAssertTrue(textView.accessibleOverlayViews.isEmpty)
        XCTAssertNil(textView.accessibilityCustomActions())
    }

    // MARK: - 3. Mermaid Zoom Window Canvas Accessibility, Focus Ring, Light/Dark & Resizing

    func testMermaidZoomWindowCanvasAccessibilityFocusRingAndResponsiveResizing() throws {
        let light = AppearancePreferences.default.snapshot(for: .light)
        let dark = AppearancePreferences.default.snapshot(for: .dark)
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

        let toggleSource = try XCTUnwrap(customActions.first { $0.name == "Toggle source" })
        XCTAssertTrue(toggleSource.handler?() == true)
        XCTAssertTrue(zoom.isShowingSource)
        XCTAssertTrue(toggleSource.handler?() == true)
        XCTAssertFalse(zoom.isShowingSource)

        // Apply Dark theme and verify narrow (minimum 480x340) & wide (1040x720) window resizes.
        zoom.applyTheme(dark)
        XCTAssertEqual(window.appearance?.name, .darkAqua)
        XCTAssertEqual(contentView.appearance?.name, .darkAqua)

        window.setContentSize(NSSize(width: 480, height: 340))
        contentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(contentView.bounds.width, 480, accuracy: 1.0)

        window.setContentSize(NSSize(width: 1040, height: 720))
        contentView.layoutSubtreeIfNeeded()
        XCTAssertEqual(contentView.bounds.width, 1040, accuracy: 1.0)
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

        let lightColors = AppearancePreferences.default.snapshot(for: .light).colors
        let darkColors = AppearancePreferences.default.snapshot(for: .dark).colors
        let passageController = PassageSelectionController()

        func makePreview(colors: ThemePaletteColors) -> some View {
            IsolatedHTMLPreviewView(
                documentURL: reportURL,
                libraryRootURL: root,
                contentRevision: "rev-1",
                colors: colors,
                passageSelectionController: passageController,
                onBlockedNavigation: { _ in },
                onViewSource: {},
                onStateChange: { _ in }
            )
            .defaultAppStorage(defaults)
        }

        let host = NSHostingView(rootView: makePreview(colors: lightColors))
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

        let loadedLight = await waitUntil(timeout: 5.0) {
            host.layoutSubtreeIfNeeded()
            return self.firstSubview(of: IsolatedHTMLWebView.self, in: host)?.title == "Bench"
                && passageController.isReady
        }
        XCTAssertTrue(loadedLight)

        // Apply an active highlight so PassageHTMLHighlightOverlayView mounts above IsolatedHTMLWebView.
        let highlightRange = NSRange(location: 0, length: 9)
        if case .failure(let error) = await passageController.setHighlights([
            PassageHighlight(id: "h1", utf16Range: highlightRange, role: .privateNote)
        ]) {
            XCTFail("Expected highlight to apply on loaded HTML report: \(error)")
        }

        let webView = try XCTUnwrap(firstSubview(of: IsolatedHTMLWebView.self, in: host))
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
        XCTAssertEqual(webView.accessibilityLabel(), "Isolated HTML report preview: benchmark.html")
        XCTAssertEqual(webView.accessibilityValue() as? String, "JavaScript On")

        // Switch to Dark colors and disable JavaScript in preferences.
        defaults.set(false, forKey: HTMLPreviewPreferences.javaScriptEnabledKey)
        host.rootView = makePreview(colors: darkColors)

        let loadedDark = await waitUntil(timeout: 5.0) {
            host.layoutSubtreeIfNeeded()
            guard let next = self.firstSubview(of: IsolatedHTMLWebView.self, in: host) else { return false }
            return next !== webView && next.title == "Bench"
        }
        XCTAssertTrue(loadedDark)

        let updatedWebView = try XCTUnwrap(firstSubview(of: IsolatedHTMLWebView.self, in: host))
        let updatedContainer = try XCTUnwrap(updatedWebView.superview)
        let updatedUnignored = NSAccessibility.unignoredChildren(
            from: updatedContainer.accessibilityChildren() ?? []
        )
        XCTAssertEqual(updatedUnignored.count, 1)
        XCTAssertTrue((updatedUnignored.first as AnyObject?) === updatedWebView)
        XCTAssertEqual(updatedContainer.appearance?.name, .darkAqua)
        XCTAssertEqual(updatedWebView.appearance?.name, .darkAqua)
        XCTAssertEqual(updatedWebView.accessibilityLabel(), "Isolated HTML report preview: benchmark.html")
        XCTAssertEqual(updatedWebView.accessibilityValue() as? String, "JavaScript Off")
    }

    // MARK: - 5. Navigate Commands & Keyboard Usability Across Reader -> Review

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

        store.isDistractionFree = true
        NeonInkCommands.performShowReviewCommand(on: store)
        XCTAssertFalse(store.isDistractionFree)
        XCTAssertTrue(store.showOutline)
        XCTAssertEqual(store.selectedInspectorTab, .review)

        store.isDistractionFree = true
        NeonInkCommands.performShowInboxCommand(on: store)
        XCTAssertFalse(store.isDistractionFree)
        XCTAssertEqual(store.middlePane, .reviewInbox)

        store.isDistractionFree = true
        NeonInkCommands.performShowRecentlyChangedCommand(on: store)
        XCTAssertFalse(store.isDistractionFree)
        XCTAssertEqual(store.middlePane, .recentlyChanged)

        store.isDistractionFree = true
        NeonInkCommands.performShowDocumentsCommand(on: store)
        XCTAssertFalse(store.isDistractionFree)
        XCTAssertEqual(store.middlePane, .documents)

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

        // 3. Focused unmodified note edit dismisses cleanly.
        XCTAssertEqual(
            store.dismissOnEscape(for: docID, focusedNoteEditID: noteID),
            .noteEdit(noteID)
        )
        XCTAssertNil(store.bucket(for: docID).noteEdits[noteID])

        // 4. Focused empty reply dismisses cleanly.
        XCTAssertEqual(
            store.dismissOnEscape(for: docID, focusedReplyThreadID: threadID),
            .reply(threadID)
        )
        XCTAssertNil(store.bucket(for: docID).replies[threadID])

        // 5. Empty composer dismisses cleanly.
        XCTAssertEqual(store.dismissOnEscape(for: docID), .composer)
        XCTAssertFalse(store.bucket(for: docID).composer.isExpanded)

        // 6. Unsent edits, replies, and composer drafts are NEVER discarded by Escape.
        store.openComposer(for: docID, selection: selection)
        store.updateComposerBody("Unsent feedback", for: docID)
        store.beginEditingNote(note, documentID: docID)
        store.updateNoteEditBody("Edited text", noteID: noteID, documentID: docID)
        store.openReply(for: threadID, documentID: docID)
        store.updateReplyBody("Unsent reply", threadID: threadID, documentID: docID)

        XCTAssertNil(
            store.dismissOnEscape(
                for: docID,
                focusedNoteEditID: noteID,
                focusedReplyThreadID: threadID
            )
        )
        XCTAssertEqual(store.bucket(for: docID).composer.body, "Unsent feedback")
        XCTAssertEqual(store.bucket(for: docID).noteEdits[noteID]?.body, "Edited text")
        XCTAssertEqual(store.bucket(for: docID).replies[threadID]?.body, "Unsent reply")
    }

    // MARK: - 7. DocumentChangesView Light/Dark, Narrow/Wide & Diff Line Accessibility

    func testDocumentChangesViewLayoutAndVoiceOverLineDescriptionsAcrossLightDarkAndNarrowWide() {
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

        // Narrow light layout and wide dark layout both lay out cleanly with a native segmented control.
        host.frame = NSRect(x: 0, y: 0, width: 520, height: 480)
        host.layoutSubtreeIfNeeded()
        XCTAssertNotNil(firstSubview(of: NSSegmentedControl.self, in: host))

        host.rootView = makeChangesView(theme: dark)
        window.setContentSize(NSSize(width: 960, height: 680))
        host.frame = NSRect(x: 0, y: 0, width: 960, height: 680)
        host.layoutSubtreeIfNeeded()
        XCTAssertNotNil(firstSubview(of: NSSegmentedControl.self, in: host))
        XCTAssertEqual(host.bounds.width, 960, accuracy: 1.0)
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
                appearance: .default,
                libraryBaselines: [:]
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

        // Resize wide and switch to Dark mode.
        store.appearance.mode = .dark
        window.setContentSize(NSSize(width: 1120, height: 760))
        host.frame = NSRect(x: 0, y: 0, width: 1120, height: 760)
        let switchedDark = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return textView.appearance?.name == .darkAqua
        }
        XCTAssertTrue(switchedDark)
        XCTAssertEqual(textView.appearance?.name, .darkAqua)
    }
}
