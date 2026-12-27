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

    private func step(_ window: NSWindow, back: Bool = false) async throws -> NSResponder? {
        // A text field’s editor turns Tab into its own command.
        if let editor = window.firstResponder as? NSTextView {
            if back { editor.insertBacktab(nil) } else { editor.insertTab(nil) }
        } else if back { window.selectPreviousKeyView(nil) } else { window.selectNextKeyView(nil) }
        try await Task.sleep(for: .milliseconds(20))
        window.contentView?.layoutSubtreeIfNeeded()
        return window.firstResponder
    }

    /// Goes around the pane, checks that both actions are neighbors with one stop each, then stops on Refresh.
    private func reachRecovery(in window: NSWindow, _ name: String, line: UInt = #line) async throws -> (KeyboardButton, NSButton)? {
        var stops: [NSResponder?] = []
        for _ in 0..<16 { try await stops.append(step(window)) }
        let found = stops.indices.filter { (stops[$0] as? NSButton)?.accessibilityLabel()?.hasPrefix("Refresh") == true }
        guard let first = found.first, found.count > 1, let refresh = stops[first] as? KeyboardButton,
              let reconnect = stops[first + 1] as? NSButton else {
            XCTFail("\(name): Tab didn’t reach Refresh and Reconnect Folder", line: line)
            return nil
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
            let recovery = try await reachRecovery(in: window, "Inbox \(scope)")
            let (refresh, reconnect) = try XCTUnwrap(recovery)
            XCTAssertEqual(refresh.accessibilityLabel(), "Refresh Studio")
            XCTAssertEqual(reconnect.accessibilityLabel(), "Reconnect Studio")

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
            _ = try await reachRecovery(in: window, "List \(sidebar)")
        }
        store.selectedSidebar = .library(here.id)
        let note = DocumentID(libraryID: away.id, relativePath: "Fresh Snow.md")
        store.currentDocumentID = note
        let reader = makeWindow(UnloadedNoteView(store: store, id: note))
        defer { reader.close() }
        _ = try await reachRecovery(in: reader, "Waiting note")
        store.currentDocumentID = nil
        store.selectedSidebar = .library(away.id)
        XCTAssertEqual(store.restingReader, .reconnect(away.id))
        let resting = makeWindow(ReaderRestingView(store: store, state: .reconnect(away.id)))
        defer { resting.close() }
        _ = try await reachRecovery(in: resting, "Resting reader")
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
        menu.menu?.performActionForItem(at: 2)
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
        probe.isEnabled = false
        XCTAssertFalse(probe.canBecomeKeyView)
    }

    func testRefreshKeepsItsPlaceWhileChecking() throws {
        let libraries = try XCTUnwrap(OfflineLibraries([.init(id: UUID(), name: "Studio")]))
        func actions(_ refreshing: Bool) -> OfflineLibraryActions {
            OfflineLibraryActions(libraries: libraries, isRefreshing: refreshing, refresh: { _ in }, reconnect: { _ in })
        }
        let host = NSHostingView(rootView: actions(false))
        let size = host.fittingSize
        XCTAssertGreaterThan(size.width, 100)
        host.rootView = actions(true)
        XCTAssertEqual(host.fittingSize, size)
    }
}
