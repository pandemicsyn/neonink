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
        try "#travel/italy #film".write(to: notes.appendingPathComponent("Trip.md"), atomically: true, encoding: .utf8)
        try "#archived".write(to: notes.appendingPathComponent("Old.md"), atomically: true, encoding: .utf8)
        let library = LibraryRecord(displayName: "Notes", rootPath: notes.path)
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        _ = try await index.syncLibrary(library)
        let store = AppStore(persistence: persistence, searchIndex: index, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        store.selectSearch(scope: .allLibraries)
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

        func key(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], repeating: Bool = false) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: repeating, keyCode: code))
        }
        // Give the field editor a turn on the main queue. Only poll when the
        // next key depends on a pending focus, inventory or result change.
        func settle(line: UInt = #line, until ready: () -> Bool = { true }) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            host.layoutSubtreeIfNeeded()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            repeat {
                host.layoutSubtreeIfNeeded()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(30))
            } while ContinuousClock.now < deadline
            XCTFail("Search field did not settle for \(store.searchQuery)", line: line)
        }

        func typeAurora() throws {
            for (character, code) in zip("Aurora", [0, 32, 15, 31, 15, 0] as [UInt16]) {
                window.sendEvent(try key(code, String(character), character == "A" ? .shift : []))
            }
        }

        func complete(_ before: String, suffix: String = "", event: NSEvent? = nil, hold: Bool = false) async throws {
            window.sendEvent(try event ?? key(36, "\r"))
            try await settle {
                guard let editor = window.firstResponder as? NSTextView else { return false }
                return store.searchQuery == before + " " + suffix && editor.string == before + " " + suffix
                    && editor.selectedRange() == NSRange(location: before.utf16.count + 1, length: 0)
            }
            if hold {
                try await settle { !store.searchState.results.isEmpty }
                window.sendEvent(try key(36, "\r", repeating: true))
                try await settle()
                XCTAssertTrue(opened.isEmpty)
            }
            let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
            XCTAssertEqual(editor.string, before + " " + suffix)
            try typeAurora()
            try await settle { store.searchQuery == before + " Aurora" + suffix }
            XCTAssertEqual(store.searchQuery, before + " Aurora" + suffix)
        }

        try await settle { window.firstResponder is NSTextView }
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)

        // Send the keystrokes without yielding between events. A fresh
        // operator and a token inserted before a suffix must both complete.
        let codes: [Character: UInt16] = ["-": 27, "t": 17, "a": 0, "g": 5, ":": 41, "r": 15, "v": 9, "e": 14, "l": 37, "/": 44, "i": 34]
        func typeRapidly(_ typed: String) throws {
            for character in typed {
                window.sendEvent(try key(XCTUnwrap(codes[character]), String(character), character == ":" ? .shift : []))
            }
        }
        for (before, typed, after, completion) in [
            ("", "tag:trav", "", "tag:travel"),
            ("", "-tag:trav", "", "-tag:travel"),
            ("tag:film ", "-tag:ar", "", "-tag:archived"),
            ("", "tag:trav", " tag:film", "tag:travel"),
            ("tag:白鳥 ", "-tag:ar", " tag:film", "-tag:archived"),
            ("café ", "tag:travel/it", " tag:film", "tag:travel/italy")
        ] {
            if !before.isEmpty || !after.isEmpty {
                store.replaceSearchQuery(before + after, scope: .allLibraries)
                try await settle { editor.string == before + after }
                editor.setSelectedRange(NSRange(location: before.utf16.count, length: 0))
                try await settle()
            }
            try typeRapidly(typed)
            try await settle {
                if case .results = store.searchState { return store.searchQuery == before + typed + after }
                return false
            }
            try await complete(before + completion, suffix: after, hold: before.isEmpty && after.isEmpty)
            window.sendEvent(try key(53, "\u{1b}"))
            try await settle { editor.string.isEmpty && store.searchQuery.isEmpty }
        }
        XCTAssertTrue(opened.isEmpty)
        // Clear Search in the reader updates the store without a focus request.
        store.replaceSearchQuery("long missing term", scope: .allLibraries, selectAll: true)
        try await settle { editor.selectedRange().length == 17 }
        store.updateSearchQuery("")
        try await settle { editor.string.isEmpty }
        window.sendEvent(try key(17, "t"))
        try await settle { store.searchQuery == "t" }

        // Leave the field before activating a suggestion by keyboard.
        store.replaceSearchQuery(" tag:film", scope: .allLibraries)
        try await settle { editor.string == " tag:film" }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        try await settle()
        try typeRapidly("tag:trav")
        try await settle { editor.string == "tag:trav tag:film" }
        XCTAssertTrue(window.makeFirstResponder(nil))
        try await settle()
        let literal = try key(36, "\r", .control)
        try await settle { window.performKeyEquivalent(with: literal) }
        try await settle { store.searchQuery == "\"tag:trav\"  tag:film" }
        try await settle { (window.firstResponder as? NSTextView)?.selectedRange() == NSRange(location: 11, length: 0) }
        try typeAurora()
        try await settle { store.searchQuery == "\"tag:trav\" Aurora tag:film" }

        store.replaceSearchQuery("#travel", scope: .allLibraries)
        // This shortcut is registered only once the indexed tag is available.
        let shortcut = try key(36, "\r", .control)
        try await settle { window.performKeyEquivalent(with: shortcut) }
        try await settle { editor.string == "tag:travel " }
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 11, length: 0))
        // A transfer replaces even an existing long selection. Canonically
        // equivalent spellings can have different field-editor offsets.
        for text in ["tag:café/film", "tag:cafe\u{301}/film", "tag:"] {
            store.replaceSearchQuery(text, scope: .allLibraries, selectAll: true)
            try await settle {
                editor.string == text && editor.selectedRange() == NSRange(location: 0, length: editor.string.utf16.count)
            }
        }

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
            try await settle { editor.string == "tag:trav" }
            try await complete("tag:travel", event: event)
        }
        store.replaceSearchQuery("tag:travel -tag:ar tag:film", scope: .allLibraries)
        try await settle { editor.string == "tag:travel -tag:ar tag:film" }
        editor.setSelectedRange(NSRange(location: "tag:travel -tag:ar".utf16.count, length: 0))
        try await settle()
        try await complete("tag:travel -tag:archived", suffix: " tag:film")
        XCTAssertTrue(opened.isEmpty)

        store.replaceSearchQuery("tag:", scope: .allLibraries)
        try await settle { editor.string == "tag:" }
        XCTAssertTrue(window.performKeyEquivalent(with: try key(36, "\r", .control)))
        try await settle { editor.string == "\"tag:\" " }
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 7, length: 0))

        store.replaceSearchQuery("tag:trav", scope: .allLibraries)
        try await settle { editor.string == "tag:trav" }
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
        try await settle { !opened.isEmpty }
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
