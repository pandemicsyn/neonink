import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

/// Drives the real search pane at its narrowest width with synthetic notes.
@MainActor
final class SearchFilterChoiceTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var store: AppStore!
    private var window: NSWindow!
    private var library: LibraryRecord!

    private struct Pane: View {
        let store: AppStore

        var body: some View {
            FullTextSearchView(
                query: Binding(get: { store.searchQuery }, set: store.updateSearchQuery),
                scope: Binding(get: { store.searchScope }, set: store.updateSearchScope), libraries: store.searchLibraryOptions,
                state: store.searchState, colors: store.activeColors, onOpenResult: { _ in }
            ).environment(store)
        }
    }

    private func start(_ notes: [String: String]) async throws {
        _ = NSApplication.shared
        let folder = root.appendingPathComponent("Northlight")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in notes { try Data(text.utf8).write(to: folder.appendingPathComponent(name)) }
        library = LibraryRecord(displayName: "Northlight", rootPath: folder.path)
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("Profile/state.json"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Profile"), withIntermediateDirectories: true)
        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        _ = try await index.syncLibrary(library)
        store = AppStore(persistence: persistence, searchIndex: index, autoLaunchRestore: false)
        store.libraries = [library]
        store.selectSearch(scope: .library(library.id))
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: Pane(store: store))
        store.itemReaderWindow = window
        window.orderBack(nil)
        try await settle { self.window.firstResponder is NSTextView }
    }

    override func tearDown() async throws {
        window?.close()
        store?.shutdownMonitoring()
        try? FileManager.default.removeItem(at: root)
    }

    private func settle(line: UInt = #line, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if ready() { return }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        XCTFail("Did not settle for \(store.searchQuery)", line: line)
    }

    private func press(_ code: UInt16, _ text: String, _ flags: NSEvent.ModifierFlags = [], in target: NSWindow? = nil) throws {
        let target = target ?? window!
        try target.sendEvent(XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: target.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code
        )))
    }

    private func replace(_ query: String) async throws {
        store.replaceSearchQuery(query, scope: .library(library.id))
        try await settle { (self.window.firstResponder as? NSTextView)?.string == query }
        // Typing leaves the caret at the end. Replacing the text may not.
        (window.firstResponder as? NSTextView)?.setSelectedRange(NSRange(location: query.utf16.count, length: 0))
        try await Task.sleep(for: .milliseconds(60))
    }

    private func rows() async throws -> [String] {
        store.executeSearchNow()
        try await settle { if case .results = self.store.searchState { true } else { false } }
        return store.searchState.results.map(\.relativePath)
    }

    func testNoMatchesKeepsTheLiteralQueryReadable() {
        XCTAssertEqual(FullTextSearchView.noMatchesTitle(for: " dawn "), "No matches for “dawn”")
        XCTAssertEqual(FullTextSearchView.noMatchesTitle(for: "\"has:\" "), "No matches for \"has:\"")
        XCTAssertEqual(FullTextSearchView.noMatchesTitle(for: "dawn \"modified:\""), "No matches for dawn \"modified:\"")
    }

    func testKeyboardChoosesFilterItsOppositeAndLiteralText() async throws {
        try await start(["Open.md": "- [ ] Pack", "Done.md": "- [x] Pack", "Syntax.md": "Type has: to filter"])
        try await replace("has:")
        try press(36, "\r")
        try await settle { self.store.searchQuery == "has:task" }
        let open = try await rows()
        XCTAssertEqual(open, ["Open.md"])

        try await replace("has:")
        for _ in 0..<2 {
            try press(125, "\u{F701}", [.function, .numericPad])
            try await Task.sleep(for: .milliseconds(40))
        }
        try press(36, "\r")
        try await settle { self.store.searchQuery == "-has:task" }
        let others = try await rows()
        XCTAssertEqual(Set(others), ["Done.md", "Syntax.md"])

        try await replace("has:")
        try await settle { (try? self.literalKey()) == true }
        try await settle { self.store.searchQuery == "\"has:\"" }
        let literal = try await rows()
        XCTAssertEqual(literal, ["Syntax.md"])
    }

    private func literalKey() throws -> Bool {
        try window.performKeyEquivalent(with: XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        )))
    }

    func testChooseDatesInsertsOrLeavesTheQuery() async throws {
        try await start(["Trip.md": "#travel"])
        let query = "tag:travel modified:"
        try await replace(query)
        func openDates(moving steps: Int) async throws -> NSWindow {
            for _ in 0..<steps {
                try press(125, "\u{F701}", [.function, .numericPad])
                try await Task.sleep(for: .milliseconds(40))
            }
            try press(36, "\r")
            try await settle { self.window.attachedSheet != nil }
            try await Task.sleep(for: .milliseconds(100))
            return try XCTUnwrap(window.attachedSheet)
        }
        let cancelled = try await openDates(moving: 3)
        XCTAssertEqual(store.searchQuery, query)
        try press(53, "\u{1b}", in: cancelled)
        try await settle { self.window.attachedSheet == nil }
        XCTAssertEqual(store.searchQuery, query)

        // Cancel returns to the field with Choose Dates still selected.
        try await settle { (self.window.firstResponder as? NSTextView)?.selectedRange() == NSRange(location: query.utf16.count, length: 0) }
        try await Task.sleep(for: .milliseconds(60))
        let accepted = try await openDates(moving: 0)
        try press(36, "\r", in: accepted)
        try await settle { self.window.attachedSheet == nil && self.store.searchQuery != query }
        let calendar = SearchTime.live.calendar
        let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -6, to: Date()))
        let expected = try "tag:travel " + XCTUnwrap(DateFilterSheet.filter(prefix: "modified:", start: start, end: Date(), calendar: calendar))
        XCTAssertEqual(store.searchQuery, expected)
        XCTAssertNil(DocumentSearchQuery.unfinishedFilter(in: store.searchQuery))
        // The caret returns to the end of the new filter, ready for another word.
        try await settle {
            (self.window.firstResponder as? NSTextView).map { $0.string == expected && $0.selectedRange() == NSRange(location: expected.utf16.count, length: 0) } == true
        }
        try press(49, " ")
        try await settle { self.store.searchQuery == expected + " " }
    }

    func testCountsMatchesPastTheFirstPage() async throws {
        try await start(Dictionary(uniqueKeysWithValues: (0..<160).map { ("\($0).md", "- [ ] Pack") }))
        try await replace("has:task")
        try await settle { self.store.searchTotal == 160 }
        XCTAssertEqual(store.searchState.results.count, 150)
        XCTAssertEqual(store.searchState.results.first?.evidence, [.task("Pack")])
        try await replace("has:attachment")
        try await settle { self.store.searchTotal == 0 }
        XCTAssertEqual(FullTextSearchView.resultCount(shown: 150, total: nil), "150+ results")
        XCTAssertEqual(FullTextSearchView.resultCount(shown: 1, total: 1), "1 result")
        XCTAssertEqual(FullTextSearchView.resultCount(shown: 150, total: 1028), "\(1028.formatted()) results")
    }

    func testSaveCollectionFitsBesideTheLibrary() {
        let button = NSHostingView(rootView: SaveCollectionButton(query: "has:task", scope: .allLibraries, draft: .constant(nil)))
        XCTAssertEqual(DocumentSearchQuery.unfinishedFilter(in: "has: film"), "has:")
        // 260 points less the gutters and the gap leaves the library at least 90.
        XCTAssertLessThanOrEqual(button.fittingSize.width, 260 - 24 - 8 - 90)
    }
}
