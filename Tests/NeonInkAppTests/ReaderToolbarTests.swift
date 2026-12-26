import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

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

        func resize(to width: CGFloat) async throws {
            window.setContentSize(NSSize(width: width, height: 720))
            try await settle()
        }

        /// Sidebar and toolbar changes animate. Wait for several identical layouts.
        func settle() async throws {
            var last: [NSRect] = [], stable = 0
            for _ in 0..<80 where stable < 6 {
                root.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(15))
                stable = groups == last ? stable + 1 : 0
                last = groups
            }
        }

        func waitFor(_ message: String, file: StaticString = #filePath, line: UInt = #line, _ ready: @MainActor () -> Bool) async throws {
            for _ in 0..<200 {
                root.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail(message, file: file, line: line)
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
        let groups = workspace.groups
        XCTAssertGreaterThanOrEqual(groups.count, 3, context, file: file, line: line)
        for (left, right) in zip(groups, groups.dropFirst()) {
            XCTAssertGreaterThanOrEqual(right.minX - left.maxX, Self.minimumGap - 0.5, "\(context): \(groups)", file: file, line: line)
        }
        if let last = groups.last {
            XCTAssertLessThanOrEqual(last.maxX, workspace.window.frame.width, context, file: file, line: line)
        }
    }

    func testToolbarGroupsKeepTheirGapsAsTheWindowNarrows() async throws {
        try await withWorkspace { workspace in
            for name in [Self.note, Self.longNote] {
                try await workspace.open(name)
                for inspector in [true, false] {
                    workspace.store.showOutline = inspector
                    for width in [1400, 1218, 1080, 1000, 920] as [CGFloat] {
                        try await workspace.resize(to: width)
                        let context = "\(name), inspector \(inspector), \(width) pt"
                        assertGaps(workspace, context)
                        XCTAssertEqual(workspace.views(named: "NSToolbarClippedItemsIndicator").count, 0, "Nothing needs to overflow. \(context)")
                    }
                }
            }
        }
    }

    func testHTMLToolbarKeepsItsGaps() async throws {
        try await withWorkspace { workspace in
            try await workspace.open(Self.report)
            for inspector in [true, false] {
                workspace.store.showOutline = inspector
                for width in [1218, 1000, 920] as [CGFloat] {
                    try await workspace.resize(to: width)
                    assertGaps(workspace, "HTML, inspector \(inspector), \(width) pt")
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
                let item = try choices()[index]
                let menu = try XCTUnwrap(item.menu)
                menu.performActionForItem(at: index)
                try await workspace.waitFor("Choosing \(item.title) did not switch modes") {
                    store.sourceEditor.mode == mode && (try? modeItem().title) == item.title
                }
                XCTAssertEqual(try choices().map { $0.state }, Self.modes.map { $0 == item.title ? .on : .off })
            }

            // Choosing the current mode again leaves it alone.
            try choices()[1].menu?.performActionForItem(at: 1)
            try await workspace.settle()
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
            store.hideInspector()
            for mode in [MarkdownWorkspaceMode.live, .source] {
                store.sourceEditor.selectMode(mode)
                try await workspace.settle()
                let editor = try XCTUnwrap(store.sourceEditor.readingPosition.view)
                let scroll = try XCTUnwrap(editor.enclosingScrollView)
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                try await workspace.settle()
                XCTAssertFalse(store.canResearchSelection)
                let frame = scroll.convert(scroll.bounds, to: nil), origin = scroll.contentView.bounds.origin

                let range = (editor.string as NSString).range(of: "auroras green")
                editor.setSelectedRange(range)
                try await workspace.waitFor("Selecting text did not enable Research") { store.canResearchSelection }
                try await workspace.settle()
                XCTAssertEqual(scroll.convert(scroll.bounds, to: nil), frame)
                XCTAssertEqual(scroll.contentView.bounds.origin, origin)
                XCTAssertFalse(store.showOutline)
                XCTAssertNil(store.passageResearch)

                store.researchSelection()
                let research = try XCTUnwrap(store.passageResearch)
                XCTAssertEqual(research.query, "auroras green")
                XCTAssertFalse(research.searching, "Opening Research must not send the passage")
                XCTAssertNil(research.results)
                store.closeResearch()
                try await workspace.waitFor("Closing Research did not restore the selection") { editor.selectedRange() == range }
            }
        }
    }

    func testResearchButtonFitsBesideTheSaveStatus() {
        // The editor column can be 220 points wide with the inspector open.
        for (width, automatic) in [(CGFloat(220), true), (290, true), (510, false), (600, false)] {
            let style = ResearchSelectionButton.style(width: width, savesAutomatically: automatic)
            let colors = AppearancePreferences.default.snapshot(for: .light).colors
            let button = NSHostingView(rootView: ResearchSelectionButton(colors: colors) {}.labelStyle(style)).fittingSize.width
            XCTAssertLessThanOrEqual(button, style.showsTitle ? 95 : 32)
            XCTAssertEqual(style.showsTitle, width >= (automatic ? 290 : 600))
        }
    }
}
