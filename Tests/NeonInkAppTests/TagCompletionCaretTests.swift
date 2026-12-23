import AppKit
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class TagCompletionCaretTests: XCTestCase {
    private struct SearchPane: View {
        let store: AppStore
        let open: (SearchResultRowItem) -> Void

        var body: some View {
            FullTextSearchView(
                query: Binding(get: { store.searchQuery }, set: store.updateSearchQuery),
                scope: .constant(.allLibraries), libraries: store.searchLibraryOptions,
                state: store.searchState, colors: store.activeColors, onOpenResult: open
            ).environment(store)
        }
    }

    func testReturnContinuesEditingAtCompletedToken() async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let notes = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "#travel #film".write(to: notes.appendingPathComponent("Trip.md"), atomically: true, encoding: .utf8)
        try "#archived".write(to: notes.appendingPathComponent("Old.md"), atomically: true, encoding: .utf8)
        let library = LibraryRecord(displayName: "Notes", rootPath: notes.path)
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        _ = try await index.syncLibrary(library)
        let store = AppStore(persistence: persistence, searchIndex: index, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.replaceSearchQuery("#travel", scope: .allLibraries)
        var opened: [String] = []
        let host = NSHostingView(rootView: SearchPane(store: store) { opened.append($0.relativePath) })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 600),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        store.itemReaderWindow = window
        window.orderBack(nil)
        defer { window.close() }

        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        }
        // Allow the field editor to process an event and wait for asynchronous
        // focus, inventory or result changes when the next key depends on them.
        func settle(line: UInt = #line, until ready: () -> Bool = { true }) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            repeat {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(30))
                if ready() { return }
            } while ContinuousClock.now < deadline
            XCTFail("Search field did not settle for \(store.searchQuery)", line: line)
        }

        func complete(_ before: String, suffix: String = "", event: NSEvent? = nil) async throws {
            window.sendEvent(try event ?? key(36, "\r"))
            try await settle { store.searchQuery == before + suffix }
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertEqual(editor.string, before + suffix)
            XCTAssertEqual(editor.selectedRange(), NSRange(location: before.utf16.count, length: 0))
            window.sendEvent(try key(49, " "))
            try await settle()
            XCTAssertEqual(store.searchQuery, before + " " + suffix)
        }

        try await settle { window.firstResponder is NSTextView }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)

        // This shortcut is registered only once the indexed tag is available.
        let shortcut = try key(36, "\r", .control)
        try await settle { window.performKeyEquivalent(with: shortcut) }
        try await settle { editor.string == "tag:travel" }
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 10, length: 0))
        store.replaceSearchQuery("tag:", scope: .allLibraries, selectAll: true)
        try await settle { editor.string == "tag:" && editor.selectedRange() == NSRange(location: 0, length: 4) }

        // Down twice passes archived and film to select travel.
        for _ in 0..<2 {
            window.sendEvent(try key(125, "\u{F701}", [.function, .numericPad]))
            try await settle()
        }
        try await complete("tag:travel")
        editor.insertText("tag:trav", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await settle()
        try await complete("tag:travel")
        for event in [try key(36, "\r", .capsLock), try key(76, "\u{3}", .numericPad)] {
            store.replaceSearchQuery("tag:trav", scope: .allLibraries)
            try await settle()
            try await complete("tag:travel", event: event)
        }
        store.replaceSearchQuery("tag:travel -tag:ar tag:film", scope: .allLibraries)
        try await settle()
        editor.setSelectedRange(NSRange(location: "tag:travel -tag:ar".utf16.count, length: 0))
        try await settle()
        try await complete("tag:travel -tag:archived", suffix: " tag:film")
        XCTAssertTrue(opened.isEmpty)

        store.replaceSearchQuery("tag:", scope: .allLibraries)
        try await settle { editor.string == "tag:" }
        XCTAssertTrue(window.performKeyEquivalent(with: try key(36, "\r", .control)))
        try await settle { editor.string == "\"tag:\"" }
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 6, length: 0))

        store.replaceSearchQuery("tag:trav", scope: .allLibraries)
        try await settle()
        window.sendEvent(try key(36, "\r", .shift))
        try await settle()
        XCTAssertEqual(store.searchQuery, "tag:trav")
        editor.setMarkedText("tag:trav", selectedRange: NSRange(location: 8, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await settle()
        XCTAssertTrue(editor.hasMarkedText())
        window.sendEvent(try key(36, "\r"))
        try await settle()
        XCTAssertEqual(store.searchQuery, "tag:trav")
        editor.unmarkText()
        XCTAssertTrue(opened.isEmpty)

        store.replaceSearchQuery("tag:travel", scope: .allLibraries)
        try await settle { store.searchState.results.first?.relativePath == "Trip.md" && editor.string == "tag:travel" }
        window.sendEvent(try key(36, "\r"))
        try await settle()
        XCTAssertEqual(opened, ["Trip.md"])

        let plain = root.appendingPathComponent("Plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try "tag examples".write(to: plain.appendingPathComponent("Text.md"), atomically: true, encoding: .utf8)
        let empty = LibraryRecord(displayName: "Plain", rootPath: plain.path)
        _ = try await index.syncLibrary(empty)
        store.libraries = [empty]
        store.replaceSearchQuery("tag:", scope: .allLibraries)
        try await settle { store.searchState.results.first?.relativePath == "Text.md" && editor.string == "tag:" }
        window.sendEvent(try key(36, "\r"))
        try await settle()
        XCTAssertEqual(store.searchQuery, "tag:")
        XCTAssertEqual(opened, ["Trip.md"])
    }
}
