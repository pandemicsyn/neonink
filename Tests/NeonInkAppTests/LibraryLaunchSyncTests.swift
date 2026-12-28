import Darwin
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import Synchronization
import XCTest

@MainActor
final class LibraryLaunchSyncTests: XCTestCase, BoolWaitUntilTestSupport {
    func testIndexingProgressFollowsScopeAndClearsOnCompletion() async {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let store = AppStore(persistence: PersistenceStore(fileURL: workspace.appendingPathComponent("state.json")), autoLaunchRestore: false)
        let notes = LibraryRecord(displayName: "Notes", rootPath: workspace.appendingPathComponent("Notes").path)
        let books = LibraryRecord(displayName: "Books", rootPath: workspace.appendingPathComponent("Books").path)
        store.libraries = [notes, books]
        let progress = SearchIndexProgress(libraryID: notes.id, completed: 7, total: 10)
        func deliver(_ update: SearchIndexProgress?) async {
            store.indexingStatus.receive(update)
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        await deliver(progress)
        XCTAssertEqual(store.indexingProgress(for: nil), progress)
        XCTAssertEqual(store.indexingProgress(for: notes.id), progress)
        XCTAssertNil(store.indexingProgress(for: books.id))
        store.offlineLibraryIDs = [notes.id]
        XCTAssertNil(store.indexingProgress(for: nil))
        store.offlineLibraryIDs = []
        store.libraries = [books]
        XCTAssertNil(store.indexingProgress(for: nil))
        store.libraries = [notes, books]
        await deliver(nil)
        XCTAssertNil(store.indexingProgress(for: notes.id))
    }

    func testUnchangedLibraryReturnsToSearchAfterOfflineRebuild() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let detached = workspace.appendingPathComponent("Detached")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("Lighthouse".utf8).write(to: root.appendingPathComponent("Plan.md"))
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let persistence = PersistenceStore(fileURL: workspace.appendingPathComponent("Support/state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library]))
        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        let store = AppStore(persistence: persistence, searchIndex: index, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let snapshot = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        await store.lastSearchSyncTask?.value
        let initial = try await index.search("Lighthouse", allowedLibraryIDs: [library.id])
        XCTAssertEqual(initial.count, 1)

        store.offlineLibraryIDs.insert(library.id)
        try FileManager.default.moveItem(at: root, to: detached)
        let summary = try await index.rebuild(libraries: [library])
        XCTAssertTrue(summary.unavailableLibraryIDs.contains(library.id))
        let offline = try await index.search("Lighthouse", allowedLibraryIDs: [library.id])
        XCTAssertTrue(offline.isEmpty)

        try FileManager.default.moveItem(at: detached, to: root)
        await store.applySuccessfulSnapshot(snapshot, reconciliation: .empty(libraryID: library.id), isInitialBaseline: false)
        await store.lastSearchSyncTask?.value
        let restored = try await index.search("Lighthouse", allowedLibraryIDs: [library.id])
        XCTAssertEqual(restored.map(\.relativePath), ["Plan.md"])
    }

    func testLaunchRebuildsADamagedSearchIndexByItself() async throws {
        // Without a library, no scan can start the rebuild instead.
        try await checkDamagedSearchIndexIsRebuiltOnce(folders: [], scanNoticesFirst: false)
    }

    func testDamagedSearchIndexIsRebuiltOnceAlongsideScans() async throws {
        try await checkDamagedSearchIndexIsRebuiltOnce(scanNoticesFirst: false)
    }

    func testDamagedSearchIndexIsRebuiltOnceWhenAScanNoticesFirst() async throws {
        try await checkDamagedSearchIndexIsRebuiltOnce(scanNoticesFirst: true)
    }

    private func checkDamagedSearchIndexIsRebuiltOnce(folders: [String] = ["Notes", "Books", "Trips"], scanNoticesFirst: Bool) async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let persistence = PersistenceStore(fileURL: workspace.appendingPathComponent("Support/state.json"))
        var libraries: [LibraryRecord] = []
        for name in folders {
            let root = workspace.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try Data("Lighthouse".utf8).write(to: root.appendingPathComponent("Plan.md"))
            libraries.append(LibraryRecord(displayName: name, rootPath: root.path))
        }
        try persistence.save(AppStateSnapshot(libraries: libraries))
        try Data(repeating: 0x3C, count: 4096).write(to: persistence.searchDatabaseURL)

        // The app replaced the damaged file while opening it.
        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        XCTAssertTrue(index.didRecoverFromCorruption)
        let store = AppStore(
            persistence: persistence, changeMonitor: LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false),
            searchIndex: index, autoLaunchRestore: false
        )
        defer { store.shutdownMonitoring() }
        let rebuilds = Mutex(0)
        await store.searchCoordinator.setHooks(onRebuildDidStart: { [weak store] in
            rebuilds.withLock { $0 += 1 }
            // Another report of the same damage arrives while the rebuild runs.
            await store?.recoverSearchIndex()
        })
        if scanNoticesFirst { store.recoverSearchIndex() }
        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value
        // Scans publish separately from launch, and a late one could start another rebuild.
        let published = await waitUntil(timeout: 10) {
            libraries.allSatisfy { store.latestSnapshotsByLibrary[$0.id] != nil && !store.isPublishingSnapshot(for: $0.id) }
        }
        XCTAssertTrue(published)
        await store.lastSearchSyncTask?.value
        let settled = await waitUntil(timeout: 10) {
            let working = await store.searchCoordinator.hasPendingWork()
            return !working && !store.isRebuildingSearchIndex
        }
        XCTAssertTrue(settled)
        XCTAssertEqual(rebuilds.withLock { $0 }, 1)
        let hits = try await store.searchCoordinator.searchWithSnippets("Lighthouse", in: libraries)
        XCTAssertEqual(hits.count, folders.count)
    }

    func testLaunchReusesSavedRevisionsAndRecoversMissingSearchRows() async throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let persistence = PersistenceStore(fileURL: workspace.appendingPathComponent("Support/state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library]))
        let plan = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let file = root.appendingPathComponent(plan.relativePath)
        let original = "[Before](A.md)"
        let edited = "[Edited](B.md)"
        try Data(original.utf8).write(to: file)
        try Data("Alpha".utf8).write(to: root.appendingPathComponent("A.md"))
        try Data("Beta".utf8).write(to: root.appendingPathComponent("B.md"))
        try Data("<a href=\"A.md\">Report</a>".utf8).write(to: root.appendingPathComponent("Report.html"))

        let hashes = Mutex<[String]>([])
        let activity = Mutex<[SearchIndex.SyncActivity]>([])
        func launch() async throws -> AppStore {
            hashes.withLock { $0.removeAll() }
            activity.withLock { $0.removeAll() }
            let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
            let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
            await index.observeSyncForTesting { event in activity.withLock { $0.append(event) } }
            let store = AppStore(
                persistence: persistence,
                changeMonitor: LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false),
                searchIndex: index, autoLaunchRestore: false
            )
            let synced = expectation(description: "Launch sync")
            await store.searchCoordinator.setHooks(onLibrarySyncCompleted: { _ in synced.fulfill() })
            store.restoreOnLaunch()
            await store.restoreOnLaunchTask?.value
            await fulfillment(of: [synced], timeout: 10)
            await store.lastSearchSyncTask?.value
            let committed = await waitUntil { !store.isPublishingSnapshot(for: library.id) }
            XCTAssertTrue(committed)
            store.saveImmediately()
            store.shutdownMonitoring()
            return store
        }

        let first = try await launch()
        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["A.md", "B.md", "Plan.md", "Report.html"])
        let checkpoint = try await LibraryCheckpointStore(persistence: persistence).load(for: library)
        let baseline = try XCTUnwrap(checkpoint?.baseline)
        let withoutCounters = baseline.documents.values.filter { $0.fileVersion == nil }.map(\.documentID.relativePath).sorted()
        func checkSearchActivity(including paths: [String] = []) {
            let events = activity.withLock { $0 }
            let reads = events.compactMap { if case .read(let path) = $0 { path } else { nil } }
            let rehashed = events.compactMap { if case .hash(let path) = $0 { path } else { nil } }
            XCTAssertEqual(reads.sorted(), Set(withoutCounters + paths).sorted())
            XCTAssertEqual(rehashed.sorted(), withoutCounters)
        }
        let initial = await first.reviewInboxStore?.documentState(for: plan)
        let originalState = try XCTUnwrap(initial)
        let authority = DocumentRevisionAuthority(reviewState: originalState)
        let approvals = try XCTUnwrap(first.revisionReviewStore)
        _ = try await approvals.captureBaselineIfNeeded(for: originalState, expected: authority, sourceText: original, trigger: .reviewStarted)
        _ = try await approvals.approveByHuman(for: originalState, expected: authority)

        let second = try await launch()
        XCTAssertEqual(hashes.withLock { $0.sorted() }, withoutCounters)
        checkSearchActivity()
        let relaunched = await second.reviewInboxStore?.documentState(for: plan)
        let relaunchedState = try XCTUnwrap(relaunched)
        XCTAssertEqual(DocumentRevisionAuthority(reviewState: relaunchedState), authority)
        let stillApproved = await second.revisionReviewStore?.currentApprovalStatus(for: relaunchedState)
        XCTAssertEqual(stillApproved?.isApproved, true)

        // Rewrite the link in place and restore its exact mtime while the app is closed.
        var before = stat()
        XCTAssertEqual(Darwin.lstat(file.path, &before), 0)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(edited.utf8))
        try handle.close()
        var times = [before.st_atimespec, before.st_mtimespec]
        XCTAssertEqual(Darwin.utimensat(AT_FDCWD, file.path, &times, 0), 0)
        let third = try await launch()
        XCTAssertEqual(hashes.withLock { $0.sorted() }, Set(withoutCounters + ["Plan.md"]).sorted())
        checkSearchActivity(including: ["Plan.md"])
        let changed = await third.reviewInboxStore?.documentState(for: plan)
        let newState = try XCTUnwrap(changed)
        let approval = await third.revisionReviewStore?.currentApprovalStatus(for: newState)
        XCTAssertEqual(approval?.isApproved, false)
        let index = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        let hits = try await index.search("Edited", in: [library])
        XCTAssertEqual(hits.map(\.revision), [DocumentRevisionHasher.sha256Hex(data: Data(edited.utf8))])
        let previousLinks = try await index.backlinks(libraryID: library.id, relativePath: "A.md", in: [library])
        XCTAssertEqual(previousLinks.map(\.relativePath), ["Report.html"])
        let updatedLinks = try await index.backlinks(libraryID: library.id, relativePath: "B.md", in: [library])
        XCTAssertEqual(updatedLinks.map(\.documentID), [plan])

        // The saved baseline and the disposable index can be lost independently.
        try await index.delete(libraryID: library.id, relativePath: plan.relativePath)
        _ = try await launch()
        XCTAssertEqual(hashes.withLock { $0.sorted() }, withoutCounters)
        checkSearchActivity(including: ["Plan.md"])
        let repaired = try await index.backlinks(libraryID: library.id, relativePath: "B.md", in: [library])
        XCTAssertEqual(repaired, updatedLinks)
    }
}
