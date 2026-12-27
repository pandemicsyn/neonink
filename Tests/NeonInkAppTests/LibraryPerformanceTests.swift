import Foundation
@testable import NeonInk
@testable import NeonInkCore
import Synchronization
import XCTest

/// Opt in separately from WorkspacePerformanceTests. All timings are elapsed wall time.
@MainActor
final class LibraryPerformanceTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let libraries: [LibraryRecord]
        let notes: Int
        let samples: Int

        var library: LibraryRecord { libraries[0] }

        func id(_ number: Int) -> DocumentID {
            DocumentID(libraryID: library.id, relativePath: Self.path(number))
        }

        static func path(_ number: Int) -> String {
            "Area \(number % 40)/Note \(number).md"
        }

        static func source(_ number: Int, version: Int = 0) -> String {
            // Two negative controls test the intersection of text and tag predicates.
            let tag = number == 1 ? "home" : "work/team\(number % 8)"
            let title = number == 2 ? "Agenda" : "Report"
            let extra = number < 100 && [4, 5].contains(number % 10) ? String(repeating: "Details. ", count: 40) : ""
            return "# \(title) \(number)\n\n#\(tag)\n\nField notes for revision\(version). \(extra)\n"
        }

        func edit(_ count: Int, version: Int) throws -> [DocumentID: String] {
            var revisions: [DocumentID: String] = [:]
            for number in 0..<count {
                let data = Data(Self.source(number, version: version).utf8)
                let doc = id(number)
                try data.write(to: library.rootURL.appendingPathComponent(doc.relativePath), options: .atomic)
                revisions[doc] = DocumentRevisionHasher.sha256Hex(data: data)
            }
            return revisions
        }

        func register(_ profile: String, current: DocumentID? = nil) throws -> URL {
            let file = root.appendingPathComponent("\(profile)/state.json")
            try PersistenceStore(fileURL: file).save(AppStateSnapshot(
                libraries: libraries, selectedSidebar: .library(library.id), currentDocument: current, welcomeCompleted: true
            ))
            return file
        }
    }

    private func fixture() throws -> Fixture {
        let environment = ProcessInfo.processInfo.environment
        guard let value = environment["NEONINK_LIBRARY_BENCH_NOTES"] else {
            throw XCTSkip("Set NEONINK_LIBRARY_BENCH_NOTES to run library benchmarks.")
        }
        let notes = try XCTUnwrap(Int(value).flatMap { (120...50000).contains($0) ? $0 : nil }, "Use 120 to 50000 notes per library.")
        let libraries = try XCTUnwrap(Int(environment["NEONINK_LIBRARY_BENCH_LIBRARIES"] ?? "1")
            .flatMap { (1...10).contains($0) && $0 * notes <= 50000 ? $0 : nil }, "Use 1 to 10 libraries and at most 50000 notes total.")
        let samples = try XCTUnwrap(Int(environment["NEONINK_LIBRARY_BENCH_SAMPLES"] ?? "5")
            .flatMap { (1...9).contains($0) ? $0 : nil }, "Use 1 to 9 samples.")
        let root = try makeTempDirectory(prefix: "LibraryBenchmark").resolvingSymlinksInPath()
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        print("Library benchmark notesPerLibrary=\(notes) libraries=\(libraries) samples=\(samples) warmups=1")
        let records = try (0..<libraries).map { index in
            let folder = root.appendingPathComponent("Library \(index)")
            for group in 0..<40 {
                try FileManager.default.createDirectory(at: folder.appendingPathComponent("Area \(group)"), withIntermediateDirectories: true)
            }
            for number in 0..<notes {
                try Data(Fixture.source(number).utf8).write(to: folder.appendingPathComponent(Fixture.path(number)))
            }
            return LibraryRecord(displayName: "Notes \(index)", rootPath: folder.path, rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: folder)))
        }
        return Fixture(root: root, libraries: records, notes: notes, samples: samples)
    }

    private var samples: [String: [Double]] = [:]

    private func record(_ sample: Int, _ name: String, _ values: [String: Double]) {
        guard sample > 0 else { return }
        for (key, value) in values {
            samples["\(name).\(key)", default: []].append(value)
        }
    }

    private func report() {
        for (key, values) in samples.sorted(by: { $0.key < $1.key }) {
            let sorted = values.sorted()
            let median = (sorted[(values.count - 1) / 2] + sorted[values.count / 2]) / 2
            print("Library \(key) median=\(median) min=\(sorted[0]) max=\(sorted[sorted.count - 1]) samples=\(values)")
        }
    }

    private func ms(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant = .now) -> Double {
        let elapsed = start.duration(to: end).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }

    private func prepare(_ fixture: Fixture, monitor: LibraryChangeMonitor, policy: ReviewRetentionPolicy = .default) async throws -> AppStore {
        let persistence = PersistenceStore(fileURL: try fixture.register("Profile"))
        let review = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL, retentionPolicy: policy)
        let store = AppStore(persistence: persistence, changeMonitor: monitor, reviewInboxStore: review, autoLaunchRestore: false, currentAppVersion: nil)
        addTeardownBlock { @MainActor in
            await store.lastSearchSyncTask?.value
            store.saveImmediately()
            store.shutdownMonitoring()
            await monitor.shutdown()
        }
        // No AppStore event loop here. Each result goes through publication exactly once.
        for library in fixture.libraries {
            let initial = try await monitor.startMonitoring(library).get()
            await store.applySuccessfulSnapshot(initial.snapshot, reconciliation: nil, isInitialBaseline: true)
            await store.lastSearchSyncTask?.value
            try await checkCatalog(store, library: library, count: fixture.notes)
        }
        store.saveImmediately()
        return store
    }

    private func checkCatalog(_ store: AppStore, library: LibraryRecord, count: Int) async throws {
        let snapshot = try XCTUnwrap(store.latestSnapshotsByLibrary[library.id])
        let current = await store.searchCoordinator.currentIndex()
        let indexed = try await XCTUnwrap(current).indexedRevisions(for: library.id)
        XCTAssertEqual(snapshot.documents.count, count)
        XCTAssertEqual(indexed.count, count)
        XCTAssertTrue(snapshot.documents.values.allSatisfy { indexed[$0.id.relativePath] == $0.revision }, "Stale index in \(library.displayName)")
        XCTAssertTrue(store.documentsByLibrary[library.id] == snapshot.sortedItems, "Stale catalog in \(library.displayName)")
        XCTAssertNil(store.reviewStoreErrorMessage)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
    }

    func testEditBatches() async throws {
        let fixture = try fixture()
        struct Counts {
            var visits = 0
            var hashes = 0
            var indexReads = 0
            var indexHashes = 0
            var metadataRows = 0
            var indexCompleted: ContinuousClock.Instant?
        }
        let work = Mutex(Counts())
        let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { _ in work.withLock { $0.visits += 1 } },
                                             beforeHashForTesting: { _ in work.withLock { $0.hashes += 1 } })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let store = try await prepare(fixture, monitor: monitor)
        let current = await store.searchCoordinator.currentIndex()
        let index = try XCTUnwrap(current)
        let review = try XCTUnwrap(store.reviewInboxStore)
        await store.searchCoordinator.setHooks(onLibrarySyncCompleted: { [id = fixture.library.id] libraryID in
            if libraryID == id { work.withLock { $0.indexCompleted = .now } }
        })
        await index.observeSyncMetadataForTesting { rows in
            work.withLock { $0.metadataRows += rows }
        }
        await index.observeSyncForTesting { activity in
            switch activity {
            case .read: work.withLock { $0.indexReads += 1 }
            case .hash: work.withLock { $0.indexHashes += 1 }
            }
        }

        for sample in 0...fixture.samples {
            for count in [1, 2, 20, 21, 100] {
                let revisions = try fixture.edit(count, version: sample * 1000 + count)
                let paths = Set(revisions.keys.map(\.relativePath))
                work.withLock { $0 = Counts() }
                let start = ContinuousClock.now
                let result = try await monitor.reconcileEditorSave(libraryID: fixture.library.id, dirtyRelativePaths: paths).get()
                let scanned = ContinuousClock.now
                await store.applySuccessfulSnapshot(result.snapshot, reconciliation: result.reconciliation, isInitialBaseline: false)
                let published = ContinuousClock.now
                await store.lastSearchSyncTask?.value
                let indexed = ContinuousClock.now
                store.saveImmediately()
                let flushed = ContinuousClock.now
                let counts = work.withLock { $0 }
                let inbox = await review.persistenceWork
                let completed = try XCTUnwrap(counts.indexCompleted, "The edit never completed an index sync.")
                record(sample, "edit.\(count)", [
                    "scanMs": ms(start, scanned), "publishMs": ms(scanned, published),
                    "indexCompleteFromPublishStartMs": ms(scanned, completed),
                    "indexWaitMs": ms(published, indexed), "flushMs": ms(indexed, flushed), "scanThroughFlushMs": ms(start, flushed),
                    "visits": Double(counts.visits), "hashes": Double(counts.hashes),
                    "inboxRowsVisited": Double(inbox.documentsVisited), "inboxRowsWritten": Double(inbox.documentsWritten),
                    "indexRowsVisited": Double(counts.metadataRows),
                    "indexReadCallbacks": Double(counts.indexReads), "indexHashCallbacks": Double(counts.indexHashes)
                ])

                XCTAssertEqual(result.reconciliation, LibraryReconciliation(libraryID: fixture.library.id, modified: Array(revisions.keys)))
                XCTAssertGreaterThanOrEqual(counts.visits, count)
                XCTAssertGreaterThanOrEqual(counts.hashes, count)
                XCTAssertTrue(store.latestSnapshotsByLibrary[fixture.library.id]?.documents == result.snapshot.documents)
                for (id, revision) in revisions {
                    XCTAssertEqual(result.snapshot.documents[id]?.revision, revision)
                    let state = await review.documentState(for: id)
                    XCTAssertEqual(state?.currentRevision, revision)
                }
                try await checkCatalog(store, library: fixture.library, count: fixture.notes)
            }
        }
        let full = try await LibrarySnapshotScanner().scanSnapshot(for: fixture.library).get()
        XCTAssertTrue(full.documents == store.latestSnapshotsByLibrary[fixture.library.id]?.documents)
        report()
    }

    func testCollections() async throws {
        let fixture = try fixture()
        let store = try await prepare(fixture, monitor: LibraryChangeMonitor(eventSource: nil))
        let current = await store.searchCoordinator.currentIndex()
        let index = try XCTUnwrap(current)
        let review = try XCTUnwrap(store.reviewInboxStore)
        let read = fixture.id(0)
        let receipt = try await review.markRead(documentID: read, expectedRevision: sha256(Fixture.source(0)))
        XCTAssertTrue(receipt.isApplied)
        await store.refreshReviewInboxFromStore()
        let all = Set(fixture.libraries.flatMap { library in
            (0..<fixture.notes).map { DocumentID(libraryID: library.id, relativePath: Fixture.path($0)) }
        })
        let excluded = [Fixture.path(1), Fixture.path(2)]
        let expected = all.filter { !excluded.contains($0.relativePath) }
        let expectedUnread = all.subtracting([read])
        let tagged = SavedSearch(name: "Reports", query: "tag:work report")
        let unread = SavedSearch(name: "Unread", query: "", reading: .init(status: .unread))
        let taggedUnread = SavedSearch(name: "Unread reports", query: tagged.query, reading: unread.reading)
        let ranked = try await index.search(tagged.query, in: fixture.libraries, limit: .max)
        XCTAssertTrue(Set(ranked.map(\.documentID)) == expected)
        for sample in 0...fixture.samples {
            // Displace the previous membership. The SQLite pages stay warm.
            _ = try await store.searchCoordinator.collectionMatches("tag:unrelated", in: fixture.libraries)
            let start = ContinuousClock.now
            let matches = try await store.searchCoordinator.collectionMatches(tagged.query, in: fixture.libraries)
            let queried = ContinuousClock.now
            let repeated = try await store.searchCoordinator.collectionMatches(tagged.query, in: fixture.libraries)
            let cached = ContinuousClock.now
            let members = store.members(of: tagged, matches: matches ?? [])
            let filtered = ContinuousClock.now
            let privateIDs = store.members(of: unread, matches: [])
            let privateFiltered = ContinuousClock.now
            let combined = store.members(of: taggedUnread, matches: matches ?? [])
            let done = ContinuousClock.now
            record(sample, "collection", [
                "taggedTextMs": ms(start, queried), "repeatQueryMs": ms(queried, cached), "taggedFilterMs": ms(cached, filtered),
                "unreadMs": ms(filtered, privateFiltered), "taggedUnreadFilterMs": ms(privateFiltered, done),
                "taggedCount": Double(members.count), "unreadCount": Double(privateIDs.count), "taggedUnreadCount": Double(combined.count)
            ])
            XCTAssertTrue(matches == expected && repeated == expected && members == expected)
            XCTAssertTrue(privateIDs == expectedUnread)
            XCTAssertTrue(combined == expected.subtracting([read]))
        }
        report()
    }

    func testReadingAndRetention() async throws {
        let fixture = try fixture()
        // Each pass retains three short notes. Fill the budget before timing evictions.
        let capacity = 3 * (fixture.samples + 1)
        let policy = ReviewRetentionPolicy(maxBytesPerDocument: 256, maxSnapshotCount: capacity)
        let store = try await prepare(fixture, monitor: LibraryChangeMonitor(eventSource: nil), policy: policy)
        let review = try XCTUnwrap(store.reviewInboxStore)
        let snapshot = try XCTUnwrap(store.latestSnapshotsByLibrary[fixture.library.id])

        func mark(_ number: Int, retaining: Bool, at date: Date, sample: Int, name: String) async throws {
            let id = fixture.id(number)
            let revision = try XCTUnwrap(snapshot.documents[id]?.revision)
            let text = retaining ? Fixture.source(number) : nil
            let start = ContinuousClock.now
            let result = try await review.markRead(documentID: id, expectedRevision: revision, sourceText: text, at: date)
            let elapsed = ms(start)
            let work = await review.persistenceWork
            let state = try XCTUnwrap(result.documentState)
            let retained = await review.retainedLastReadSource(for: id)
            XCTAssertEqual(state.lastReadRevision, revision)
            XCTAssertTrue(state.isCurrentRevisionRead)
            XCTAssertFalse(state.isCurrentRevisionReviewed)
            XCTAssertEqual(retained?.text, text)
            record(sample, name, [
                "ms": elapsed, "retainedBytes": Double(retained?.byteCount ?? 0),
                "rowsWritten": Double(work.documentsWritten), "historyAdded": Double(work.historyInserted),
                "retentionCandidates": Double(work.retentionCandidates), "scanSteps": Double(work.fullScanSteps)
            ])
        }

        for sample in 0...fixture.samples {
            let base = 10 * sample
            try await mark(base, retaining: false, at: Date(), sample: sample, name: "markRead.noSource")
            // Give these sources the oldest distinct timestamps so the eviction victim is predictable.
            try await mark(base + 1, retaining: true, at: Date(timeIntervalSince1970: Double(sample + 1)), sample: sample, name: "markRead.retained")

            for offset in 2...5 {
                let id = fixture.id(base + offset)
                let automatic = offset.isMultiple(of: 2)
                let retained = offset < 4
                if !automatic {
                    store.openDocument(id, recordHistory: false, userInitiated: false)
                    await flushDocumentWork(store)
                    XCTAssertEqual(store.currentDocumentReviewState?.isCurrentRevisionRead, false)
                }
                let start = ContinuousClock.now
                if automatic {
                    store.openDocument(id, recordHistory: false)
                    await flushDocumentWork(store)
                } else {
                    store.markCurrentDocumentRead()
                    await store.markReadTask?.value
                }
                let elapsed = ms(start)
                let state = await review.documentState(for: id)
                let source = await review.retainedLastReadSource(for: id)
                XCTAssertEqual(store.loadedDocument?.id, id)
                XCTAssertEqual(state?.lastReadRevision, snapshot.documents[id]?.revision)
                XCTAssertEqual(state?.isCurrentRevisionRead, true)
                XCTAssertEqual(state?.isCurrentRevisionReviewed, false)
                XCTAssertEqual(source?.text, retained ? Fixture.source(base + offset) : nil)
                if !retained {
                    XCTAssertEqual(state?.retainedSourceUnavailableReason, .exceedsPerDocumentLimit(
                        actualBytes: Fixture.source(base + offset).utf8.count, limitBytes: policy.maxBytesPerDocument
                    ))
                }
                let action = automatic ? "openAndRead" : "manualRead"
                record(sample, "\(action).\(retained ? "retained" : "overSizeLimit")", [
                    "ms": elapsed, "retainedBytes": Double(source?.byteCount ?? 0)
                ])
            }
            let start = ContinuousClock.now
            store.reportReadingPosition(characterOffset: 7 + sample, scrollFraction: 0.25)
            store.saveImmediately()
            let queued = ContinuousClock.now
            store.readingPositions.database.waitForWrites()
            let committed = ContinuousClock.now
            record(sample, "position", ["enqueueMs": ms(start, queued), "updateAndFlushMs": ms(start, committed)])
            let db = ReadingPositionStore(databaseURL: store.persistence.positionsDatabaseURL)
            let saved = try await db.anchor(for: fixture.id(base + 5))
            XCTAssertEqual(saved, store.currentLiveAnchor)
            XCTAssertEqual(saved?.characterOffset, 7 + sample)
        }

        let filled = await review.libraryState(for: fixture.library.id)
        XCTAssertEqual(filled?.retainedSourceCount, capacity)
        for sample in 0...fixture.samples {
            try await mark(10 * sample + 6, retaining: true, at: Date(), sample: sample, name: "markRead.evict")
            let victim = await review.documentState(for: fixture.id(10 * sample + 1))
            XCTAssertEqual(victim?.isCurrentRevisionRead, true)
            XCTAssertEqual(victim?.retainedSourceUnavailableReason, .evictedForBudget)
        }
        let reopened = try ReviewInboxStore(storageDirectoryURL: review.storageDirectoryURL, retentionPolicy: policy)
        let state = await reopened.libraryState(for: fixture.library.id)
        XCTAssertEqual(state?.retainedSourceCount, capacity)
        XCTAssertEqual(state?.pendingInboxCount, 0)
        var expectedBytes = 0
        for sample in 0...fixture.samples {
            for offset in 0...6 {
                let number = 10 * sample + offset
                let id = fixture.id(number)
                let history = await reopened.history(documentID: id)
                let source = await reopened.retainedLastReadSource(for: id)
                XCTAssertEqual(history.map(\.kind), [.markedRead(revision: try XCTUnwrap(snapshot.documents[id]?.revision))])
                let expected = [2, 3, 6].contains(offset) ? Fixture.source(number) : nil
                XCTAssertEqual(source?.text, expected)
                expectedBytes += expected?.utf8.count ?? 0
            }
        }
        XCTAssertEqual(state?.retainedSourceBytes, expectedBytes)
        report()
    }

    func testFirstOpenAndRelaunch() async throws {
        let fixture = try fixture()
        let id = fixture.id(0)
        for sample in 0...fixture.samples {
            // Reuse the files, but never the private state or open actors from another sample.
            let file = try fixture.register("Profile \(sample)", current: id)
            let first = try await launch(fixture, file: file, version: sample, sample: sample, phase: "first")
            XCTAssertEqual(first.characterOffset, 8)
            let unchanged = try await launch(fixture, file: file, version: sample, sample: sample, phase: "unchanged")
            XCTAssertEqual(first, unchanged)
            _ = try fixture.edit(2, version: sample + 1)
            _ = try await launch(fixture, file: file, version: sample + 1, sample: sample, phase: "edited")
            try FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
        report()
    }

    private func launch(_ fixture: Fixture, file: URL, version: Int, sample: Int, phase: String) async throws -> ReadingAnchor {
        let id = fixture.id(0)
        let visits = Mutex(0)
        let hashes = Mutex(0)
        let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { _ in visits.withLock { $0 += 1 } },
                                             beforeHashForTesting: { _ in hashes.withLock { $0 += 1 } })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let start = ContinuousClock.now
        let store = AppStore(persistence: PersistenceStore(fileURL: file), changeMonitor: monitor, currentAppVersion: nil)
        defer { store.shutdownMonitoring() }
        let initialized = ContinuousClock.now
        // A small library can finish indexing before the first render.
        let reader = Task {
            while store.loadedDocument?.id != id || store.renderedDocument == nil {
                guard start.duration(to: .now) < .seconds(300) else { throw LaunchTimeout(phase: phase, waitingFor: "reader") }
                try await Task.sleep(for: .milliseconds(2))
            }
            return ContinuousClock.now
        }
        defer { reader.cancel() }
        await store.restoreOnLaunchTask?.value
        while !store.inbox.awaitingInitialScan.isEmpty || fixture.libraries.contains(where: { store.isPublishingSnapshot(for: $0.id) }) {
            guard start.duration(to: .now) < .seconds(300) else { throw LaunchTimeout(phase: phase, waitingFor: "catalog") }
            try await Task.sleep(for: .milliseconds(2))
        }
        let published = ContinuousClock.now
        await store.lastSearchSyncTask?.value
        while await store.searchCoordinator.hasPendingWork() {
            guard start.duration(to: .now) < .seconds(300) else { throw LaunchTimeout(phase: phase, waitingFor: "search") }
            try await Task.sleep(for: .milliseconds(2))
        }
        let indexed = ContinuousClock.now
        let rendered = try await reader.value
        record(sample, "launch.\(phase)", [
            "initMs": ms(start, initialized), "renderedMs": ms(start, rendered),
            "publishedMs": ms(start, published), "searchReadyMs": ms(start, indexed),
            "visits": visits.withLock { Double($0) }, "hashes": hashes.withLock { Double($0) }
        ])
        XCTAssertEqual(store.loadedDocument?.sourceText, Fixture.source(0, version: version))
        for library in fixture.libraries {
            try await checkCatalog(store, library: library, count: fixture.notes)
        }
        for number in 0..<2 {
            let doc = fixture.id(number)
            let expected = sha256(Fixture.source(number, version: version))
            let state = await store.reviewInboxStore?.documentState(for: doc)
            XCTAssertEqual(store.latestSnapshotsByLibrary[doc.libraryID]?.documents[doc]?.revision, expected)
            XCTAssertEqual(state?.currentRevision, expected)
            XCTAssertEqual(state?.isCurrentRevisionRead, false)
        }
        if phase == "first" { store.reportReadingPosition(characterOffset: 8, scrollFraction: 0.25) }
        let anchor = store.currentLiveAnchor
        store.saveImmediately()
        store.readingPositions.database.waitForWrites()
        await monitor.shutdown()
        return anchor
    }

    private struct LaunchTimeout: Error {
        let phase: String
        let waitingFor: String
    }
}
