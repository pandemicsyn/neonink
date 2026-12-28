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
        // The scene can still name the note. The focused collection wins.
        let menu = NSHostingMenu(rootView: FocusedLibraryCommands(store: store, itemTarget: note))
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
        let noteMenu = NSHostingMenu(rootView: FocusedLibraryCommands(store: store, itemTarget: store.focusedLibraryItem))
        noteMenu.update()
        let trash = try XCTUnwrap(noteMenu.items.first { $0.title == "Move to Trash…" })
        XCTAssertEqual(trash.keyEquivalentModifierMask, .command)
        XCTAssertFalse(noteMenu.items.contains { $0.title == "Remove Collection…" })

        store.setCollectionFocus(trips.id, active: true)
        store.openFind()
        XCTAssertNil(store.focusedCollection)

        // An open draft hides commands for the note behind it.
        store.resumeTestDraft()
        XCTAssertNotNil(store.noteDrafts.active)
        XCTAssertNil(store.focusedCollection)
        let draftMenu = NSHostingMenu(rootView: FocusedLibraryCommands(store: store, itemTarget: note))
        draftMenu.update()
        let shown = draftMenu.items.map(\.title)
        for title in ["Copy", "Rename…", "Move to Trash…", "Remove Collection…"] { XCTAssertFalse(shown.contains(title), title) }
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

        // The rows sit one above the other, with Trips on top. Go through the
        // app so the window's event monitor sees each click before the row does.
        let row = NSHostingView(rootView: CollectionRow(store: store, search: trips).environment(store)).fittingSize.height
        XCTAssertGreaterThan(row, 0)
        func click(_ search: SavedSearch) throws {
            let offset = row / 2 + 4
            let point = NSPoint(x: host.bounds.midX, y: host.bounds.midY + (search.id == trips.id ? offset : -offset))
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                )))
            }
        }
        // Selecting the current row again must restore the commands that a
        // mouse down clears.
        for search in [trips, trips, films, trips] {
            store.middlePane = .reviewInbox
            try click(search)
            try await settle { store.selectedSidebar == .collection(search.id) && store.middlePane == .documents }
            try await settle { store.focusedCollection == search.id }
        }

        let menu = NSHostingMenu(rootView: FocusedLibraryCommands(store: store, itemTarget: nil))
        menu.update()
        XCTAssertTrue(menu.performKeyEquivalent(with: try commandDelete()))
        try await settle { window.attachedSheet != nil }
        XCTAssertNil(store.collectionRequest)
        XCTAssertNil(store.focusedCollection)
        XCTAssertEqual(store.savedSearches.map(\.id), [trips.id, films.id])

        func press(_ title: String, line: UInt = #line) throws {
            func button(in view: NSView) -> NSButton? {
                if let button = view as? NSButton, button.title == title { return button }
                return view.subviews.lazy.compactMap(button(in:)).first
            }
            let sheet = try XCTUnwrap(window.attachedSheet, line: line)
            try XCTUnwrap(sheet.contentView.flatMap(button(in:)), title, line: line).performClick(nil)
        }
        // Cancel keeps the collection and its commands. Confirm removes it.
        try press("Cancel")
        try await settle { window.attachedSheet == nil && store.focusedCollection == trips.id }
        XCTAssertEqual(store.savedSearches.count, 2)
        menu.update()
        XCTAssertTrue(menu.performKeyEquivalent(with: try commandDelete()))
        try await settle { window.attachedSheet != nil }
        try press("Remove Collection")
        try await settle { store.savedSearches.map(\.id) == [films.id] && store.focusedCollection == nil }
        store.requestCollection(.remove, for: trips.id)
        XCTAssertNil(store.collectionRequest)
    }

    func testReturnAndSpaceOpenTheFocusedCollection() async throws {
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

        func press(_ text: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = [], repeating: Bool = false, in target: NSWindow? = nil) async throws {
            let target = target ?? window
            target.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: target.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeating, keyCode: code
            )))
            try await Task.sleep(for: .milliseconds(60))
        }
        func showInbox() { store.middlePane = .reviewInbox }

        // The window focuses its first key view: the row, not the button inside
        // it. Tab lands there too.
        try await settle { window.firstResponder is NSView && window.firstResponder !== host }
        for (text, code) in [("\r", 36), (" ", 49)] as [(String, UInt16)] {
            showInbox()
            // Other shortcuts and a key held from elsewhere leave the Inbox alone.
            for flags in [NSEvent.ModifierFlags.shift, .control, [.shift, .option]] { try await press(text, code, flags) }
            try await press(text, code, repeating: true)
            XCTAssertEqual(store.middlePane, .reviewInbox, text)
            try await press(text, code)
            XCTAssertEqual(store.middlePane, .documents, text)
            XCTAssertEqual(store.selectedSidebar, .collection(trips.id), text)
            try await settle { store.focusedCollection == trips.id }
        }
        XCTAssertNil(window.attachedSheet)

        func fields(in view: NSView?) -> [String] {
            guard let view else { return [] }
            if let field = view as? NSTextField, field.isEditable { return [field.stringValue] }
            return view.subviews.flatMap(fields(in:))
        }
        // Edit and rename keep their shortcuts, and their keys stay in the sheet.
        // Only Edit offers the search as well as the name.
        for flags in [NSEvent.ModifierFlags.command, .option] {
            showInbox()
            try await press("\r", 36, flags)
            try await settle { window.attachedSheet?.firstResponder is NSTextView }
            let sheet = try XCTUnwrap(window.attachedSheet)
            XCTAssertEqual(fields(in: sheet.contentView), flags == .command ? ["Trips", "tag:travel"] : ["Trips"])
            try await press(" ", 49, in: sheet)
            XCTAssertEqual(store.middlePane, .reviewInbox)
            XCTAssertNil(store.focusedCollection)
            try await press("\u{1b}", 53, in: sheet)
            try await settle { window.attachedSheet == nil && store.focusedCollection == trips.id }
            XCTAssertEqual(store.middlePane, .reviewInbox)
        }
        XCTAssertEqual(store.savedSearches, [trips, films])
    }

    private struct SearchPane: View {
        let store: AppStore
        let dismiss: () -> Void

        var body: some View {
            FullTextSearchView(
                query: Binding(get: { store.searchQuery }, set: store.updateSearchQuery),
                scope: .constant(.allLibraries), libraries: store.searchLibraryOptions,
                state: store.searchState, colors: store.activeColors, onOpenResult: { _ in }, onDismiss: dismiss
            ).environment(store)
        }
    }

    func testEscapeInTheSaveSheetLeavesTheSearchAlone() async throws {
        _ = NSApplication.shared
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore()
        defer { store.shutdownMonitoring() }
        // The search bar only offers Save once there's a library to search.
        store.libraries = [LibraryRecord(displayName: "Notes", rootPath: root.path)]
        var dismissals = 0
        let host = NSHostingView(rootView: SearchPane(store: store) { dismissals += 1 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        let query = "tag:travel has:task film"
        store.replaceSearchQuery(query, scope: .allLibraries)
        try await settle { store.searchQuery == query && (window.firstResponder as? NSTextView)?.string == query }

        func views<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
            guard let view else { return [] }
            return (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
        }
        func send(_ code: UInt16, _ text: String, to window: NSWindow) throws {
            window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: code
            )))
        }
        func click(_ point: NSPoint, in window: NSWindow) throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0
                )))
            }
        }
        for typed in [nil, "has:", "modified:", ""] {
            // SwiftUI draws Save itself, in the row below the field. The result
            // count can appear after it, so look from the trailing edge.
            let field = try XCTUnwrap(views(NSTextField.self, in: host).first { $0.isEditable })
            let row = field.convert(field.bounds, to: nil).minY - 37
            for inset in [38, 60, 82, 104, 38, 60, 82, 104] as [CGFloat] where window.attachedSheet == nil {
                try click(NSPoint(x: host.bounds.maxX - inset, y: row), in: window)
                try await Task.sleep(for: .milliseconds(200))
            }
            try await settle { window.attachedSheet?.firstResponder is NSTextView }
            let sheet = try XCTUnwrap(window.attachedSheet)
            if let typed {
                // The query starts as a summary. Edit Filters shows its field.
                let name = try XCTUnwrap(views(NSTextField.self, in: sheet.contentView).first { $0.isEditable })
                let row = name.convert(name.bounds, to: nil).minY - 28
                for y in [row, row - 6, row + 6, row - 12] where !views(NSTextField.self, in: sheet.contentView).contains(where: { $0.isEditable && $0.stringValue == query }) {
                    try click(NSPoint(x: sheet.frame.width - 50, y: y), in: sheet)
                    try await Task.sleep(for: .milliseconds(200))
                }
                try await settle { views(NSTextField.self, in: sheet.contentView).contains { $0.isEditable && $0.stringValue == query } }
                let field = try XCTUnwrap(views(NSTextField.self, in: sheet.contentView).first { $0.isEditable && $0.stringValue == query })
                XCTAssertTrue(sheet.makeFirstResponder(field))
                try await settle { (sheet.firstResponder as? NSTextView)?.string == query }
                let editor = try XCTUnwrap(sheet.firstResponder as? NSTextView)
                editor.insertText(typed, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
                try await settle { editor.string == typed }
            }
            try send(53, "\u{1b}", to: sheet)
            try await settle { window.attachedSheet == nil }
            XCTAssertEqual(store.searchQuery, query, typed ?? "Name")
            XCTAssertEqual(dismissals, 0)
        }
        XCTAssertEqual(store.savedSearches.count, 2)
    }

    func testTextKeepsCommandDeleteWhileACollectionHasFocus() throws {
        _ = NSApplication.shared
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore()
        defer { store.shutdownMonitoring() }
        func makeWindow() -> (NSWindow, NSTextView) {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.alphaValue = 0
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 40))
            text.string = "blue hour"
            window.contentView?.addSubview(text)
            window.makeFirstResponder(text)
            return (window, text)
        }
        func delete(in window: NSWindow) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: "\u{7f}",
                                           charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51))
        }
        let (window, text) = makeWindow()
        let probe = ItemReaderWindow.Probe()
        probe.store = store
        window.contentView?.addSubview(probe)
        window.orderBack(nil)
        defer { window.close() }
        store.setCollectionFocus(trips.id, active: true)

        // The app's event monitor has to edit the text before the menu can match the key.
        NSApp.sendEvent(try delete(in: window))
        XCTAssertEqual(text.string, "")
        XCTAssertNil(store.collectionRequest)
        store.requestCollection(.remove, for: trips.id)
        XCTAssertNil(store.collectionRequest)

        window.makeFirstResponder(nil)
        XCTAssertFalse(probe.sendDeleteToText(try delete(in: window)))
        let (sheet, field) = makeWindow()
        window.beginSheet(sheet)
        NSApp.sendEvent(try delete(in: sheet))
        XCTAssertEqual(field.string, "")
        XCTAssertNil(store.collectionRequest)
        store.requestCollection(.remove, for: trips.id)
        XCTAssertNil(store.collectionRequest)
        window.endSheet(sheet)
        XCTAssertEqual(store.savedSearches.count, 2)
    }
}
