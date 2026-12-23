import AppKit
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class TagInteractionTests: XCTestCase {
    func testExplicitChoiceOnlyForOneValidHashtag() throws {
        for input in ["#", "##heading", "#123", "#travel/", "#travel and", "\"#travel\"", "word#travel", "#travel.", "`#code`", "\"word tag:\""] {
            XCTAssertNil(TagInput(input), input)
        }
        let hash = try XCTUnwrap(TagInput("  #Travel/Iceland "))
        XCTAssertTrue(hash.isHash)
        XCTAssertEqual(hash.prefix, "travel/iceland")
        XCTAssertTrue(hash.options([]).isEmpty)
        XCTAssertTrue(try XCTUnwrap(TagInput("tag:")).unfinished)
        XCTAssertFalse(try XCTUnwrap(TagInput("tag:unknown")).unfinished)
    }

    func testInventoryScopeAndCompletionChoices() {
        var library = LibraryRecord(displayName: "Notes", rootPath: "/tmp/Notes")
        let key = TagInventoryKey(libraries: [library], revision: 1)
        library.lastDocumentPath = "Daybreak.md"
        library.readingPositions["Daybreak.md"] = .init()
        XCTAssertEqual(key, TagInventoryKey(libraries: [library], revision: 1))
        XCTAssertTrue(key.sameScope(as: TagInventoryKey(libraries: [library], revision: 2)))
        library.exclusions.append("Archive")
        XCTAssertFalse(key.sameScope(as: TagInventoryKey(libraries: [library], revision: 2)))

        let inventory = ["film", "travel", "travel/iceland"].map { TagSuggestion(name: $0, count: 2) }
        XCTAssertEqual(TagInput("#Travel")?.options(inventory), [inventory[1]])
        XCTAssertEqual(TagInput("tag:tra")?.options(inventory), Array(inventory.dropFirst()))
        XCTAssertEqual(TagInput("tag:travel")?.options(inventory), [])
        XCTAssertEqual(TagInput("-tag:travel/")?.options(inventory), [inventory[2]])
    }

    func testCompletionPreservesSurroundingQueryAndCaret() throws {
        let two = "tag: blue tag:tra"
        XCTAssertEqual(TagInput(two)?.replacing(in: two, with: "travel").0, "tag: blue tag:travel")
        let query = "\"blue hour\" tag:film   -tag:ar tag:travel"
        let end = try XCTUnwrap(query.range(of: "-tag:ar")).upperBound
        let completion = try XCTUnwrap(TagInput(query, caret: end))
        let (result, caret) = completion.replacing(in: query, with: "archived")
        XCTAssertEqual(result, "\"blue hour\" tag:film   -tag:archived tag:travel")
        XCTAssertEqual(result[caret...], " tag:travel")
        XCTAssertEqual(completion.replacing(in: query, with: nil).0, "\"blue hour\" tag:film   \"-tag:ar\" tag:travel")
    }

    func testFocusedReaderActionKeepsSelectionAndRejectsStaleTarget() throws {
        let view = NeonInkTextView(frame: .zero)
        let href = try XCTUnwrap(TagLink.matches("#film").first).href
        view.string = "Try #film"
        let selection = NSRange(location: 4, length: 5)
        view.textStorage?.addAttribute(.link, value: href, range: selection)
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(view.selectTag(backwards: false))
        var opened: String?
        view.onLinkTap = { opened = $0 }
        let action = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "Search tag film" })
        XCTAssertEqual(action.handler?(), true)
        XCTAssertEqual(opened, href)
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual((view.string as NSString).substring(with: selection), "#film")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertEqual(action.handler?(), false)
    }

    func testTagNavigationSpansStyleRunsAndStopsOnlyOnce() throws {
        let view = NeonInkTextView(frame: .zero)
        let label = "#design-日本語"
        view.string = label + " #film"
        let storage = try XCTUnwrap(view.textStorage)
        let first = (view.string as NSString).range(of: label)
        let second = (view.string as NSString).range(of: "#film")
        storage.addAttribute(.link, value: try XCTUnwrap(TagLink.matches(label).first).href, range: first)
        storage.addAttribute(.link, value: try XCTUnwrap(TagLink.matches("#film").first).href, range: second)
        storage.addAttribute(.foregroundColor, value: NSColor.systemPink, range: (view.string as NSString).range(of: "日本語"))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertTrue(view.selectTag(backwards: false))
        XCTAssertEqual(view.selectedRange(), first)
        XCTAssertTrue(view.selectTag(backwards: false))
        XCTAssertEqual(view.selectedRange(), second)
        XCTAssertTrue(view.selectTag(backwards: true))
        XCTAssertEqual(view.selectedRange(), first)
    }

    func testQuerySelectionIsBoundToTheTextAndReplacementRequest() {
        let original = "tag:café/film"
        let cursor = SearchFieldCursor(text: original, request: 1, selection: TextSelection(insertionPoint: original.endIndex))
        XCTAssertNotNil(cursor.selection(for: original, request: 1))
        XCTAssertNil(cursor.selection(for: "tag:a", request: 1))
        XCTAssertNil(cursor.selection(for: original.decomposedStringWithCanonicalMapping, request: 1))
        XCTAssertNil(cursor.selection(for: original, request: 2))
    }

    func testReaderOpensTagInOriginatingLibraryWithoutChangingDocument() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        store.libraries = [library]
        let id = DocumentID(libraryID: library.id, relativePath: "Daybreak.md")
        store.currentDocumentID = id
        let link = try XCTUnwrap(TagLink.matches("#travel/iceland").first)
        store.replaceSearchQuery("longer than the next term", scope: .allLibraries, selectAll: true)
        let previous = store.queryFocusRequest
        store.handleLinkTap(rawHref: link.href)
        XCTAssertNotEqual(store.queryFocusRequest, previous)
        XCTAssertFalse(store.selectTransferredQuery)
        XCTAssertEqual(store.searchQuery, "tag:travel/iceland")
        XCTAssertTrue(store.isSearchSelected)
        XCTAssertEqual(store.searchScope, .library(library.id))
        XCTAssertEqual(store.currentDocumentID, id)
    }
}
