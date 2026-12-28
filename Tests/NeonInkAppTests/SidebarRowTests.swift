import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

/// Names come first in a narrow sidebar. Counts give way, and the menu never moves a name.
@MainActor
final class SidebarRowTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private func window(_ content: some View, width: CGFloat) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 700), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return window
    }

    private final class Widths { var name: CGFloat = 0, count: CGFloat = 0 }

    private func measure(_ name: String, count: String?, width: CGFloat) -> Widths {
        let widths = Widths()
        let window = window(HStack(spacing: 6) {
            Text(name).lineLimit(1).layoutPriority(1)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.name = $0 }
            SidebarTrailing {
                if let count {
                    Text(count).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.count = $0 }
                }
            }
        }.frame(width: width), width: width)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        return widths
    }

    func testCountsYieldToNamesAndTheMenuSpaceStaysReserved() {
        let ideal = measure("Field Notes", count: nil, width: 600).name
        XCTAssertGreaterThan(ideal, 40)
        for width in [110, 126, 150, 246] as [CGFloat] {
            let row = measure("Field Notes", count: "7", width: width)
            XCTAssertEqual(row.name, ideal, accuracy: 0.5, "Field Notes stays whole at \(width)")
            XCTAssertGreaterThan(row.count, 0)
        }
        let long = "Community Garden Planning and Seed Exchange"
        for width in [110, 126, 150, 246] as [CGFloat] {
            let row = measure(long, count: "12,480", width: width)
            XCTAssertEqual(row.count, 0, "The count leaves before the name shortens at \(width)")
            XCTAssertGreaterThan(row.name, width - 38)
            XCTAssertLessThanOrEqual(row.name, width - 24, "The menu needs 18 points inside the row’s edge, and a gap")
            // A count becoming a progress ring, or going away, leaves the name alone.
            XCTAssertEqual(row.name, measure(long, count: "…", width: width).name, accuracy: 0.5)
            XCTAssertEqual(row.name, measure(long, count: nil, width: width).name, accuracy: 0.5)
        }
        XCTAssertGreaterThan(measure(long, count: "12,480", width: 600).count, 0)
    }

    /// Only the space at the end of a row may change when keyboard focus reveals its menu.
    func testKeyboardFocusRevealsTheMenuWithoutMovingNames() async throws {
        let workspace = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: FileManager.default.temporaryDirectory, create: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Field Notes")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Coastal walks"), withIntermediateDirectories: true)
        for name in ["One.md", "Coastal walks/Two.md"] { try "# Sample".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        let store = AppStore(persistence: PersistenceStore(fileURL: workspace.appendingPathComponent("Profile/state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let scanned = await waitUntil { store.documentsByLibrary[library.id]?.count == 2 && store.folderTreesByLibrary[library.id]?.count == 1 }
        XCTAssertTrue(scanned)
        store.expandedLibraryIDs.insert(library.id)

        for width in [200, 220, 240, 320] as [CGFloat] {
            for (path, selection) in [("", SidebarSelection.library(library.id)), ("Coastal walks", .folder(libraryID: library.id, relativePath: "Coastal walks"))] {
                store.selectSidebar(selection)
                let window = window(SidebarView(store: store), width: width)
                defer { window.close() }
                let host = try XCTUnwrap(window.contentView)
                let target = LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: path), folder: true)
                window.makeFirstResponder(nil)
                try await settle(host)
                XCTAssertNotEqual(store.focusedLibraryItem, target)
                XCTAssertEqual(rowMenus(in: host).count, 0, "Selection alone adds no buttons")
                let before = try pixels(host)
                store.itemFeedback.focusRequest = target
                let focused = await waitUntil { store.focusedLibraryItem == target }
                XCTAssertTrue(focused, "\(path) at \(width)")
                try await settle(host)
                XCTAssertNil(try changes(before, pixels(host)), "Focus from a click adds nothing")
                XCTAssertEqual(rowMenus(in: host).count, 0)
                try press(.keyDown, in: store)
                try await settle(host)
                XCTAssertEqual(rowMenus(in: host).count, 1, "\(path) at \(width)")
                let after = try pixels(host)
                let changed = try XCTUnwrap(changes(before, after))
                XCTAssertTrue(changed.trailing, "The menu replaces the count at \(width)")
                XCTAssertFalse(changed.name, "\(path.isEmpty ? "Field Notes" : path) moved at \(width)")
                try press(.leftMouseDown, in: store)
            }
        }
    }

    /// SwiftUI can lose its focused view while the store keeps the row for file commands.
    func testTheMenuFollowsTheOutlinedRow() async throws {
        let workspace = try makeTempDirectory(prefix: "SidebarOutline")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = LibraryRecord(displayName: "Field Notes", rootPath: "/missing/Field Notes")
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.folderTreesByLibrary[library.id] = [FolderNode(libraryID: library.id, name: "Coastal walks", relativePath: "Coastal walks", children: [], documentCount: 4)]
        store.expandedLibraryIDs.insert(library.id)
        let window = window(SidebarView(store: store), width: 220)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try press(.keyDown, in: store)
        var positions: [CGFloat] = []
        for path in ["", "Coastal walks"] {
            store.setItemFocus(LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: path), folder: true), active: true)
            try await settle(host)
            let menus = rowMenus(in: host)
            XCTAssertEqual(menus.count, 1, path)
            try positions.append(XCTUnwrap(menus.first).convert(.zero, to: nil).y)
        }
        XCTAssertGreaterThan(positions[0], positions[1] + 20, "Each menu sits on its own row")
    }

    func testHoverRevealsTheMenuInPlace() async throws {
        // Some locked sessions suppress even directly delivered SwiftUI hover
        // events. Probe a plain view independently of the sidebar in that case.
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
           session["CGSSessionScreenIsLocked"] as? Bool == true {
            var entered = false
            let control = window(Color.blue.onHover { if $0 { entered = true } }, width: 220)
            defer { control.close() }
            try await settle(XCTUnwrap(control.contentView))
            try await movePointer(to: NSPoint(x: 90, y: 350), in: control)
            try XCTSkipUnless(entered, "This locked Mac didn’t deliver hover events to a plain SwiftUI view. Run on an unlocked desktop.")
        }
        let workspace = try makeTempDirectory(prefix: "SidebarHover")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = LibraryRecord(displayName: "Field Notes", rootPath: "/missing/Field Notes")
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        defer { store.shutdownMonitoring() }
        store.folderTreesByLibrary[library.id] = [FolderNode(libraryID: library.id, name: "Coastal walks", relativePath: "Coastal walks", children: [], documentCount: 4)]
        store.expandedLibraryIDs.insert(library.id)
        let window = window(SidebarView(store: store), width: 220)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        for path in ["", "Coastal walks"] {
            // Focus shows where each menu belongs.
            try press(.keyDown, in: store)
            let target = LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: path), folder: true)
            store.setItemFocus(target, active: true)
            try await settle(host)
            let place = try XCTUnwrap(rowMenus(in: host).first).convert(XCTUnwrap(rowMenus(in: host).first).bounds, to: nil)
            store.setItemFocus(target, active: false)
            try await settle(host)
            XCTAssertEqual(rowMenus(in: host).count, 0)
            // Point at the name, then at the menu itself.
            for x in [90, place.midX] {
                try await movePointer(to: NSPoint(x: x, y: place.midY), in: window)
                let menu = try XCTUnwrap(rowMenus(in: host).first, "\(path) at \(x)")
                XCTAssertEqual(menu.convert(menu.bounds, to: nil), place)
            }
            try await movePointer(to: NSPoint(x: 90, y: 20), in: window)
            XCTAssertEqual(rowMenus(in: host).count, 0, "Leaving restores the count")
        }
    }

    /// Changes only the counts, so any difference to the left of them means a name gave way.
    func testRealRowsGiveNamesPriorityOverCounts() async throws {
        let long = "Community Garden Planning and Seed Exchange"
        // The second library gives “docs” a long location, which matters more than its count.
        let cases: [(name: String, twin: Bool, blocked: Bool, folder: String?, showsCount: Bool)] = [
            ("Field Notes", false, false, nil, true), (long, false, false, nil, false), ("docs", true, false, nil, false),
            ("Studio", false, true, nil, true), ("Journal", false, false, "Ideas", true), ("Journal", false, false, long, false)
        ]
        for item in cases {
            let workspace = try makeTempDirectory(prefix: "SidebarCounts")
            defer { try? FileManager.default.removeItem(at: workspace) }
            let library = LibraryRecord(displayName: item.name, rootPath: "/missing/northwind-and-company/website-and-guides/\(item.name)")
            let twin = LibraryRecord(displayName: item.name, rootPath: "/missing/northwind-and-company/handbook-and-policies/\(item.name)")
            let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: item.twin ? [library, twin] : [library])
            defer { store.shutdownMonitoring() }
            if item.twin { XCTAssertNotEqual(store.libraryLabel(for: library.id), item.name) }
            if item.blocked { store.mcpGrantStatusesByLibrary[library.id] = .invalidatedRootMismatch(configuredLevel: .readWrite) }
            store.expandedLibraryIDs.insert(library.id)
            store.selectSidebar(.allLibraries)
            let window = window(SidebarView(store: store), width: 200)
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            var images: [NSBitmapImageRep] = []
            // One digit can share the menu’s space. Four need more, so they only show beside a name that fits.
            for count in [1111, 1888] {
                if let folder = item.folder {
                    store.folderTreesByLibrary[library.id] = [FolderNode(libraryID: library.id, name: folder, relativePath: folder, children: [], documentCount: count)]
                } else {
                    store.documentsByLibrary[library.id] = (0..<count).map { index in
                        let name = "Note \(index).md"
                        return DocumentItem(
                            id: DocumentID(libraryID: library.id, relativePath: name), title: name, fileName: name, relativePath: name,
                            directoryPath: "", format: .markdown, fileSize: 1, modifiedAt: nil
                        )
                    }
                }
                try await settle(host)
                try images.append(pixels(host))
            }
            let scale = CGFloat(images[0].pixelsWide) / images[0].size.width
            var name = false, count = false
            // Start below All Libraries, whose count changes too.
            for y in Int(180 * scale)..<Int(500 * scale) {
                for x in Int(10 * scale)..<Int(190 * scale) where differs(images[0], images[1], x, y) {
                    if CGFloat(x) < 130 * scale { name = true } else { count = true }
                }
            }
            XCTAssertFalse(name, "\(item) moved")
            XCTAssertEqual(count, item.showsCount, "\(item)")
        }
    }

    func testTheMenuStaysWhileItsOpenAndLeavesWithTheSelection() async throws {
        let workspace = try makeTempDirectory(prefix: "SidebarOpenMenu")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = LibraryRecord(displayName: "Field Notes", rootPath: "/missing/Field Notes")
        let journal = LibraryRecord(displayName: "Journal", rootPath: "/missing/Journal")
        let other = LibraryTarget(id: DocumentID(libraryID: journal.id, relativePath: ""), folder: true)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library, journal])
        defer { store.shutdownMonitoring() }
        store.folderTreesByLibrary[library.id] = [FolderNode(libraryID: library.id, name: "Coastal walks", relativePath: "Coastal walks", children: [], documentCount: 4)]
        store.expandedLibraryIDs.insert(library.id)
        let window = window(SidebarView(store: store), width: 220)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView)
        try press(.keyDown, in: store)
        for path in ["", "Coastal walks"] {
            let target = LibraryTarget(id: DocumentID(libraryID: library.id, relativePath: path), folder: true)
            store.setItemFocus(target, active: true)
            try await settle(host)
            // The menu bar and other rows post the same notifications.
            let unrelated = NSMenu()
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: unrelated)
            store.invalidateItemFocus()
            try await settle(host)
            XCTAssertEqual(rowMenus(in: host).count, 0, "\(path) kept its button for another menu")
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: unrelated)

            store.setItemFocus(target, active: true)
            try await settle(host)
            let menu = try XCTUnwrap(rowMenus(in: host).first)
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: menu.menu)
            // Pressing the mouse clears the outline, and the pointer leaves the row to reach the menu.
            store.invalidateItemFocus()
            try await settle(host)
            XCTAssertTrue(rowMenus(in: host).first === menu, "\(path) kept its button")
            NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: unrelated)
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: unrelated)
            try await settle(host)
            XCTAssertTrue(rowMenus(in: host).first === menu, "Another menu closing leaves \(path) alone")
            // Another row’s menu can come and go while this one is open.
            store.setItemFocus(other, active: true)
            try await settle(host)
            XCTAssertEqual(rowMenus(in: host).count, 2, path)
            store.invalidateItemFocus()
            try await settle(host)
            XCTAssertTrue(rowMenus(in: host).first === menu, "\(path) lost its button to another row")
            NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: menu.menu)
            try await settle(host)
            XCTAssertEqual(rowMenus(in: host).count, 0, path)

            // Choosing All Libraries clears the outline but may not move SwiftUI’s focus.
            store.selectSidebar(path.isEmpty ? .library(library.id) : .folder(libraryID: library.id, relativePath: path))
            try await settle(host)
            store.itemFeedback.focusRequest = target
            let focused = await waitUntil { store.focusedLibraryItem == target }
            XCTAssertTrue(focused)
            store.invalidateItemFocus()
            store.selectSidebar(.allLibraries)
            try await settle(host)
            XCTAssertEqual(rowMenus(in: host).count, 0, "\(path) kept a menu without an outline")
        }
    }

    /// A problem changes the end of its own row. It never adds a line or moves the rows below.
    func testRowsKeepOneHeightAndOnlyMissingFoldersAreMarked() async throws {
        let workspace = try makeTempDirectory(prefix: "SidebarHeights")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let libraries = ["Travel Drive", "Journal"].map { LibraryRecord(displayName: $0, rootPath: "/missing/\($0)") }
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: libraries)
        defer { store.shutdownMonitoring() }
        let id = libraries[0].id
        for width in [200, 240, 320] as [CGFloat] {
            store.offlineLibraryIDs = []
            store.mcpGrantStatusesByLibrary = [:]
            store.selectSidebar(.allLibraries)
            let window = window(SidebarView(store: store), width: width)
            defer { window.close() }
            let host = try XCTUnwrap(window.contentView)
            try await settle(host)
            let plain = try pixels(host)

            store.mcpGrantStatusesByLibrary[id] = .invalidatedRootMismatch(configuredLevel: .readWrite)
            try await settle(host)
            XCTAssertNil(try changedRows(plain, pixels(host)), "Blocked agent access stays in the menu and Settings")

            store.selectSidebar(.library(id))
            try await settle(host)
            // All Libraries loses its selection too, so look below it.
            let selected = try XCTUnwrap(changedRows(plain, pixels(host), from: 100))
            XCTAssertEqual(selected.count, 28, "Selected at \(width)")

            store.selectSidebar(.allLibraries)
            store.offlineLibraryIDs = [id]
            try await settle(host)
            let offline = try XCTUnwrap(changedRows(plain, pixels(host)))
            XCTAssertTrue(selected.contains(offline.lowerBound) && selected.contains(offline.upperBound - 1), "Offline at \(width)")

            store.selectSidebar(.library(id))
            try await settle(host)
            XCTAssertEqual(try changedRows(plain, pixels(host), from: 100), selected, "Selecting an offline library at \(width)")
        }
    }

    func testLocationsShortenBeforeNamesButStayVisible() {
        func widths(_ name: String, _ place: String, in width: CGFloat) -> Widths {
            let widths = Widths()
            let window = window(SidebarNameLayout {
                Text(name).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.name = $0 }
                Text(place).onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.count = $0 }
            }.lineLimit(1).frame(width: width), width: width)
            defer { window.close() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            return widths
        }
        let ideal = widths("Recipes", "Home", in: 600)
        XCTAssertGreaterThan(ideal.count, 20)
        let narrow = widths("Recipes", "Home", in: 108)
        XCTAssertEqual(narrow.name, ideal.name, accuracy: 0.5)
        XCTAssertEqual(narrow.count, ideal.count, accuracy: 0.5)
        let path = widths("Recipes", "northwind-and-company/website", in: 108)
        XCTAssertEqual(path.name, ideal.name, accuracy: 0.5)
        XCTAssertGreaterThan(path.count, 30)
        XCTAssertGreaterThan(widths("Community Garden Planning", "northwind-and-company", in: 108).count, 25)
    }

    func testOnlyTypingShowsKeyboardFocus() throws {
        let feedback = ItemFeedback()
        XCTAssertFalse(feedback.showsFocus)
        try feedback.noteInput(event(.keyDown, modifiers: .command))
        XCTAssertFalse(feedback.showsFocus, "Copying from a clicked row adds no outline")
        try feedback.noteInput(event(.keyDown))
        XCTAssertTrue(feedback.showsFocus)
        try feedback.noteInput(event(.leftMouseDown))
        XCTAssertFalse(feedback.showsFocus)
    }

    private func press(_ type: NSEvent.EventType, in store: AppStore) throws { try store.itemFeedback.noteInput(event(type)) }

    private func event(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try XCTUnwrap(type == .keyDown
            ? NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                               characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)
            : NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                                 eventNumber: 0, clickCount: 1, pressure: 1))
    }

    /// The first menu button is Add Library.
    private func rowMenus(in host: NSView) -> [NSPopUpButton] {
        func find(_ view: NSView) -> [NSPopUpButton] { [view as? NSPopUpButton].compactMap(\.self) + view.subviews.flatMap(find) }
        return find(host).sorted { $0.convert(NSPoint.zero, to: nil).y > $1.convert(NSPoint.zero, to: nil).y }.dropFirst().map(\.self)
    }

    private func movePointer(to point: NSPoint, in window: NSWindow) async throws {
        let host = try XCTUnwrap(window.contentView)
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .mouseMoved, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
        ))
        // Tell the hosting view directly, so the test never moves the real pointer.
        host.mouseExited(with: event)
        host.mouseEntered(with: event)
        try await settle(host)
    }

    private func settle(_ host: NSView) async throws {
        for _ in 0..<5 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func pixels(_ host: NSView) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: image)
        return image
    }

    private func differs(_ before: NSBitmapImageRep, _ after: NSBitmapImageRep, _ x: Int, _ y: Int) -> Bool {
        // Read the bytes. Asking for an NSColor at every pixel takes seconds.
        guard let a = before.bitmapData, let b = after.bitmapData, after.bitsPerSample == 8, !after.isPlanar,
              before.bytesPerRow == after.bytesPerRow, before.bitsPerPixel == after.bitsPerPixel else { return false }
        let start = y * after.bytesPerRow + x * after.bitsPerPixel / 8
        return (0..<after.samplesPerPixel).reduce(0) { $0 + abs(Int(a[start + $1]) - Int(b[start + $1])) } > 15
    }

    /// The range of points from the top that changed.
    private func changedRows(_ before: NSBitmapImageRep, _ after: NSBitmapImageRep, from top: Int = 0) -> Range<Int>? {
        let scale = after.pixelsHigh / Int(after.size.height)
        let rows = (top..<Int(after.size.height)).filter { y in
            (y * scale..<(y + 1) * scale).contains { row in
                if let a = before.bitmapData, let b = after.bitmapData, before.bytesPerRow == after.bytesPerRow,
                   memcmp(a + row * after.bytesPerRow, b + row * after.bytesPerRow, after.bytesPerRow) == 0 { return false }
                return (0..<after.pixelsWide).contains { differs(before, after, $0, row) }
            }
        }
        guard let first = rows.first, let last = rows.last else { return nil }
        return first..<(last + 1)
    }

    /// Finds the focused row by its outline, then compares what’s inside it.
    private func changes(_ before: NSBitmapImageRep, _ after: NSBitmapImageRep) -> (name: Bool, trailing: Bool)? {
        func differs(_ x: Int, _ y: Int) -> Bool { self.differs(before, after, x, y) }
        let scale = Double(after.pixelsWide) / Double(after.size.width), middle = after.pixelsWide / 2
        let outline = (0..<after.pixelsHigh).filter { differs(middle, $0) }
        guard let top = outline.first, let bottom = outline.last, Double(bottom - top) > 15 * scale else { return nil }
        let inset = Int(4 * scale), end = after.pixelsWide - Int(10 * scale) - inset, split = end - Int(26 * scale)
        var result = (name: false, trailing: false)
        for y in (top + inset)..<(bottom - inset) {
            for x in (Int(10 * scale) + inset)..<end where differs(x, y) {
                if x < split { result.name = true } else { result.trailing = true }
            }
        }
        return result
    }
}
