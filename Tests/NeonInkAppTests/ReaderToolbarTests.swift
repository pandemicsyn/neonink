import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import SwiftUI
import XCTest

private actor ResearchKeys: ExaKeyStore {
    private var key: String?
    func load() -> String? { key }
    func replace(with key: String?) { self.key = key }
}

private actor ResearchProvider {
    private(set) var queries: [String] = []

    func send(_ request: URLRequest) -> (Data, Int) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        queries.append(body?["query"] as? String ?? "unreadable request")
        return (Data(#"{"results":[{"title":"Aurora","url":"https://example.com/aurora","highlights":["Oxygen"]}]}"#.utf8), 200)
    }
}

/// Hosts the workspace in a window with its real toolbar and checks the frames AppKit chose.
@MainActor
final class ReaderToolbarTests: XCTestCase {
    private static let note = "Aurora.md"
    private static let longNote = "Talking about auroras and every other light we saw over the lagoon that winter.md"
    private static let report = "Night-Watch.html"
    private static let minimumGap: CGFloat = 8

    @MainActor private struct Workspace {
        let store: AppStore
        let library: UUID
        let window: NSWindow

        var root: NSView { window.contentView!.superview! }

        var groups: [NSRect] {
            views(named: "NSToolbarPlatterView").filter { platter in
                descendants(platter).contains { type(of: $0).description() == "NSToolbarItemViewer" }
            }.map { $0.convert($0.bounds, to: nil) }.sorted { $0.minX < $1.minX }
        }

        func views(named name: String) -> [NSView] {
            descendants(root).filter { String(describing: type(of: $0)) == name && !$0.isHiddenOrHasHiddenAncestor }
        }

        func descendants(_ view: NSView) -> [NSView] {
            view.subviews.flatMap { [$0] + descendants($0) }
        }

        /// The title has no glass behind it, so it sits outside the platters.
        var title: NSRect? {
            views(named: "NSToolbarItemViewer").first { viewer in
                var parent = viewer.superview
                while let view = parent {
                    if String(describing: type(of: view)) == "NSToolbarPlatterView" { return false }
                    parent = view.superview
                }
                return descendants(viewer).contains { String(describing: type(of: $0)).hasPrefix("ToolbarItemHostingView") }
            }.map { $0.convert($0.bounds, to: nil) }
        }

        func resize(to width: CGFloat) async throws {
            window.setContentSize(NSSize(width: width, height: 720))
            try await settle()
        }

        var visibleLabels: Set<String> { Set((window.toolbar?.visibleItems ?? []).map { $0.label }) }

        /// Wait for the toolbar to change before `resize` checks that it has stopped moving.
        func showInspector(_ shown: Bool) async throws {
            store.showOutline = shown
            try await waitFor("The inspector button never changed") { visibleLabels.contains(shown ? "Hide Inspector" : "Show Inspector") }
        }

        /// AppKit animates sidebar and toolbar changes without saying when they end. Wait for several identical layouts.
        func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
            var last: [NSRect?] = [], stable = 0
            for _ in 0..<200 {
                root.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
                let frames = groups + [title]
                stable = frames == last ? stable + 1 : 0
                if stable == 6 { return }
                last = frames
            }
            XCTFail("The toolbar never stopped moving: \(last)", file: file, line: line)
        }

        func waitFor(_ message: String, file: StaticString = #filePath, line: UInt = #line, _ ready: @MainActor () -> Bool) async throws {
            for _ in 0..<200 {
                root.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail(message, file: file, line: line)
        }

        /// The save status and Research, at the trailing end of the row above the page.
        func trailingActions(above scroll: NSScrollView) throws -> Data {
            let page = scroll.convert(scroll.bounds, to: nil)
            let area = root.convert(NSRect(x: page.maxX - 200, y: page.maxY + 2, width: 200, height: 36), from: nil)
            let image = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: area))
            root.cacheDisplay(in: area, to: image)
            return try XCTUnwrap(image.representation(using: .png, properties: [:]))
        }

        /// Research sits just before “Saved”.
        func clickResearch(above scroll: NSScrollView) throws {
            let page = scroll.convert(scroll.bounds, to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                try window.sendEvent(XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: page.maxX - 90, y: page.maxY + 20), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                )))
            }
        }

        func open(_ name: String) async throws {
            let id = DocumentID(libraryID: library, relativePath: name)
            store.openDocument(id)
            try await waitFor("\(name) did not open") {
                store.loadedDocument?.id == id && store.openingMode == nil && (id.format == .html || store.sourceEditor.isEditing)
            }
            try await settle()
        }
    }

    private func withWorkspace(_ check: @MainActor (Workspace) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Field Notes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for name in [Self.note, Self.longNote] {
            try "# Aurora\n\nWhy are auroras green?\n".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try "<!doctype html><title>Watch</title><p>Midnight</p>".write(to: root.appendingPathComponent(Self.report), atomically: true, encoding: .utf8)
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.sourceEditor.session.startAutosaving()
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let host = NSHostingView(rootView: MainContentView(
            store: store, coordinator: AppSceneCoordinator(), initialSettingsTab: nil,
            reviewDraftSession: ReviewInspectorDraftSession(), onEnsureDelegateConfigured: {}
        ))
        host.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1218, height: 720),
                              styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        defer { window.close() }
        window.contentView = host
        window.orderFrontRegardless()
        try await check(Workspace(store: store, library: library.id, window: window))
    }

    private func assertGaps(_ workspace: Workspace, _ context: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let title = workspace.title else { return XCTFail("No title. \(context)", file: file, line: line) }
        let groups = (workspace.groups + [title]).sorted { $0.minX < $1.minX }
        XCTAssertGreaterThanOrEqual(groups.count, 4, context, file: file, line: line)
        for (left, right) in zip(groups, groups.dropFirst()) {
            XCTAssertGreaterThanOrEqual(right.minX - left.maxX, Self.minimumGap - 0.5, "\(context): \(groups)", file: file, line: line)
        }
        if let last = groups.last {
            XCTAssertLessThanOrEqual(last.maxX, workspace.window.frame.width, context, file: file, line: line)
        }
    }

    /// The long title is the tightest fit. Below 1,100 points the inspector also takes the sidebar’s place.
    func testToolbarGroupsKeepTheirGapsAsTheWindowNarrows() async throws {
        try await withWorkspace { workspace in
            for (name, widths) in [(Self.longNote, [1218, 920]), (Self.report, [920])] as [(String, [CGFloat])] {
                try await workspace.open(name)
                for inspector in [true, false] {
                    try await workspace.showInspector(inspector)
                    for width in widths {
                        try await workspace.resize(to: width)
                        let context = "\(name), inspector \(inspector), \(width) pt"
                        assertGaps(workspace, context)
                        let labels = workspace.visibleLabels
                        XCTAssertTrue(labels.isSuperset(of: ["Review", inspector ? "Hide Inspector" : "Show Inspector"]), "\(context): \(labels)")
                        guard name == Self.longNote else { continue }
                        XCTAssertEqual(workspace.views(named: "NSToolbarClippedItemsIndicator").count, 0, "Nothing needs to overflow. \(context)")
                        XCTAssertTrue(labels.contains("Find in Document"), "\(context): \(labels)")
                        let items = workspace.window.toolbar?.visibleItems ?? []
                        XCTAssertTrue(items.contains { Self.modes.contains($0.menuFormRepresentation?.title ?? "") }, "No mode menu. \(context)")
                    }
                }
            }
        }
    }

    func testModeMenuUsesPlainNamesAndChecksTheActiveMode() async throws {
        try await withWorkspace { workspace in
            try await workspace.open(Self.note)
            let store = workspace.store
            @MainActor func modeItem() throws -> NSMenuItem {
                let items = (workspace.window.toolbar?.items ?? []).compactMap { $0.menuFormRepresentation }
                return try XCTUnwrap(items.first { Self.modes.contains($0.title) }, "\(items.map { $0.title })")
            }
            @MainActor func choices() throws -> [NSMenuItem] {
                let menu = try XCTUnwrap(modeItem().submenu)
                menu.delegate?.menuNeedsUpdate?(menu)
                return menu.items
            }
            XCTAssertEqual(try modeItem().title, "Live")
            XCTAssertEqual(try choices().map { $0.title }, Self.modes)
            XCTAssertTrue(try choices().allSatisfy { $0.image == nil && $0.submenu == nil })
            XCTAssertEqual(try choices().map { $0.state }, [.off, .on, .off])

            for (index, mode) in [(2, MarkdownWorkspaceMode.source), (0, .read), (1, .live)] {
                let item = try XCTUnwrap(choices().dropFirst(index).first, Self.modes[index])
                let menu = try XCTUnwrap(item.menu)
                menu.performActionForItem(at: index)
                try await workspace.waitFor("Choosing \(item.title) did not switch modes") {
                    store.sourceEditor.mode == mode && (try? modeItem().title) == item.title
                }
                XCTAssertEqual(try choices().map { $0.state }, Self.modes.map { $0 == item.title ? .on : .off })
            }

            // Choosing the current mode again leaves it alone.
            try XCTUnwrap(choices().dropFirst().first?.menu).performActionForItem(at: 1)
            XCTAssertEqual(store.sourceEditor.mode, .live)
            XCTAssertEqual(try choices().map { $0.state }, [.off, .on, .off])
        }
    }

    private nonisolated static let modes = ["Read", "Live", "Source"]

    func testReviewBadgeCountsOpenCommentsAndClearsWhenResolved() async throws {
        try await withWorkspace { workspace in
            try await workspace.open(Self.note)
            let store = workspace.store
            @MainActor func review() throws -> NSToolbarItem {
                let items = workspace.window.toolbar?.items ?? []
                return try XCTUnwrap(items.first { $0.label == "Review" })
            }
            XCTAssertNil(try review().badge)

            store.sourceEditor.selectMode(.read)
            try await workspace.waitFor("The reader did not appear") { store.passageSelection.linkView?.window != nil && store.isReaderSettled }
            let reader = try XCTUnwrap(store.passageSelection.linkView)
            let controller = store.documentReview
            await controller.refresh()
            await controller.waitForPendingTasks()
            reader.setSelectedRange((reader.string as NSString).range(of: "auroras green"))
            let selection = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
            let document = try XCTUnwrap(controller.state.document)
            controller.send(.createAnnotation(ReviewCreateAnnotationRequest(
                operationID: UUID(), documentID: document.documentID, revision: document.version.currentRevision,
                selectionID: selection.selectionID, audience: .sharedComment, body: "Which altitude?"
            )))
            await controller.waitForPendingTasks()
            try await workspace.waitFor("The open comment has no badge") { (try? review())?.badge?.text == "1" }

            guard case .sharedThread(let thread) = try XCTUnwrap(controller.state.document?.items.first) else { return XCTFail("Expected a shared comment") }
            controller.send(.setThreadResolved(operationID: UUID(), documentID: document.documentID, threadID: thread.id, isResolved: true))
            await controller.waitForPendingTasks()
            try await workspace.waitFor("The badge outlived the comment") { (try? review())?.badge == nil }
        }
    }

    func testSelectingTextOffersResearchWithoutMovingTheNoteOrOpeningTheInspector() async throws {
        try await withWorkspace { workspace in
            try await workspace.open(Self.note)
            let store = workspace.store
            // A key and a folder with access, so only the reader's choice holds back a request.
            let provider = ResearchProvider()
            let library = try XCTUnwrap(store.library(for: workspace.library))
            let identity = try XCTUnwrap(LibraryRootIdentity.capture(at: library.rootURL))
            let settings = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: settings) }
            store.researchService = ExaResearchService(
                stateURL: settings.appendingPathComponent("state.json"), keys: ResearchKeys(),
                registeredRoot: { _ in identity }, root: { _ in identity },
                client: ExaClient(checkAddresses: { _ in }, transport: { await provider.send($0) }), now: Date.init
            )
            try await store.researchService.replaceKey(with: "synthetic-secret")
            XCTAssertTrue(store.canSearchExa(for: workspace.library))
            store.hideInspector()
            for (searches, mode) in [MarkdownWorkspaceMode.live, .source].enumerated() {
                store.sourceEditor.selectMode(mode)
                try await workspace.settle()
                let editor = try XCTUnwrap(store.sourceEditor.readingPosition.view)
                let scroll = try XCTUnwrap(editor.enclosingScrollView)
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                try await workspace.waitFor("Clearing the selection left Research on") { !store.canResearchSelection }
                try await workspace.settle()
                let frame = scroll.convert(scroll.bounds, to: nil), origin = scroll.contentView.bounds.origin
                let unselected = try workspace.trailingActions(above: scroll)

                let range = (editor.string as NSString).range(of: "auroras green")
                editor.setSelectedRange(range)
                try await workspace.waitFor("Selecting text did not show Research") {
                    store.canResearchSelection && (try? workspace.trailingActions(above: scroll)).map { $0 != unselected } == true
                }
                try await workspace.settle()
                XCTAssertEqual(scroll.convert(scroll.bounds, to: nil), frame)
                XCTAssertEqual(scroll.contentView.bounds.origin, origin)
                XCTAssertFalse(store.showOutline)
                XCTAssertNil(store.passageResearch)

                try workspace.clickResearch(above: scroll)
                try await workspace.waitFor("The Research button did not open Research") { store.passageResearch != nil }
                let research = try XCTUnwrap(store.passageResearch)
                XCTAssertEqual(research.query, "auroras green")
                XCTAssertFalse(research.searching, "Opening Research must not send the passage")
                XCTAssertNil(research.results)
                research.query = "aurora altitude"
                try await workspace.settle()
                let unasked = await provider.queries
                XCTAssertEqual(unasked.count, searches, "Research sent a request before the reader asked")
                store.submitResearch()
                try await workspace.waitFor("Research did not finish") { research.results != nil || research.message != nil }
                XCTAssertNil(research.message)
                let asked = await provider.queries
                XCTAssertEqual(asked, Array(repeating: "aurora altitude", count: searches + 1))

                editor.setSelectedRange(NSRange(location: 0, length: 0))
                XCTAssertEqual(editor.selectedRange().length, 0)
                store.closeResearch()
                XCTAssertNil(store.passageResearch)
                try await workspace.waitFor("Closing Research did not restore the selection") { editor.selectedRange() == range }
            }
        }
    }

    func testSaveControlsStayInsideTheEditorRowWithTextSelected() {
        // Review leaves the narrowest column, beside a one-point divider.
        let container: CGFloat = 490
        let narrowest = container - ReaderWorkspaceLayout.inspectorWidth(isReviewTab: true, containerWidth: container) - 1
        XCTAssertEqual(narrowest, 193)
        // Controls only appear or grow at these widths, so each is the tightest fit for its layout.
        let widths: [CGFloat] = [narrowest, 220, 305, 350, 425, 445, 480, 510, 600]
        for save in [EditorSaveState.clean, .dirty, .saving, .saved(nil), .failed("Check write permissions.")] {
            for automatic in [true, false] {
                let pane = EditorPane(
                    text: .constant("Aurora"), selection: .constant(EditorSelection(location: 0, length: 6)),
                    state: EditorPaneState(documentID: "a", documentTitle: "a", savesAutomatically: automatic, saveState: save, canSave: true),
                    themeSnapshot: AppearancePreferences.default.snapshot(for: .light),
                    actions: EditorPaneActions(onSave: {}, onReturnToReader: { _ in })
                )
                for width in widths {
                    let row = NSHostingView(rootView: pane.toolbarRow(width: width, showsResearch: true, undoController: EditorUndoController())).fittingSize.width
                    XCTAssertLessThanOrEqual(row, width, "\(save), automatic \(automatic), \(width) pt")
                }
            }
        }
    }

    func testTagToolbarFitsWithResearchAndSaveAtEveryBreakpoint() async throws {
        try await withWorkspace { workspace in
            try await workspace.open(Self.note)
            let store = workspace.store
            let id = try XCTUnwrap(store.sourceEditor.session.documentID)
            XCTAssertTrue(store.canTag(id))
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            for automatic in [true, false] {
                for save in [EditorSaveState.clean, .dirty, .saving, .saved(nil), .failed("Check permissions.")] {
                    let pane = EditorPane(
                        text: .constant("Aurora"), selection: .constant(EditorSelection(location: 0, length: 6)),
                        state: EditorPaneState(documentID: "a", documentTitle: "a", savesAutomatically: automatic, saveState: save, canSave: true),
                        themeSnapshot: AppearancePreferences.default.snapshot(for: .light),
                        actions: EditorPaneActions(onSave: {}, onReturnToReader: { _ in }), controller: store.sourceEditor
                    )
                    for width: CGFloat in [193, 220, 305, 350, 425, 445, 480, 490, 510, 520, 550, 600, 690] {
                        @MainActor func measure(learned: Bool) -> CGFloat {
                            defaults.set(learned, forKey: NoteTagRequest.learnedKey)
                            let row = pane.toolbarRow(width: width, showsResearch: true, undoController: EditorUndoController())
                            let size = NSHostingView(rootView: row.defaultAppStorage(defaults)).fittingSize.width
                            XCTAssertLessThanOrEqual(size, width, "\(save), automatic \(automatic), learned \(learned), \(width) pt")
                            return size
                        }
                        let first = measure(learned: false)
                        let later = measure(learned: true)
                        if width >= 600 { XCTAssertGreaterThan(first, later) } else { XCTAssertEqual(first, later) }
                    }
                }
            }
        }
    }
}
