import Foundation
@testable import NeonInk
@testable import NeonInkCore
import Synchronization
import XCTest

@MainActor
final class CollectionTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var persistence: PersistenceStore { PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")) }

    private func library(_ name: String = "Trips", count: Int = 1, task: Bool = false) throws -> LibraryRecord {
        let url = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for number in 0..<count {
            try Data(("# Blue hour\n#travel/iceland" + (task ? "\n\n- [ ] Pack" : "")).utf8).write(to: url.appendingPathComponent("\(number).md"))
        }
        return LibraryRecord(displayName: name, rootPath: url.path, rootIdentity: LibraryRootIdentity.capture(at: url))
    }

    private func scan(_ library: LibraryRecord, in store: AppStore) async throws {
        try await scan(store, library)
        await store.lastSearchSyncTask?.value
        await store.collectionResults.task?.value
    }

    func testRestoredCollectionQueriesEachVerifiedCatalogEvenIfIndexWritesFail() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let first = try library()
        let second = try library("Second")
        let search = SavedSearch(name: "Blue", query: "tag:travel blue")
        var state = AppStateSnapshot(libraries: [first, second], selectedSidebar: .collection(search.id))
        state.savedSearches = [search]
        try persistence.save(state)
        let prior = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        let libraries = [first, second]
        for library in libraries {
            let snapshot = try await scanSnapshot(for: library)
            _ = try await prior.syncLibrary(library, snapshot: snapshot)
            try Data("Another note".utf8).write(to: library.rootURL.appending(path: "Else.md"))
        }
        // A fresh connection has no in-memory coverage for these unchanged roots.
        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        let store = AppStore(persistence: persistence, searchIndex: index, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionResults.phase, .loading)
        // Simulate a non-corruption write failure. The last good index remains readable.
        try await index.blockCollectionTestWrites()
        let completions = Mutex(0)
        await store.searchCoordinator.setHooks(onLibrarySyncCompleted: { _ in completions.withLock { $0 += 1 } })
        var expected = Set<DocumentID>()
        for library in libraries {
            try await scan(library, in: store)
            expected.insert(DocumentID(libraryID: library.id, relativePath: "0.md"))
            XCTAssertEqual(store.collectionIDs, expected)
            XCTAssertEqual(store.collectionResults.phase, library.id == first.id ? .loading : .ready)
            XCTAssertEqual(completions.withLock { $0 }, 0)
        }
    }

    func testOpenCollectionFollowsTaskAttachmentAndDateOnlyChanges() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library()
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let file = lib.rootURL.appendingPathComponent("0.md")
        let day = try Date("2026-12-26T12:00:00Z", strategy: .iso8601)
        func update(_ text: String?, date: Date, count: Int) async throws {
            if let text { try Data(text.utf8).write(to: file) }
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
            try await scan(lib, in: store)
            XCTAssertEqual(store.visibleDocuments.count, count)
        }
        let raw = "  has:task\tHAS:attachment  modified:2026-12-25..2026-12-27  "
        var draft = SaveCollectionButton(query: raw, scope: .library(lib.id), draft: .constant(nil)).search
        draft.name = "Pack"
        try store.saveCollection(draft)
        XCTAssertEqual(Array(try XCTUnwrap(persistence.load().savedSearches.first).query.utf8), Array(raw.utf8))
        store.selectSidebar(.collection(draft.id))
        let task = "- [ ] Pack"
        let withMap = task + "\n\n![[map.png]]"
        try await update(task, date: day, count: 0)
        try await update(withMap, date: day, count: 1)
        try await update("- [x] Pack\n\n![[map.png]]", date: day, count: 0)
        try await update(withMap, date: day, count: 1)
        try await update(nil, date: day.addingTimeInterval(-4 * 86400), count: 0)
        try await update(nil, date: day, count: 1)
    }

    func testOpenCollectionRequeriesAtMidnightAndZoneChange() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 4)
        let dates = ["26T00:30", "26T18:00", "20T18:00", "25T18:00"]
        for (i, date) in dates.enumerated() {
            let modified = try Date("2026-12-\(date):00Z", strategy: .iso8601)
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: lib.rootURL.appendingPathComponent("\(i).md").path)
        }
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        let before = try Date("2026-12-26T23:59:00Z", strategy: .iso8601)
        let after = before.addingTimeInterval(120)
        var calendar = Calendar(identifier: .gregorian)
        let cases: [(String, [Int], [Int], [Int])] = [
            ("today", [0, 1], [], [1]),
            ("yesterday", [3], [0, 1], [0, 3]),
            ("7d", [0, 1, 2, 3], [0, 1, 3], [0, 1, 2, 3]),
            ("2026-12-26", [0, 1], [0, 1], [1])
        ]
        for (filter, initial, midnight, shifted) in cases {
            let search = SavedSearch(name: filter, query: "modified:" + filter)
            try store.saveCollection(search)
            store.selectSidebar(.collection(search.id))
            calendar.timeZone = .gmt
            store.checkCollectionDay(now: before, calendar: calendar)
            store.refreshCollection(reset: true, time: SearchTime(now: before, calendar: calendar, timeZone: .gmt))
            func assertRows(_ expected: [Int], at date: Date) async {
                await store.collectionResults.task?.value
                XCTAssertEqual(Set(store.visibleDocuments.map(\.relativePath)), Set(expected.map { "\($0).md" }), filter)
                let time = SearchTime(now: date, calendar: calendar, timeZone: calendar.timeZone)
                let count = await store.countMatches(search, time: time)
                XCTAssertEqual(count, .ready(expected.count), filter)
            }
            await assertRows(initial, at: before)
            store.checkCollectionDay(now: after, calendar: calendar)
            await assertRows(midnight, at: after)
            calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: -7200))
            store.checkCollectionDay(now: after, calendar: calendar)
            await assertRows(shifted, at: after)
        }
    }

    func testCollectionSelectionRoundTripAndAccessibility() throws {
        let search = SavedSearch(name: "Travel", query: "tag:travel")
        var snapshot = AppStateSnapshot(selectedSidebar: .collection(search.id))
        snapshot.savedSearches = [search]
        let data = try JSONEncoder().encode(snapshot)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["selectedCollection"])
        XCTAssertEqual(json["schemaVersion"] as? Int, AppStateSnapshot.currentSchemaVersion)
        XCTAssertEqual(try JSONDecoder().decode(AppStateSnapshot.self, from: data), snapshot)
        json.removeValue(forKey: "savedSearches")
        let restored = try JSONDecoder().decode(AppStateSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(restored.selectedSidebar, .allLibraries)
        XCTAssertEqual(CollectionRow.label(search.name), "Travel, collection")
        XCTAssertEqual(ReadingFilter.Status.changedSinceLastRead.title, "Changed Since Last Read")
    }

    func testUncappedIntersectionReadingAndScope() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 160, task: true)
        let other = try library("More", task: true)
        try persistence.save(AppStateSnapshot(libraries: [lib, other]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        try await scan(other, in: store)
        var search = SavedSearch(name: "Trips", query: "has:task tag:travel -tag:archived \"blue hour\"", scope: .library(lib.id))
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        let all = Set(store.visibleDocuments.map(\.id))
        XCTAssertEqual(all.count, 160)
        let today = Date(timeIntervalSince1970: 3600)
        let token = store.collectionResults.token
        store.checkCollectionDay(now: today)
        XCTAssertEqual(store.collectionResults.token, token)
        store.checkCollectionDay(now: today)
        XCTAssertEqual(store.collectionResults.token, token)
        store.checkCollectionDay(now: today.addingTimeInterval(86400))
        XCTAssertGreaterThan(store.collectionResults.token, token)
        await store.collectionResults.task?.value
        let a = DocumentID(libraryID: lib.id, relativePath: "99.md")
        let b = DocumentID(libraryID: lib.id, relativePath: "98.md")
        let eligible = SearchLibraryScope.eligible(in: store.collectionScope(for: search).connected,
                                                   documents: store.documentsByLibrary, snapshots: store.latestSnapshotsByLibrary, indexed: true)
        XCTAssertEqual(eligible, all)
        func filtered(_ status: ReadingFilter.Status, starred: Bool = false) -> Set<DocumentID> {
            search.reading = .init(status: status, favoritesOnly: starred)
            return search.members(eligible: eligible, matches: all, read: [a], changed: [b], favorites: [b], retained: nil)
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
        store.offlineLibraryIDs.remove(lib.id)
        await store.collectionResults.task?.value
        XCTAssertEqual(store.visibleDocuments.count, 159)
        store.removeLibrary(id: lib.id)
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertEqual(store.libraries.map(\.id), [other.id])
        XCTAssertEqual(persistence.load().savedSearches, [original])
        XCTAssertEqual(persistence.load().selectedSidebar, .collection(original.id))
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        XCTAssertEqual(store.activeCollection, original)
        try store.removeCollection(search.id)
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(try savedRegistry(persistence).selectedSidebar, .allLibraries)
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
        XCTAssertTrue(restored.savedSearches.isEmpty)
        XCTAssertTrue(restored.isFavorite(moved))
        restored.saveImmediately()
        let relaunched = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { relaunched.shutdownMonitoring() }
        XCTAssertTrue(relaunched.savedSearches.isEmpty)
        // A star counts only once a scan has found the same file again.
        try await scan(lib, in: relaunched)
        XCTAssertTrue(relaunched.isFavorite(moved))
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
            results.refresh(reset: true, search: search, rebuilding: false) { _ in
                await withCheckedContinuation {
                    resume = $0
                    started.resume(returning: results.task)
                }
            }
        }
        results.refresh(reset: true, search: search, rebuilding: false) { _ in [id] }
        await results.task?.value
        resume?.resume(returning: [])
        await old?.value
        XCTAssertEqual(results.matches, [id])
        results.refresh(reset: false, search: search, rebuilding: true) { _ in [id] }
        XCTAssertEqual(results.phase, .loading)
        XCTAssertTrue(results.matches.isEmpty)
        results.refresh(reset: true, search: search, rebuilding: false) { _ in throw CocoaError(.fileReadUnknown) }
        await results.task?.value
        XCTAssertEqual(results.phase, .failed)

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let today = Date(timeIntervalSince1970: 3600)
        XCTAssertFalse(results.calendarChanged(now: today, calendar: calendar))
        XCTAssertFalse(results.calendarChanged(now: today.addingTimeInterval(3600), calendar: calendar))
        XCTAssertTrue(results.calendarChanged(now: today.addingTimeInterval(86400), calendar: calendar))
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 7200))
        XCTAssertTrue(results.calendarChanged(now: today.addingTimeInterval(86400), calendar: calendar))
    }

    func testChangingTimeZoneRefreshesDatesEvenWhenTheDayStartsAtTheSameMoment() throws {
        // London keeps GMT in winter, but its saved summer dates start an hour earlier.
        let noon = try Date("2026-01-15T12:00:00Z", strategy: .iso8601)
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = .gmt
        var london = gmt
        london.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        XCTAssertEqual(gmt.startOfDay(for: noon), london.startOfDay(for: noon))
        XCTAssertNotEqual(gmt.timeZone, london.timeZone)

        let results = CollectionResults()
        XCTAssertFalse(results.calendarChanged(now: noon, calendar: gmt))
        let revision = results.calendarRevision
        XCTAssertTrue(results.calendarChanged(now: noon, calendar: london))
        XCTAssertGreaterThan(results.calendarRevision, revision)
        XCTAssertFalse(results.calendarChanged(now: noon, calendar: london))
    }

    func testMembershipReuseAndReadingHistoryReadiness() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 2)
        let search = SavedSearch(name: "Unread", query: "", reading: .init(status: .unread))
        var state = AppStateSnapshot(libraries: [lib], selectedSidebar: .collection(search.id))
        state.savedSearches = [search]
        try persistence.save(state)
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let a = DocumentID(libraryID: lib.id, relativePath: "0.md")
        store.documentsByLibrary[lib.id] = [DocumentItem(id: a, title: "A", fileName: a.fileName, relativePath: a.relativePath,
                                                         directoryPath: "", format: .markdown, fileSize: 0, modifiedAt: nil)]
        XCTAssertTrue(store.waitingForHistory(search))
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        try await scan(lib, in: store)
        XCTAssertFalse(store.waitingForHistory(search))
        XCTAssertEqual(store.visibleDocuments.count, 2)
        let initial = store.collectionResults.evaluations
        store.listFilterQuery = "  0.md "
        XCTAssertEqual(store.visibleDocuments.map(\.id), [a])
        store.listFilterQuery = "nothing"
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        store.listFilterQuery = "  \n "
        XCTAssertEqual(store.visibleDocuments.count, 2)
        XCTAssertEqual(store.collectionResults.evaluations, initial)
        store.documentsByLibrary[lib.id]?.removeAll { $0.id == a }
        XCTAssertEqual(store.visibleDocuments.count, 1)
        store.libraries = []
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        store.libraries = [lib]
        XCTAssertEqual(store.visibleDocuments.count, 1)
        store.resumeTestDraft(at: .library(lib.id))
        let beforeDraft = store.collectionResults.evaluations
        store.documentsByLibrary[lib.id] = []
        _ = store.visibleDocuments
        XCTAssertEqual(store.collectionResults.evaluations, beforeDraft)
        store.returnFromDraft()
        try await scan(lib, in: store)
        store.openDocument(a)
        await flushDocumentWork(store)
        XCTAssertEqual(store.visibleDocuments.count, 2)
        store.collectionResults.retained = nil
        XCTAssertEqual(store.visibleDocuments.count, 1)
        store.inbox.invalidate(libraryID: lib.id)
        XCTAssertTrue(store.waitingForHistory(search))
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        await store.refreshReviewInboxFromStore()
        XCTAssertEqual(store.visibleDocuments.count, 1)
        store.saveImmediately()
        XCTAssertEqual(persistence.load().savedSearches, [search])
    }

    func testUnavailableHistoryDoesNotWaitOrAssumeUnread() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library()
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let review = persistence.reviewStorageDirectoryURL
        try FileManager.default.createDirectory(at: review, withIntermediateDirectories: true)
        try Data("invalid".utf8).write(to: review.appendingPathComponent("review.sqlite"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        XCTAssertNil(store.reviewInboxStore)
        try await scan(lib, in: store)
        XCTAssertEqual(store.visibleDocuments.count, 1)
        for status in [ReadingFilter.Status.unread, .read, .changedSinceLastRead] {
            let search = SavedSearch(name: status.title, query: "", reading: .init(status: status))
            try store.saveCollection(search)
            store.selectSidebar(.collection(search.id))
            XCTAssertFalse(store.waitingForHistory(search))
            XCTAssertTrue(store.visibleDocuments.isEmpty)
        }
    }

    func testCollectionNoteDestination() throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library()
        let other = try library("Books")
        try persistence.save(AppStateSnapshot(libraries: [lib, other]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let search = SavedSearch(name: "Trips", query: "", scope: .library(lib.id))
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        store.currentDocumentID = DocumentID(libraryID: other.id, relativePath: "Other/Title.md")
        XCTAssertEqual(store.noteDestination(for: nil), NoteLocation(lib))
        store.currentDocumentID = DocumentID(libraryID: lib.id, relativePath: "Coast/Title.md")
        XCTAssertEqual(store.noteDestination(for: nil), NoteLocation(lib, "Coast"))
        store.offlineLibraryIDs.insert(lib.id)
        XCTAssertNil(store.noteDestination(for: nil))
    }

    func testRetainedRowRenameAndAdjacentNavigation() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 4)
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        let search = SavedSearch(name: "Trips", query: "tag:travel", reading: .init(status: .unread))
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        let ids = store.visibleDocuments.map(\.id)
        guard ids.count == 4 else { return XCTFail("Expected four unread notes") }
        store.openDocument(ids[1])
        await flushDocumentWork(store)
        store.selectAdjacentDocument(offset: 1)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, ids[2])
        XCTAssertEqual(store.visibleDocuments.map(\.id), [ids[0], ids[2], ids[3]])
        store.selectAdjacentDocument(offset: -1)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, ids[0])
        let moved = DocumentID(libraryID: lib.id, relativePath: "Moved.md")
        try FileManager.default.moveItem(at: lib.rootURL.appendingPathComponent(ids[0].relativePath),
                                         to: lib.rootURL.appendingPathComponent(moved.relativePath))
        try await scan(lib, in: store)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, moved)
        XCTAssertEqual(store.collectionResults.retained, moved)
        XCTAssertTrue(store.visibleDocuments.contains { $0.id == moved })
        store.selectSidebar(.allLibraries)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        XCTAssertEqual(store.visibleDocuments.map(\.id), [ids[3]])
    }
}

