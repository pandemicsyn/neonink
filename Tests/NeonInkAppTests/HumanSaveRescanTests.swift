import CoreServices
import Darwin
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import os
import XCTest

@MainActor
final class HumanSaveRescanTests: XCTestCase {
    // MARK: - Deterministic Scan Synchronization & Workspace Helpers

    private final class ScanBarrier: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: State())
        let hashes = OSAllocatedUnfairLock(initialState: Set<String>())
        private let enteredContinuation: AsyncStream<Void>.Continuation
        let enteredStream: AsyncStream<Void>
        private struct State {
            var isArmed = false
            var scanCount = 0
            var paused: [DispatchSemaphore] = []
        }

        init() {
            let (stream, continuation) = AsyncStream.makeStream(of: Void.self)
            self.enteredStream = stream
            self.enteredContinuation = continuation
        }

        var scanCount: Int {
            state.withLock { $0.scanCount }
        }

        func armForNextScan() {
            state.withLock { $0.isArmed = true }
        }

        func recordAndPauseIfArmed() {
            let pause = state.withLock { current -> DispatchSemaphore? in
                current.scanCount += 1
                guard current.isArmed else { return nil }
                current.isArmed = false
                let gate = DispatchSemaphore(value: 0)
                current.paused.append(gate)
                return gate
            }
            guard let pause else { return }
            enteredContinuation.yield()
            _ = pause.wait(timeout: .now() + 5)
        }

        func release() {
            let first = state.withLock { $0.paused.isEmpty ? nil : $0.paused.removeFirst() }
            first?.signal()
        }
    }

    private struct Harness {
        let workspaceDir: URL
        let libraryRoot: URL
        let aliasDir: URL
        let library: LibraryRecord
        let barrier: ScanBarrier
        let monitor: LibraryChangeMonitor
        let store: AppStore
    }

    private func makeHarness(
        prefix: String,
        initialFiles: [String: String],
        useControlledCacheFixture: Bool = false,
        deliverLiveEvents: Bool = true
    ) throws -> Harness {
        let rawDir = try makeTempDirectory(prefix: prefix)
        let workspaceDir = LibraryFileSystem.canonicalDirectoryURL(for: rawDir)
        let appSupportDir = workspaceDir.appendingPathComponent("AppSupport", isDirectory: true)
        let rawLibraryRoot = workspaceDir.appendingPathComponent("Library", isDirectory: true)
        let aliasDir = workspaceDir.appendingPathComponent("Aliases", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rawLibraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: aliasDir, withIntermediateDirectories: true)
        let libraryRoot = LibraryFileSystem.canonicalDirectoryURL(for: rawLibraryRoot)

        addTeardownBlock {
            try? FileManager.default.removeItem(at: workspaceDir)
        }

        for (relativePath, content) in initialFiles {
            let fileURL = try writeUTF8(content, to: relativePath, in: libraryRoot)
            if useControlledCacheFixture {
                let aliasURL = aliasDir.appendingPathComponent(relativePath, isDirectory: false)
                try FileManager.default.createDirectory(
                    at: aliasURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.linkItem(at: fileURL, to: aliasURL)
            }
        }

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let persistence = PersistenceStore(
            fileURL: appSupportDir.appendingPathComponent("state.json", isDirectory: false)
        )
        try persistence.save(
            AppStateSnapshot(
                libraries: [library],
                selectedSidebar: .library(library.id),
                currentDocument: nil,
                appearance: .default
            )
        )
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let barrier = ScanBarrier()
        let scanner = LibrarySnapshotScanner(
            // Both targeted saves and full refreshes open the root. Only refreshes require discovery.
            beforeOpenRootForTesting: {
                barrier.recordAndPauseIfArmed()
            },
            beforeHashForTesting: { path in _ = barrier.hashes.withLock { $0.insert(path) } }
        )
        let monitor = LibraryChangeMonitor(
            configuration: LibraryChangeMonitorConfiguration(
                debounceInterval: .seconds(30),
                fsEventsLatency: 0.02,
                hashChunkSize: 4096,
                eventBufferLimit: 64
            ),
            scanner: scanner,
            // Hard-link writes can still generate events. Cache tests supply their own dirty
            // paths and raw events, while keeping the watcher active for targeted rescans.
            deliverLiveEvents: deliverLiveEvents && !useControlledCacheFixture
        )
        let store = AppStore(
            persistence: persistence,
            changeMonitor: monitor,
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )

        return Harness(
            workspaceDir: workspaceDir,
            libraryRoot: libraryRoot,
            aliasDir: aliasDir,
            library: library,
            barrier: barrier,
            monitor: monitor,
            store: store
        )
    }

    /// Overwrites a file in place through a hard-link alias outside the watched library root while
    /// preserving identical `(dev, ino, size, mtime)` metadata. This lets tests
    /// observe whether `LibrarySnapshotScanner` rehashed a file or reused cache.
    private func overwriteViaAliasPreservingStat(
        _ text: String,
        relativePath: String,
        in harness: Harness
    ) throws {
        let aliasURL = harness.aliasDir.appendingPathComponent(relativePath, isDirectory: false)
        var originalStat = stat()
        XCTAssertEqual(Darwin.lstat(aliasURL.path, &originalStat), 0)

        let data = Data(text.utf8)
        XCTAssertEqual(
            Int64(data.count),
            Int64(originalStat.st_size),
            "Stat-preserving overwrite requires equal byte length for \(relativePath)"
        )

        let fd = Darwin.open(aliasURL.path, O_WRONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)

        let written = data.withUnsafeBytes { rawBuffer -> Int in
            guard let baseAddress = rawBuffer.baseAddress else { return 0 }
            return Darwin.write(fd, baseAddress, rawBuffer.count)
        }
        XCTAssertEqual(written, data.count)

        let times = [originalStat.st_atimespec, originalStat.st_mtimespec]
        XCTAssertEqual(Darwin.futimens(fd, times), 0)
        XCTAssertEqual(Darwin.close(fd), 0)

        let libraryURL = harness.libraryRoot.appendingPathComponent(relativePath)
        var restored = stat()
        XCTAssertEqual(Darwin.lstat(libraryURL.path, &restored), 0)
        XCTAssertEqual(restored.st_dev, originalStat.st_dev)
        XCTAssertEqual(restored.st_ino, originalStat.st_ino)
        XCTAssertEqual(restored.st_size, originalStat.st_size)
        XCTAssertEqual(restored.st_mtimespec.tv_sec, originalStat.st_mtimespec.tv_sec)
        XCTAssertEqual(restored.st_mtimespec.tv_nsec, originalStat.st_mtimespec.tv_nsec)
    }

    // MARK: - Overlapping Human Saves Keep Library Monitored & Observe Latest Bytes

    func testRefreshSupersedingSaveScanKeepsReceiptUntilReconciliation() async throws {
        try await checkRefreshDuringSave(externalEdit: nil)
    }

    func testSupersedingRefreshRejectsReceiptWhenSomeoneElseEditsTheFile() async throws {
        try await checkRefreshDuringSave(externalEdit: "# Written by someone else\n")
    }

    private func checkRefreshDuringSave(externalEdit: String?) async throws {
        let harness = try makeHarness(prefix: "RefreshDuringSave", initialFiles: ["a.md": "# Before\n"])
        defer {
            harness.barrier.release()
            harness.barrier.release()
            harness.store.shutdownMonitoring()
            try? FileManager.default.removeItem(at: harness.workspaceDir)
        }
        let store = harness.store
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        let id = DocumentID(libraryID: harness.library.id, relativePath: "a.md")
        let baseline = try await harness.monitor.startMonitoring(harness.library).get()
        await store.applySuccessfulSnapshot(baseline.snapshot, reconciliation: nil, isInitialBaseline: true)
        let text = "# Written by me\n"
        try writeUTF8(text, to: id.relativePath, in: harness.libraryRoot)
        let saved = EditorSaveReceipt(revision: sha256(text), data: Data(text.utf8))
        var entered = harness.barrier.enteredStream.makeAsyncIterator()
        harness.barrier.armForNextScan()
        store.reloadAfterHumanSave(id, saved: saved)
        _ = await entered.next()

        // Refresh takes ownership of the editor's dirty path. Let the cancelled
        // scan return while the replacement scan is still reading the library.
        if let externalEdit { try writeUTF8(externalEdit, to: id.relativePath, in: harness.libraryRoot) }
        harness.barrier.armForNextScan()
        store.refreshAllLibraries()
        _ = await entered.next()
        harness.barrier.release()
        await store.humanSaveRescanTasks[id.libraryID]?.value
        XCTAssertEqual(store.pendingEditorSaves[id]?.revision, saved.revision)
        harness.barrier.release()
        await store.lastMonitoringTask?.value

        let expectedRevision = sha256(externalEdit ?? text)
        let deadline = ContinuousClock.now + .seconds(4)
        while ContinuousClock.now < deadline {
            let state = await inbox.documentState(for: id)
            if state?.currentRevision == expectedRevision, store.pendingEditorSaves[id] == nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let state = await inbox.documentState(for: id)
        XCTAssertEqual(state?.currentRevision, expectedRevision)
        XCTAssertEqual(state?.isCurrentRevisionRead, externalEdit == nil)
        XCTAssertNil(store.pendingEditorSaves[id])
    }

    func testOverlappingHumanSavesKeepLibraryMonitoredAndObserveLatestBytes() async throws {
        let harness = try makeHarness(
            prefix: "HumanSaveOverlapSameFile",
            initialFiles: [
                "a.md": "# Alpha\n\nVersion 1.\n",
                "untouched.md": "# Untouched\n\nStable.\n"
            ]
        )
        defer {
            harness.barrier.release()
            harness.store.shutdownMonitoring()
        }

        _ = try await harness.monitor.startMonitoring(harness.library).get()
        let baselineScans = harness.barrier.scanCount
        let docA = DocumentID(libraryID: harness.library.id, relativePath: "a.md")

        _ = try writeUTF8("# Alpha\n\nVersion 2.\n", to: "a.md", in: harness.libraryRoot)
        harness.barrier.armForNextScan()
        harness.store.reloadAfterHumanSave(docA)

        var entered = harness.barrier.enteredStream.makeAsyncIterator()
        _ = await entered.next()

        // Second save arrives while the first human-save rescan is actively mid-flight.
        let finalText = "# Alpha\n\nVersion 3 final.\n"
        _ = try writeUTF8(finalText, to: "a.md", in: harness.libraryRoot)
        harness.store.reloadAfterHumanSave(docA)

        harness.barrier.release()
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value

        let isMonitored = await harness.monitor.isMonitoring(libraryID: harness.library.id)
        XCTAssertTrue(isMonitored, "Overlapping human saves must never stop library monitoring")

        let snapshot = await harness.monitor.snapshot(for: harness.library.id)
        XCTAssertEqual(snapshot?.documents[docA]?.revision, sha256(finalText))
        XCTAssertEqual(
            harness.barrier.scanCount - baselineScans,
            2,
            "A follow-up rescan must run for the save that arrived mid-scan"
        )
        XCTAssertNil(harness.store.humanSaveRescanTasks[harness.library.id])
        XCTAssertTrue(harness.store.humanSavePendingDirtyPaths[harness.library.id]?.isEmpty ?? true)
    }

    func testOverlappingSavesThroughHardLinksAlsoRecoverUnreportedChanges() async throws {
        let aV1 = "# File A\n\nBody v1.\n"
        let bV1 = "# File B\n\nBody v1.\n"
        let untouchedV1 = "# Untouch\nBody v1.\n"

        let harness = try makeHarness(
            prefix: "HumanSaveTwoFilesTargeted",
            initialFiles: [
                "a.md": aV1,
                "b.md": bV1,
                "untouched.md": untouchedV1
            ],
            useControlledCacheFixture: true
        )
        defer {
            harness.barrier.release()
            harness.store.shutdownMonitoring()
        }

        _ = try await harness.monitor.startMonitoring(harness.library).get()
        let docA = DocumentID(libraryID: harness.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: harness.library.id, relativePath: "b.md")
        let docUntouched = DocumentID(libraryID: harness.library.id, relativePath: "untouched.md")

        // Second file saved while first file's rescan is mid-flight.
        let aV2 = "# File A\n\nBody v2.\n"
        let bV2 = "# File B\n\nBody v2.\n"
        let untouchedV2 = "# Untouch\nBody v2.\n"
        try overwriteViaAliasPreservingStat(aV2, relativePath: "a.md", in: harness)
        try overwriteViaAliasPreservingStat(bV2, relativePath: "b.md", in: harness)
        try overwriteViaAliasPreservingStat(untouchedV2, relativePath: "untouched.md", in: harness)

        let scansBeforeOverlap = harness.barrier.scanCount
        harness.barrier.armForNextScan()
        harness.store.reloadAfterHumanSave(docA)

        var entered = harness.barrier.enteredStream.makeAsyncIterator()
        _ = await entered.next()

        // Hard links are always hashed, so check that the second save asks for its own scan.
        harness.store.reloadAfterHumanSave(docB)
        XCTAssertEqual(harness.store.humanSavePendingDirtyPaths[harness.library.id], ["b.md"])
        harness.barrier.release()
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value
        XCTAssertEqual(harness.barrier.scanCount - scansBeforeOverlap, 2)

        let monitoredAfterMidFlight = await harness.monitor.isMonitoring(libraryID: harness.library.id)
        XCTAssertTrue(monitoredAfterMidFlight)
        let snapA = await harness.monitor.snapshot(for: harness.library.id)
        XCTAssertEqual(snapA?.documents[docA]?.revision, sha256(aV2))
        XCTAssertEqual(snapA?.documents[docB]?.revision, sha256(bV2))
        XCTAssertEqual(
            snapA?.documents[docUntouched]?.revision,
            sha256(untouchedV2),
            "A hard link may change through an unreported alias even with the same size and timestamp"
        )

        // Back-to-back synchronous saves for two different files coalesce without losing either.
        let aV3 = "# File A\n\nBody v3.\n"
        let bV3 = "# File B\n\nBody v3.\n"
        let untouchedV3 = "# Untouch\nBody v3.\n"
        try overwriteViaAliasPreservingStat(aV3, relativePath: "a.md", in: harness)
        try overwriteViaAliasPreservingStat(bV3, relativePath: "b.md", in: harness)
        try overwriteViaAliasPreservingStat(untouchedV3, relativePath: "untouched.md", in: harness)

        let scansBeforeBurst = harness.barrier.scanCount
        harness.store.reloadAfterHumanSave(docA)
        harness.store.reloadAfterHumanSave(docB)
        XCTAssertEqual(harness.store.humanSavePendingDirtyPaths[harness.library.id], ["a.md", "b.md"])
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value

        let monitoredAfterBurst = await harness.monitor.isMonitoring(libraryID: harness.library.id)
        XCTAssertTrue(monitoredAfterBurst)
        let snapB = await harness.monitor.snapshot(for: harness.library.id)
        XCTAssertEqual(snapB?.documents[docA]?.revision, sha256(aV3))
        XCTAssertEqual(snapB?.documents[docB]?.revision, sha256(bV3))
        XCTAssertEqual(snapB?.documents[docUntouched]?.revision, sha256(untouchedV3))
        XCTAssertEqual(
            harness.barrier.scanCount - scansBeforeBurst,
            1,
            "Synchronous saves for two files before scan start should coalesce into one scan"
        )
    }

    // MARK: - Preserves Accumulated Dirty Paths & Full-Scan Obligations

    func testHumanSavePreservesAccumulatedDirtyPathsAndFullScanObligations() async throws {
        let aV1 = "# File A\n\nBody v1.\n"
        let fsEventV1 = "# Event \n\nBody v1.\n"
        let untouchedV1 = "# Untouch\nBody v1.\n"

        let harness = try makeHarness(
            prefix: "HumanSaveMonitorObligations",
            initialFiles: [
                "a.md": aV1,
                "fsevent.md": fsEventV1,
                "untouched.md": untouchedV1
            ],
            useControlledCacheFixture: true
        )
        defer {
            harness.barrier.release()
            harness.store.shutdownMonitoring()
        }

        _ = try await harness.monitor.startMonitoring(harness.library).get()
        let docA = DocumentID(libraryID: harness.library.id, relativePath: "a.md")
        let docFSEvent = DocumentID(libraryID: harness.library.id, relativePath: "fsevent.md")
        let docUntouched = DocumentID(libraryID: harness.library.id, relativePath: "untouched.md")

        let aV2 = "# File A\n\nBody v2.\n"
        let fsEventV2 = "# Event \n\nBody v2.\n"
        let untouchedV2 = "# Untouch\nBody v2.\n"
        try overwriteViaAliasPreservingStat(aV2, relativePath: "a.md", in: harness)
        try overwriteViaAliasPreservingStat(fsEventV2, relativePath: "fsevent.md", in: harness)
        try overwriteViaAliasPreservingStat(untouchedV2, relativePath: "untouched.md", in: harness)

        let fsEventPath = harness.libraryRoot.appendingPathComponent("fsevent.md", isDirectory: false).path
        await harness.monitor.ingestRawFSEventsForTesting(
            [
                RawFileSystemEvent(
                    path: fsEventPath,
                    flags: UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
                )
            ],
            libraryID: harness.library.id
        )

        harness.store.reloadAfterHumanSave(docA)
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value

        let snapA = await harness.monitor.snapshot(for: harness.library.id)
        XCTAssertEqual(snapA?.documents[docA]?.revision, sha256(aV2))
        XCTAssertEqual(snapA?.documents[docFSEvent]?.revision, sha256(fsEventV2))
        XCTAssertEqual(snapA?.documents[docUntouched]?.revision, sha256(untouchedV2))

        // Confirm a history gap forces hashing even the unchanged alias.
        harness.barrier.hashes.withLock { $0.removeAll() }
        let aV3 = "# File A\n\nBody v3.\n"
        try overwriteViaAliasPreservingStat(aV3, relativePath: "a.md", in: harness)

        await harness.monitor.ingestRawFSEventsForTesting(
            [
                RawFileSystemEvent(
                    path: harness.libraryRoot.path,
                    flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs)
                )
            ],
            libraryID: harness.library.id
        )

        harness.store.reloadAfterHumanSave(docA)
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value

        let snapB = await harness.monitor.snapshot(for: harness.library.id)
        XCTAssertEqual(snapB?.documents[docA]?.revision, sha256(aV3))
        XCTAssertEqual(harness.barrier.hashes.withLock { $0 }, ["a.md", "fsevent.md", "untouched.md"])
        XCTAssertEqual(
            snapB?.documents[docUntouched]?.revision,
            sha256(untouchedV2),
            "Pending full-scan obligation must force a full rehash on the human-save rescan"
        )
    }

    func testRescanAfterASaveHashesReportedFilesThenEveryFileAfterAHistoryGap() async throws {
        // Unlinked files can reuse their cached hash, so these scans show which paths were requested.
        let harness = try makeHarness(
            prefix: "HumanSaveReportedPaths",
            initialFiles: ["a.md": "Version 1\n", "reported.md": "Unchanged\n", "untouched.md": "Unchanged\n"],
            deliverLiveEvents: false
        )
        defer {
            harness.barrier.release()
            harness.store.shutdownMonitoring()
        }
        _ = try await harness.monitor.startMonitoring(harness.library).get()
        let docA = DocumentID(libraryID: harness.library.id, relativePath: "a.md")

        harness.barrier.hashes.withLock { $0.removeAll() }
        try writeUTF8("Version 2\n", to: "a.md", in: harness.libraryRoot)
        await harness.monitor.ingestRawFSEventsForTesting(
            [
                RawFileSystemEvent(
                    path: harness.libraryRoot.appendingPathComponent("reported.md", isDirectory: false).path,
                    flags: UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
                )
            ],
            libraryID: harness.library.id
        )
        harness.store.reloadAfterHumanSave(docA)
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value
        XCTAssertEqual(harness.barrier.hashes.withLock { $0 }, ["a.md", "reported.md"])

        harness.barrier.hashes.withLock { $0.removeAll() }
        await harness.monitor.ingestRawFSEventsForTesting(
            [RawFileSystemEvent(path: harness.libraryRoot.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs))],
            libraryID: harness.library.id
        )
        harness.store.reloadAfterHumanSave(docA)
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value
        XCTAssertEqual(harness.barrier.hashes.withLock { $0 }, ["a.md", "reported.md", "untouched.md"])
    }

    // MARK: - Unmonitored Cold Start Overlap

    func testOverlappingHumanSavesBeforeMonitoringStartsKeepLibraryMonitoredAndObserveLatestBytes() async throws {
        let harness = try makeHarness(
            prefix: "HumanSaveColdStartOverlap",
            initialFiles: [
                "a.md": "# Alpha\n\nVersion 1.\n",
                "b.md": "# Beta\n\nVersion 1.\n"
            ]
        )
        defer {
            harness.barrier.release()
            harness.store.shutdownMonitoring()
        }

        let initiallyMonitored = await harness.monitor.isMonitoring(libraryID: harness.library.id)
        XCTAssertFalse(initiallyMonitored)
        let scansBeforeStart = harness.barrier.scanCount

        let docA = DocumentID(libraryID: harness.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: harness.library.id, relativePath: "b.md")

        harness.barrier.armForNextScan()
        harness.store.reloadAfterHumanSave(docA)

        var entered = harness.barrier.enteredStream.makeAsyncIterator()
        _ = await entered.next()

        let aV2 = "# Alpha\n\nVersion 2 while starting.\n"
        let bV2 = "# Beta\n\nVersion 2 while starting.\n"
        _ = try writeUTF8(aV2, to: "a.md", in: harness.libraryRoot)
        _ = try writeUTF8(bV2, to: "b.md", in: harness.libraryRoot)
        harness.store.reloadAfterHumanSave(docA)
        harness.store.reloadAfterHumanSave(docB)

        harness.barrier.release()
        await harness.store.humanSaveRescanTasks[harness.library.id]?.value

        let isMonitored = await harness.monitor.isMonitoring(libraryID: harness.library.id)
        XCTAssertTrue(isMonitored)
        let snapshot = await harness.monitor.snapshot(for: harness.library.id)
        XCTAssertEqual(snapshot?.documents[docA]?.revision, sha256(aV2))
        XCTAssertEqual(snapshot?.documents[docB]?.revision, sha256(bV2))
        XCTAssertEqual(harness.barrier.scanCount - scansBeforeStart, 2, "Saves during the first scan need a follow-up")
        XCTAssertTrue(harness.store.humanSavePendingDirtyPaths[harness.library.id]?.isEmpty ?? true)
    }

    // MARK: - Removal & Shutdown Guards Remain Enforced

    func testRemoveLibraryDuringInFlightHumanSaveStopsMonitoring() async throws {
        let harness = try makeHarness(
            prefix: "HumanSaveRemoveGuard",
            initialFiles: ["a.md": "# Alpha\n\nVersion 1.\n"]
        )
        defer {
            harness.barrier.release()
            harness.store.shutdownMonitoring()
        }

        let docA = DocumentID(libraryID: harness.library.id, relativePath: "a.md")
        harness.barrier.armForNextScan()
        harness.store.reloadAfterHumanSave(docA)
        let rescanTask = try XCTUnwrap(harness.store.humanSaveRescanTasks[harness.library.id])

        var entered = harness.barrier.enteredStream.makeAsyncIterator()
        _ = await entered.next()

        harness.store.removeLibrary(id: harness.library.id)
        harness.barrier.release()
        await rescanTask.value
        await harness.store.flushPendingLibraryRemovalCleanup()

        let isMonitored = await harness.monitor.isMonitoring(libraryID: harness.library.id)
        XCTAssertFalse(isMonitored, "Removing a library during an in-flight human save must stop monitoring")
        XCTAssertNil(harness.store.humanSaveRescanTasks[harness.library.id])
        XCTAssertNil(harness.store.humanSavePendingDirtyPaths[harness.library.id])
    }

    func testShutdownMonitoringDuringInFlightHumanSaveStopsMonitoring() async throws {
        let harness = try makeHarness(
            prefix: "HumanSaveShutdownGuard",
            initialFiles: ["a.md": "# Alpha\n\nVersion 1.\n"]
        )
        defer {
            harness.barrier.release()
            harness.store.shutdownMonitoring()
        }

        let docA = DocumentID(libraryID: harness.library.id, relativePath: "a.md")
        harness.barrier.armForNextScan()
        harness.store.reloadAfterHumanSave(docA)
        let rescanTask = try XCTUnwrap(harness.store.humanSaveRescanTasks[harness.library.id])

        var entered = harness.barrier.enteredStream.makeAsyncIterator()
        _ = await entered.next()

        harness.store.shutdownMonitoring()
        harness.barrier.release()
        await rescanTask.value

        let isMonitored = await harness.monitor.isMonitoring(libraryID: harness.library.id)
        XCTAssertFalse(isMonitored, "Shutting down monitoring during an in-flight human save must stop monitoring")
        XCTAssertTrue(harness.store.humanSaveRescanTasks.isEmpty)
        XCTAssertTrue(harness.store.humanSavePendingDirtyPaths.isEmpty)
    }
}
