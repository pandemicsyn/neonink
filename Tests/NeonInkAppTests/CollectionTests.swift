import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class CollectionTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var persistence: PersistenceStore { PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")) }

    private func library(_ name: String = "Trips", count: Int = 1) throws -> LibraryRecord {
        let url = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for number in 0..<count {
            try Data("# Blue hour\n#travel/iceland".utf8).write(to: url.appendingPathComponent("\(number).md"))
        }
        return LibraryRecord(displayName: name, rootPath: url.path, rootIdentity: LibraryRootIdentity.capture(at: url))
    }

    private func scan(_ library: LibraryRecord, in store: AppStore) async throws {
        let scanner = LibrarySnapshotScanner()
        if let previous = store.latestSnapshotsByLibrary[library.id] {
            let result = try await scanner.scanAndReconcile(library, against: previous).get()
            await store.applySuccessfulSnapshot(result.snapshot, reconciliation: result.reconciliation, isInitialBaseline: false)
        } else {
            let snapshot = try await scanner.scanSnapshot(for: library).get()
            await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        }
        await store.lastSearchSyncTask?.value
        await store.collectionResults.task?.value
    }

    func testSelectionCompatibilityAndAccessibility() throws {
        let search = SavedSearch(name: "Travel", query: "tag:travel")
        var snapshot = AppStateSnapshot(selectedSidebar: .collection(search.id))
        snapshot.savedSearches = [search]
        let data = try JSONEncoder().encode(snapshot)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["selectedSidebar"] as? [String: [String: String]], ["allLibraries": [:]])
        XCTAssertEqual(json["selectedCollection"] as? String, search.id.uuidString)
        XCTAssertEqual(json["schemaVersion"] as? Int, 2)
        XCTAssertEqual(try JSONDecoder().decode(AppStateSnapshot.self, from: data), snapshot)
        json.removeValue(forKey: "savedSearches")
        let restored = try JSONDecoder().decode(AppStateSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(restored.selectedSidebar, .allLibraries)
        XCTAssertEqual(CollectionRow.label(search.name), "Travel, collection")
        XCTAssertEqual(ReadingFilter.Status.changedSinceLastRead.title, "Changed Since Last Read")
    }

    func testUncappedIntersectionReadingAndScope() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 160)
        let other = try library("More")
        try persistence.save(AppStateSnapshot(libraries: [lib, other]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        try await scan(other, in: store)
        var search = SavedSearch(name: "Trips", query: "tag:travel -tag:archived \"blue hour\"", scope: .library(lib.id))
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        let all = Set(store.visibleDocuments.map(\.id))
        XCTAssertEqual(all.count, 160)
        let today = Date(timeIntervalSince1970: 3600)
        store.checkCollectionDay(now: today)
        let token = store.collectionResults.token
        store.checkCollectionDay(now: today)
        XCTAssertEqual(store.collectionResults.token, token)
        store.checkCollectionDay(now: today.addingTimeInterval(86400))
        XCTAssertGreaterThan(store.collectionResults.token, token)
        await store.collectionResults.task?.value
        let a = DocumentID(libraryID: lib.id, relativePath: "99.md")
        let b = DocumentID(libraryID: lib.id, relativePath: "98.md")
        func filtered(_ status: ReadingFilter.Status, starred: Bool = false) -> Set<DocumentID> {
            search.reading = .init(status: status, favoritesOnly: starred)
            return search.members(libraries: store.libraries, offline: [], documents: store.documentsByLibrary,
                                  matches: all, read: [a], changed: [b], favorites: [b], retained: nil)
        }
        XCTAssertEqual(filtered(.any), all)
        XCTAssertEqual(filtered(.read), [a])
        XCTAssertEqual(filtered(.changedSinceLastRead), [b])
        XCTAssertEqual(filtered(.unread), all.subtracting([a]))
        XCTAssertEqual(filtered(.unread, starred: true), [b])
        XCTAssertTrue(filtered(.read, starred: true).isEmpty)
        let original = try XCTUnwrap(store.activeCollection)
        search.reading = .init(favoritesOnly: true)
        try store.saveCollection(search, replacing: original)
        await store.collectionResults.task?.value
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        store.toggleFavorite(a)
        XCTAssertEqual(store.visibleDocuments.map(\.id), [a])
        store.toggleFavorite(a)
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        try store.saveCollection(original, replacing: search)
        await store.collectionResults.task?.value
        store.libraries[0].exclusions.append("99.md")
        XCTAssertFalse(store.visibleDocuments.contains { $0.id == a })
        store.offlineLibraryIDs.insert(lib.id)
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        store.removeLibrary(id: lib.id)
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertEqual(store.libraries.map(\.id), [other.id])
        XCTAssertEqual(persistence.load().savedSearches, [original])
        XCTAssertEqual(persistence.load().selectedSidebar, .collection(original.id))
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        XCTAssertEqual(store.activeCollection, original)
        try store.removeCollection(search.id)
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(persistence.load().selectedSidebar, .allLibraries)
    }

    func testTagRenameRelaunchAndAgentPrivacy() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library()
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        let before = try MCPReadService.search(query: "tag:travel", in: store.libraries)
        let search = SavedSearch(name: "Private trips", query: "tag:travel")
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        let id = try XCTUnwrap(store.visibleDocuments.first?.id)
        store.toggleFavorite(id)
        try store.updateSavedSearchQueries([.init(id: search.id, expectedQuery: search.query, newQuery: "tag:missing")])
        await store.collectionResults.task?.value
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        try store.updateSavedSearchQueries([.init(id: search.id, expectedQuery: "tag:missing", newQuery: search.query)])
        await store.collectionResults.task?.value
        XCTAssertEqual(store.visibleDocuments.map(\.id), [id])
        XCTAssertEqual(try MCPReadService.search(query: "tag:travel", in: store.libraries), before)
        let newURL = lib.rootURL.appendingPathComponent("Aurora.md")
        try FileManager.default.moveItem(at: lib.rootURL.appendingPathComponent(id.relativePath), to: newURL)
        try await scan(lib, in: store)
        let moved = DocumentID(libraryID: lib.id, relativePath: "Aurora.md")
        XCTAssertEqual(store.visibleDocuments.map(\.id), [moved])
        store.saveImmediately()
        let restored = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { restored.shutdownMonitoring() }
        try await scan(lib, in: restored)
        XCTAssertEqual(restored.activeCollection, search)
        XCTAssertEqual(restored.visibleDocuments.map(\.id), [moved])
        XCTAssertTrue(restored.isFavorite(moved))
        try Data("# No tag".utf8).write(to: newURL)
        try await scan(lib, in: restored)
        XCTAssertTrue(restored.visibleDocuments.isEmpty)
        XCTAssertTrue(restored.isFavorite(moved))
        try restored.removeCollection(search.id)
        XCTAssertEqual(try Data(contentsOf: newURL), Data("# No tag".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: lib.rootPath), ["Aurora.md"])
    }

    func testUnreadRowStaysUntilMovingOn() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 2)
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        let search = SavedSearch(name: "Unread", query: "", reading: .init(status: .unread))
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        let a = DocumentID(libraryID: lib.id, relativePath: "0.md")
        let b = DocumentID(libraryID: lib.id, relativePath: "1.md")
        for id in [a, b] {
            store.openDocument(id)
            await flushDocumentWork(store)
            XCTAssertTrue(store.inbox.readDocuments.contains(id))
            XCTAssertTrue(store.visibleDocuments.contains { $0.id == id })
        }
        XCTAssertEqual(store.visibleDocuments.map(\.id), [b])
        store.selectSearch()
        store.selectSidebar(.collection(search.id))
        XCTAssertEqual(store.visibleDocuments.map(\.id), [b])
        store.selectSidebar(.favorites)
        store.selectSidebar(.collection(search.id))
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        try Data("# New revision".utf8).write(to: lib.rootURL.appendingPathComponent(a.relativePath))
        try await scan(lib, in: store)
        XCTAssertEqual(store.visibleDocuments.map(\.id), [a])
        XCTAssertTrue(store.changedSinceReading.contains(a))
    }

    func testStaleCompletionsAndCalendar() async throws {
        let results = CollectionResults()
        let search = SavedSearch(name: "Trips", query: "tag:travel")
        let id = DocumentID(libraryID: UUID(), relativePath: "1.md")
        var resume: CheckedContinuation<Set<DocumentID>, Never>?
        let old: Task<Void, Never>? = await withCheckedContinuation { started in
            results.refresh(reset: true, search: search, rebuilding: false) {
                await withCheckedContinuation {
                    resume = $0
                    started.resume(returning: results.task)
                }
            }
        }
        results.refresh(reset: true, search: search, rebuilding: false) { [id] }
        await results.task?.value
        resume?.resume(returning: [])
        await old?.value
        XCTAssertEqual(results.matches, [id])
        results.refresh(reset: false, search: search, rebuilding: true) { [id] }
        XCTAssertEqual(results.phase, .loading)
        XCTAssertTrue(results.matches.isEmpty)
        results.refresh(reset: true, search: search, rebuilding: false) { throw CocoaError(.fileReadUnknown) }
        await results.task?.value
        XCTAssertEqual(results.phase, .failed)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let today = Date(timeIntervalSince1970: 3600)
        XCTAssertTrue(results.calendarChanged(now: today, calendar: calendar))
        XCTAssertFalse(results.calendarChanged(now: today.addingTimeInterval(3600), calendar: calendar))
        XCTAssertTrue(results.calendarChanged(now: today.addingTimeInterval(86400), calendar: calendar))
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 7200))
        XCTAssertTrue(results.calendarChanged(now: today.addingTimeInterval(86400), calendar: calendar))
    }
}
