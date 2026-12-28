import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

/// Tab must reach recovery with the default macOS setting, which skips ordinary buttons.
@MainActor
final class OfflineKeyboardTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private final class MenuProbe: KeyboardMenuButton {
        var opened = 0
        override func performClick(_: Any?) { opened += 1 }
    }

    private func makeWindow(_ content: some View) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 340, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        window.makeFirstResponder(host)
        return window
    }

    /// The element VoiceOver sees, which is not always the view.
    private func spoken(_ view: NSView) throws -> NSAccessibilityProtocol {
        try XCTUnwrap(NSAccessibility.unignoredDescendant(of: view) as? NSAccessibilityProtocol)
    }

    private func step(_ window: NSWindow, back: Bool = false) async throws -> NSResponder? {
        let before = window.firstResponder
        // A text field’s editor turns Tab into its own command.
        if let editor = window.firstResponder as? NSTextView {
            if back { editor.insertBacktab(nil) } else { editor.insertTab(nil) }
        } else if back { window.selectPreviousKeyView(nil) } else { window.selectNextKeyView(nil) }
        // SwiftUI can apply focus after the key view changes. Moving between its own controls may
        // keep the same responder, so a step that stays put isn’t a failure here.
        _ = await waitUntil(timeout: 0.1) {
            window.contentView?.layoutSubtreeIfNeeded()
            return window.firstResponder !== before
        }
        return window.firstResponder
    }

    /// Goes around the pane, checks that both actions are neighbors with one stop each, then stops on Refresh.
    private func reachRecovery(in window: NSWindow, _ name: String, library: String? = nil, line: UInt = #line) async throws -> (KeyboardButton, NSButton)? {
        var stops: [NSResponder?] = [], found: [Int] = []
        // Two visits to Refresh make a full lap.
        while stops.count < 16, found.count < 2 {
            try await stops.append(step(window))
            if (stops.last as? NSButton)?.title == "Refresh" { found.append(stops.count - 1) }
        }
        guard let first = found.first, found.count > 1, let refresh = stops[first] as? KeyboardButton,
              let reconnect = stops[first + 1] as? NSButton else {
            XCTFail("\(name): Tab didn’t reach Refresh and Reconnect Folder", line: line)
            return nil
        }
        XCTAssertEqual(reconnect.title, "Reconnect Folder…", name, line: line)
        if let library {
            XCTAssertTrue(reconnect is KeyboardButton, name, line: line)
            XCTAssertEqual(try spoken(reconnect).accessibilityLabel(), "Reconnect \(library)", name, line: line)
        } else {
            XCTAssertTrue(reconnect is KeyboardMenuButton, name, line: line)
        }
        let lap = stops[first..<found[1]]
        XCTAssertEqual(lap.count(where: { $0 is KeyboardButton || $0 is KeyboardMenuButton }), 2, name, line: line)
        for _ in 0..<16 where window.firstResponder !== reconnect { _ = try await step(window) }
        let previous = try await step(window, back: true)
        XCTAssertTrue(previous === refresh, "\(name): Shift-Tab returns to Refresh", line: line)
        return (refresh, reconnect)
    }

    func testTabAndSpaceUseTheInboxNoticeWithoutOpeningARequest() async throws {
        let here = UUID(), away = UUID()
        let request = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: here, relativePath: "Trip.md"), title: "Trip", libraryName: "Northlight",
            target: .init(revision: "r", revisionGeneration: 1, submittedGeneration: 1),
            readState: .unread, reviewState: .needsReview, isReviewRequested: true
        )
        var refreshed: [[UUID]] = [], reconnected: [UUID] = [], opened = 0
        for scope in [FullTextSearchScope.allLibraries, .library(away)] {
            (refreshed, reconnected) = ([], [])
            let window = makeWindow(ReviewInboxView(
                entries: [request], filter: .constant(.needsReview),
                libraries: [.init(id: here, displayName: "Northlight"), .init(id: away, displayName: "Studio", isOffline: true)],
                scope: .constant(scope), colors: AppearancePreferences.default.snapshot(for: .light).colors,
                onOpenDocument: { _ in opened += 1 }, onMarkReviewed: { _ in }, onReopenReview: { _ in },
                onReconnectLibrary: { reconnected.append($0) }, onRefreshLibraries: { refreshed.append($0) }
            ).environment(AppSceneCoordinator()))
            defer { window.close() }
            let recovery = try await reachRecovery(in: window, "Inbox \(scope)", library: "Studio")
            let (refresh, reconnect) = try XCTUnwrap(recovery)
            for (button, name, help) in [
                (refresh, "Refresh Studio", "Look for the folder in the same place."),
                (reconnect, "Reconnect Studio", "Choose the folder in its current location.")
            ] {
                let element = try spoken(button)
                XCTAssertEqual(element.accessibilityLabel(), name)
                XCTAssertEqual(element.accessibilityTitle() ?? "", "", "VoiceOver reads one name")
                XCTAssertEqual(element.accessibilityRole(), .button)
                XCTAssertEqual(element.accessibilityHelp(), help)
                XCTAssertEqual(button.toolTip, help)
            }

            try window.sendPaneKey(" ", 49, modifiers: .option)
            XCTAssertEqual(refreshed, [])
            try window.sendPaneKey(" ", 49)
            XCTAssertEqual(refreshed, [[away]])
            XCTAssertTrue(window.firstResponder === refresh, "Refresh keeps focus")
            // Return belongs to the list, which doesn’t have focus here.
            try window.sendPaneKey("\r", 36)
            let next = try await step(window)
            XCTAssertTrue(next === reconnect)
            try window.sendPaneKey("\r", 36)
            XCTAssertEqual(reconnected, [])
            try window.sendPaneKey(" ", 49)
            XCTAssertEqual(reconnected, [away])
            XCTAssertEqual(refreshed, [[away]])
            XCTAssertEqual(opened, 0)
        }
    }

    func testTabReachesRecoveryInListsAndTheReader() async throws {
        let workspace = try makeTempDirectory(prefix: "OfflineKeys")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let away = LibraryRecord(displayName: "Northlight", rootPath: "/missing/Northlight")
        let here = LibraryRecord(displayName: "Studio", rootPath: "/missing/Studio")
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [away, here])
        defer { store.shutdownMonitoring() }
        store.offlineLibraryIDs = [away.id]
        let collection = SavedSearch(name: "Film journal", query: "tag:travel", scope: .library(away.id))
        try store.saveCollection(collection)
        // With nothing open, the reader offers recovery instead of the library’s list.
        store.currentDocumentID = DocumentID(libraryID: here.id, relativePath: "Plan.md")
        for sidebar in [SidebarSelection.library(away.id), .collection(collection.id)] {
            store.selectedSidebar = sidebar
            let window = makeWindow(DocumentListView(store: store).environment(AppSceneCoordinator()))
            defer { window.close() }
            _ = try await reachRecovery(in: window, "List \(sidebar)", library: "Northlight")
        }
        store.selectedSidebar = .library(here.id)
        let note = DocumentID(libraryID: away.id, relativePath: "Fresh Snow.md")
        store.currentDocumentID = note
        let reader = makeWindow(UnloadedNoteView(store: store, id: note))
        defer { reader.close() }
        _ = try await reachRecovery(in: reader, "Waiting note", library: "Northlight")
        store.currentDocumentID = nil
        store.selectedSidebar = .library(away.id)
        XCTAssertEqual(store.restingReader, .reconnect(away.id))
        let resting = makeWindow(ReaderRestingView(store: store, state: .reconnect(away.id)))
        defer { resting.close() }
        _ = try await reachRecovery(in: resting, "Resting reader", library: "Northlight")
    }

    func testSeveralLibrariesUseANativeMenu() async throws {
        let items = ["Studio", "Studio", "Archive"].map { OfflineLibraries.Item(id: UUID(), name: $0) }
        let libraries = try XCTUnwrap(OfflineLibraries(items))
        var chosen: [UUID] = []
        let window = makeWindow(OfflineLibraryActions(libraries: libraries, refresh: { _ in }, reconnect: { chosen.append($0) }))
        defer { window.close() }
        let recovery = try await reachRecovery(in: window, "Several libraries")
        let menu = try XCTUnwrap(recovery?.1 as? KeyboardMenuButton)
        XCTAssertEqual(menu.itemTitles, ["Reconnect Folder…", "Studio", "Studio", "Archive"])
        XCTAssertEqual(try spoken(menu).accessibilityTitle(), "Reconnect Folder…")
        XCTAssertEqual(try spoken(menu).accessibilityHelp(), "Choose a library to reconnect.")
        menu.menu?.performActionForItem(at: 2)
        XCTAssertEqual(chosen, [items[1].id])

        // Tab leaves the menu in both directions without choosing anything.
        XCTAssertTrue(window.makeFirstResponder(menu))
        try window.sendPaneKey("\t", 48)
        XCTAssertFalse(window.firstResponder === menu, "Tab moves on")
        XCTAssertTrue(window.makeFirstResponder(menu))
        try window.sendPaneKey("\u{19}", 48, modifiers: .shift)
        XCTAssertTrue(window.firstResponder === recovery?.0, "Shift-Tab returns to Refresh")
        XCTAssertEqual(chosen, [items[1].id])

        // Opening the real menu would take over the screen, so only check that Space asks for it once.
        let probe = MenuProbe(frame: .zero, pullsDown: true)
        let plain = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        plain.isReleasedWhenClosed = false
        defer { plain.close() }
        plain.contentView = probe
        XCTAssertTrue(probe.canBecomeKeyView)
        XCTAssertTrue(plain.makeFirstResponder(probe))
        try plain.sendPaneKey(" ", 49)
        XCTAssertEqual(probe.opened, 1)
        // Holding Space doesn’t press again.
        try plain.sendEvent(XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: plain.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: true, keyCode: 49
        )))
        XCTAssertEqual(probe.opened, 1)
        let studio = KeyboardMenuButton.Choice(id: items[0].id, name: "Studio")
        probe.show("Reconnect Folder…", choices: [studio])
        probe.show("Reconnect…", choices: [studio])
        XCTAssertEqual(probe.itemTitles, ["Reconnect…", "Studio"])
        probe.isEnabled = false
        XCTAssertFalse(probe.canBecomeKeyView)
    }

    func testRefreshKeepsItsPlaceWhileChecking() throws {
        let libraries = try XCTUnwrap(OfflineLibraries([.init(id: UUID(), name: "Studio")]))
        func actions(_ refreshing: Bool) -> OfflineLibraryActions {
            OfflineLibraryActions(libraries: libraries, isRefreshing: refreshing, refresh: { _ in }, reconnect: { _ in })
        }
        func refreshButton(in view: NSView) -> KeyboardButton? {
            if let button = view as? KeyboardButton, button.title == "Refresh" { return button }
            return view.subviews.lazy.compactMap(refreshButton).first
        }
        let host = NSHostingView(rootView: actions(false))
        host.frame.size = NSSize(width: 340, height: 100)
        host.layoutSubtreeIfNeeded()
        let button = try XCTUnwrap(refreshButton(in: host))
        let size = host.fittingSize
        XCTAssertGreaterThan(size.width, 100)
        host.rootView = actions(true)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.fittingSize, size)
        XCTAssertEqual(try spoken(button).accessibilityValue() as? String, "Checking")
        XCTAssertEqual(button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .clear)
        XCTAssertTrue(button.isEnabled)
        host.rootView = actions(false)
        host.layoutSubtreeIfNeeded()
        XCTAssertNotEqual(try spoken(button).accessibilityValue() as? String, "Checking")
        XCTAssertNotEqual(button.attributedTitle.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, .clear)
    }
}