extension CollectionTests: BoolWaitUntilTestSupport {
    private func assertCount(_ expected: CollectionCount, for search: SavedSearch, in store: AppStore,
                             file: StaticString = #filePath, line: UInt = #line) async {
        let count = await store.countMatches(search)
        XCTAssertEqual(count, expected, file: file, line: line)
    }

    private func openCollection(_ search: SavedSearch, in libraries: [LibraryRecord], also saved: [SavedSearch] = []) async throws -> AppStore {
        var state = AppStateSnapshot(libraries: libraries, selectedSidebar: .collection(search.id))
        state.savedSearches = [search] + saved
        try persistence.save(state)
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        for library in libraries { try await scan(library, in: store) }
        return store
    }

    private func replaceFolder(_ library: LibraryRecord, in store: AppStore,
                               note: String = "0.md", text: String = "# Sunset\n#coast") async throws -> LibraryRecord {
        try FileManager.default.moveItem(at: library.rootURL, to: base.appending(path: "Original"))
        try FileManager.default.createDirectory(at: library.rootURL, withIntermediateDirectories: false)
        try Data(text.utf8).write(to: library.rootURL.appending(path: note))
        var replacement = library
        replacement.rootIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: library.rootURL))
        XCTAssertNotEqual(library.rootIdentity, replacement.rootIdentity)
        let snapshot = try await scanSnapshot(for: replacement)
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        await store.lastSearchSyncTask?.value
        await store.collectionResults.task?.value
        XCTAssertFalse(store.offlineLibraryIDs.contains(library.id))
        XCTAssertEqual(store.latestSnapshotsByLibrary[library.id]?.scannedRootIdentity, replacement.rootIdentity?.filesystemIdentity)
        return try XCTUnwrap(store.library(for: library.id))
    }

    func testReplacementWaitsForItsOwnIndexWithReusedPaths() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let first = try library()
        let second = try library("More")
        let search = SavedSearch(name: "Trips", query: "tag:travel blue")
        let coast = SavedSearch(name: "Coast", query: "tag:coast sunset", scope: .library(first.id))
        let unread = SavedSearch(name: "Unread", query: "", scope: .library(first.id), reading: .init(status: .unread))
        let store = try await openCollection(search, in: [first, second], also: [coast, unread])
        defer { store.shutdownMonitoring() }
        let reused = DocumentID(libraryID: first.id, relativePath: "0.md")
        let untouched = DocumentID(libraryID: second.id, relativePath: "0.md")
        XCTAssertEqual(store.collectionIDs, [reused, untouched])

        let index = try await store.searchCoordinator.openIndex().index
        try await index.blockCollectionTestWrites()
        let replacement = try await replaceFolder(first, in: store)
        XCTAssertEqual(store.collectionIDs, [untouched])
        XCTAssertEqual(store.members(of: search, matches: [reused, untouched]), [untouched])
        await assertCount(.preparing, for: search, in: store)
        await assertCount(.preparing, for: coast, in: store)
        await assertCount(.ready(1), for: SavedSearch(name: "More", query: "blue", scope: .library(second.id)), in: store)
        store.selectSidebar(.collection(unread.id))
        XCTAssertEqual(store.collectionIDs, [reused])
        await assertCount(.ready(1), for: unread, in: store)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionResults.matches, [untouched])

        try await index.allowCollectionTestWrites()
        try await scan(replacement, in: store)
        XCTAssertEqual(store.collectionIDs, [untouched])
        await assertCount(.ready(1), for: search, in: store)
        await assertCount(.ready(1), for: coast, in: store)
        store.selectSidebar(.collection(coast.id))
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [reused])
    }

    func testReplacementWaitsAcrossRelaunchUntilASuccessfulRebuild() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let original = try library()
        let search = SavedSearch(name: "Trips", query: "tag:travel")
        let first = try await openCollection(search, in: [original])
        try await first.searchCoordinator.openIndex().index.blockCollectionTestWrites()
        let replacement = try await replaceFolder(original, in: first)
        let saved = try XCTUnwrap(persistence.load().libraries.first)
        XCTAssertNil(saved.pendingReviewReset)
        XCTAssertNotNil(saved.pendingCollectionIndex)
        first.saveImmediately()
        first.shutdownMonitoring()

        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        try await index.blockCollectionTestWrites()
        let store = AppStore(persistence: persistence, searchIndex: index, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(replacement, in: store)
        XCTAssertTrue(store.collectionIDs.isEmpty)
        await assertCount(.preparing, for: search, in: store)
        for writable in [false, true] {
            if writable { try await index.allowCollectionTestWrites() }
            store.rebuildSearchIndex()
            let settled = await waitUntil { !store.isRebuildingSearchIndex && (!writable || store.collectionResults.phase == .ready) }
            XCTAssertTrue(settled)
            await store.collectionResults.task?.value
            XCTAssertTrue(store.collectionIDs.isEmpty)
            await assertCount(writable ? .ready(0) : .preparing, for: search, in: store)
        }
        await assertCount(.ready(1), for: SavedSearch(name: "Coast", query: "sunset"), in: store)
        store.saveImmediately()
        XCTAssertNil(try XCTUnwrap(persistence.load().libraries.first).pendingCollectionIndex)
    }

    func testOrdinaryEditQueuedBehindFailedRebuildRefreshesTagsAndCollectionAfterRetry() async throws {
        try await checkQueuedEdit(retryFails: false)
    }

    func testDirectEditAfterAFailedRetryPublishesTagChangesFromTheEarlierEdit() async throws {
        try await checkQueuedEdit(retryFails: true)
    }

    private func checkQueuedEdit(retryFails: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let library = try library(count: 20)
        let search = SavedSearch(name: "Coast", query: retryFails ? "tag:coast" : "tag:coast sunset")
        let store = try await openCollection(search, in: [library])
        defer { store.shutdownMonitoring() }
        XCTAssertTrue(store.collectionIDs.isEmpty)
        let index = try await store.searchCoordinator.openIndex().index
        let started = expectation(description: "Rebuild started")
        let committed = expectation(description: "Queued edit committed")
        let rebuild = AsyncStream<Void>.makeStream()
        let retry = AsyncStream<Void>.makeStream()
        defer { rebuild.continuation.finish(); retry.continuation.finish() }
        await store.searchCoordinator.setHooks(onLibrarySyncCompleted: { _ in committed.fulfill() }, onRebuildDidStart: {
            started.fulfill()
            for await _ in rebuild.stream {}
        })
        await store.searchCoordinator.beforeRetryForTesting {
            for await _ in retry.stream {}
        }
        try await index.blockCollectionTestWrites()
        store.rebuildSearchIndex()
        await fulfillment(of: [started], timeout: 5)
        try Data("# Sunset\n#coast".utf8).write(to: library.rootURL.appending(path: "0.md"))
        try await scan(library, in: store)
        rebuild.continuation.finish()
        let failed = await waitUntil { !store.isRebuildingSearchIndex }
        XCTAssertTrue(failed)
        guard case .error = store.searchState else { return XCTFail("Expected the rebuild to fail") }
        await store.collectionResults.task?.value
        XCTAssertTrue(store.collectionIDs.isEmpty)
        let tags = store.tagInventoryRevision
        if retryFails {
            retry.continuation.finish()
            let settled = await waitUntil { await !store.searchCoordinator.hasPendingWork(for: library.id) }
            XCTAssertTrue(settled)
            try await index.allowCollectionTestWrites()
            // The next publication only changes the body of a different file.
            // Its recovery pass also commits the tag edit that was left behind.
            let prior = try XCTUnwrap(store.latestSnapshotsByLibrary[library.id])
            try Data("# New body\n#travel/iceland".utf8).write(to: library.rootURL.appending(path: "1.md"))
            let current = try await LibrarySnapshotScanner().scanSnapshot(for: library, reusing: .replacement(prior, path: "1.md")).get()
            let changes = LibraryReconciler.reconcile(previous: prior, current: current)
            XCTAssertTrue(changes.isReplacement)
            await store.applySuccessfulSnapshot(current, reconciliation: changes, isInitialBaseline: false)
            await store.lastSearchSyncTask?.value
        } else {
            try await index.allowCollectionTestWrites()
            retry.continuation.finish()
        }
        await fulfillment(of: [committed], timeout: 5)
        let id = DocumentID(libraryID: library.id, relativePath: "0.md")
        let matches = try await store.searchCoordinator.collectionMatches(search.query, in: [library])
        XCTAssertEqual(matches, [id])
        let updated = await waitUntil { store.collectionIDs == [id] && store.tagInventoryRevision != tags }
        XCTAssertTrue(updated)
        await assertCount(.ready(1), for: search, in: store)
    }

    func testReplacementQueuedBehindFailedRebuildBecomesReadyAfterRetryWithoutAnotherScan() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let original = try library()
        let search = SavedSearch(name: "Coast", query: "tag:coast sunset")
        let store = try await openCollection(search, in: [original])
        defer { store.shutdownMonitoring() }
        let index = try await store.searchCoordinator.openIndex().index
        let started = expectation(description: "Rebuild started with the original folder")
        let committed = expectation(description: "Queued replacement committed")
        let rebuild = AsyncStream<Void>.makeStream()
        let retry = AsyncStream<Void>.makeStream()
        defer { rebuild.continuation.finish(); retry.continuation.finish() }
        await store.searchCoordinator.setHooks(onLibrarySyncCompleted: { _ in committed.fulfill() }, onRebuildDidStart: {
            started.fulfill()
            for await _ in rebuild.stream {}
        })
        await store.searchCoordinator.beforeRetryForTesting {
            for await _ in retry.stream {}
        }
        try await index.blockCollectionTestWrites()
        store.rebuildSearchIndex()
        await fulfillment(of: [started], timeout: 5)
        let replacement = try await replaceFolder(original, in: store)
        let token = try XCTUnwrap(replacement.pendingCollectionIndex)
        rebuild.continuation.finish()
        let failed = await waitUntil { !store.isRebuildingSearchIndex }
        XCTAssertTrue(failed)
        guard case .error = store.searchState else { return XCTFail("Expected the rebuild to fail") }
        XCTAssertEqual(store.library(for: original.id)?.pendingCollectionIndex, token)
        XCTAssertEqual(store.collectionResults.phase, .loading)
        await assertCount(.preparing, for: search, in: store)

        try await index.allowCollectionTestWrites()
        retry.continuation.finish()
        await fulfillment(of: [committed], timeout: 5)
        let indexed = await index.hasIndexedReplacement(replacement)
        XCTAssertTrue(indexed)
        let ready = await waitUntil { store.collectionResults.phase == .ready }
        XCTAssertTrue(ready)
        XCTAssertNil(store.library(for: original.id)?.pendingCollectionIndex)
        XCTAssertEqual(store.collectionIDs, [DocumentID(libraryID: original.id, relativePath: "0.md")])
        await assertCount(.ready(1), for: search, in: store)
    }

    func testReplacementQueuedBehindFailedSyncOfOriginalFolderRecoversWithoutAnotherScan() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let original = try library()
        let search = SavedSearch(name: "Coast", query: "sunset")
        let store = try await openCollection(search, in: [original])
        defer { store.shutdownMonitoring() }
        let index = try await store.searchCoordinator.openIndex().index
        let started = expectation(description: "Reading from the original folder")
        let release = DispatchSemaphore(value: 0)
        let retry = AsyncStream<Void>.makeStream()
        defer { release.signal(); retry.continuation.finish() }
        await store.searchCoordinator.beforeRetryForTesting {
            for await _ in retry.stream {}
        }
        let firstRead = Mutex(true)
        await index.observeSyncForTesting { event in
            guard event == .read("0.md"), firstRead.withLock({ first in defer { first = false }; return first }) else { return }
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        }
        let worker = Task {
            try await store.searchCoordinator.enqueueSync(for: original, reconciliation: nil, forceFullSync: true)
        }
        await fulfillment(of: [started], timeout: 5)
        let version = store.searchIndexRevision
        let replacement = Task { try await replaceFolder(original, in: store) }
        // The enqueue publishes its changes before the check for coverage waits on the busy index.
        let queued = await waitUntil { store.searchIndexRevision != version }
        XCTAssertTrue(queued)
        release.signal()
        do {
            try await worker.value
            XCTFail("The original root changed before commit")
        } catch LibraryScanError.folderUnavailable {}
        let pending = try await replacement.value
        XCTAssertNotNil(pending.pendingCollectionIndex)
        await assertCount(.preparing, for: search, in: store)

        retry.continuation.finish()
        let ready = await waitUntil { store.collectionResults.phase == .ready }
        XCTAssertTrue(ready)
        XCTAssertNil(store.library(for: original.id)?.pendingCollectionIndex)
        XCTAssertEqual(store.collectionIDs, [DocumentID(libraryID: original.id, relativePath: "0.md")])
        await assertCount(.ready(1), for: search, in: store)
    }

    func testReplacementWhileCollectionIsHiddenRetiresThePreviousMatches() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let original = try library()
        let search = SavedSearch(name: "Trips", query: "blue")
        let store = try await openCollection(search, in: [original])
        defer { store.shutdownMonitoring() }
        XCTAssertEqual(store.collectionRows.count, 1)
        store.middlePane = .search
        _ = try await replaceFolder(original, in: store)
        store.middlePane = .documents
        // The next refresh is debounced. Do not draw the old row in the meantime.
        XCTAssertTrue(store.collectionRows.isEmpty)
        let refresh = try XCTUnwrap(store.collectionResults.task)
        await refresh.value
        XCTAssertEqual(store.collectionResults.phase, .ready)
        XCTAssertTrue(store.collectionRows.isEmpty)
        await assertCount(.ready(0), for: search, in: store)
    }

    func testReplacementWhileCollectionIsHiddenListsItsOwnMatches() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let original = try library()
        let search = SavedSearch(name: "Trips", query: "blue")
        let store = try await openCollection(search, in: [original])
        defer { store.shutdownMonitoring() }
        XCTAssertEqual(store.collectionRows.map(\.id.relativePath), ["0.md"])
        store.middlePane = .search
        _ = try await replaceFolder(original, in: store, note: "Harbor.md", text: "# Blue harbor")
        store.middlePane = .documents
        let refresh = try XCTUnwrap(store.collectionResults.task)
        await refresh.value
        XCTAssertEqual(store.collectionResults.phase, .ready)
        XCTAssertEqual(store.collectionRows.map(\.id.relativePath), ["Harbor.md"])
    }

    func testRemovingAQueuedReplacementDoesNotBlockOtherLibraries() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let original = try library()
        let other = try library("More")
        let search = SavedSearch(name: "Trips", query: "blue")
        let store = try await openCollection(search, in: [original, other])
        defer { store.shutdownMonitoring() }
        let started = expectation(description: "Rebuilt original library")
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }
        await store.searchCoordinator.setHooks(onRebuildDidScanDisk: {
            started.fulfill()
            for await _ in released { break }
        })
        store.rebuildSearchIndex()
        await fulfillment(of: [started], timeout: 5)
        // The enqueue returned, but this rebuild only covered the old root.
        let replacement = try await replaceFolder(original, in: store)
        XCTAssertNotNil(replacement.pendingCollectionIndex)
        store.removeLibrary(id: original.id)
        release.yield()
        await store.flushPendingLibraryRemovalCleanup()
        let settled = await waitUntil { !store.isRebuildingSearchIndex }
        XCTAssertTrue(settled)
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [DocumentID(libraryID: other.id, relativePath: "0.md")])
        await assertCount(.ready(1), for: search, in: store)
    }

    func testReadingAndStarsReuseBothMembershipAndEligibilityForListAndCount() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 2)
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        let index = try await store.searchCoordinator.openIndex().index
        let queries = Mutex(0)
        await index.observeStatementsForTesting { sql in
            if sql.contains("content_fts MATCH") { queries.withLock { $0 += 1 } }
        }

        let a = DocumentID(libraryID: lib.id, relativePath: "0.md")
        let b = DocumentID(libraryID: lib.id, relativePath: "1.md")
        let search = SavedSearch(name: "Unread", query: "tag:travel blue hour", reading: .init(status: .unread))
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [a, b])
        await assertCount(.ready(2), for: search, in: store)
        let scopes = store.collectionResults.scopeEvaluations
        XCTAssertEqual(scopes, 1)
        XCTAssertEqual(queries.withLock { $0 }, 1)

        store.openDocument(a)
        await flushDocumentWork(store)
        XCTAssertTrue(store.inbox.readDocuments.contains(a))
        XCTAssertEqual(store.collectionResults.retained, a)
        XCTAssertEqual(store.collectionIDs, [a, b])
        await assertCount(.ready(1), for: search, in: store)
        store.collectionResults.retained = nil
        XCTAssertEqual(store.collectionIDs, [b])

        var starred = search
        starred.reading = .init(status: .read, favoritesOnly: true)
        try store.saveCollection(starred, replacing: search)
        XCTAssertTrue(store.collectionIDs.isEmpty)
        await assertCount(.ready(0), for: starred, in: store)
        store.toggleFavorite(a)
        store.toggleFavorite(b)
        XCTAssertEqual(store.collectionIDs, [a])
        await assertCount(.ready(1), for: starred, in: store)
        store.toggleFavorite(a)
        XCTAssertTrue(store.collectionIDs.isEmpty)
        await assertCount(.ready(0), for: starred, in: store)

        let token = store.collectionResults.token
        store.readingPositions.record(ReadingAnchor(scrollFraction: 0.25), for: a)
        XCTAssertEqual(store.collectionResults.token, token)
        XCTAssertEqual(store.collectionResults.scopeEvaluations, scopes)
        XCTAssertEqual(queries.withLock { $0 }, 1)
        await index.observeStatementsForTesting(nil)
        let anotherQuery = SavedSearch(name: "Trips", query: "tag:travel")
        await assertCount(.ready(2), for: anotherQuery, in: store)
        XCTAssertEqual(store.collectionResults.scopeEvaluations, scopes)
    }

    func testEligibilityFollowsScopeAndAvailabilityAheadOfTheIndex() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 3)
        let other = try library("Second")
        try persistence.save(AppStateSnapshot(libraries: [lib, other]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        try await scan(other, in: store)
        let search = SavedSearch(name: "All", query: "blue")
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        let a = DocumentID(libraryID: lib.id, relativePath: "0.md")
        let b = DocumentID(libraryID: lib.id, relativePath: "1.md")
        let c = DocumentID(libraryID: lib.id, relativePath: "2.md")
        let d = DocumentID(libraryID: other.id, relativePath: "0.md")
        XCTAssertEqual(store.collectionIDs, [a, b, c, d])
        let scopes = store.collectionResults.scopeEvaluations
        store.collectionResults.retained = a
        store.libraries[0].exclusions = ["0.md"]
        XCTAssertEqual(store.collectionIDs, [b, c, d])
        XCTAssertEqual(store.collectionResults.scopeEvaluations, scopes + 1)
        await store.collectionResults.task?.value
        await assertCount(.ready(3), for: search, in: store)
        store.libraries[0].exclusions = []
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [a, b, c, d])
        await assertCount(.ready(4), for: search, in: store)

        let items = try XCTUnwrap(store.documentsByLibrary[lib.id])
        let cloud = try XCTUnwrap(items.first { $0.id == a }).cloudListing
        store.documentsByLibrary[lib.id] = [cloud] + items.filter { $0.id == b }
        XCTAssertEqual(store.collectionIDs, [b, d])
        await assertCount(.ready(2), for: search, in: store)
        let libraryOnly = SavedSearch(name: "Everything", query: "", scope: .library(lib.id))
        await assertCount(.ready(2), for: libraryOnly, in: store)
        // The file may still have its ordinary listing while its content is
        // unavailable. A snapshot change alone must retire cached eligibility.
        let snapshot = try XCTUnwrap(store.latestSnapshotsByLibrary[lib.id])
        var pending = LibrarySnapshot(libraryID: lib.id, rootPath: lib.rootPath, documents: [:],
                                      scannedRootIdentity: snapshot.scannedRootIdentity)
        pending.pendingPaths[b.relativePath] = .init()
        store.latestSnapshotsByLibrary[lib.id] = pending
        XCTAssertEqual(store.collectionIDs, [d])
        await assertCount(.ready(1), for: search, in: store)
        await assertCount(.ready(2), for: libraryOnly, in: store)
        store.latestSnapshotsByLibrary[lib.id] = nil
        XCTAssertEqual(store.collectionIDs, [d])
        await assertCount(.preparing, for: search, in: store)
        store.latestSnapshotsByLibrary[lib.id] = snapshot
        XCTAssertEqual(store.collectionIDs, [b, d])
        store.offlineLibraryIDs.insert(other.id)
        XCTAssertEqual(store.collectionIDs, [b])
        await assertCount(.offline, for: search, in: store)
        store.offlineLibraryIDs.remove(other.id)
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [b, d])
        await assertCount(.ready(2), for: search, in: store)

        // A stale catalog under the same library UUID can't authorize matches
        // for an entirely different folder with the same filenames.
        let replacement = try library("Replacement", count: 3)
        store.libraries[0].rootPath = replacement.rootPath
        store.libraries[0].rootIdentity = replacement.rootIdentity
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [d])
        XCTAssertTrue(store.members(of: libraryOnly, matches: []).isEmpty)
        store.libraries[0] = lib
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [b, d])

        try FileManager.default.moveItem(at: other.rootURL, to: base.appendingPathComponent("Moved"))
        try FileManager.default.createDirectory(at: other.rootURL, withIntermediateDirectories: false)
        await assertCount(.offline, for: search, in: store)
        store.refreshCollection()
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [b])
    }

    func testCountDiscardsAnAnswerFromAnOlderScope() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library(count: 2)
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        let search = SavedSearch(name: "Blue", query: "blue")
        let index = try await store.searchCoordinator.openIndex().index
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let release = DispatchSemaphore(value: 0)
        await index.observeStatementsForTesting { sql in
            guard sql.contains("content_fts MATCH") else { return }
            start.yield()
            _ = release.wait(timeout: .now() + 10)
        }
        let task = Task {
            defer { start.finish() }
            return await store.countMatches(search)
        }
        var iterator = started.makeAsyncIterator()
        let paused: Void? = await iterator.next()
        XCTAssertNotNil(paused)
        store.libraries[0].exclusions = ["0.md"]
        release.signal()
        let stale = await task.value
        await index.observeStatementsForTesting(nil)
        XCTAssertEqual(stale, .preparing)
        await assertCount(.ready(1), for: search, in: store)
    }

    func testCollectionCountWaitsForPendingTagRewriteEvenWithACachedQuery() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library()
        try persistence.save(AppStateSnapshot(libraries: [lib]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await scan(lib, in: store)
        let search = SavedSearch(name: "Travel", query: "tag:travel")
        try store.saveCollection(search)
        store.selectSidebar(.collection(search.id))
        await store.collectionResults.task?.value
        let id = try XCTUnwrap(store.collectionIDs.first)
        let old = try XCTUnwrap(store.latestSnapshotsByLibrary[lib.id]?.documents[id]?.revision)
        var renamed = search
        renamed.query = "tag:trips"
        await assertCount(.ready(0), for: renamed, in: store)
        try store.updateSavedSearchQueries([.init(id: search.id, expectedQuery: search.query, newQuery: renamed.query)],
                                           replacing: [id: .init(replaced: [old], written: "new")])
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [id])
        await assertCount(.preparing, for: renamed, in: store)
        try Data("#trips".utf8).write(to: lib.rootURL.appendingPathComponent(id.relativePath))
        try await scan(lib, in: store)
        XCTAssertTrue(store.collectionResults.rewritten.isEmpty)
        XCTAssertEqual(store.collectionIDs, [id])
        await assertCount(.ready(1), for: renamed, in: store)
    }
}

private extension SearchIndex {
    func blockCollectionTestWrites() throws {
        try database.run("PRAGMA query_only = ON")
    }

    func allowCollectionTestWrites() throws {
        try database.run("PRAGMA query_only = OFF")
    }
}
