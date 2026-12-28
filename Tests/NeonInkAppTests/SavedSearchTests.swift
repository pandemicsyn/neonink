import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class SavedSearchTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var persistence: PersistenceStore { PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")) }

    func testMalformedEntriesAndMissingKey() throws {
        let minimal = try JSONSerialization.data(withJSONObject: ["schemaVersion": AppStateSnapshot.currentSchemaVersion, "libraries": []] as [String: Any])
        let decodedMinimal = try JSONDecoder().decode(AppStateSnapshot.self, from: minimal)
        XCTAssertTrue(decodedMinimal.savedSearches.isEmpty)
        var state = AppStateSnapshot()
        state.savedSearches = [SavedSearch(name: "Trips", query: "  tag:travel  "), SavedSearch(name: "Books", query: "tag:read")]
        let data = try JSONEncoder().encode(state)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var entries = try XCTUnwrap(json["savedSearches"] as? [Any])
        entries.insert(["bad": 1], at: 1)
        entries.insert(NSNull(), at: 0)
        entries.append(entries[1])
        json["savedSearches"] = entries
        let decoded = try JSONDecoder().decode(AppStateSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(decoded, state)
    }

    func testBatchKeepsOrderAndRequiresExactQueries() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let a = SavedSearch(name: "Trips", query: "café")
        let b = SavedSearch(name: "Photos", query: "tag:blue")
        try store.saveCollection(a)
        try store.saveCollection(b)
        let decomposed = "cafe\u{301}"
        let first = SavedSearchQueryChange(id: a.id, expectedQuery: a.query, newQuery: decomposed)
        let second = SavedSearchQueryChange(id: b.id, expectedQuery: b.query, newQuery: " tag:sky  ")
        let missing = UUID()
        XCTAssertThrowsError(try store.updateSavedSearchQueries([
            second, .init(id: a.id, expectedQuery: decomposed, newQuery: "wrong"),
            .init(id: missing, expectedQuery: "", newQuery: "wrong")
        ])) { XCTAssertEqual($0 as? SavedSearchError, .conflicts([a.id, missing])) }
        XCTAssertThrowsError(try store.updateSavedSearchQueries([first, second, first])) {
            XCTAssertEqual($0 as? SavedSearchError, .conflicts([a.id]))
        }
        XCTAssertThrowsError(try store.updateSavedSearchQueries([first, .init(id: b.id, expectedQuery: b.query, newQuery: "  ")])) {
            XCTAssertEqual($0 as? SavedSearchError, .invalid)
        }
        XCTAssertEqual(store.savedSearches, [a, b])
        XCTAssertEqual(persistence.load().savedSearches, [a, b])
        try store.updateSavedSearchQueries([second, first])
        XCTAssertEqual(store.savedSearches.map(\.id), [a.id, b.id])
        XCTAssertEqual(store.savedSearches.map(\.query), [decomposed, second.newQuery])
        XCTAssertEqual(persistence.load().savedSearches, store.savedSearches)
        try store.updateSavedSearchQueries([.init(id: a.id, expectedQuery: decomposed, newQuery: a.query)])
        XCTAssertTrue(persistence.load().savedSearches[0].query.utf8.elementsEqual(a.query.utf8))
        try FileManager.default.removeItem(at: persistence.fileURL)
        try FileManager.default.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.updateSavedSearchQueries([first]))
        XCTAssertEqual(store.savedSearches.first, a)
    }

    func testValidationRenameEditRemove() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        XCTAssertThrowsError(try store.saveCollection(.init(name: " ", query: "tag:a")))
        XCTAssertThrowsError(try store.saveCollection(.init(name: "Trips", query: "  ")))
        let a = SavedSearch(name: "Trips", query: "", reading: .init(status: .unread))
        try store.saveCollection(a)
        XCTAssertThrowsError(try store.saveCollection(.init(name: " trips ", query: "tag:b")))
        var b = a
        b.name = "  Iceland  "
        b.scope = .library(UUID())
        b.reading = .init()
        try store.saveCollection(b, replacing: a)
        b.name = "Iceland"
        XCTAssertEqual(store.savedSearches, [b])
        XCTAssertThrowsError(try store.saveCollection(b, replacing: a))
        let films = SavedSearch(name: "Films", query: "tag:film")
        try store.saveCollection(films)
        try store.removeCollection(a.id)
        XCTAssertEqual(store.savedSearches, [films])
        XCTAssertEqual(try savedRegistry(persistence).savedSearches, [films])
    }
}
