import AppKit
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class CollectionShortcutTests: XCTestCase {
    private struct Rows: View {
        let store: AppStore
        var body: some View {
            VStack { ForEach(store.savedSearches) { CollectionRow(store: store, search: $0) } }
                .background(ItemReaderWindow(store: store).frame(width: 0, height: 0))
                .environment(store)
        }
    }

    private struct ItemMenu: View {
        let store: AppStore
        var body: some View {
            if let id = store.focusedCollection {
                CollectionCommands(store: store, id: id)
            } else if let target = store.focusedLibraryItem {
                LibraryItemActions(store: store, target: target, requiresFocus: true)
            }
        }
    }

    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let trips = SavedSearch(name: "Trips", query: "tag:travel")
    private let films = SavedSearch(name: "Films", query: "tag:film")

    private func makeStore() throws -> AppStore {
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        try store.saveCollection(trips)
        try store.saveCollection(films)
        return store
    }

    /// AppKit matches a Quartz Delete event to the menu, but not one built with
    /// `NSEvent.keyEvent`, even though both report U+007F.
    private func commandDelete() throws -> NSEvent {
        let event = try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 51, keyDown: true))
        event.flags = .maskCommand
        return try XCTUnwrap(NSEvent(cgEvent: event))
    }

    private func settle(line: UInt = #line, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() {
            guard ContinuousClock.now < deadline else { return XCTFail("Did not settle", line: line) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testCommandDeleteFollowsTheFocusedItem() throws {
        _ = NSApplication.shared
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore()
        defer { store.shutdownMonitoring() }
        let note = LibraryTarget(id: DocumentID(libraryID: UUID(), relativePath: "Trip.md"), folder: false)

        store.setItemFocus(note, active: true)
        store.setCollectionFocus(trips.id, active: true)
        XCTAssertNil(store.focusedLibraryItem)
        let menu = NSHostingMenu(rootView: ItemMenu(store: store))
        menu.update()
        XCTAssertFalse(menu.items.contains { $0.title.contains("Trash") })
        XCTAssertTrue(menu.performKeyEquivalent(with: try commandDelete()))
        XCTAssertEqual(store.collectionRequest, CollectionRequest(id: trips.id, action: .remove))
        XCTAssertFalse(store.organizingItem)
        XCTAssertEqual(store.savedSearches.count, 2)

        // The menu above still names the collection after a note takes focus.
        store.collectionRequest = nil
        store.setItemFocus(note, active: true)
        XCTAssertNil(store.focusedCollection)
        store.requestCollection(.remove, for: trips.id)
        XCTAssertNil(store.collectionRequest)
        // A late blur from the old row leaves the new target alone.
        store.setCollectionFocus(trips.id, active: false)
        XCTAssertEqual(store.focusedLibraryItem, note)
        let noteMenu = NSHostingMenu(rootView: ItemMenu(store: store))
        noteMenu.update()
        let trash = try XCTUnwrap(noteMenu.items.first { $0.title == "Move to Trash…" })
        XCTAssertEqual(trash.keyEquivalentModifierMask, .command)
        XCTAssertFalse(noteMenu.items.contains { $0.title == "Remove Collection…" })

        store.setCollectionFocus(trips.id, active: true)
        store.openFind()
        XCTAssertNil(store.focusedCollection)
    }

    func testClickingARowKeepsItsCommandsAndConfirmsRemoval() async throws {
        _ = NSApplication.shared
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore()
        defer { store.shutdownMonitoring() }
        let host = NSHostingView(rootView: Rows(store: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 160), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        try await settle { store.itemReaderWindow === window }

        // Selecting the current row again must restore the commands that a
        // mouse down clears.
        for id in [trips.id, trips.id, films.id, trips.id] {
            store.invalidateItemFocus()
            store.selectCollectionRow(id)
            XCTAssertNil(store.focusedCollection)
            try await settle { store.focusedCollection == id }
        }

        let menu = NSHostingMenu(rootView: ItemMenu(store: store))
        menu.update()
        XCTAssertTrue(menu.performKeyEquivalent(with: try commandDelete()))
        try await settle { window.attachedSheet != nil }
        XCTAssertNil(store.collectionRequest)
        XCTAssertNil(store.focusedCollection)
        XCTAssertEqual(store.savedSearches.map(\.id), [trips.id, films.id])
        if let sheet = window.attachedSheet { window.endSheet(sheet) }
    }
}
