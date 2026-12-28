import Foundation
@testable import NeonInkCore
import SQLite3
import Synchronization
import XCTest

final class SearchCoordinatorRemediationTests: XCTestCase {
    // MARK: - Helpers

    private static func pauseFirstRebuild(on coordinator: SearchIndexCoordinator) async -> (OneShotTestSignal, OneShotTestSignal) {
        let enteredStart = OneShotTestSignal()
        let releaseStart = OneShotTestSignal()
        let pauseOnce = Mutex(false)

        await coordinator.setHooks(onRebuildDidStart: {
            guard pauseOnce.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            enteredStart.signal()
            guard await releaseStart.wait(timeout: .seconds(20)) else {
                return XCTFail("Timed out waiting to release the primary rebuild")
            }
        })
        return (enteredStart, releaseStart)
    }

    private static func waitForQueuedRebuild(
        on coordinator: SearchIndexCoordinator,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while await coordinator.pendingRebuildRequestCount == 0 {
            guard ContinuousClock.now < deadline else {
                return XCTFail("Secondary rebuild never queued", file: file, line: line)
            }
            await Task.yield()
        }
    }

    /// Pauses the first read of `path` until the caller signals. Later reads pass through.
    private func pauseFirstRead(
        of path: String, in index: SearchIndex, _ description: String,
        file: StaticString = #filePath, line: UInt = #line
    ) async -> (started: XCTestExpectation, release: DispatchSemaphore) {
        let started = expectation(description: description)
        let release = DispatchSemaphore(value: 0)
        let once = Mutex(true)
        await index.observeSyncForTesting { event in
            guard event == .read(path), once.withLock({ pending in defer { pending = false }; return pending }) else { return }
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success, file: file, line: line)
        }
        return (started, release)
    }

    // MARK: - Full-text query lifecycle

    @MainActor
    func testTypingInvalidatesInFlightSearchBeforeLatestDebounceFires() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = SearchSessionController(coordinator: SearchIndexCoordinator(
            databaseURL: root.appendingPathComponent("search.sqlite")
        ))
        var states: [FullTextSearchState] = []
        session.onSearchStateChange = { states.append($0) }
        let old = try XCTUnwrap(session.executeSearch(
            query: "old", scope: .allLibraries,
            libraries: [LibraryRecord(displayName: "Notes", rootPath: root.path)],
            offlineLibraryIDs: [], modifiedDatesByDocumentID: [:]
        ))
        let replaced = try XCTUnwrap(session.scheduleSearch(query: "n") { XCTFail("Superseded") })
        var runs = 0
        let latest = try XCTUnwrap(session.scheduleSearch(query: "new") { runs += 1 })

        await old.value
        await replaced.value
        await latest.value
        XCTAssertTrue(old.isCancelled)
        XCTAssertTrue(replaced.isCancelled)
        XCTAssertEqual(runs, 1)
        XCTAssertEqual(states, [.searching, .searching, .searching])
    }

    @MainActor
    func testClearImmediateSearchAndShutdownCancelDebounce() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = SearchSessionController(coordinator: SearchIndexCoordinator(
            databaseURL: root.appendingPathComponent("search.sqlite")
        ))
        let cleared = try XCTUnwrap(session.scheduleSearch(query: "a") { XCTFail("Cleared") })
        XCTAssertNil(session.scheduleSearch(query: "  \n") { XCTFail("Blank query") })
        XCTAssertTrue(cleared.isCancelled)
        XCTAssertEqual(session.searchState, .idle)

        let submitted = try XCTUnwrap(session.scheduleSearch(query: "b") { XCTFail("Already submitted") })
        session.executeSearch(
            query: "b", scope: .allLibraries, libraries: [],
            offlineLibraryIDs: [], modifiedDatesByDocumentID: [:]
        )
        XCTAssertEqual(session.searchState, .results([]))
        XCTAssertTrue(submitted.isCancelled)

        let stopped = try XCTUnwrap(session.scheduleSearch(query: "c") { XCTFail("Stopped") })
        session.cancelPendingQueries()
        for task in [cleared, submitted, stopped] {
            XCTAssertTrue(task.isCancelled)
            await task.value
        }
    }

    @MainActor
    func testReplacingSearchCancelsTheRunningTotal() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let index = try SearchIndex(databaseURL: root.appendingPathComponent("search.sqlite"))
        let session = SearchSessionController(coordinator: SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index))
        try await index.upsert((0...SearchSessionController.resultLimit).map { i in
            SearchRecord(libraryID: library.id, relativePath: "\(i).md", revision: "1", title: "Common",
                         headings: [], body: i == 0 ? "Unique" : "", outboundLinks: [])
        })
        let started = expectation(description: "Counting beyond the first page")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await index.observeStatementsForTesting { sql in
            guard sql.hasPrefix("SELECT d.library, d.path ") else { return }
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            XCTAssertTrue(Task.isCancelled)
        }
        var totals: [Int] = []
        session.onSearchTotalChange = { if let total = $0 { totals.append(total) } }
        func search(_ query: String) throws -> Task<Void, Never> {
            try XCTUnwrap(session.executeSearch(query: query, scope: .allLibraries, libraries: [library],
                                                offlineLibraryIDs: [], modifiedDatesByDocumentID: [:]))
        }
        let old = try search("Common")
        let result = await XCTWaiter.fulfillment(of: [started], timeout: 10)
        XCTAssertEqual(result, .completed)
        XCTAssertNil(session.searchTotal)
        let successor = try search("Unique")
        XCTAssertTrue(old.isCancelled)
        release.signal()
        await old.value
        await successor.value
        XCTAssertEqual(totals, [1])
    }

    @MainActor
    func testLaunchRestoresCorruptIndexAfterEarlyLibraryRemoval() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("Recoverable", to: "Note.md", in: root)
        let url = workspace.appendingPathComponent("search.sqlite")
        try Data(repeating: 0x3C, count: 4096).write(to: url)
        let coordinator = SearchIndexCoordinator(databaseURL: url)
        try await coordinator.removeLibrary(UUID())
        let session = SearchSessionController(coordinator: coordinator)
        let restore = await session.restoreIndexOnLaunch(libraries: [library], hasActiveDocument: { false },
                                                         hasSearchQuery: { false }, onSettledRefresh: {})
        XCTAssertNotNil(restore)
        await restore?.value
        let hits = try await coordinator.searchWithSnippets("Recoverable", in: [library])
        XCTAssertEqual(hits.map(\.result.relativePath), ["Note.md"])
        let again = await session.restoreIndexOnLaunch(libraries: [library], hasActiveDocument: { false },
                                                       hasSearchQuery: { false }, onSettledRefresh: {})
        XCTAssertNil(again)
    }

    // MARK: - 1. Mid-Rebuild Updates After Disk Scan Drain Cleanly

    func testCoalescedReplacementsDuringRebuildDropStaleSnapshotsAndReadTheirUnionOnce() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let ids = (0..<120).map { DocumentID(libraryID: library.id, relativePath: "\($0).md") }
        for id in ids { try writeUTF8("Original", to: id.relativePath, in: root, atomic: false) }
        let scanner = LibrarySnapshotScanner()
        let before = try await scanner.scanSnapshot(for: library).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let metadata = Mutex<[Int]>([])
        let reads = Mutex<[String]>([])
        await index.observeSyncMetadataForTesting { count in metadata.withLock { $0.append(count) } }
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            do {
                await index.observeSyncForTesting { event in
                    if case .read(let path) = event { reads.withLock { $0.append(path) } }
                }
                // Repeated empty updates cannot give a rebuild the scanner's generation
                // or turn the following path-only requests into a full sync.
                try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: false)
                let folder = try await scanner.scanSnapshot(for: library).get()
                let empty = LibraryReconciler.reconcile(previous: before, current: folder)
                for _ in 0..<2 {
                    try await coordinator.enqueueSync(for: library, reconciliation: empty, forceFullSync: false, snapshot: folder)
                }
                for id in ids.prefix(21) { try writeUTF8("Scanned", to: id.relativePath, in: root) }
                let snapshot = try await scanner.scanSnapshot(for: library).get()
                for range in [0..<15, 10..<21] {
                    let diff = LibraryReconciliation(libraryID: library.id, modified: Array(ids[range]))
                    try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: snapshot)
                }
                // The monitor snapshot is already obsolete by the time the rebuild drains.
                for id in ids.prefix(21) { try writeUTF8("Newest \(id.fileName)", to: id.relativePath, in: root) }
            } catch { XCTFail("Failed to queue edits: \(error)") }
        })
        let result = try await coordinator.rebuild(libraries: [library])
        await coordinator.setHooks()
        XCTAssertEqual(result.totalIndexedDocuments, 120)
        XCTAssertEqual(metadata.withLock { $0 }, [0, 21])
        let coverage = await index.synchronizedLibraries[library.id]
        XCTAssertNil(try XCTUnwrap(coverage).generation)
        XCTAssertEqual(reads.withLock { $0.sorted() }, ids.prefix(21).map(\.relativePath).sorted())
        let current = try await index.indexedRevisions(for: library.id)
        for id in ids.prefix(21) {
            XCTAssertEqual(current[id.relativePath], sha256("Newest \(id.fileName)"))
        }
        let pending = await coordinator.hasPendingWork()
        XCTAssertFalse(pending)
    }

    func testQueuedEditsSurviveAnActiveReplacementAndCancellationOfItsCaller() async throws {
        for cancel in [false, true] {
            let workspace = try makeAutoCleaningTempDirectory()
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let ids = (0..<40).map { DocumentID(libraryID: library.id, relativePath: "\($0).md") }
            for id in ids { try writeUTF8("Original", to: id.relativePath, in: root, atomic: false) }
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
            _ = try await index.syncLibrary(library)
            let completed = expectation(description: "Later changes committed")
            completed.expectedFulfillmentCount = cancel ? 1 : 2
            let rows = Mutex<[Int]>([])
            await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
            let (started, release) = await pauseFirstRead(of: "1.md", in: index, "Second document opened")
            defer { release.signal() }
            await coordinator.setHooks(onLibrarySyncCompleted: { _ in completed.fulfill() })
            try writeUTF8("First", to: "0.md", in: root)
            try writeUTF8("Second", to: "1.md", in: root)
            let work = Task {
                let diff = LibraryReconciliation(libraryID: library.id, modified: Array(ids.prefix(2)))
                try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false)
            }
            await fulfillment(of: [started], timeout: 10)
            for id in [ids[0], ids[2], ids[2]] {
                try writeUTF8("Newest \(id.fileName)", to: id.relativePath, in: root)
                try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciliation(libraryID: library.id, modified: [id]),
                                                  forceFullSync: false)
            }
            if cancel { work.cancel() }
            release.signal()
            do {
                try await work.value
                XCTAssertFalse(cancel)
            } catch LibraryScanError.cancelled where cancel {}
            await fulfillment(of: [completed], timeout: 10)
            let revisions = try await index.indexedRevisions(for: library.id)
            XCTAssertEqual(revisions["0.md"], sha256("Newest 0.md"))
            XCTAssertEqual(revisions["1.md"], sha256("Second"))
            XCTAssertEqual(revisions["2.md"], sha256("Newest 2.md"))
            // Without an identity inventory we cannot rule out a move from a sibling.
            XCTAssertEqual(rows.withLock { $0 }, cancel ? [2, 40] : [2, 40, 2])
            let pending = await coordinator.hasPendingWork()
            XCTAssertFalse(pending)
        }
    }

    func testFolderOnlyScanCannotDisplaceAClaimedEditWhenTheWorkerIsCancelled() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        for n in 0..<30 { try writeUTF8("Before", to: "\(n).md", in: root, atomic: false) }
        let scanner = LibrarySnapshotScanner()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        let before = try await scanner.scanSnapshot(for: library).get()
        _ = try await index.syncLibrary(library, snapshot: before)

        let firstRead = expectation(description: "Original worker is reading")
        let queuedRead = expectation(description: "Same worker claimed the queued edit")
        let completed = expectation(description: "Original edit and recovered edit committed")
        completed.expectedFulfillmentCount = 2
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let waiting = Mutex<Set<String>>(["0.md", "1.md"])
        await index.observeSyncForTesting { event in
            guard case .read(let path) = event, waiting.withLock({ $0.remove(path) != nil }) else { return }
            (path == "0.md" ? firstRead : queuedRead).fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        }
        await coordinator.setHooks(onLibrarySyncCompleted: { _ in completed.fulfill() })

        try writeUTF8("First", to: "0.md", in: root)
        let first = try await scanner.scanSnapshot(for: library).get()
        let worker = Task {
            try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciler.reconcile(previous: before, current: first),
                                              forceFullSync: false, snapshot: first)
        }
        await fulfillment(of: [firstRead], timeout: 10)
        try writeUTF8("Queued", to: "1.md", in: root)
        let next = try await scanner.scanSnapshot(for: library).get()
        try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciler.reconcile(previous: first, current: next),
                                          forceFullSync: false, snapshot: next)
        release.signal()
        await fulfillment(of: [queuedRead], timeout: 10)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("New"), withIntermediateDirectories: false)
        let folder = try await scanner.scanSnapshot(for: library).get()
        let empty = LibraryReconciler.reconcile(previous: next, current: folder)
        XCTAssertTrue(empty.isEmpty)
        try await coordinator.enqueueSync(for: library, reconciliation: empty, forceFullSync: false, snapshot: folder)
        worker.cancel()
        release.signal()
        do {
            try await worker.value
            XCTFail("The queued transaction should have rolled back")
        } catch LibraryScanError.cancelled {}
        await fulfillment(of: [completed], timeout: 10)
        let revisions = try await index.indexedRevisions(for: library.id)
        XCTAssertEqual(revisions["0.md"], sha256("First"))
        XCTAssertEqual(revisions["1.md"], sha256("Queued"))
        let pending = await coordinator.hasPendingWork()
        XCTAssertFalse(pending)
    }

    func testQueuedScannerPatchesRequireAContinuousChainIncludingSilentEchoes() async throws {
        for skipMiddle in [false, true] {
            let workspace = try makeAutoCleaningTempDirectory()
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            for n in 0..<40 { try writeUTF8("Initial", to: "\(n).md", in: root, atomic: false) }
            let scanner = LibrarySnapshotScanner()
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
            let before = try await scanner.scanSnapshot(for: library).get()
            _ = try await index.syncLibrary(library, snapshot: before)
            let stale = try await scanner.scanSnapshot(for: library).get()
            let rows = Mutex<[Int]>([])
            await index.observeSyncMetadataForTesting { count in rows.withLock { $0.append(count) } }
            let (started, release) = await pauseFirstRead(of: "0.md", in: index, "First patch is in flight")
            defer { release.signal() }
            try writeUTF8("Edit 0", to: "0.md", in: root)
            let first = try await scanner.scanSnapshot(for: library, reusing: .replacement(before, path: "0.md")).get()
            let worker = Task {
                try await coordinator.enqueueSync(for: library, reconciliation: LibraryReconciler.reconcile(previous: before, current: first),
                                                  forceFullSync: false, snapshot: first)
            }
            await fulfillment(of: [started], timeout: 10)
            // This empty scan predates the active worker. A later edit can still
            // follow the worker directly, without picking up the stale predecessor.
            let late = LibraryReconciler.reconcile(previous: before, current: stale)
            try await coordinator.enqueueSync(for: library, reconciliation: late, forceFullSync: false, snapshot: stale)
            var previous = first
            for n in 1...3 {
                var echo = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: "0.md")).get()
                let silent = LibraryReconciler.reconcile(previous: previous, current: echo)
                XCTAssertFalse(echo.prepareForPublication(after: previous, changes: silent))
                try writeUTF8("Edit \(n)", to: "\(n).md", in: root)
                let next = try await scanner.scanSnapshot(for: library, reusing: .replacement(echo, path: "\(n).md")).get()
                let changes = LibraryReconciler.reconcile(previous: echo, current: next)
                XCTAssertTrue(changes.isReplacement)
                if n != 2 || !skipMiddle {
                    try await coordinator.enqueueSync(for: library, reconciliation: changes, forceFullSync: false, snapshot: next)
                }
                // A published folder-only scan belongs in the same chain as the queued
                // edits. It cannot repair a missing patch or force discovery on its own.
                try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty\(n)"), withIntermediateDirectories: false)
                var folder = try await scanner.scanSnapshot(for: library).get()
                let diff = LibraryReconciler.reconcile(previous: next, current: folder)
                XCTAssertTrue(diff.isEmpty)
                XCTAssertTrue(folder.prepareForPublication(after: next, changes: diff))
                try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: folder)
                previous = folder
            }
            release.signal()
            try await worker.value
            XCTAssertEqual(rows.withLock { $0 }, skipMiddle ? [1, 40] : [1, 3])
            let generation = await index.synchronizedLibraries[library.id]?.generation
            XCTAssertTrue(generation === previous.inventoryGeneration)
            let revisions = try await index.indexedRevisions(for: library.id)
            for n in 0...3 { XCTAssertEqual(revisions["\(n).md"], sha256("Edit \(n)")) }
        }
    }

    func testCancellingANewCallerThatClaimsAPendingRetryCannotLoseTheEarlierEdit() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let ids = (0..<20).map { DocumentID(libraryID: library.id, relativePath: "\($0).md") }
        for id in ids { try writeUTF8("Initial", to: id.relativePath, in: root, atomic: false) }
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library)
        let retry = AsyncStream<Void>.makeStream()
        defer { retry.continuation.finish() }
        let completed = expectation(description: "Queued edit recovered")
        await coordinator.setHooks(onLibrarySyncCompleted: { _ in completed.fulfill() })
        await coordinator.beforeRetryForTesting {
            for await _ in retry.stream {}
        }
        let (started, release) = await pauseFirstRead(of: "0.md", in: index, "First worker started")
        defer { release.signal() }
        let enqueue: @Sendable (Int) async throws -> Void = { n in
            try writeUTF8("Edit \(n)", to: ids[n].relativePath, in: root)
            let changes = LibraryReconciliation(libraryID: library.id, modified: [ids[n]])
            try await coordinator.enqueueSync(for: library, reconciliation: changes, forceFullSync: false)
        }
        let first = Task { try await enqueue(0) }
        await fulfillment(of: [started], timeout: 10)
        try await enqueue(1)
        first.cancel()
        release.signal()
        do {
            try await first.value
            XCTFail("Expected the original worker to roll back")
        } catch LibraryScanError.cancelled {}

        // The retry task has yet to claim the pending work. A third caller takes it,
        // merges the second request and is itself cancelled before entering SQLite.
        let third = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await enqueue(2)
        }
        do {
            try await third.value
            XCTFail("Expected the new caller to cancel")
        } catch LibraryScanError.cancelled {}
        retry.continuation.finish()
        await fulfillment(of: [completed], timeout: 10)
        let revisions = try await index.indexedRevisions(for: library.id)
        for n in 0...2 { XCTAssertEqual(revisions[ids[n].relativePath], sha256("Edit \(n)")) }
        let pending = await coordinator.hasPendingWork()
        XCTAssertFalse(pending)
    }

    func testChangesJoiningADetachedRetryEachRequestPublicationOnCommit() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let ids = (0..<20).map { DocumentID(libraryID: library.id, relativePath: "\($0).md") }
        for id in ids { try writeUTF8("Initial", to: id.relativePath, in: root, atomic: false) }
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        _ = try await index.syncLibrary(library)
        let first = expectation(description: "First pass")
        let retry = expectation(description: "Detached recovery pass")
        // Each edit must request its own refresh. Publishing one twice would fail its expectation.
        let published = [1, 2].map { expectation(description: "Edit \($0) requests a refresh") }
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); release.signal() }
        let passes = Mutex(0)
        await index.observeSyncForTesting { event in
            guard event == .read("0.md") else { return }
            let pass = passes.withLock { $0 += 1; return $0 }
            guard pass <= 2 else { return }
            (pass == 1 ? first : retry).fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
        }
        let enqueue: @Sendable (Int) async throws -> Void = { n in
            try writeUTF8("Edit \(n)", to: ids[n].relativePath, in: root)
            let changes = LibraryReconciliation(libraryID: library.id, modified: [ids[n]])
            try await coordinator.enqueueSync(for: library, reconciliation: changes, forceFullSync: false) { needsPublication in
                XCTAssertTrue(needsPublication, "Detached worker committed edit \(n)")
                guard n > 0 else { return XCTFail("The cancelled caller already published its failure") }
                published[n - 1].fulfill()
            }
        }
        let worker = Task { try await enqueue(0) }
        await fulfillment(of: [first], timeout: 10)
        try await enqueue(1)
        worker.cancel()
        release.signal()
        do {
            try await worker.value
            XCTFail("Expected the original worker to roll back")
        } catch LibraryScanError.cancelled {}
        await fulfillment(of: [retry], timeout: 10)
        try await enqueue(2)
        release.signal()
        await fulfillment(of: published, timeout: 10)
        let revisions = try await index.indexedRevisions(for: library.id)
        for n in 0...2 { XCTAssertEqual(revisions[ids[n].relativePath], sha256("Edit \(n)")) }
    }

    func testQueuedWorkRetainsRootIdentityWithoutReusingScannedBytes() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        try writeUTF8("Original", to: id.relativePath, in: root)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            do {
                let diff = LibraryReconciliation(libraryID: library.id, modified: [id])
                try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false, snapshot: snapshot)
                try FileManager.default.moveItem(at: root, to: workspace.appendingPathComponent("Parked"))
                try writeUTF8("Wrong library", to: id.relativePath, in: root)
            } catch { XCTFail("Could not replace the queued root: \(error)") }
        })
        let result = try await coordinator.rebuild(libraries: [library])
        await coordinator.setHooks()
        XCTAssertEqual(result.unavailableLibraryIDs, [library.id])
        let remaining = try await index.indexedRevisions(for: library.id)
        XCTAssertEqual(remaining, [id.relativePath: sha256("Original")])
    }

    func testQueuedSyncOfAnUnindexedLibraryRejectsAReplacedFolder() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let indexedRoot = workspace.appendingPathComponent("Indexed")
        let queuedRoot = workspace.appendingPathComponent("Queued")
        let indexed = LibraryRecord(displayName: "Indexed", rootPath: indexedRoot.path)
        // Never indexed, so only the queued scan knows which folder this should be.
        let queued = LibraryRecord(displayName: "Queued", rootPath: queuedRoot.path)
        let id = DocumentID(libraryID: queued.id, relativePath: "Plan.md")
        for root in [indexedRoot, queuedRoot] { try writeUTF8("Original", to: id.relativePath, in: root) }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: queued).get()
        let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            do {
                let diff = LibraryReconciliation(libraryID: queued.id, added: [id])
                try await coordinator.enqueueSync(for: queued, reconciliation: diff, forceFullSync: false, snapshot: snapshot)
                try FileManager.default.moveItem(at: queuedRoot, to: workspace.appendingPathComponent("Parked"))
                try writeUTF8("Wrong library", to: id.relativePath, in: queuedRoot)
            } catch { XCTFail("Could not replace the queued root: \(error)") }
        })
        let result = try await coordinator.rebuild(libraries: [indexed])
        await coordinator.setHooks()
        XCTAssertEqual(result.unavailableLibraryIDs, [queued.id])
        let rows = try await index.indexedRevisions(for: queued.id)
        XCTAssertEqual(rows, [:])
        let kept = try await index.indexedRevisions(for: indexed.id)
        XCTAssertEqual(kept, [id.relativePath: sha256("Original")])
    }

    func testCancelledRebuildDoesNotCancelAnIndependentlyQueuedEdit() async throws {
        for duringDrain in [false, true] {
            let workspace = try makeAutoCleaningTempDirectory()
            let root = workspace.appendingPathComponent("Notes")
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
            try writeUTF8("Original", to: id.relativePath, in: root)
            let index = try SearchIndex(databaseURL: workspace.appendingPathComponent("search.sqlite"))
            let coordinator = SearchIndexCoordinator(databaseURL: index.databaseURL, initialIndex: index)
            _ = try await index.syncLibrary(library)
            let completed = expectation(description: "Queued work committed independently")
            let enqueue: @Sendable () async -> Void = { [weak coordinator] in
                guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
                do {
                    try writeUTF8("Newest", to: id.relativePath, in: root)
                    let diff = LibraryReconciliation(libraryID: library.id, modified: [id])
                    try await coordinator.enqueueSync(for: library, reconciliation: diff, forceFullSync: false)
                    if duringDrain {
                        let once = Mutex(true)
                        await index.observeSyncForTesting { event in
                            guard event == .read(id.relativePath), once.withLock({ pending in defer { pending = false }; return pending }) else { return }
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                    } else {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                } catch { XCTFail("Could not queue later work: \(error)") }
            }
            await coordinator.setHooks(
                onLibrarySyncCompleted: { _ in completed.fulfill() },
                onRebuildDidStart: duringDrain ? nil : enqueue,
                onRebuildDidScanDisk: duringDrain ? enqueue : nil
            )
            let request = Task { try await coordinator.rebuild(libraries: [library]) }
            do {
                _ = try await request.value
                XCTFail("Expected cancellation")
            } catch is CancellationError where !duringDrain {
            } catch LibraryScanError.cancelled where duringDrain {}
            await fulfillment(of: [completed], timeout: 10)
            await coordinator.setHooks()
            let current = try await index.indexedRevisions(for: library.id)
            XCTAssertEqual(current, [id.relativePath: sha256("Newest")])
            let pending = await coordinator.hasPendingWork()
            XCTAssertFalse(pending)
        }
    }

    func testLaunchSyncQueuedDuringRebuildReadsChangesMadeAfterItsSnapshot() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let file = try writeUTF8("original", to: "Plan.md", in: root)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let coordinator = SearchIndexCoordinator(databaseURL: workspace.appendingPathComponent("search.sqlite"))
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            do {
                try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true, snapshot: snapshot)
                try Data("latechange".utf8).write(to: file, options: .atomic)
            } catch {
                XCTFail("Could not queue launch sync and update the file: \(error)")
            }
        })
        _ = try await coordinator.rebuild(libraries: [library])
        let hits = try await coordinator.searchWithSnippets("latechange", in: [library])
        XCTAssertEqual(hits.map(\.result.relativePath), ["Plan.md"])
    }

    func testRebuildDrainsLateUpdatesAfterDiskScanWithHasPendingWorkFalseBacklinksAndQueries() async throws {
        let workspace = try makeTempDirectory(prefix: "RebuildPostScanDrain")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)
        try FileManager.default.createDirectory(
            at: libRoot.appendingPathComponent("docs", isDirectory: true),
            withIntermediateDirectories: true
        )

        _ = try writeUTF8("# Hub\n\nLinks to [Late Target](docs/target.md).\n", to: "Hub.md", in: libRoot)
        _ = try writeUTF8("# Alpha\n\nInitial oldalphatoken content.\n", to: "Alpha.md", in: libRoot)
        _ = try writeUTF8("# Obsolete\n\nDoomed obsoletetoken content.\n", to: "Obsolete.md", in: libRoot)

        let library = LibraryRecord(displayName: "PostScanLib", rootPath: libRoot.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true)
        let pendingAfterInitialSync = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterInitialSync)

        let dbInodeBefore = try XCTUnwrap(LibraryFileSystem.fileIdentity(of: dbURL))

        let targetID = DocumentID(libraryID: library.id, relativePath: "docs/target.md")
        let lateID = DocumentID(libraryID: library.id, relativePath: "late-arrival.md")
        let alphaID = DocumentID(libraryID: library.id, relativePath: "Alpha.md")
        let obsoleteID = DocumentID(libraryID: library.id, relativePath: "Obsolete.md")

        let injected = Mutex(false)
        let sawPendingDuringRebuild = Mutex(false)

        // Inject edits AFTER `targetIndex.rebuild` has finished scanning disk, while `isRebuilding` is still true.
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            guard injected.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            do {
                try Data("# Target\n\nTarget created after disk scan.\n".utf8).write(
                    to: libRoot.appendingPathComponent("docs/target.md"),
                    options: .atomic
                )
                try Data("# Late Arrival\n\nUnique postscanmarker token.\n".utf8).write(
                    to: libRoot.appendingPathComponent("late-arrival.md"),
                    options: .atomic
                )
                try Data("# Alpha\n\nUpdated freshalphatoken content.\n".utf8).write(
                    to: libRoot.appendingPathComponent("Alpha.md"),
                    options: .atomic
                )
                try FileManager.default.removeItem(at: libRoot.appendingPathComponent("Obsolete.md"))

                let reconciliation = LibraryReconciliation(
                    libraryID: library.id,
                    added: [targetID, lateID],
                    modified: [alphaID],
                    removed: [obsoleteID]
                )
                try await coordinator.enqueueSync(for: library, reconciliation: reconciliation, forceFullSync: false)
            } catch { XCTFail("Could not queue the late edits: \(error)") }
            let pending = await coordinator.hasPendingWork(for: library.id)
            sawPendingDuringRebuild.withLock { $0 = pending }
        })

        let summary = try await coordinator.rebuild(libraries: [library])

        XCTAssertTrue(sawPendingDuringRebuild.withLock { $0 }, "Late sync should have queued while rebuild was active.")
        let pendingAfterRebuild = await coordinator.hasPendingWork()
        let libPendingAfterRebuild = await coordinator.hasPendingWork(for: library.id)
        XCTAssertFalse(pendingAfterRebuild, "Coordinator must drain all mid-rebuild queued work before returning.")
        XCTAssertFalse(libPendingAfterRebuild)
        XCTAssertEqual(summary.totalIndexedDocuments, 4)

        // Transactional rebuild kept the exact live SQLite inode.
        let dbInodeAfter = try XCTUnwrap(LibraryFileSystem.fileIdentity(of: dbURL))
        XCTAssertEqual(dbInodeBefore, dbInodeAfter)

        let lateHits = try await coordinator.searchWithSnippets("postscanmarker", in: [library])
        XCTAssertEqual(lateHits.map(\.result.documentID), [lateID])

        let oldAlphaHits = try await coordinator.searchWithSnippets("oldalphatoken", in: [library])
        XCTAssertTrue(oldAlphaHits.isEmpty)
        let freshAlphaHits = try await coordinator.searchWithSnippets("freshalphatoken", in: [library])
        XCTAssertEqual(freshAlphaHits.map(\.result.documentID), [alphaID])

        let obsoleteHits = try await coordinator.searchWithSnippets("obsoletetoken", in: [library])
        XCTAssertTrue(obsoleteHits.isEmpty)

        // Backlinks to newly created target converged without touching Hub.md.
        let backlinks = try await coordinator.backlinks(
            libraryID: library.id,
            relativePath: "docs/target.md",
            in: [library]
        )
        XCTAssertEqual(backlinks.map(\.relativePath), ["Hub.md"])
    }

    // MARK: - 2. Cancelling Secondary Overlapping Rebuild Throws CancellationError Immediately

    func testCancellingSecondaryOverlappingRebuildThrowsCancellationErrorWithoutBusySpin() async throws {
        let workspace = try makeTempDirectory(prefix: "RebuildSecondaryCancel")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)
        _ = try writeUTF8("# Note\n\nSearchable canceltesttoken.\n", to: "note.md", in: libRoot)

        let library = LibraryRecord(displayName: "CancelLib", rootPath: libRoot.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        let (enteredStart, releaseStart) = await Self.pauseFirstRebuild(on: coordinator)

        let primaryFinished = OneShotTestSignal()
        let primaryTask = Task {
            defer { primaryFinished.signal() }
            return try await coordinator.rebuild(libraries: [library])
        }
        guard await enteredStart.wait() else {
            releaseStart.signal()
            primaryTask.cancel()
            _ = await primaryFinished.wait()
            return XCTFail("The primary rebuild never reached its start hook")
        }

        let secondaryFinished = OneShotTestSignal()
        let secondaryTask = Task {
            defer { secondaryFinished.signal() }
            return try await coordinator.rebuild(libraries: [library])
        }

        await Self.waitForQueuedRebuild(on: coordinator)

        // Cancel secondary WHILE primary is still paused! Secondary must throw CancellationError promptly.
        secondaryTask.cancel()
        guard await secondaryFinished.wait() else {
            releaseStart.signal()
            primaryTask.cancel()
            _ = await primaryFinished.wait()
            return XCTFail("Secondary cancellation did not finish while the primary was paused")
        }
        do {
            _ = try await secondaryTask.value
            XCTFail("Expected secondary overlapping rebuild to throw CancellationError upon cancellation.")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got: \(error)")
        }
        let queuedAfterCancellation = await coordinator.pendingRebuildRequestCount
        XCTAssertEqual(queuedAfterCancellation, 0, "A cancelled request must not schedule another rebuild.")

        // Primary must still be running until we release its barrier, then complete cleanly.
        releaseStart.signal()
        let summary = try await primaryTask.value
        XCTAssertEqual(summary.totalIndexedDocuments, 1)
        let pendingAfterPrimary = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterPrimary)

        let hits = try await coordinator.searchWithSnippets("canceltesttoken", in: [library])
        XCTAssertEqual(hits.count, 1)
    }

    // MARK: - 3. Coalesced Rebuilds Return Real Summary & Propagate Errors

    func testCoalescedOverlappingRebuildsReturnRealSummaryAndPropagateFailure() async throws {
        let workspace = try makeTempDirectory(prefix: "RebuildCoalesce")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("A", isDirectory: true)
        let rootB = workspace.appendingPathComponent("B", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)
        _ = try writeUTF8("# Doc A\n\nAlpha coalescedtoken.\n", to: "a.md", in: rootA)
        _ = try writeUTF8("# Doc B\n\nBeta coalescedtoken.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "A", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "B", rootPath: rootB.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        let (enteredStart, releaseStart) = await Self.pauseFirstRebuild(on: coordinator)

        let primaryTask = Task {
            try await coordinator.rebuild(libraries: [libA])
        }
        guard await enteredStart.wait() else {
            releaseStart.signal()
            primaryTask.cancel()
            return XCTFail("The primary rebuild never reached its start hook")
        }

        // Secondary requests rebuilding BOTH libA and libB -> coalesces into follow-up pass.
        let secondaryTask = Task {
            try await coordinator.rebuild(libraries: [libA, libB])
        }
        await Self.waitForQueuedRebuild(on: coordinator)

        releaseStart.signal()
        let (summary1, summary2) = try await (primaryTask.value, secondaryTask.value)

        XCTAssertEqual(summary1.totalIndexedDocuments, 2)
        XCTAssertEqual(Set(summary2.librarySummaries.map(\.libraryID)), [libA.id, libB.id])
        XCTAssertEqual(summary1, summary2)
        let pendingAfterCoalesced = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterCoalesced)

        let hits = try await coordinator.searchWithSnippets("coalescedtoken", in: [libA, libB])
        XCTAssertEqual(Set(hits.map(\.result.libraryID)), [libA.id, libB.id])

        // Failure propagation: databaseURL pointing to a directory fails SQLite open for BOTH callers.
        let badDBDir = workspace.appendingPathComponent("NotAFileDB", isDirectory: true)
        try FileManager.default.createDirectory(at: badDBDir, withIntermediateDirectories: true)
        let failingCoordinator = SearchIndexCoordinator(databaseURL: badDBDir)

        let (failEntered, failRelease) = await Self.pauseFirstRebuild(on: failingCoordinator)

        let failPrimary = Task {
            try await failingCoordinator.rebuild(libraries: [libA])
        }
        guard await failEntered.wait() else {
            failRelease.signal()
            failPrimary.cancel()
            return XCTFail("The primary rebuild never reached its start hook")
        }

        let failSecondary = Task {
            try await failingCoordinator.rebuild(libraries: [libA, libB])
        }
        await Self.waitForQueuedRebuild(on: failingCoordinator)
        failRelease.signal()

        var primaryError: SearchDatabaseError?
        do {
            _ = try await failPrimary.value
            XCTFail("Expected primary failing rebuild to throw.")
        } catch let error as SearchDatabaseError {
            // Mask the extended code, which can also say that the path is a directory.
            XCTAssertEqual(error.code & 0xFF, SQLITE_CANTOPEN, "Unexpected failure: \(error)")
            primaryError = error
        }

        do {
            _ = try await failSecondary.value
            XCTFail("Expected secondary coalesced rebuild to receive the thrown error.")
        } catch let error as SearchDatabaseError {
            XCTAssertEqual(error, primaryError)
        }

        let pendingAfterFailure = await failingCoordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterFailure)
    }

    // MARK: - 4. Library Removal During Active Rebuild & Queued Sync Converges

    func testRemoveLibraryDuringRebuildDoesNotResurrectLibraryAndConvergesPendingWork() async throws {
        let workspace = try makeTempDirectory(prefix: "RebuildRemoveLib")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("A", isDirectory: true)
        let rootB = workspace.appendingPathComponent("B", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)

        _ = try writeUTF8("# Doc A\n\nRemoved removaltoken linking to [Target](target.md).\n", to: "a.md", in: rootA)
        _ = try writeUTF8("# Target A\n\nTarget content.\n", to: "target.md", in: rootA)
        _ = try writeUTF8("# Doc B\n\nSurvivor removaltoken.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "A", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "B", rootPath: rootB.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        let removedOnce = Mutex(false)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            guard removedOnce.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            // Queue a sync for libA and then remove libA AFTER disk scan already indexed libA.
            do {
                try await coordinator.enqueueSync(for: libA, reconciliation: nil, forceFullSync: true)
                let queued = await coordinator.hasPendingWork(for: libA.id)
                XCTAssertTrue(queued, "The sync must be waiting when its library is removed.")
                try await coordinator.removeLibrary(libA.id)
                let remaining = await coordinator.hasPendingWork(for: libA.id)
                XCTAssertFalse(remaining, "Removing a library must discard its queued sync.")
            } catch { XCTFail("Could not queue a sync and remove its library: \(error)") }
        })

        let summary = try await coordinator.rebuild(libraries: [libA, libB])

        let pendingAll = await coordinator.hasPendingWork()
        let pendingA = await coordinator.hasPendingWork(for: libA.id)
        XCTAssertFalse(pendingAll)
        XCTAssertFalse(pendingA)
        XCTAssertEqual(summary.totalIndexedDocuments, 1)

        let hits = try await coordinator.searchWithSnippets("removaltoken", in: [libA, libB])
        XCTAssertEqual(hits.map(\.result.libraryID), [libB.id])

        let removedBacklinks = try await coordinator.backlinks(
            libraryID: libA.id,
            relativePath: "target.md",
            in: [libA, libB]
        )
        XCTAssertTrue(removedBacklinks.isEmpty)
    }

    // MARK: - 5. Offline Library During Post-Rebuild Drain & Failed EnqueueSync Converge

    func testOfflineLibraryDuringPostRebuildDrainAndDirectSyncFailureConverge() async throws {
        let workspace = try makeTempDirectory(prefix: "RebuildOfflineDrain")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let onlineRoot = workspace.appendingPathComponent("Online", isDirectory: true)
        let offlineRoot = workspace.appendingPathComponent("Offline", isDirectory: true)
        let parkedRoot = workspace.appendingPathComponent("OfflineParked", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)

        _ = try writeUTF8("# Online\n\nInitial online doc.\n", to: "online.md", in: onlineRoot)
        _ = try writeUTF8("# Offline\n\nInitial offline doc.\n", to: "offline.md", in: offlineRoot)

        let onlineLib = LibraryRecord(displayName: "Online", rootPath: onlineRoot.path)
        let offlineLib = LibraryRecord(displayName: "Offline", rootPath: offlineRoot.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        let injected = Mutex(false)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            guard injected.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            do {
                try Data("# Late Online\n\nUnique survivoronlinetoken.\n".utf8).write(
                    to: onlineRoot.appendingPathComponent("late-online.md"),
                    options: .atomic
                )
                // Queue full sync for offlineLib, then take offlineLib offline before Phase 2 drains.
                try await coordinator.enqueueSync(for: offlineLib, reconciliation: nil, forceFullSync: true)
                try await coordinator.enqueueSync(
                    for: onlineLib,
                    reconciliation: LibraryReconciliation(
                        libraryID: onlineLib.id,
                        added: [DocumentID(libraryID: onlineLib.id, relativePath: "late-online.md")]
                    ),
                    forceFullSync: false
                )
                try FileManager.default.moveItem(at: offlineRoot, to: parkedRoot)
            } catch { XCTFail("Could not queue both syncs and disconnect the folder: \(error)") }
        })

        let summary = try await coordinator.rebuild(libraries: [onlineLib, offlineLib])

        let pendingAfterDrain = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterDrain)
        XCTAssertEqual(summary.unavailableLibraryIDs, [offlineLib.id])

        let onlineHits = try await coordinator.searchWithSnippets("survivoronlinetoken", in: [onlineLib, offlineLib])
        XCTAssertEqual(onlineHits.map(\.result.relativePath), ["late-online.md"])

        // Direct enqueueSync on an offline library fails and leaves zero pending work behind.
        do {
            try await coordinator.enqueueSync(for: offlineLib, reconciliation: nil, forceFullSync: true)
            XCTFail("Expected enqueueSync on offline library to throw.")
        } catch let error as LibraryScanError {
            XCTAssertEqual(error, .folderUnavailable(offlineLib.rootPath))
        }
        let pendingAfterSyncFail = await coordinator.hasPendingWork()
        let offlinePendingAfterSyncFail = await coordinator.hasPendingWork(for: offlineLib.id)
        XCTAssertFalse(pendingAfterSyncFail)
        XCTAssertFalse(offlinePendingAfterSyncFail)
    }

    // MARK: - 6. Corruption Recovery (FTS5 Shadow Table, Live Handle In-Place, External Atomic Replacement)

    func testCorruptionRecoveryCoversFTS5ShadowCorruptionLiveInPlaceCorruptionAndAtomicReplacement() async throws {
        let workspace = try makeTempDirectory(prefix: "CorruptionRecovery")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)

        _ = try writeUTF8("# Hub\n\nSee [Guide](guide.md) for recovery.\n", to: "hub.md", in: libRoot)
        _ = try writeUTF8("# Guide\n\nDurable corruptionrecoveryphrase text.\n", to: "guide.md", in: libRoot)
        let library = LibraryRecord(displayName: "RecoveryLib", rootPath: libRoot.path)

        // Part A: Corrupt FTS5 content payload in-place to produce a malformed inverted index.
        do {
            let initial = try SearchIndex(databaseURL: dbURL)
            _ = try await initial.rebuild(libraries: [library])
            let initialOK = try await initial.integrityCheck()
            XCTAssertTrue(initialOK)
        }

        do {
            var bytes = try Data(contentsOf: dbURL)
            let needle = Data("corruptionrecoveryphrase".utf8)
            let range = try XCTUnwrap(bytes.range(of: needle), "Expected indexed text in SQLite file.")
            bytes[range.lowerBound] = UInt8(ascii: "x")
            try bytes.write(to: dbURL, options: .atomic)
        }

        let recoveredFTS = try SearchIndex(databaseURL: dbURL)
        XCTAssertTrue(recoveredFTS.didRecoverFromCorruption, "FTS5 inverted-index corruption must trigger automatic recovery on open.")
        let recoveredOK = try await recoveredFTS.integrityCheck()
        XCTAssertTrue(recoveredOK)

        // Part B: In-place file corruption (same inode) while coordinator already holds a live SearchIndex handle.
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)
        _ = try await coordinator.rebuild(libraries: [library])
        let initialHits = try await coordinator.searchWithSnippets("corruptionrecoveryphrase", in: [library])
        XCTAssertEqual(initialHits.count, 1)

        do {
            let handle = try FileHandle(forUpdating: dbURL)
            defer { try? handle.close() }
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(repeating: 0x5A, count: 4096))
            try handle.synchronize()
        }

        let summaryAfterInPlace = try await coordinator.rebuild(libraries: [library])
        XCTAssertEqual(summaryAfterInPlace.totalIndexedDocuments, 2)
        let pendingAfterInPlace = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterInPlace)
        let inPlaceHits = try await coordinator.searchWithSnippets("corruptionrecoveryphrase", in: [library])
        XCTAssertEqual(inPlaceHits.count, 1)
        let inPlaceBacklinks = try await coordinator.backlinks(libraryID: library.id, relativePath: "guide.md", in: [library])
        XCTAssertEqual(inPlaceBacklinks.map(\.relativePath), ["hub.md"])

        // Part C: External atomic replacement with corrupt bytes (new inode) while coordinator holds a live handle.
        try Data("externally replaced corrupt sqlite bytes".utf8).write(to: dbURL, options: .atomic)

        let summaryAfterAtomicReplace = try await coordinator.rebuild(libraries: [library])
        XCTAssertEqual(summaryAfterAtomicReplace.totalIndexedDocuments, 2)
        let pendingAfterAtomicReplace = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterAtomicReplace)

        // Opening a brand-new SearchIndex on the same path confirms the on-disk file was recovered & rebuilt.
        let verifiedReopen = try SearchIndex(databaseURL: dbURL)
        XCTAssertFalse(verifiedReopen.didRecoverFromCorruption)
        let reopenedHits = try await verifiedReopen.search("corruptionrecoveryphrase", in: [library])
        XCTAssertEqual(reopenedHits.count, 1)
    }

    // MARK: - 7. Launch Corruption Recovery With Connected Libraries & Concurrent Monitor Syncs

    @MainActor
    func testLaunchCorruptionRecoveryWithConnectedLibrariesConvergesBusyStateSearchAndBacklinks() async throws {
        let workspace = try makeTempDirectory(prefix: "LaunchCorruptionRecovery")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let alphaRoot = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let betaRoot = workspace.appendingPathComponent("Beta", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        _ = try writeUTF8("# Alpha Hub\n\nPoints to [Target](target.md).\n", to: "hub.md", in: alphaRoot)
        _ = try writeUTF8("# Alpha Target\n\nContains launchrecoveryalpha token.\n", to: "target.md", in: alphaRoot)
        _ = try writeUTF8("# Beta Note\n\nContains launchrecoverybeta token.\n", to: "notes.md", in: betaRoot)

        try Data("corrupted sqlite file before launch!".utf8).write(to: dbURL, options: .atomic)

        let alphaLib = LibraryRecord(displayName: "Alpha", rootPath: alphaRoot.path)
        let betaLib = LibraryRecord(displayName: "Beta", rootPath: betaRoot.path)
        let libraries = [alphaLib, betaLib]
        let targetDocID = DocumentID(libraryID: alphaLib.id, relativePath: "target.md")

        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)
        let session = SearchSessionController(coordinator: coordinator)
        let monitor = LibraryChangeMonitor()
        defer { Task { await monitor.shutdown() } }
        // Hold recovery open until the monitor's first scan of each library is waiting behind it.
        let queuedDuringRecovery = Mutex<Set<UUID>>([])
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            let deadline = ContinuousClock.now + .seconds(10)
            for library in libraries {
                while await coordinator?.hasPendingWork(for: library.id) != true {
                    guard ContinuousClock.now < deadline else {
                        return XCTFail("The monitor never queued a sync for \(library.displayName) during recovery")
                    }
                    await Task.yield()
                }
                queuedDuringRecovery.withLock { _ = $0.insert(library.id) }
            }
        })

        var observedBusyStates: [Bool] = []
        var observedBanners: [(String, Bool)] = []
        session.onRebuildingStateChange = { observedBusyStates.append($0) }
        session.onBanner = { message, isWarning in observedBanners.append((message, isWarning)) }

        var syncTasks: [Task<Void, Never>] = []
        let stream = await monitor.events()
        let streamEnded = expectation(description: "The monitor's event stream ended")
        let eventLoopTask = Task { @MainActor in
            defer { streamEnded.fulfill() }
            for await event in stream {
                guard !Task.isCancelled else { break }
                guard let library = libraries.first(where: { $0.id == event.snapshot?.libraryID }) else { continue }
                syncTasks.append(session.enqueueSync(
                    for: library,
                    reconciliation: event.reconciliation,
                    forceFullSync: true,
                    isLibraryPresent: { true },
                    onSynced: {},
                    onCorruption: {}
                ))
            }
        }
        defer { eventLoopTask.cancel() }

        var postRebuildRefreshTask: Task<Void, Never>?

        // Mirror `AppStore.restoreOnLaunch()`: open/recover triggers rebuildSearchIndex() RIGHT BEFORE
        // `changeMonitor.startMonitoringLibraries(...)` starts enqueuing syncs concurrently!
        let recoveryRebuildTask = await session.restoreIndexOnLaunch(
            libraries: libraries,
            hasActiveDocument: { true },
            hasSearchQuery: { false },
            onSettledRefresh: {
                postRebuildRefreshTask = session.refreshBacklinks(
                    for: targetDocID,
                    libraries: libraries,
                    offlineLibraryIDs: [],
                    currentDocumentProvider: { targetDocID }
                )
            }
        )

        XCTAssertNotNil(recoveryRebuildTask, "Corrupt search.sqlite on launch must trigger recovery rebuild.")
        XCTAssertTrue(session.isRebuildingSearchIndex)

        let scans = await monitor.startMonitoringLibraries(libraries, baselines: [:])
        for library in libraries { XCTAssertNoThrow(try XCTUnwrap(scans[library.id]).get()) }

        await recoveryRebuildTask?.value
        XCTAssertEqual(queuedDuringRecovery.withLock { $0 }, Set(libraries.map(\.id)))
        await monitor.shutdown()
        await fulfillment(of: [streamEnded], timeout: 10)
        // Cancelling lets the join finish even if shutdown left the stream open.
        eventLoopTask.cancel()
        await eventLoopTask.value
        for task in syncTasks {
            await task.value
        }
        await postRebuildRefreshTask?.value

        XCTAssertFalse(session.isRebuildingSearchIndex, "isRebuildingSearchIndex must reset to false after launch corruption recovery.")
        XCTAssertEqual(session.activeRebuildRequests, 0)
        let pendingAfterLaunchRecovery = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfterLaunchRecovery)
        XCTAssertEqual(session.searchState, .idle)
        XCTAssertEqual(observedBusyStates, [true, false])
        XCTAssertEqual(observedBanners.count, 1)
        XCTAssertEqual(observedBanners.first?.1, false)

        if case .loaded(let rows) = session.backlinksState {
            XCTAssertEqual(rows.map(\.sourceRelativePath), ["hub.md"])
        } else {
            XCTFail("Expected .loaded backlinks after launch recovery, got: \(session.backlinksState)")
        }

        let alphaSearch = session.executeSearch(
            query: "launchrecoveryalpha",
            scope: .allLibraries,
            libraries: libraries,
            offlineLibraryIDs: [],
            modifiedDatesByDocumentID: [:]
        )
        await alphaSearch?.value
        XCTAssertEqual(session.searchState.results.map(\.documentID), [targetDocID])

        let betaSearch = session.executeSearch(
            query: "launchrecoverybeta",
            scope: .allLibraries,
            libraries: libraries,
            offlineLibraryIDs: [],
            modifiedDatesByDocumentID: [:]
        )
        await betaSearch?.value
        XCTAssertEqual(
            session.searchState.results.map(\.documentID),
            [DocumentID(libraryID: betaLib.id, relativePath: "notes.md")]
        )
    }

    // MARK: - 8. UI Busy State Converges Across Overlapping Rebuilds & Rebuild Failures

    @MainActor
    func testUIBusyStateConvergesForOverlappingRebuildsAndRebuildFailure() async throws {
        let workspace = try makeTempDirectory(prefix: "UIBusyStateConvergence")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)

        _ = try writeUTF8("# Hub\n\nLinks to [Target](target.md).\n", to: "hub.md", in: libRoot)
        _ = try writeUTF8("# Target\n\nContains busyconvergetoken.\n", to: "target.md", in: libRoot)

        let library = LibraryRecord(displayName: "BusyLib", rootPath: libRoot.path)
        let targetID = DocumentID(libraryID: library.id, relativePath: "target.md")
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)
        let session = SearchSessionController(coordinator: coordinator)

        let (enteredStart, releaseStart) = await Self.pauseFirstRebuild(on: coordinator)

        var banners: [(String, Bool)] = []
        session.onBanner = { message, isWarning in banners.append((message, isWarning)) }

        var settledSearchTask: Task<Void, Never>?
        var settledBacklinksTask: Task<Void, Never>?

        let settledRefresh: @MainActor () -> Void = {
            settledSearchTask = session.executeSearch(
                query: "busyconvergetoken",
                scope: .allLibraries,
                libraries: [library],
                offlineLibraryIDs: [],
                modifiedDatesByDocumentID: [:]
            )
            settledBacklinksTask = session.refreshBacklinks(
                for: targetID,
                libraries: [library],
                offlineLibraryIDs: [],
                currentDocumentProvider: { targetID }
            )
        }

        let rebuildTask1 = session.rebuildSearchIndex(
            libraries: [library],
            hasActiveDocument: { true },
            hasSearchQuery: { true },
            onSettledRefresh: settledRefresh
        )
        guard await enteredStart.wait() else {
            releaseStart.signal()
            rebuildTask1.cancel()
            return XCTFail("The primary rebuild never reached its start hook")
        }

        let rebuildTask2 = session.rebuildSearchIndex(
            libraries: [library],
            hasActiveDocument: { true },
            hasSearchQuery: { true },
            onSettledRefresh: settledRefresh
        )
        XCTAssertTrue(session.isRebuildingSearchIndex)
        XCTAssertEqual(session.activeRebuildRequests, 2)
        XCTAssertEqual(session.backlinksState, .loading)

        releaseStart.signal()
        await rebuildTask1.value
        await rebuildTask2.value
        await settledSearchTask?.value
        await settledBacklinksTask?.value

        XCTAssertFalse(session.isRebuildingSearchIndex)
        XCTAssertEqual(session.activeRebuildRequests, 0)
        XCTAssertEqual(banners.count, 1, "Overlapping coalesced rebuilds should surface one completion banner.")
        XCTAssertEqual(banners.first?.1, false)
        XCTAssertEqual(session.searchState.results.map(\.documentID), [targetID])
        if case .loaded(let rows) = session.backlinksState {
            XCTAssertEqual(rows.map(\.sourceRelativePath), ["hub.md"])
        } else {
            XCTFail("Expected .loaded backlinks after overlapping rebuilds, got: \(session.backlinksState)")
        }

        // Failure case: rebuild failure must clear busy state AND move backlinks out of .loading!
        let badDBDir = workspace.appendingPathComponent("BadDBDir", isDirectory: true)
        try FileManager.default.createDirectory(at: badDBDir, withIntermediateDirectories: true)
        let failingSession = SearchSessionController(
            coordinator: SearchIndexCoordinator(databaseURL: badDBDir)
        )
        var failureBanners: [(String, Bool)] = []
        failingSession.onBanner = { message, isWarning in failureBanners.append((message, isWarning)) }

        let failedTask = failingSession.rebuildSearchIndex(
            libraries: [library],
            hasActiveDocument: { true },
            hasSearchQuery: { false },
            onSettledRefresh: { XCTFail("A failed rebuild has nothing new to refresh") }
        )
        await failedTask.value

        XCTAssertFalse(failingSession.isRebuildingSearchIndex)
        XCTAssertEqual(failingSession.activeRebuildRequests, 0)
        if case .error = failingSession.searchState {
            // Expected.
        } else {
            XCTFail("Expected .error searchState after rebuild failure, got: \(failingSession.searchState)")
        }
        if case .unavailable = failingSession.backlinksState {
            // Expected (never stuck on .loading!).
        } else {
            XCTFail("Expected .unavailable backlinksState after rebuild failure, got: \(failingSession.backlinksState)")
        }
        XCTAssertEqual(failureBanners.count, 1)
        XCTAssertEqual(failureBanners.first?.1, true)
    }

    // MARK: - 9. Late Sync & Late Coalesced Rebuild During Final Summary Refresh Await

    func testLateSyncDuringSummaryRefreshDrainsWithoutRepeatingTheRebuildAndConverges() async throws {
        let workspace = try makeTempDirectory(prefix: "SummaryRefreshLateSync")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)
        try FileManager.default.createDirectory(
            at: libRoot.appendingPathComponent("docs", isDirectory: true),
            withIntermediateDirectories: true
        )

        _ = try writeUTF8("# Hub\n\nLinks to [Summary Target](docs/summary-target.md).\n", to: "Hub.md", in: libRoot)
        let library = LibraryRecord(displayName: "SummarySyncLib", rootPath: libRoot.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        let rebuildPassCount = Mutex(0)
        let injectedPostScan = Mutex(false)
        let injectedDuringSummary = Mutex(false)
        let sawPendingDuringSummary = Mutex(false)

        let midDocID = DocumentID(libraryID: library.id, relativePath: "mid-scan.md")
        let lateDocID = DocumentID(libraryID: library.id, relativePath: "late-summary.md")
        let lateTargetID = DocumentID(libraryID: library.id, relativePath: "docs/summary-target.md")

        await coordinator.setHooks(
            onRebuildDidStart: {
                rebuildPassCount.withLock { $0 += 1 }
            },
            onRebuildDidScanDisk: { [weak coordinator] in
                guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
                guard injectedPostScan.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
                do {
                    try Data("# Mid Scan\n\nTriggers phase-2 drain.\n".utf8).write(
                        to: libRoot.appendingPathComponent("mid-scan.md"),
                        options: .atomic
                    )
                    try await coordinator.enqueueSync(
                        for: library,
                        reconciliation: LibraryReconciliation(libraryID: library.id, added: [midDocID]),
                        forceFullSync: false
                    )
                } catch { XCTFail("Could not queue the edit after the scan: \(error)") }
            },
            onRebuildDidRefreshSummary: { [weak coordinator] in
                guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
                guard injectedDuringSummary.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
                do {
                    try Data("# Late Summary\n\nContains latesummarysynctoken marker.\n".utf8).write(
                        to: libRoot.appendingPathComponent("late-summary.md"),
                        options: .atomic
                    )
                    try Data("# Summary Target\n\nBacklink target added during summary refresh.\n".utf8).write(
                        to: libRoot.appendingPathComponent("docs/summary-target.md"),
                        options: .atomic
                    )
                    try await coordinator.enqueueSync(
                        for: library,
                        reconciliation: LibraryReconciliation(libraryID: library.id, added: [lateDocID, lateTargetID]),
                        forceFullSync: false
                    )
                } catch { XCTFail("Could not queue the edit during the summary: \(error)") }
                let pending = await coordinator.hasPendingWork(for: library.id)
                sawPendingDuringSummary.withLock { $0 = pending }
            }
        )

        let summary = try await coordinator.rebuild(libraries: [library])

        XCTAssertTrue(sawPendingDuringSummary.withLock { $0 }, "Late sync should have queued during summary refresh suspension.")
        XCTAssertEqual(rebuildPassCount.withLock { $0 }, 1, "A late sync during summary refresh must not repeat the whole-index rebuild.")
        let pendingAfter = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfter, "Coordinator must drain late syncs arriving during summary refresh before returning.")
        XCTAssertEqual(summary.totalIndexedDocuments, 4)

        let lateHits = try await coordinator.searchWithSnippets("latesummarysynctoken", in: [library])
        XCTAssertEqual(lateHits.map(\.result.documentID), [lateDocID])

        let backlinks = try await coordinator.backlinks(
            libraryID: library.id,
            relativePath: "docs/summary-target.md",
            in: [library]
        )
        XCTAssertEqual(backlinks.map(\.relativePath), ["Hub.md"])
    }

    func testRemovalDuringSummaryRefreshRecountsTheIndex() async throws {
        try await checkRemovalDuringRefresh(.remove)
    }

    func testPruneDuringRefreshIncludesWorkerThatClaimedItsSyncBeforeRebuild() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let a = LibraryRecord(displayName: "A", rootPath: root.appendingPathComponent("A").path)
        let b = LibraryRecord(displayName: "B", rootPath: root.appendingPathComponent("B").path)
        try writeUTF8("Keep", to: "Keep.md", in: a.rootURL)
        try writeUTF8("Remove", to: "Remove.md", in: b.rootURL)
        let coordinator = SearchIndexCoordinator(databaseURL: root.appendingPathComponent("search.sqlite"))
        let claimed = expectation(description: "B has left the pending queue")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        await coordinator.beforeNextDrainSyncForTesting {
            claimed.fulfill()
            for await _ in release.stream {}
        }
        let worker = Task { try await coordinator.enqueueSync(for: b, reconciliation: nil, forceFullSync: true) }
        await fulfillment(of: [claimed], timeout: 10)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            // The rebuild got the index first. B now commits and leaves the active
            // worker set before A's queued sync triggers the summary refresh.
            release.continuation.finish()
            do {
                try await worker.value
                try await coordinator.enqueueSync(for: a, reconciliation: nil, forceFullSync: true)
            } catch { XCTFail(String(describing: error)) }
        }, onRebuildDidRefreshSummary: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            do {
                let index = try await coordinator.openIndex().index
                let before = try await index.documentCount()
                XCTAssertEqual(before, 2)
                try await coordinator.pruneLibraries(keeping: [a.id])
            } catch { XCTFail(String(describing: error)) }
        })
        let summary = try await coordinator.rebuild(libraries: [a])
        let index = try await coordinator.openIndex().index
        let count = try await index.documentCount()
        XCTAssertEqual(count, 1)
        XCTAssertEqual(summary.totalIndexedDocuments, count)
        XCTAssertEqual(summary.librarySummaries.map(\.libraryID), [a.id])
    }

    func testPruneDuringSummaryRefreshDropsFinishedLibraries() async throws {
        try await checkRemovalDuringRefresh(.prune)
    }

    func testCancellationDuringRemovalDoesNotPublishARebuildSummary() async throws {
        try await checkRemovalDuringRefresh(.cancelAfterRemoval)
    }

    private enum Cleanup: Sendable { case remove, prune, cancelAfterRemoval }

    private func checkRemovalDuringRefresh(_ cleanup: Cleanup) async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        _ = try writeUTF8("Hub", to: "Hub.md", in: folder)
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        let coordinator = SearchIndexCoordinator(databaseURL: root.appendingPathComponent("search.sqlite"))
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            do {
                try Data("Added".utf8).write(to: folder.appendingPathComponent("Added.md"))
                try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true)
            } catch { XCTFail(String(describing: error)) }
        }, onRebuildDidRefreshSummary: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            do {
                let index = try await coordinator.openIndex().index
                // Model a count that overtakes the database delete.
                let before = try await index.documentCount()
                XCTAssertEqual(before, 2)
                let excluding = try await SearchIndexCoordinator.rebuildCount(on: index, excluding: [library.id])
                XCTAssertEqual(excluding, 0)
                if cleanup == .prune { try await coordinator.pruneLibraries(keeping: []) }
                else { try await coordinator.removeLibrary(library.id) }
                if cleanup == .cancelAfterRemoval { withUnsafeCurrentTask { $0?.cancel() } }
            } catch { XCTFail(String(describing: error)) }
        })
        let request = Task { try await coordinator.rebuild(libraries: [library]) }
        do {
            let summary = try await request.value
            XCTAssertNotEqual(cleanup, .cancelAfterRemoval)
            XCTAssertTrue(summary.librarySummaries.isEmpty)
            XCTAssertEqual(summary.totalIndexedDocuments, 0)
        } catch is CancellationError where cleanup == .cancelAfterRemoval {}
        let pending = await coordinator.hasPendingWork()
        XCTAssertFalse(pending)
        let index = try await coordinator.openIndex().index
        let count = try await index.documentCount()
        XCTAssertEqual(count, 0)
    }

    func testLateCoalescedRebuildDuringSummaryRefreshRunsFollowUpPassWithoutDroppingRequest() async throws {
        try await checkLateRebuild(during: .refresh)
    }

    func testCorruptReopenedDrainRetriesQueuedLibraryOutsideRebuild() async throws {
        try await checkReopenedDrain(corruptOnOpen: false)
    }

    func testOpenTimeDrainRecoveryRefillsRebuiltAndQueuedLibraries() async throws {
        try await checkReopenedDrain(corruptOnOpen: true)
    }

    private func checkReopenedDrain(corruptOnOpen: Bool) async throws {
        let root = try makeAutoCleaningTempDirectory()
        let a = LibraryRecord(displayName: "A", rootPath: root.appendingPathComponent("A").path)
        let b = LibraryRecord(displayName: "B", rootPath: root.appendingPathComponent("B").path)
        try writeUTF8("First", to: "A.md", in: a.rootURL)
        try writeUTF8("Second", to: "B.md", in: b.rootURL)
        let url = root.appendingPathComponent("search.sqlite")
        let coordinator = SearchIndexCoordinator(databaseURL: url)
        let completed = expectation(description: "Queued B committed after recovery")
        let scans = Mutex(0)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            guard scans.withLock({ $0 += 1; return $0 }) == 1 else { return }
            do {
                await coordinator.invalidateOpenIndexForTesting()
                if corruptOnOpen {
                    try Data("invalid SQLite".utf8).write(to: url, options: .atomic)
                } else {
                    await coordinator.beforeNextDrainSyncForTesting { throw SearchDatabaseError.recoveryRequired }
                }
                try await coordinator.enqueueSync(for: b, reconciliation: nil, forceFullSync: true) { _ in completed.fulfill() }
            } catch { XCTFail(String(describing: error)) }
        })
        let summary = try await coordinator.rebuild(libraries: [a])
        XCTAssertEqual(scans.withLock { $0 }, 2)
        XCTAssertEqual(summary.totalIndexedDocuments, 2)
        let ids = try await coordinator.openIndex().index.indexedLibraryIDs()
        XCTAssertEqual(ids, [a.id, b.id])
        let gated = await coordinator.awaitsRecoveryRebuild
        XCTAssertFalse(gated)
        await fulfillment(of: [completed], timeout: 5)
    }

    func testRepeatedDrainCorruptionLeavesRecoveryGatedWithoutBackgroundRetry() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.appendingPathComponent("Notes").path)
        try writeUTF8("Note", to: "Note.md", in: library.rootURL)
        let coordinator = SearchIndexCoordinator(databaseURL: root.appendingPathComponent("search.sqlite"))
        let attempts = Mutex(0)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            await coordinator.beforeNextDrainSyncForTesting {
                if attempts.withLock({ $0 += 1; return $0 }) <= 2 { throw SearchDatabaseError.recoveryRequired }
            }
            do {
                try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true)
            } catch { XCTFail(String(describing: error)) }
        })
        do {
            _ = try await coordinator.rebuild(libraries: [library])
            XCTFail("The second corrupt drain must fail")
        } catch let error as SearchDatabaseError {
            XCTAssertEqual(error, .recoveryRequired)
        }
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        let gated = await coordinator.awaitsRecoveryRebuild
        let pending = await coordinator.hasPendingWork()
        XCTAssertTrue(gated)
        XCTAssertFalse(pending)
    }

    func testRebuildQueuedDuringCorruptDrainSuppliesTheRecoveryLibraries() async throws {
        try await checkLateRebuild(during: .drain)
    }

    func testRebuildQueuedDuringCorruptSummaryCountSuppliesTheRecoveryLibraries() async throws {
        try await checkLateRebuild(during: .count)
    }

    private enum RebuildStage: Sendable { case drain, count, refresh }

    private func checkLateRebuild(during stage: RebuildStage) async throws {
        let workspace = try makeTempDirectory(prefix: "SummaryRefreshLateRebuild")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("A", isDirectory: true)
        let rootB = workspace.appendingPathComponent("B", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)

        _ = try writeUTF8("# Doc A\n\nAlpha latesummaryrebuildtoken.\n", to: "a.md", in: rootA)
        _ = try writeUTF8("# Doc B\n\nBeta latesummaryrebuildtoken.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "A", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "B", rootPath: rootB.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        let rebuildPassCount = Mutex(0)
        let injectedPostScan = Mutex(false)
        let secondaryTaskBox = Mutex<Task<SearchRebuildSummary, Error>?>(nil)
        let queueRebuild: @Sendable () async -> Void = { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            let secondary = Task { try await coordinator.rebuild(libraries: [libA, libB]) }
            secondaryTaskBox.withLock { $0 = secondary }
            await Self.waitForQueuedRebuild(on: coordinator)
        }
        let fail: @Sendable () async throws -> Void = {
            await queueRebuild()
            throw SearchDatabaseError.recoveryRequired
        }
        switch stage {
        case .drain: await coordinator.beforeNextDrainSyncForTesting(fail)
        case .count: await coordinator.beforeNextSummaryCountForTesting(fail)
        case .refresh: break
        }

        let midDocID = DocumentID(libraryID: libA.id, relativePath: "mid-a.md")

        await coordinator.setHooks(
            onRebuildDidStart: {
                rebuildPassCount.withLock { $0 += 1 }
            },
            onRebuildDidScanDisk: { [weak coordinator] in
                guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
                guard injectedPostScan.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
                do {
                    try Data("# Mid A\n\nTriggers phase-2 summary refresh.\n".utf8).write(
                        to: rootA.appendingPathComponent("mid-a.md"),
                        options: .atomic
                    )
                    try await coordinator.enqueueSync(
                        for: libA,
                        reconciliation: LibraryReconciliation(libraryID: libA.id, added: [midDocID]),
                        forceFullSync: false
                    )
                } catch { XCTFail("Could not queue the edit after the scan: \(error)") }
            },
            onRebuildDidRefreshSummary: {
                if stage == .refresh, secondaryTaskBox.withLock({ $0 == nil }) { await queueRebuild() }
            }
        )

        let summary1 = try await coordinator.rebuild(libraries: [libA])
        let secondaryTask = try XCTUnwrap(secondaryTaskBox.withLock { $0 })
        let summary2 = try await secondaryTask.value

        XCTAssertEqual(rebuildPassCount.withLock { $0 }, 2, "Coalesced rebuild arriving during summary refresh must execute a follow-up rebuild pass.")
        XCTAssertEqual(summary1, summary2)
        XCTAssertEqual(summary2.totalIndexedDocuments, 3)
        XCTAssertEqual(Set(summary2.librarySummaries.map(\.libraryID)), [libA.id, libB.id])

        let pendingAfter = await coordinator.hasPendingWork()
        XCTAssertFalse(pendingAfter)

        let hits = try await coordinator.searchWithSnippets("latesummaryrebuildtoken", in: [libA, libB])
        XCTAssertEqual(Set(hits.map(\.result.libraryID)), [libA.id, libB.id])
    }

    // MARK: - 10. Queued Search Sync After RemoveLibrary Respects Tombstone

    @MainActor
    func testLateEnqueueSyncAfterRemoveLibraryRespectsTombstoneAndWritesNoRows() async throws {
        let workspace = try makeTempDirectory(prefix: "SearchTombstoneLateSync")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Beta", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite", isDirectory: false)

        _ = try writeUTF8("# Alpha\n\nSurvivor tombstonesurvivortoken content.\n", to: "alpha.md", in: rootA)
        _ = try writeUTF8("# Beta Hub\n\nRemoved tombstonedbetatoken linking to [Target](target.md).\n", to: "hub.md", in: rootB)
        _ = try writeUTF8("# Beta Target\n\nTarget content.\n", to: "target.md", in: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)
        let betaHubID = DocumentID(libraryID: libB.id, relativePath: "hub.md")

        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)
        let session = SearchSessionController(coordinator: coordinator)

        try await coordinator.enqueueSync(for: libA, reconciliation: nil, forceFullSync: true)
        try await coordinator.enqueueSync(for: libB, reconciliation: nil, forceFullSync: true)

        let initialCount = try await SearchIndex(databaseURL: dbURL).documentCount()
        XCTAssertEqual(initialCount, 3)

        // Remove libB -> records tombstone and removes libB rows from search.sqlite.
        try await coordinator.removeLibrary(libB.id)

        // Check storage after each call. The rebuild below would erase rows written here.
        func assertNoBetaRows(line: UInt = #line) async throws {
            let count = try await SearchIndex(databaseURL: dbURL).documentCount(for: libB.id)
            XCTAssertEqual(count, 0, line: line)
        }
        try await assertNoBetaRows()

        // Late full and incremental enqueueSync calls directly on coordinator must be dropped.
        try await coordinator.enqueueSync(for: libB, reconciliation: nil, forceFullSync: true)
        try await assertNoBetaRows()
        try await coordinator.enqueueSync(
            for: libB,
            reconciliation: LibraryReconciliation(libraryID: libB.id, added: [betaHubID]),
            forceFullSync: false
        )
        try await assertNoBetaRows()

        // Simulate an already-started SearchSessionController.enqueueSync that passed `isLibraryPresent()`
        // right before removal and hops onto SearchIndexCoordinator after `removeLibrary(libB.id)`.
        var isLibBPresentCalls = 0
        var onSyncedCalled = false
        let lateSessionSync = session.enqueueSync(
            for: libB,
            reconciliation: nil,
            forceFullSync: true,
            isLibraryPresent: {
                isLibBPresentCalls += 1
                // True before hopping onto coordinator, false when returning to MainActor after removal.
                return isLibBPresentCalls == 1
            },
            onSynced: {
                onSyncedCalled = true
            },
            onCorruption: {}
        )
        await lateSessionSync.value

        XCTAssertEqual(isLibBPresentCalls, 2)
        XCTAssertFalse(onSyncedCalled)
        try await assertNoBetaRows()

        // Also verify a late enqueueSync arriving during an active rebuild after removal stays tombstoned.
        let injectedAfterRemoval = Mutex(false)
        await coordinator.setHooks(onRebuildDidScanDisk: { [weak coordinator] in
            guard let coordinator else { return XCTFail("Coordinator released during rebuild") }
            guard injectedAfterRemoval.withLock({ guard !$0 else { return false }; $0 = true; return true }) else { return }
            do {
                try await coordinator.enqueueSync(for: libB, reconciliation: nil, forceFullSync: true)
            } catch { XCTFail("A late sync of a removed library should be ignored: \(error)") }
            let queued = await coordinator.hasPendingWork(for: libB.id)
            XCTAssertFalse(queued, "A removed library must not queue work behind a rebuild.")
        })
        let summary = try await coordinator.rebuild(libraries: [libA])
        XCTAssertTrue(injectedAfterRemoval.withLock { $0 })
        XCTAssertEqual(summary.totalIndexedDocuments, 1)

        let pendingAll = await coordinator.hasPendingWork()
        let pendingB = await coordinator.hasPendingWork(for: libB.id)
        XCTAssertFalse(pendingAll)
        XCTAssertFalse(pendingB)

        let removedHits = try await coordinator.searchWithSnippets("tombstonedbetatoken", in: [libA, libB])
        XCTAssertTrue(removedHits.isEmpty, "Removed library must never be re-indexed by late enqueueSync.")
        let removedBacklinks = try await coordinator.backlinks(
            libraryID: libB.id,
            relativePath: "target.md",
            in: [libA, libB]
        )
        XCTAssertTrue(removedBacklinks.isEmpty)

        _ = try writeUTF8("# Alpha\n\nUpdated alphasyncafterremovaltoken content.\n", to: "alpha.md", in: rootA)
        try await coordinator.enqueueSync(
            for: libA,
            reconciliation: LibraryReconciliation(
                libraryID: libA.id,
                modified: [DocumentID(libraryID: libA.id, relativePath: "alpha.md")]
            ),
            forceFullSync: false
        )
        let updatedAlphaHits = try await coordinator.searchWithSnippets("alphasyncafterremovaltoken", in: [libA])
        XCTAssertEqual(updatedAlphaHits.map(\.result.libraryID), [libA.id])

        let finalSQLiteCount = try await SearchIndex(databaseURL: dbURL).documentCount()
        XCTAssertEqual(finalSQLiteCount, 1, "search.sqlite must contain only surviving library rows.")
    }
}
