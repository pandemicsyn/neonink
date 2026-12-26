import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class AppStoreLibraryRemovalTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkRemovalTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func directorySnapshot(at root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        )
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                result[relative] = try Data(contentsOf: url)
            }
        }
        return result
    }

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = [],
        currentDocument: DocumentID? = nil,
        baselines: [UUID: LibraryBaseline] = [:],
        changeMonitor: LibraryChangeMonitor = LibraryChangeMonitor()
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty || currentDocument != nil || !baselines.isEmpty {
            try persistence.save(
                AppStateSnapshot(
                    libraries: libraries,
                    selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                    currentDocument: currentDocument,
                    appearance: .default,
                    libraryBaselines: baselines
                )
            )
        }
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: changeMonitor,
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, persistence, reviewStore)
    }

    private func flushDocumentWork(_ store: AppStore) async {
        for _ in 0..<4 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            let markRead = store.markReadTask
            await markRead?.value
            if store.loadTask == nil || (store.loadTask == load && store.renderTask == render && store.markReadTask == markRead) {
                break
            }
        }
    }

    // MARK: - 1. Late Refresh After Removal

    func testSupersededInboxScanKeepsLibraryMonitored() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let barrier = ScanBarrier()
        let monitor = LibraryChangeMonitor(scanner: LibrarySnapshotScanner(beforeOpenRootForTesting: {
            barrier.onBeforeOpenRoot()
        }))
        _ = await monitor.startMonitoring(library, baseline: nil)
        let inbox = ReviewInboxController(store: nil) { .init() }
        func refresh() {
            inbox.startRefresh(ready: Task {}, monitor: monitor, libraryIDs: [library.id],
                               isCurrent: { true }, registration: { _ in (library, nil) }, isRegistered: { _ in true },
                               drain: {}, refresh: {})
        }
        barrier.arm()
        refresh()
        let first = inbox.refreshTask
        await barrier.waitUntilEntered()
        refresh()
        barrier.releasePausedScan()
        await first?.value
        await inbox.refreshTask?.value
        let monitored = await monitor.isMonitoring(libraryID: library.id)
        await monitor.stopMonitoring(libraryID: library.id)
        XCTAssertTrue(monitored)
    }

    func testRefreshReviewInboxSkipsLibraryRemovedWhileEarlierLibraryIsScanning() async throws {
        let workspace = try makeTempDirectory(prefix: "RefreshRemovalRace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        _ = try writeUTF8("# Alpha\n\nAlpha content.\n", to: "alpha.md", in: rootA)
        _ = try writeUTF8("# Beta\n\nBeta content.\n", to: "beta.md", in: rootB)

        let beforeA = try directorySnapshot(at: rootA)
        let beforeB = try directorySnapshot(at: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)

        let barrier = ScanBarrier()
        let scanner = LibrarySnapshotScanner(beforeOpenRootForTesting: {
            barrier.onBeforeOpenRoot()
        })
        let monitor = LibraryChangeMonitor(scanner: scanner)

        let (store, _, _) = try makeStore(
            appSupportDir: appSupport,
            libraries: [libA, libB],
            changeMonitor: monitor
        )
        defer { store.shutdownMonitoring() }

        // Start monitoring both libraries before triggering refreshReviewInbox.
        _ = await monitor.startMonitoring(libA, baseline: nil)
        _ = await monitor.startMonitoring(libB, baseline: nil)
        let monitoringABefore = await monitor.isMonitoring(libraryID: libA.id)
        let monitoringBBefore = await monitor.isMonitoring(libraryID: libB.id)
        XCTAssertTrue(monitoringABefore)
        XCTAssertTrue(monitoringBBefore)

        // Arm the barrier so refreshReviewInbox pauses deterministically while scanning libA.
        barrier.arm()
        store.refreshReviewInbox()
        XCTAssertTrue(store.isRefreshingReviewInbox)
        await barrier.waitUntilEntered()

        // While libA is mid-scan, remove libB and wait for its removal cleanup to finish.
        store.removeLibrary(id: libB.id)
        await store.lastRemoveLibraryTask?.value

        XCTAssertNil(store.library(for: libB.id))
        let monitoringBAfterRemove = await monitor.isMonitoring(libraryID: libB.id)
        XCTAssertFalse(monitoringBAfterRemove)

        // Release libA's scan so refreshReviewInbox advances to libB and completes.
        barrier.releasePausedScan()
        await store.refreshReviewInboxTask?.value

        XCTAssertFalse(store.isRefreshingReviewInbox)
        let monitoringBAfterRefresh = await monitor.isMonitoring(libraryID: libB.id)
        let snapshotBAfterRefresh = await monitor.snapshot(for: libB.id)
        let monitoringAAfterRefresh = await monitor.isMonitoring(libraryID: libA.id)
        XCTAssertFalse(monitoringBAfterRefresh, "refreshReviewInbox must never restart monitoring for a removed library.")
        XCTAssertNil(snapshotBAfterRefresh)
        XCTAssertTrue(monitoringAAfterRefresh, "Surviving library A must remain monitored.")
        XCTAssertEqual(barrier.scansSinceArm, 1, "Removed library B must be skipped without launching a scan.")

        // Verify both user library directories stayed strictly read-only.
        XCTAssertEqual(try directorySnapshot(at: rootA), beforeA)
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeB)
    }

    // MARK: - 2. Monitoring Entry Points Do Not Resurrect Removed Libraries

    func testInFlightMonitoringEntryPointsDoNotResurrectRemovedLibrary() async throws {
        let workspace = try makeTempDirectory(prefix: "EntryPointRemovalGuards")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let rootC = workspace.appendingPathComponent("LibC", isDirectory: true)
        let rootC2 = workspace.appendingPathComponent("LibC2", isDirectory: true)
        let rootD = workspace.appendingPathComponent("LibD", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [rootA, rootB, rootC, rootC2, rootD] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            _ = try writeUTF8("# Doc\n\nBody.\n", to: "doc.md", in: dir)
        }

        // Case A: restoreOnLaunch followed immediately by removeLibrary(libB)
        do {
            let libA = LibraryRecord(displayName: "A", rootPath: rootA.path)
            let libB = LibraryRecord(displayName: "B", rootPath: rootB.path)
            let (store, _, _) = try makeStore(
                appSupportDir: appSupport.appendingPathComponent("RestoreCase", isDirectory: true),
                libraries: [libA, libB]
            )
            defer { store.shutdownMonitoring() }

            store.restoreOnLaunch()
            store.removeLibrary(id: libB.id)
            await store.restoreOnLaunchTask?.value
            await store.lastRemoveLibraryTask?.value

            let isMonitoringA = await store.changeMonitor.isMonitoring(libraryID: libA.id)
            let isMonitoringB = await store.changeMonitor.isMonitoring(libraryID: libB.id)
            XCTAssertTrue(isMonitoringA)
            XCTAssertFalse(isMonitoringB, "restoreOnLaunch must not start monitoring a library removed before launch scan begins.")
        }

        // Case B: addLibrary followed immediately by removeLibrary
        do {
            let (store, _, _) = try makeStore(
                appSupportDir: appSupport.appendingPathComponent("AddCase", isDirectory: true)
            )
            defer { store.shutdownMonitoring() }

            let added = try XCTUnwrap(store.addLibrary(url: rootA))
            let addTask = store.lastMonitoringTask
            store.removeLibrary(id: added.id)
            let removeTask = store.lastRemoveLibraryTask
            await addTask?.value
            await removeTask?.value

            let isMonitoringAdded = await store.changeMonitor.isMonitoring(libraryID: added.id)
            XCTAssertFalse(isMonitoringAdded, "addLibrary task must not leave a zombie watcher after immediate removal.")
            XCTAssertFalse(store.scanningLibraryIDs.contains(added.id))
        }

        // Case C: updateLibraryExclusions followed immediately by removeLibrary
        do {
            let libB = LibraryRecord(displayName: "B", rootPath: rootB.path)
            let (store, _, _) = try makeStore(
                appSupportDir: appSupport.appendingPathComponent("ExclusionsCase", isDirectory: true),
                libraries: [libB]
            )
            defer { store.shutdownMonitoring() }

            store.updateLibraryExclusions(id: libB.id, exclusions: ["drafts/"])
            let exclusionsTask = store.lastMonitoringTask
            store.removeLibrary(id: libB.id)
            let removeTask = store.lastRemoveLibraryTask
            await exclusionsTask?.value
            await removeTask?.value

            let isMonitoringB = await store.changeMonitor.isMonitoring(libraryID: libB.id)
            XCTAssertFalse(isMonitoringB, "updateLibraryExclusions must not restart monitoring for a removed library.")
        }

        // Case D: reconnectLibrary followed immediately by removeLibrary
        do {
            let libC = LibraryRecord(displayName: "C", rootPath: rootC.path)
            let (store, _, _) = try makeStore(
                appSupportDir: appSupport.appendingPathComponent("ReconnectCase", isDirectory: true),
                libraries: [libC]
            )
            defer { store.shutdownMonitoring() }

            store.reconnectLibrary(id: libC.id, to: rootC2)
            let reconnectTask = store.lastMonitoringTask
            store.removeLibrary(id: libC.id)
            let removeTask = store.lastRemoveLibraryTask
            await reconnectTask?.value
            await removeTask?.value

            let isMonitoringC = await store.changeMonitor.isMonitoring(libraryID: libC.id)
            XCTAssertFalse(isMonitoringC, "reconnectLibrary must not restart monitoring for a removed library.")
        }

        // Case E: scanLibrary paused mid-scan while removeLibrary runs
        do {
            let libD = LibraryRecord(displayName: "D", rootPath: rootD.path)
            let barrier = ScanBarrier()
            let scanner = LibrarySnapshotScanner(beforeOpenRootForTesting: {
                barrier.onBeforeOpenRoot()
            })
            let monitor = LibraryChangeMonitor(scanner: scanner)
            let (store, _, _) = try makeStore(
                appSupportDir: appSupport.appendingPathComponent("ScanCase", isDirectory: true),
                libraries: [libD],
                changeMonitor: monitor
            )
            defer { store.shutdownMonitoring() }

            barrier.arm()
            store.scanLibrary(id: libD.id)
            let scanTask = store.lastMonitoringTask
            await barrier.waitUntilEntered()

            store.removeLibrary(id: libD.id)
            let removeTask = store.lastRemoveLibraryTask
            await removeTask?.value
            barrier.releasePausedScan()
            await scanTask?.value

            let isMonitoringD = await monitor.isMonitoring(libraryID: libD.id)
            XCTAssertFalse(isMonitoringD, "scanLibrary must not leave a zombie watcher when removed mid-scan.")
        }
    }

    // MARK: - 3. Active Library Selection & Scope Resets on Removal

    func testRemoveLibraryResetsActiveSelectionsAndPreservesOtherLibraryScopes() async throws {
        let workspace = try makeTempDirectory(prefix: "SelectionReset")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let rootC = workspace.appendingPathComponent("LibC", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootC, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha.\n", to: "docs/a.md", in: rootA)
        _ = try writeUTF8("# Doc B\n\nBeta.\n", to: "docs/b.md", in: rootB)
        _ = try writeUTF8("# Doc C\n\nGamma.\n", to: "c.md", in: rootC)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)
        let libC = LibraryRecord(displayName: "Gamma", rootPath: rootC.path)

        let (store, _, _) = try makeStore(
            appSupportDir: appSupport,
            libraries: [libA, libB, libC]
        )
        defer { store.shutdownMonitoring() }

        let docBID = DocumentID(libraryID: libB.id, relativePath: "docs/b.md")
        store.openDocument(docBID, userInitiated: false)
        await flushDocumentWork(store)

        // Scope sidebar (nested folder), search, inbox, recently changed, and exclusions editor to libB.
        store.selectedSidebar = .folder(libraryID: libB.id, relativePath: "docs")
        store.searchScope = .library(libB.id)
        store.reviewInboxScope = .library(libB.id)
        store.recentChanges.scope = .library(libB.id)
        store.exclusionsEditorLibrary = libB

        // Remove libB -> all selections pointing at libB must reset immediately.
        store.removeLibrary(id: libB.id)
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.searchScope, .allLibraries)
        XCTAssertEqual(store.reviewInboxScope, .allLibraries)
        XCTAssertEqual(store.recentChanges.scope, .allLibraries)
        XCTAssertNil(store.exclusionsEditorLibrary)
        XCTAssertNil(store.currentDocumentID)
        XCTAssertNil(store.loadedDocument)
        await store.lastRemoveLibraryTask?.value

        // Scope everything to libA, then remove unrelated libC -> libA selections must stay intact.
        let docAID = DocumentID(libraryID: libA.id, relativePath: "docs/a.md")
        store.openDocument(docAID, userInitiated: false)
        await flushDocumentWork(store)

        store.selectedSidebar = .library(libA.id)
        store.searchScope = .library(libA.id)
        store.reviewInboxScope = .library(libA.id)
        store.recentChanges.scope = .library(libA.id)
        store.exclusionsEditorLibrary = libA

        store.removeLibrary(id: libC.id)
        XCTAssertEqual(store.selectedSidebar, .library(libA.id))
        XCTAssertEqual(store.searchScope, .library(libA.id))
        XCTAssertEqual(store.reviewInboxScope, .library(libA.id))
        XCTAssertEqual(store.recentChanges.scope, .library(libA.id))
        XCTAssertEqual(store.exclusionsEditorLibrary?.id, libA.id)
        XCTAssertEqual(store.currentDocumentID, docAID)
        await store.lastRemoveLibraryTask?.value
    }

    // MARK: - 4. Queued Search Sync After Removal Respects Tombstone

    func testQueuedSearchSyncAfterRemoveLibraryDoesNotRepopulateSQLite() async throws {
        let workspace = try makeTempDirectory(prefix: "AppStoreSearchTombstone")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        _ = try writeUTF8("# Alpha\n\nUnique alphasearchsurvivor token.\n", to: "a.md", in: rootA)
        _ = try writeUTF8("# Beta\n\nUnique betaremovaltombstone token.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)

        let (store, persistence, _) = try makeStore(
            appSupportDir: appSupport,
            libraries: [libA, libB]
        )
        defer { store.shutdownMonitoring() }

        try await store.searchCoordinator.enqueueSync(for: libA, reconciliation: nil, forceFullSync: true)
        try await store.searchCoordinator.enqueueSync(for: libB, reconciliation: nil, forceFullSync: true)

        // Remove libB through AppStore and wait for coordinator removal.
        store.removeLibrary(id: libB.id)
        await store.lastRemoveLibraryTask?.value

        // Simulate a late/already-started enqueueSync for libB hopping onto SearchIndexCoordinator.
        try await store.searchCoordinator.enqueueSync(for: libB, reconciliation: nil, forceFullSync: true)

        let removedHits = try await store.searchCoordinator.searchWithSnippets(
            "betaremovaltombstone",
            in: [libA, libB]
        )
        XCTAssertTrue(removedHits.isEmpty, "Late enqueueSync after removeLibrary must not write removed library rows back to search.sqlite.")

        let survivingHits = try await store.searchCoordinator.searchWithSnippets(
            "alphasearchsurvivor",
            in: [libA]
        )
        XCTAssertEqual(survivingHits.map(\.result.libraryID), [libA.id])

        // Reopen search.sqlite directly to confirm zero stale rows remain on disk.
        let reopened = try SearchIndex(databaseURL: persistence.searchDatabaseURL)
        let docCount = try await reopened.documentCount()
        XCTAssertEqual(docCount, 1)
    }

    // MARK: - 5. Reconnect Library Regression Check

    func testReconnectLibraryMonitorsIndexesAndRestoresOpenDocumentWithoutRegression() async throws {
        let workspace = try makeTempDirectory(prefix: "ReconnectRegression")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let originalRoot = workspace.appendingPathComponent("Original", isDirectory: true)
        let movedRoot = workspace.appendingPathComponent("Moved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: originalRoot, withIntermediateDirectories: true)

        let docContent = "# Reconnect Guide\n\nContains reconnectregressiontoken content.\n"
        _ = try writeUTF8(docContent, to: "guide.md", in: originalRoot)

        let library = LibraryRecord(displayName: "Workspace", rootPath: originalRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "guide.md")
        let initialSnapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()

        // Move folder before relaunch so initial open fails and library starts offline.
        try FileManager.default.moveItem(at: originalRoot, to: movedRoot)
        let movedBefore = try directorySnapshot(at: movedRoot)

        let (store, _, _) = try makeStore(
            appSupportDir: appSupport,
            libraries: [library],
            currentDocument: docID,
            baselines: [library.id: initialSnapshot.baseline]
        )
        defer { store.shutdownMonitoring() }

        store.offlineLibraryIDs.insert(library.id)
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertNil(store.loadedDocument, "Document should be unloaded while library folder is offline.")

        // Reconnect library to moved folder.
        store.reconnectLibrary(id: library.id, to: movedRoot)
        await store.lastMonitoringTask?.value
        await flushDocumentWork(store)

        XCTAssertFalse(store.offlineLibraryIDs.contains(library.id))
        XCTAssertEqual(
            store.library(for: library.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: movedRoot).path
        )
        let isMonitoringReconnected = await store.changeMonitor.isMonitoring(libraryID: library.id)
        XCTAssertTrue(isMonitoringReconnected, "Reconnected library must be actively monitored.")
        XCTAssertEqual(store.currentDocumentID, docID)
        XCTAssertEqual(store.loadedDocument?.id, docID)
        XCTAssertEqual(store.loadedDocument?.sourceText, docContent)

        // Ensure search sync for the reconnected library succeeds (never tombstoned).
        let reconnectedLib = try XCTUnwrap(store.library(for: library.id))
        if let syncTask = store.lastSearchSyncTask {
            await syncTask.value
        } else {
            try await store.searchCoordinator.enqueueSync(for: reconnectedLib, reconciliation: nil, forceFullSync: true)
        }
        let hits = try await store.searchCoordinator.searchWithSnippets(
            "reconnectregressiontoken",
            in: [reconnectedLib]
        )
        XCTAssertEqual(hits.map(\.result.documentID), [docID])

        // Reconnected folder on disk must remain strictly read-only.
        XCTAssertEqual(try directorySnapshot(at: movedRoot), movedBefore)
    }
}

// MARK: - Deterministic Scan Barrier

private final class ScanBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var hasEntered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private let release = DispatchSemaphore(value: 0)
    private var scanCountAfterArm = 0

    func arm() {
        lock.lock()
        armed = true
        hasEntered = false
        scanCountAfterArm = 0
        lock.unlock()
    }

    func onBeforeOpenRoot() {
        let shouldPause: Bool
        let waitersToResume: [CheckedContinuation<Void, Never>]
        lock.lock()
        shouldPause = armed && scanCountAfterArm == 0
        if armed {
            scanCountAfterArm += 1
        }
        if shouldPause {
            hasEntered = true
            waitersToResume = enteredWaiters
            enteredWaiters.removeAll()
        } else {
            waitersToResume = []
        }
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume()
        }
        if shouldPause {
            release.wait()
        }
    }

    var scansSinceArm: Int {
        lock.lock()
        defer { lock.unlock() }
        return scanCountAfterArm
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if hasEntered {
                lock.unlock()
                continuation.resume()
                return
            }
            enteredWaiters.append(continuation)
            lock.unlock()
        }
    }

    func releasePausedScan() {
        release.signal()
    }
}
