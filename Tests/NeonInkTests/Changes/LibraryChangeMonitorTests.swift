import CoreServices
import CryptoKit
import Foundation
@testable import NeonInkCore
import Synchronization
import XCTest

final class LibraryChangeMonitorTests: XCTestCase {
    func testPlaceholderCreationUsesLogicalPathForExclusionsAndRescan() {
        let flags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated)
        func classify(_ path: String) -> LibraryInvalidation {
            FSEventsEventClassifier.classify(
                events: [RawFileSystemEvent(path: "/Notes/" + path, flags: flags, eventID: 1)],
                canonicalRootPath: "/Notes", normalizedExclusions: ["Trips/Secret.md"]
            )
        }
        XCTAssertEqual(classify(".Lagoon.md.icloud"), .rescanPaths(["Lagoon.md"]))
        XCTAssertEqual(classify("Trips/.Lagoon.md.icloud"), .rescanPaths(["Trips/Lagoon.md"]))
        XCTAssertEqual(classify("Trips/.Secret.md.icloud"), .ignore)
        XCTAssertEqual(classify("..Hidden.md.icloud"), .ignore)
    }

    func testEventsPreserveCombiningMarksAtFolderBoundaries() {
        let leaf = "\u{0301}Route.md"
        let name = "\u{0301}Trips"
        let flags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        func classify(_ path: String, root: String = "/tmp/Notes") -> LibraryInvalidation {
            FSEventsEventClassifier.classify(
                events: [RawFileSystemEvent(path: path, flags: flags, eventID: 1)],
                canonicalRootPath: root, normalizedExclusions: ["Private"]
            )
        }
        XCTAssertEqual(classify("/private/tmp/Notes/" + leaf), .rescanPaths([leaf]))
        XCTAssertEqual(classify("/tmp/Notes/" + name + "/A.md"), .rescanPaths([name + "/A.md"]))
        XCTAssertEqual(classify("/tmp/Notes/Private/" + leaf), .ignore)
        XCTAssertEqual(classify("/tmp/NotesArchive/" + leaf), .ignore)
        XCTAssertEqual(classify("/tmp/Notes", root: "/tmp/Notes/" + name), .fullRescan(rootChanged: true))
    }

    private final class FakeSource: LibraryEventSource, LibraryObservation {
        let handler = Mutex<(@Sendable (LibraryInvalidation) -> Void)?>(nil)
        let stops = Mutex(0)

        func currentEventID() -> UInt64? { 42 }

        func observe(
            rootPath: String,
            libraryID: UUID,
            normalizedExclusions: [String],
            sinceEventID: UInt64?,
            onChange: @escaping @Sendable (LibraryInvalidation) -> Void
        ) -> (any LibraryObservation)? {
            XCTAssertEqual(sinceEventID, 42)
            handler.withLock { $0 = onChange }
            return self
        }

        func stop() {
            handler.withLock { $0 = nil }
            stops.withLock { $0 += 1 }
        }
    }

    func testEditorSaveAndAtomicWatcherEchoOpenOnlyTheSavedNote() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let path = "Plans/Today.md"
        let id = DocumentID(libraryID: library.id, relativePath: path)
        let url = try writeUTF8("before", to: path, in: root)
        for index in 0..<100 {
            try writeUTF8("reference", to: "Other/Note-\(index).md", in: root)
        }
        let opened = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { path in opened.withLock { $0.append(path) } })
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .zero), scanner: scanner, deliverLiveEvents: false)
        let original = try await monitor.startMonitoring(library).get().snapshot
        XCTAssertEqual(opened.withLock { $0.count }, 101)
        opened.withLock { $0.removeAll() }

        try writeUTF8("saved", to: path, in: root)
        let save = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: [path]).get()
        XCTAssertEqual(opened.withLock { $0 }, [path])
        XCTAssertEqual(save.reconciliation?.modified, [id])
        XCTAssertEqual(save.snapshot.documents[id]?.revision, DocumentRevisionHasher.sha256Hex(data: Data("saved".utf8)))
        XCTAssertEqual(save.snapshot.documents.filter { $0.key != id }, original.documents.filter { $0.key != id })
        XCTAssertEqual(save.snapshot.folderIdentities, original.folderIdentities)
        XCTAssertEqual(save.snapshot.folders, original.folders)
        XCTAssertEqual(save.snapshot.scannedExclusions, library.exclusions)
        opened.withLock { $0.removeAll() }

        let flags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemCreated)
        await monitor.ingestRawFSEventsForTesting([
            RawFileSystemEvent(path: FSEventsEventClassifier.realPath(of: url.path), flags: flags, eventID: 1)
        ], libraryID: library.id)
        let deadline = ContinuousClock.now + .seconds(5)
        while await monitor.snapshot(for: library.id)?.capturedAt == save.snapshot.capturedAt, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let echo = await monitor.snapshot(for: library.id)
        XCTAssertNotEqual(echo?.capturedAt, save.snapshot.capturedAt)
        XCTAssertEqual(echo?.documents, save.snapshot.documents)
        XCTAssertEqual(opened.withLock { $0 }, [path])
        opened.withLock { $0.removeAll() }

        // A second save notification can arrive after another editor changed the bytes.
        let recorder = await EventRecorder.start(stream: monitor.events(replayLatest: false))
        try writeUTF8("external", to: path, in: root)
        await monitor.ingestRawFSEventsForTesting([
            RawFileSystemEvent(path: FSEventsEventClassifier.realPath(of: url.path), flags: flags, eventID: 2)
        ], libraryID: library.id)
        let intervening = await nextEvent(from: recorder)
        XCTAssertEqual(intervening?.snapshot?.documents[id]?.revision, DocumentRevisionHasher.sha256Hex(data: Data("external".utf8)))
        XCTAssertEqual(opened.withLock { $0 }, [path])
        await recorder.stop()
        await monitor.shutdown()
    }

    func testLinkAndWrappedEventFlagsRequireDiscoveryEvenWithFileFlag() {
        for flag in [kFSEventStreamEventFlagItemIsSymlink, kFSEventStreamEventFlagItemIsHardlink,
                     kFSEventStreamEventFlagItemIsLastHardlink, kFSEventStreamEventFlagEventIdsWrapped] {
            let event = RawFileSystemEvent(path: "/Notes/A.md", flags: UInt32(kFSEventStreamEventFlagItemIsFile | flag), eventID: 1)
            XCTAssertEqual(FSEventsEventClassifier.classify(events: [event], canonicalRootPath: "/Notes", normalizedExclusions: []),
                           .fullRescan(rootChanged: false))
        }
    }

    func testCancelledStructuralScanStillRequiresDiscoveryOnNextSave() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("original", to: "A.md", in: root)
        let cancel = Mutex(false)
        let scanner = LibrarySnapshotScanner(afterDiscoveryForTesting: {
            if cancel.withLock({ $0 }) { withUnsafeCurrentTask { $0?.cancel() } }
        })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        _ = try await monitor.startMonitoring(library).get()
        try writeUTF8("new", to: "B.md", in: root)
        cancel.withLock { $0 = true }
        let interrupted = await monitor.rescan(libraryID: library.id, forceFullHash: false, dirtyRelativePaths: ["A.md"])
        XCTAssertEqual(interrupted, .failure(.cancelled))
        cancel.withLock { $0 = false }
        try writeUTF8("saved", to: "A.md", in: root)
        let saved = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]).get()
        XCTAssertEqual(saved.snapshot.sortedItems.map(\.relativePath), ["A.md", "B.md"])
        await monitor.shutdown()
    }

    func testCancellationDuringReplacementWinsOverRootLoss() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        try writeUTF8("original", to: "A.md", in: folder)
        let initial = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { _ in
            try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("Moved"))
            withUnsafeCurrentTask { $0?.cancel() }
        })
        let result = await scanner.scanSnapshot(for: library, reusing: .replacement(initial, path: "A.md"))
        XCTAssertEqual(result, .failure(.cancelled))
    }

    func testReplacementChecksAncestorsAboveUnchangedParent() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let path = "A/B/Note.md"
        try writeUTF8("original", to: path, in: root)
        let scanner = LibrarySnapshotScanner()
        let initial = try await scanner.scanSnapshot(for: library).get()
        try FileManager.default.moveItem(at: root.appendingPathComponent("A"), to: root.appendingPathComponent(".Old"))
        try writeUTF8("new", to: "A/New.md", in: root)
        try FileManager.default.moveItem(at: root.appendingPathComponent(".Old/B"), to: root.appendingPathComponent("A/B"))
        let saved = try await scanner.scanSnapshot(for: library, reusing: .replacement(initial, path: path)).get()
        XCTAssertEqual(saved.documents.count, 2)
        XCTAssertNotEqual(saved.folderIdentities["A"], initial.folderIdentities["A"])
        XCTAssertEqual(saved.folderIdentities["A/B"], initial.folderIdentities["A/B"])
    }

    func testDiscoveryFallbackHashesOnlyAddedOrChangedFiles() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("original", to: "A.md", in: root)
        try writeUTF8("unchanged", to: "B.md", in: root)
        let initial = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
        let added = try writeUTF8("new", to: "C.md", in: root)
        let expanded = try await scanner.scanSnapshot(for: library, reusing: .replacement(initial, path: "C.md")).get()
        XCTAssertEqual(hashes.withLock { $0 }, ["C.md"])
        hashes.withLock { $0.removeAll() }

        try FileManager.default.removeItem(at: added)
        let reduced = try await scanner.scanSnapshot(for: library, reusing: .replacement(expanded, path: "C.md")).get()
        XCTAssertEqual(reduced.documents.count, 2)
        XCTAssertTrue(hashes.withLock { $0.isEmpty })

        let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .local) })
        try await ICloudDrive.$current.withValue(drive) {
            let cloud = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            XCTAssertTrue(cloud.isICloudDrive)
            try writeUTF8("saved", to: "A.md", in: root)
            let saved = try await scanner.scanSnapshot(for: library, reusing: .replacement(cloud, path: "A.md")).get()
            XCTAssertTrue(saved.isICloudDrive)
            XCTAssertEqual(hashes.withLock { $0 }, ["A.md"])
        }
    }

    func testNetworkSaveDiscoversUnreportedChangesAndReusesUnchangedRevisions() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("original", to: "A.md", in: root)
        try writeUTF8("unchanged", to: "B.md", in: root)
        let removed = try writeUTF8("old", to: "C.md", in: root)
        let initial = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        try FileManager.default.removeItem(at: removed)
        try writeUTF8("remote", to: "D.md", in: root)
        try writeUTF8("saved", to: "A.md", in: root)
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashes.withLock { $0.append(path) } },
                                             isLocalVolume: { _ in false })
        let saved = try await scanner.scanSnapshot(for: library, reusing: .replacement(initial, path: "A.md")).get()
        XCTAssertEqual(saved.sortedItems.map(\.relativePath), ["A.md", "B.md", "D.md"])
        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["A.md", "D.md"])
    }

    func testEditorSavePreservesPendingPathsAndDroppedEvents() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .seconds(60)),
                                           scanner: LibrarySnapshotScanner(), deliverLiveEvents: false)
        try writeUTF8("before", to: "A.md", in: root)
        try writeUTF8("before", to: "B.md", in: root)
        _ = try await monitor.startMonitoring(library).get()
        try writeUTF8("saved", to: "A.md", in: root)
        try writeUTF8("external", to: "B.md", in: root)
        await monitor.ingestForTesting(libraryID: library.id) { _, _ in .rescanPaths(["B.md"]) }
        let merged = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]).get()
        XCTAssertEqual(Set(merged.reconciliation?.modified.map(\.relativePath) ?? []), ["A.md", "B.md"])

        try writeUTF8("new", to: "C.md", in: root)
        await monitor.ingestForTesting(libraryID: library.id) { _, _ in .fullRescan(rootChanged: false) }
        let recovered = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]).get()
        XCTAssertEqual(recovered.snapshot.documents.count, 3)
        await monitor.shutdown()
    }

    func testReplacementFallsBackOnRacingRenameSymlinkAndRootSwap() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path)
        let path = "A.md"
        let id = DocumentID(libraryID: library.id, relativePath: path)
        let file = try writeUTF8("one", to: path, in: folder)
        let scanner = LibrarySnapshotScanner()
        let initial = try await scanner.scanSnapshot(for: library).get()
        let race = Mutex(true)
        let racingScanner = LibrarySnapshotScanner(beforeHashForTesting: { _ in
            if race.withLock({ value in defer { value = false }; return value }) {
                try Data("two".utf8).write(to: file, options: .atomic)
            }
        })
        let raced = try await racingScanner.scanSnapshot(for: library, reusing: .replacement(initial, path: path)).get()
        XCTAssertEqual(raced.documents[id]?.revision, DocumentRevisionHasher.sha256Hex(data: Data("two".utf8)))

        let outside = try writeUTF8("outside", to: "Outside.md", in: root)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: outside)
        try writeUTF8("new", to: "B.md", in: folder)
        let linked = try await scanner.scanSnapshot(for: library, reusing: .replacement(raced, path: path)).get()
        XCTAssertEqual(linked.sortedItems.map(\.relativePath), ["B.md"])

        try FileManager.default.moveItem(at: folder, to: root.appendingPathComponent("Old"))
        try writeUTF8("replacement", to: path, in: folder)
        try writeUTF8("new", to: "C.md", in: folder)
        let swapped = try await scanner.scanSnapshot(for: library, reusing: .replacement(raced, path: path)).get()
        XCTAssertEqual(swapped.sortedItems.map(\.relativePath), ["A.md", "C.md"])
        XCTAssertNotEqual(swapped.scannedRootIdentity, raced.scannedRootIdentity)
    }

    func testInjectedSourceDeliversChangesAndStopsWithLibrary() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let source = FakeSource()
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .zero), eventSource: source)
        _ = try await monitor.startMonitoring(library).get()
        let recorder = await EventRecorder.start(stream: monitor.events(replayLatest: false))
        try writeUTF8("new", to: "Note.md", in: root)
        let send = try XCTUnwrap(source.handler.withLock { $0 })
        send(.rescanPaths(["Note.md"]))
        let event = await nextEvent(from: recorder)
        let id = DocumentID(libraryID: library.id, relativePath: "Note.md")
        XCTAssertNotNil(event?.snapshot?.documents[id])
        await monitor.shutdown()
        XCTAssertEqual(source.stops.withLock { $0 }, 1)
        await recorder.stop()
    }

    func testCancelledRescanAllSkipsUnstartedScans() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let monitor = LibraryChangeMonitor(eventSource: nil)
        _ = try await monitor.startMonitoring(library).get()
        let results = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await monitor.rescanAll()
        }.value
        XCTAssertTrue(results.isEmpty)
        await monitor.shutdown()
    }

    func testRescanAllWithoutEventSourceRefreshesAndRecoversOfflineLibraries() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let notes = LibraryRecord(displayName: "Notes", rootPath: root.appendingPathComponent("Notes").path)
        let offline = LibraryRecord(displayName: "External", rootPath: root.appendingPathComponent("External").path)
        try writeUTF8("before", to: "Note.md", in: notes.rootURL)
        let monitor = LibraryChangeMonitor(eventSource: nil)
        _ = try await monitor.startMonitoring(notes).get()
        _ = await monitor.startMonitoring(offline)
        try writeUTF8("after", to: "Note.md", in: notes.rootURL)
        try writeUTF8("back", to: "Recovered.md", in: offline.rootURL)

        let results = await monitor.rescanAll()
        let refreshed = try XCTUnwrap(results[notes.id]).get()
        let recovered = try XCTUnwrap(results[offline.id]).get()
        XCTAssertEqual(refreshed.reconciliation?.modified, [DocumentID(libraryID: notes.id, relativePath: "Note.md")])
        XCTAssertEqual(recovered.snapshot.documents.count, 1)
        XCTAssertNil(recovered.reconciliation)
        await monitor.shutdown()
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkChangesMonitor") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(
        _ content: String,
        to relativePath: String,
        in root: URL,
        atomic: Bool = true
    ) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = Data(content.utf8)
        if atomic {
            try data.write(to: url, options: .atomic)
        } else {
            try data.write(to: url)
        }
        return url
    }

    private func makeFastMonitor(debounceMs: Int = 80) -> LibraryChangeMonitor {
        LibraryChangeMonitor(
            configuration: LibraryChangeMonitorConfiguration(
                debounceInterval: .milliseconds(debounceMs),
                fsEventsLatency: 0.02,
                hashChunkSize: 4096,
                eventBufferLimit: 64
            )
        )
    }

    private actor EventRecorder {
        private var buffer: [LibraryChangeEvent] = []
        private var waiters: [(id: UUID, continuation: CheckedContinuation<LibraryChangeEvent?, Never>)] = []
        private var isFinished = false
        private var pumpTask: Task<Void, Never>?

        static func start(stream: AsyncStream<LibraryChangeEvent>) async -> EventRecorder {
            let recorder = EventRecorder()
            await recorder.beginPumping(stream: stream)
            return recorder
        }

        private func beginPumping(stream: AsyncStream<LibraryChangeEvent>) {
            pumpTask = Task {
                for await event in stream {
                    self.enqueue(event)
                }
                self.finish()
            }
        }

        private func enqueue(_ event: LibraryChangeEvent) {
            if !waiters.isEmpty {
                let waiter = waiters.removeFirst()
                waiter.continuation.resume(returning: event)
            } else {
                buffer.append(event)
            }
        }

        private func finish() {
            isFinished = true
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.continuation.resume(returning: nil)
            }
        }

        private func cancelWaiter(id: UUID) {
            if let index = waiters.firstIndex(where: { $0.id == id }) {
                let waiter = waiters.remove(at: index)
                waiter.continuation.resume(returning: nil)
            }
        }

        func popNext() async -> LibraryChangeEvent? {
            if !buffer.isEmpty {
                return buffer.removeFirst()
            }
            if isFinished || Task.isCancelled {
                return nil
            }
            let waiterID = UUID()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if !buffer.isEmpty {
                        continuation.resume(returning: buffer.removeFirst())
                    } else if isFinished || Task.isCancelled {
                        continuation.resume(returning: nil)
                    } else {
                        waiters.append((id: waiterID, continuation: continuation))
                    }
                }
            } onCancel: {
                Task { await self.cancelWaiter(id: waiterID) }
            }
        }

        func stop() {
            pumpTask?.cancel()
            pumpTask = nil
            finish()
        }
    }

    private func nextEventCollectingSkipped(
        from recorder: EventRecorder,
        timeout: Duration = .seconds(5),
        matching predicate: @escaping @Sendable (LibraryChangeEvent) -> Bool
    ) async -> (event: LibraryChangeEvent?, skipped: [LibraryChangeEvent]) {
        let deadline = ContinuousClock.now + timeout
        var skipped: [LibraryChangeEvent] = []
        while ContinuousClock.now < deadline {
            let remaining = deadline - ContinuousClock.now
            guard remaining > .zero else { break }

            let next: LibraryChangeEvent? = await withTaskGroup(of: LibraryChangeEvent?.self) { group in
                group.addTask {
                    await recorder.popNext()
                }
                group.addTask {
                    try? await Task.sleep(for: remaining)
                    return nil
                }
                let result = await group.next() ?? nil
                group.cancelAll()
                return result
            }

            guard let event = next else { return (nil, skipped) }
            if predicate(event) {
                return (event, skipped)
            }
            skipped.append(event)
        }
        return (nil, skipped)
    }

    private func nextEvent(
        from recorder: EventRecorder,
        timeout: Duration = .seconds(5),
        matching predicate: @escaping @Sendable (LibraryChangeEvent) -> Bool = { _ in true }
    ) async -> LibraryChangeEvent? {
        await nextEventCollectingSkipped(from: recorder, timeout: timeout, matching: predicate).event
    }

    private func snapshotRawDirectory(at root: URL) throws -> [String: String] {
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: root)
        let rootCount = canonical.pathComponents.count
        var result: [String: String] = [:]
        guard let enumerator = FileManager.default.enumerator(at: canonical, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return result
        }
        for case let url as URL in enumerator {
            let rel = url.standardizedFileURL.pathComponents.dropFirst(rootCount).joined(separator: "/")
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            if isDir {
                result[rel] = "dir"
            } else {
                let data = try Data(contentsOf: url)
                result[rel] = DocumentRevisionHasher.sha256Hex(data: data)
            }
        }
        return result
    }

    // MARK: - Initial Baseline, Exclusions, Zero Writes & Link Resolution

    func testInitialBaselineSnapshotExclusionsZeroWritesAndLinkResolution() async throws {
        let workspace = try makeTempDirectory(prefix: "Baseline")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        try writeUTF8("# Index\n\nSee [Guide](docs/Guide.md).\n", to: "Index.md", in: libRoot)
        try writeUTF8("# Guide\n", to: "docs/Guide.md", in: libRoot)
        try writeUTF8("<html><body>Report</body></html>", to: "reports/Bench.html", in: libRoot)
        try writeUTF8("# Skip node_modules\n", to: "node_modules/pkg/README.md", in: libRoot)
        try writeUTF8("# Skip generated\n", to: "docs/generated/API.md", in: libRoot)
        try writeUTF8("# Skip draft glob\n", to: "docs/notes.draft.md", in: libRoot)
        try writeUTF8("# Skip hidden\n", to: ".hidden.md", in: libRoot)

        let beforeInventory = try snapshotRawDirectory(at: libRoot)

        let library = LibraryRecord(
            displayName: "Notes",
            rootPath: libRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["docs/generated", "*.draft.md"]
        )

        let monitor = makeFastMonitor()
        let recorder = await EventRecorder.start(stream: monitor.events(for: library.id))

        let outcome = try await monitor.startMonitoring(library).get()
        XCTAssertTrue(outcome.isBaseline)
        XCTAssertNil(outcome.reconciliation)

        let snapshot = outcome.snapshot
        XCTAssertEqual(snapshot.sortedItems.map(\.relativePath), [
            "docs/Guide.md",
            "Index.md",
            "reports/Bench.html"
        ])

        let indexID = DocumentID(libraryID: library.id, relativePath: "Index.md")
        let guideID = DocumentID(libraryID: library.id, relativePath: "docs/Guide.md")

        XCTAssertEqual(
            snapshot.documents[indexID]?.revision,
            DocumentRevisionHasher.sha256Hex(data: Data("# Index\n\nSee [Guide](docs/Guide.md).\n".utf8))
        )
        XCTAssertNotNil(snapshot.documents[indexID]?.filesystemIdentity)

        // Reuse link resolution with discovered DocumentIDs.
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "docs/Guide.md", from: indexID, in: library),
            .libraryDocument(guideID, fragment: nil)
        )

        // Event stream received `.baseline`.
        let firstEvent = await nextEvent(from: recorder) { _ in true }
        XCTAssertEqual(firstEvent, .baseline(snapshot))

        await monitor.shutdown()
        await recorder.stop()

        // Confirm zero writes inside user library folder.
        XCTAssertEqual(beforeInventory, try snapshotRawDirectory(at: libRoot))
    }

    // MARK: - Cold Start with Persisted Identity & Revision Metadata

    func testColdStartWithSavedBaselineDetectsChangesWhileClosedIncludingRenames() async throws {
        let workspace = try makeTempDirectory(prefix: "ColdStart")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Project", isDirectory: true)
        let metadataFile = workspace.appendingPathComponent("AppSupport/baseline.json", isDirectory: false)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: metadataFile.deletingLastPathComponent(), withIntermediateDirectories: true)

        try writeUTF8("# Keep\n", to: "Keep.md", in: libRoot)
        try writeUTF8("# Edit v1\n", to: "Edit.md", in: libRoot)
        try writeUTF8("# Obsolete\n", to: "Obsolete.md", in: libRoot)
        try writeUTF8("# Pure Rename Body\n", to: "OldName.md", in: libRoot)
        try writeUTF8("# Rename And Edit v1\n", to: "Draft.md", in: libRoot)
        try writeUTF8("# Copy Delete Rename Body\n", to: "CopyOld.md", in: libRoot)

        let library = LibraryRecord(
            displayName: "Project",
            rootPath: libRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["docs/generated"]
        )

        // Run 1: capture baseline and persist outside library.
        let firstMonitor = makeFastMonitor()
        _ = try await firstMonitor.startMonitoring(library).get()
        let maybeSavedBaseline = await firstMonitor.baseline(for: library.id)
        let savedBaseline = try XCTUnwrap(maybeSavedBaseline)
        await firstMonitor.shutdown()

        let encoded = try JSONEncoder().encode(savedBaseline)
        try encoded.write(to: metadataFile, options: .atomic)

        // Simulate app closed: perform filesystem mutations offline.
        try writeUTF8("# Added Offline\n", to: "nested/Added.md", in: libRoot)
        try writeUTF8("# Edit v2\n", to: "Edit.md", in: libRoot)
        try FileManager.default.removeItem(at: libRoot.appendingPathComponent("Obsolete.md"))

        // In-place rename (same inode).
        try FileManager.default.createDirectory(at: libRoot.appendingPathComponent("moved"), withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: libRoot.appendingPathComponent("OldName.md"),
            to: libRoot.appendingPathComponent("moved/NewName.md")
        )

        // In-place rename + in-place edit (same inode, changed content).
        let finalURL = libRoot.appendingPathComponent("moved/Final.md")
        try FileManager.default.moveItem(at: libRoot.appendingPathComponent("Draft.md"), to: finalURL)
        try writeUTF8("# Rename And Edit v2\n", to: "moved/Final.md", in: libRoot, atomic: false)

        // Copy-delete rename (new inode, same content).
        try writeUTF8("# Copy Delete Rename Body\n", to: "moved/CopyNew.md", in: libRoot)
        try FileManager.default.removeItem(at: libRoot.appendingPathComponent("CopyOld.md"))

        // Excluded additions must not show up.
        try writeUTF8("# Ignored\n", to: "docs/generated/Ignored.md", in: libRoot)
        try writeUTF8("# Ignored\n", to: "node_modules/x/Ignored.md", in: libRoot)

        // Run 2: cold start from persisted JSON baseline.
        let reloadedBaseline = try JSONDecoder().decode(LibraryBaseline.self, from: Data(contentsOf: metadataFile))
        let secondMonitor = makeFastMonitor()
        let recorder = await EventRecorder.start(stream: secondMonitor.events(for: library.id))
        let coldOutcome = try await secondMonitor.startMonitoring(library, baseline: reloadedBaseline).get()

        XCTAssertFalse(coldOutcome.isBaseline)
        let rec = try XCTUnwrap(coldOutcome.reconciliation)

        let id = { (rel: String) in DocumentID(libraryID: library.id, relativePath: rel) }
        XCTAssertEqual(rec.added, [id("nested/Added.md")])
        XCTAssertEqual(rec.removed, [id("Obsolete.md")])
        XCTAssertEqual(rec.modified, [id("Edit.md"), id("moved/Final.md")])
        XCTAssertEqual(rec.renamed, [
            id("OldName.md"): id("moved/NewName.md"),
            id("Draft.md"): id("moved/Final.md"),
            id("CopyOld.md"): id("moved/CopyNew.md")
        ])

        let emitted = await nextEvent(from: recorder) { _ in true }
        XCTAssertEqual(emitted, .coldStart(snapshot: coldOutcome.snapshot, reconciliation: rec))

        await secondMonitor.shutdown()
        await recorder.stop()
    }

    // MARK: - Live Recursive FSEvents: Debounce, Atomic Saves, Renames, Deletes, Exclusions

    func testLiveRecursiveFSEventsDebounceAtomicSavesRenamesDeletesAndExclusions() async throws {
        let workspace = try makeTempDirectory(prefix: "LiveFSEvents")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("LiveLib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        try writeUTF8("# Root Note\n", to: "Root.md", in: libRoot)
        try writeUTF8("# Folder Doc\n", to: "docs/Sub.md", in: libRoot)

        let library = LibraryRecord(
            displayName: "LiveLib",
            rootPath: libRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["generated"]
        )
        let id: @Sendable (String) -> DocumentID = { rel in DocumentID(libraryID: library.id, relativePath: rel) }

        let monitor = makeFastMonitor(debounceMs: 150)
        let recorder = await EventRecorder.start(stream: monitor.events(for: library.id))
        _ = try await monitor.startMonitoring(library).get()

        // Drain initial baseline event.
        let baselineEvent = await nextEvent(from: recorder)
        if case .baseline = baselineEvent {
            // ok
        } else {
            XCTFail("Expected initial .baseline event, got \(String(describing: baselineEvent))")
        }

        // 1. Excluded & non-document writes must be ignored by FSEvents classification and
        // never emit `.updated` events or appear in snapshots.
        let excludedGenerated = try writeUTF8("# Excluded\n", to: "generated/Skip.md", in: libRoot)
        let excludedNodeModules = try writeUTF8("# Excluded\n", to: "node_modules/pkg/Skip.md", in: libRoot)
        let nonDocumentText = try writeUTF8("plain text", to: "notes.txt", in: libRoot)
        let canonicalRoot = FSEventsEventClassifier.realPath(of: libRoot.path)
        let normalizedExclusions = LibraryFileSystem.normalizedExclusions(library.exclusions)
        let fileCreatedFlags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated)
        let dirCreatedFlags = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemCreated)
        XCTAssertEqual(
            FSEventsEventClassifier.classify(
                events: [
                    RawFileSystemEvent(
                        path: FSEventsEventClassifier.realPath(of: libRoot.appendingPathComponent("generated").path),
                        flags: dirCreatedFlags,
                        eventID: 1
                    ),
                    RawFileSystemEvent(
                        path: FSEventsEventClassifier.realPath(of: excludedGenerated.path),
                        flags: fileCreatedFlags,
                        eventID: 2
                    ),
                    RawFileSystemEvent(
                        path: FSEventsEventClassifier.realPath(of: excludedNodeModules.path),
                        flags: fileCreatedFlags,
                        eventID: 3
                    ),
                    RawFileSystemEvent(
                        path: FSEventsEventClassifier.realPath(of: nonDocumentText.path),
                        flags: fileCreatedFlags,
                        eventID: 4
                    )
                ],
                canonicalRootPath: canonicalRoot,
                normalizedExclusions: normalizedExclusions
            ),
            .ignore,
            "Excluded/non-document FSEvents must be ignored without scheduling a rescan"
        )

        // 2. Rapid burst of 8 atomic saves + nested create must coalesce into a single `.updated`
        // event carrying only the final revision (no intermediate deliveries and no excluded noise).
        for step in 1...8 {
            try writeUTF8("# Burst \(step)\n", to: "Root.md", in: libRoot, atomic: true)
        }
        try writeUTF8("# Deep New\n", to: "a/b/c/Deep.md", in: libRoot, atomic: true)

        let expectedFinalRevision = DocumentRevisionHasher.sha256Hex(data: Data("# Burst 8\n".utf8))
        let burstEvent = await nextEvent(from: recorder, timeout: .seconds(5))
        guard case .updated(let burstSnapshot, let burstRec) = burstEvent else {
            XCTFail("Expected single coalesced .updated event for burst + nested create, got \(String(describing: burstEvent))")
            await monitor.shutdown()
            await recorder.stop()
            return
        }
        XCTAssertEqual(burstRec.modified, [id("Root.md")])
        XCTAssertEqual(burstRec.added, [id("a/b/c/Deep.md")])
        XCTAssertTrue(burstRec.removed.isEmpty)
        XCTAssertTrue(burstRec.renamed.isEmpty)
        XCTAssertEqual(burstSnapshot.documents[id("Root.md")]?.revision, expectedFinalRevision)
        XCTAssertEqual(
            Set(burstSnapshot.documents.keys),
            [id("Root.md"), id("docs/Sub.md"), id("a/b/c/Deep.md")]
        )

        // 3. Atomic rewrite with identical bytes must NOT emit a false modification, and no
        // trailing duplicate from the rapid burst may arrive.
        // 4. Live directory rename (`docs` -> `guides`) acts as the event barrier and must
        // arrive as the very next event with an unambiguous rename and zero modifications.
        try writeUTF8("# Burst 8\n", to: "Root.md", in: libRoot, atomic: true)
        try FileManager.default.moveItem(
            at: libRoot.appendingPathComponent("docs"),
            to: libRoot.appendingPathComponent("guides")
        )
        let renameEvent = await nextEvent(from: recorder, timeout: .seconds(5))
        guard case .updated(let renameSnapshot, let renameRec) = renameEvent else {
            XCTFail("Expected .updated event with unambiguous folder rename docs/Sub.md -> guides/Sub.md, got \(String(describing: renameEvent))")
            await monitor.shutdown()
            await recorder.stop()
            return
        }
        XCTAssertEqual(renameRec.renamed, [id("docs/Sub.md"): id("guides/Sub.md")])
        XCTAssertTrue(renameRec.added.isEmpty)
        XCTAssertTrue(renameRec.removed.isEmpty)
        XCTAssertTrue(renameRec.modified.isEmpty, "Identical atomic rewrite must not emit spurious modification")
        XCTAssertEqual(renameSnapshot.documents[id("Root.md")]?.revision, expectedFinalRevision)

        // 5. Live file deletion.
        try FileManager.default.removeItem(at: libRoot.appendingPathComponent("a/b/c/Deep.md"))
        let deleteEvent = await nextEvent(from: recorder, timeout: .seconds(5))
        guard case .updated(_, let deleteRec) = deleteEvent else {
            XCTFail("Expected .updated event with deleted a/b/c/Deep.md, got \(String(describing: deleteEvent))")
            await monitor.shutdown()
            await recorder.stop()
            return
        }
        XCTAssertEqual(deleteRec.removed, [id("a/b/c/Deep.md")])
        XCTAssertTrue(deleteRec.added.isEmpty)
        XCTAssertTrue(deleteRec.modified.isEmpty)
        XCTAssertTrue(deleteRec.renamed.isEmpty)

        // Confirm a no-op rescan emits no event and shutdown finishes with `.stopped` and no trailing duplicates.
        let noopRescan = try await monitor.rescan(libraryID: library.id, forceFullHash: true).get()
        XCTAssertEqual(noopRescan.reconciliation?.isEmpty, true)

        await monitor.shutdown()
        let stoppedEvent = await nextEvent(from: recorder, timeout: .seconds(2))
        XCTAssertEqual(stoppedEvent, .stopped(libraryID: library.id))
        let trailingEvent = await nextEvent(from: recorder, timeout: .seconds(2))
        XCTAssertNil(trailingEvent, "No trailing events should arrive after shutdown")
        await recorder.stop()
    }

    // MARK: - Unavailable Scans Never Delete & Reconnect Reconciles Cleanly

    func testUnavailableRootNeverDeletesDocumentsAndReconnectResumesMonitoring() async throws {
        let workspace = try makeTempDirectory(prefix: "Reconnect")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let originalRoot = workspace.appendingPathComponent("Original", isDirectory: true)
        let movedRoot = workspace.appendingPathComponent("Moved", isDirectory: true)
        try FileManager.default.createDirectory(at: originalRoot, withIntermediateDirectories: true)

        try writeUTF8("# Alpha\n", to: "Alpha.md", in: originalRoot)
        try writeUTF8("# Beta\n", to: "sub/Beta.md", in: originalRoot)

        let library = LibraryRecord(displayName: "Portable", rootPath: originalRoot.path)
        let id: @Sendable (String) -> DocumentID = { rel in DocumentID(libraryID: library.id, relativePath: rel) }

        let monitor = makeFastMonitor(debounceMs: 80)
        let recorder = await EventRecorder.start(stream: monitor.events(for: library.id))
        let initialOutcome = try await monitor.startMonitoring(library).get()
        XCTAssertEqual(initialOutcome.snapshot.documents.count, 2)
        _ = await nextEvent(from: recorder) { _ in true } // drain `.baseline`

        // Move the library folder away so the original path becomes unavailable.
        try FileManager.default.moveItem(at: originalRoot, to: movedRoot)

        // Explicit rescan must fail with `.folderUnavailable` and preserve prior snapshot (no deletions!).
        let failedResult = await monitor.rescan(libraryID: library.id)
        if case .failure(.folderUnavailable) = failedResult {
            // expected
        } else {
            XCTFail("Expected .folderUnavailable, got \(failedResult)")
        }

        let preservedSnapshot = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preservedSnapshot?.documents.count, 2, "Unavailable scan must preserve last known snapshot")
        let offlineError = await monitor.unavailableError(for: library.id)
        XCTAssertNotNil(offlineError)

        let unavailEvent = await nextEvent(from: recorder, timeout: .seconds(3)) { event in
            if case .unavailable(let libID, .folderUnavailable) = event {
                return libID == library.id
            }
            return false
        }
        XCTAssertNotNil(unavailEvent)

        // Edit one file at the moved location while disconnected.
        try writeUTF8("# Beta Revised While Disconnected\n", to: "sub/Beta.md", in: movedRoot)

        // Reconnect library to the moved location.
        var reconnectedLibrary = library
        reconnectedLibrary.rootPath = movedRoot.path
        let reconnectOutcome = try await monitor.reconnectLibrary(reconnectedLibrary).get()

        let reconnectRec = try XCTUnwrap(reconnectOutcome.reconciliation)
        XCTAssertTrue(reconnectRec.removed.isEmpty, "Reconnect must not report false deletions")
        XCTAssertTrue(reconnectRec.added.isEmpty)
        XCTAssertEqual(reconnectRec.modified, [id("sub/Beta.md")])
        let postReconnectError = await monitor.unavailableError(for: library.id)
        XCTAssertNil(postReconnectError)

        // Confirm live FSEvents resumed at the reconnected folder.
        try writeUTF8("# Created After Reconnect\n", to: "Gamma.md", in: movedRoot)
        let postReconnectEvent = await nextEvent(from: recorder, timeout: .seconds(5)) { event in
            if case .updated(_, let rec) = event {
                return rec.added.contains(id("Gamma.md"))
            }
            return false
        }
        XCTAssertNotNil(postReconnectEvent, "FSEvents must deliver live updates after reconnect")

        await monitor.shutdown()
        await recorder.stop()
    }

    func testColdStartUnavailableLibraryPreservesSavedBaselineUntilReconnect() async throws {
        let workspace = try makeTempDirectory(prefix: "ColdStartOffline")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let missingRoot = workspace.appendingPathComponent("OfflineVolume", isDirectory: true)
        let restoredRoot = workspace.appendingPathComponent("RestoredVolume", isDirectory: true)
        try FileManager.default.createDirectory(at: restoredRoot, withIntermediateDirectories: true)
        try writeUTF8("# Restored v2\n", to: "Doc.md", in: restoredRoot)

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "Doc.md")
        let savedBaseline = LibraryBaseline(
            libraryID: libID,
            metadata: [
                DocumentRevisionMetadata(
                    documentID: docID,
                    revision: DocumentRevisionHasher.sha256Hex(data: Data("# Restored v1\n".utf8)),
                    filesystemIdentity: nil,
                    fileSize: 14,
                    modifiedAt: nil
                )
            ]
        )

        let offlineLibrary = LibraryRecord(id: libID, displayName: "External", rootPath: missingRoot.path)
        let monitor = makeFastMonitor()
        let recorder = await EventRecorder.start(stream: monitor.events(for: libID))

        let startResult = await monitor.startMonitoring(offlineLibrary, baseline: savedBaseline)
        if case .failure(.folderUnavailable) = startResult {
            // expected
        } else {
            XCTFail("Expected .folderUnavailable on offline cold start")
        }

        // Saved baseline must remain preserved while offline.
        let preservedBaseline = await monitor.baseline(for: libID)
        XCTAssertEqual(preservedBaseline, savedBaseline)

        // Now reconnect to restored folder; should emit `.coldStart` reconciled against preserved baseline.
        var onlineLibrary = offlineLibrary
        onlineLibrary.rootPath = restoredRoot.path
        let reconnectOutcome = try await monitor.reconnectLibrary(onlineLibrary).get()
        XCTAssertEqual(reconnectOutcome.reconciliation?.modified, [docID])

        let coldStartEvent = await nextEvent(from: recorder, timeout: .seconds(3)) { event in
            if case .coldStart(_, let rec) = event {
                return rec.modified == [docID]
            }
            return false
        }
        XCTAssertNotNil(coldStartEvent)

        await monitor.shutdown()
        await recorder.stop()
    }

    func testUnreadableDirectoryReportsErrorWithoutDeletingPreservedSnapshot() async throws {
        // Skip permission-denial assertion only if running as root where chmod 000 is still readable.
        if geteuid() == 0 {
            throw XCTSkip("Skipping chmod 000 unreadability test when running as root.")
        }

        let workspace = try makeTempDirectory(prefix: "Unreadable")
        let libRoot = workspace.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: libRoot.path)
            try? FileManager.default.removeItem(at: workspace)
        }

        try writeUTF8("# Safe\n", to: "Safe.md", in: libRoot)
        let library = LibraryRecord(displayName: "Locked", rootPath: libRoot.path)
        let monitor = makeFastMonitor()

        let initial = try await monitor.startMonitoring(library).get()
        XCTAssertEqual(initial.snapshot.documents.count, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: libRoot.path)
        let failed = await monitor.rescan(libraryID: library.id)
        if case .failure(.unreadable) = failed {
            // expected
        } else {
            XCTFail("Expected .unreadable, got \(failed)")
        }
        let snapshotAfterUnreadable = await monitor.snapshot(for: library.id)
        XCTAssertEqual(snapshotAfterUnreadable?.documents.count, 1)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: libRoot.path)
        let recovered = try await monitor.rescan(libraryID: library.id).get()
        XCTAssertEqual(recovered.snapshot.documents.count, 1)
        XCTAssertEqual(recovered.reconciliation?.isEmpty, true)

        await monitor.shutdown()
    }

    // MARK: - Exclusion Updates, Stop/Cancellation, Off-Main-Thread & Multi-Library Isolation

    func testUpdateLibraryExclusionsReconcilesNewlyExcludedAndIncludedDocuments() async throws {
        let workspace = try makeTempDirectory(prefix: "ExclusionUpdate")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Repo", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try writeUTF8("# Keep\n", to: "Keep.md", in: libRoot)
        try writeUTF8("# Archived\n", to: "archive/Old.md", in: libRoot)

        var library = LibraryRecord(displayName: "Repo", rootPath: libRoot.path)
        let oldID = DocumentID(libraryID: library.id, relativePath: "archive/Old.md")

        let monitor = makeFastMonitor()
        let recorder = await EventRecorder.start(stream: monitor.events(for: library.id))
        let initial = try await monitor.startMonitoring(library).get()
        XCTAssertEqual(initial.snapshot.documents.count, 2)
        _ = await nextEvent(from: recorder) { _ in true } // baseline

        library.exclusions.append("archive")
        let afterExclude = try await monitor.updateLibrary(library).get()
        XCTAssertEqual(afterExclude.reconciliation?.removed, [oldID])
        XCTAssertEqual(afterExclude.snapshot.documents.count, 1)

        library.exclusions.removeAll { $0 == "archive" }
        let afterInclude = try await monitor.updateLibrary(library).get()
        XCTAssertEqual(afterInclude.reconciliation?.added, [oldID])
        XCTAssertEqual(afterInclude.snapshot.documents.count, 2)

        // Confirm live FSEvents remain active after exclusion updates bump watcher generation.
        try writeUTF8("# Post Exclusion Edit\n", to: "archive/Old.md", in: libRoot)
        let liveUpdate = await nextEvent(from: recorder, timeout: .seconds(5)) { event in
            if case .updated(_, let rec) = event {
                return rec.modified.contains(oldID)
            }
            return false
        }
        XCTAssertNotNil(liveUpdate, "Live FSEvents must stay active after updateLibrary changes exclusions")

        await monitor.shutdown()
        await recorder.stop()
    }

    func testStopMonitoringCancelsPendingEventsAndMultiLibraryStreamsStayIsolated() async throws {
        let workspace = try makeTempDirectory(prefix: "StopAndMulti")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        try writeUTF8("# A\n", to: "A.md", in: rootA)
        try writeUTF8("# B\n", to: "B.md", in: rootB)

        let libA = LibraryRecord(displayName: "LibA", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "LibB", rootPath: rootB.path)

        let monitor = makeFastMonitor(debounceMs: 120)
        let recorderA = await EventRecorder.start(stream: monitor.events(for: libA.id))
        let recorderB = await EventRecorder.start(stream: monitor.events(for: libB.id))

        let results = await monitor.startMonitoringLibraries([libA, libB])
        XCTAssertEqual(try results[libA.id]?.get().snapshot.documents.count, 1)
        XCTAssertEqual(try results[libB.id]?.get().snapshot.documents.count, 1)

        _ = await nextEvent(from: recorderA) { _ in true } // baseline A
        _ = await nextEvent(from: recorderB) { _ in true } // baseline B

        // Trigger a change in A and queue a pending FSEvent, then stop monitoring A before debounce completes.
        let editedA = try writeUTF8("# A Changed\n", to: "A.md", in: rootA)
        await monitor.ingestRawFSEventsForTesting(
            [
                RawFileSystemEvent(
                    path: FSEventsEventClassifier.realPath(of: editedA.path),
                    flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified),
                    eventID: 1
                )
            ],
            libraryID: libA.id
        )
        await monitor.stopMonitoring(libraryID: libA.id)

        let stoppedA = await nextEvent(from: recorderA, timeout: .seconds(2))
        XCTAssertEqual(stoppedA, .stopped(libraryID: libA.id))
        let isMonitoringA = await monitor.isMonitoring(libraryID: libA.id)
        XCTAssertFalse(isMonitoringA)

        // Further writes to A must not produce updates, while B continues working cleanly.
        // Waiting for B's live debounced update acts as an event barrier across a full
        // FSEvents + debounce cycle before confirming recorderA stayed silent.
        try writeUTF8("# A After Stop\n", to: "A2.md", in: rootA)
        try writeUTF8("# B Changed\n", to: "B.md", in: rootB)
        let updateB = await nextEvent(from: recorderB, timeout: .seconds(5)) { event in
            if case .updated(_, let rec) = event {
                return rec.modified == [DocumentID(libraryID: libB.id, relativePath: "B.md")]
            }
            return false
        }
        XCTAssertNotNil(updateB)

        await monitor.shutdown()
        let strayA = await nextEvent(from: recorderA, timeout: .seconds(2))
        XCTAssertNil(strayA, "Stopped library A must not emit updates after stopMonitoring")
        await recorderA.stop()
        await recorderB.stop()
    }

    func testScannerCancellationAndMainActorInvocationStayOffMainThread() async throws {
        let workspace = try makeTempDirectory(prefix: "MainActorAndCancel")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("MainTest", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        for index in 0..<25 {
            try writeUTF8("# Note \(index)\n\nBody text \(index)\n", to: "notes/note-\(index).md", in: libRoot)
        }

        let library = LibraryRecord(displayName: "MainTest", rootPath: libRoot.path)
        let scanner = LibrarySnapshotScanner()

        // Invoke from @MainActor to confirm async scanning works seamlessly without blocking or crashing.
        let snapshot: LibrarySnapshot = try await MainActor.run {
            XCTAssertTrue(Thread.isMainThread)
            return Task {
                try await scanner.scanSnapshot(for: library).get()
            }
        }.value
        XCTAssertEqual(snapshot.documents.count, 25)

        // Pre-cancelled task must return `.failure(.cancelled)` immediately.
        let cancelledResult = await Task<Result<LibrarySnapshot, LibraryScanError>, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await scanner.scanSnapshot(for: library)
        }.value
        XCTAssertEqual(cancelledResult, .failure(.cancelled))
    }

    func testOneShotScanAndReconcileAgainstBaseline() async throws {
        let workspace = try makeTempDirectory(prefix: "OneShotReconcile")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("OneShotLib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try writeUTF8("# Initial\n", to: "Doc.md", in: libRoot)

        let library = LibraryRecord(displayName: "OneShotLib", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "Doc.md")

        // Verify one-shot LibrarySnapshotScanner.scanAndReconcile cold-start API directly.
        let scanner = LibrarySnapshotScanner()
        let firstSnapshot = try await scanner.scanSnapshot(for: library).get()
        let baseline = firstSnapshot.baseline
        try writeUTF8("# OneShot v2\n", to: "Doc.md", in: libRoot)
        let oneShotOutcome = try await scanner.scanAndReconcile(library, against: baseline).get()
        XCTAssertFalse(oneShotOutcome.isBaseline)
        XCTAssertEqual(oneShotOutcome.reconciliation?.modified, [docID])
    }

    func testLiveRootRemovalEmitsUnavailableViaFSEventsWithoutDeletingSnapshot() async throws {
        let workspace = try makeTempDirectory(prefix: "LiveRootRemoved")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("WatchRoot", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try writeUTF8("# Important Note\n", to: "Note.md", in: libRoot)

        let library = LibraryRecord(displayName: "WatchRoot", rootPath: libRoot.path)
        let monitor = makeFastMonitor(debounceMs: 80)
        let recorder = await EventRecorder.start(stream: monitor.events(for: library.id))

        let baselineOutcome = try await monitor.startMonitoring(library).get()
        XCTAssertEqual(baselineOutcome.snapshot.documents.count, 1)
        _ = await nextEvent(from: recorder) // drain `.baseline`

        // Delete the root directory itself while FSEvents is actively watching (no manual rescan call).
        try FileManager.default.removeItem(at: libRoot)

        let unavailableEvent = await nextEvent(from: recorder, timeout: .seconds(5)) { event in
            if case .unavailable(let libID, .folderUnavailable) = event {
                return libID == library.id
            }
            return false
        }
        XCTAssertNotNil(unavailableEvent, "Removing watched root must automatically emit .unavailable")

        // Snapshot must remain preserved and never replaced with an empty/deleted snapshot.
        let preserved = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preserved?.documents.count, 1)

        await monitor.shutdown()
        await recorder.stop()
    }

    func testUnreadableNestedDirectoryAndMetadataErrorNeverDeleteTrackedChildAndRecover() async throws {
        if geteuid() == 0 {
            throw XCTSkip("Skipping chmod permission regression test when running as root.")
        }

        let workspace = try makeTempDirectory(prefix: "UnreadableNested")
        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let nestedDir = libRoot.appendingPathComponent("nested", isDirectory: true)
        let excludedLockedDir = libRoot.appendingPathComponent("node_modules/locked", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: excludedLockedDir, withIntermediateDirectories: true)

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nestedDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: excludedLockedDir.path)
            try? FileManager.default.removeItem(at: workspace)
        }

        try writeUTF8("# Root\n", to: "Root.md", in: libRoot)
        try writeUTF8("# Tracked Child\n", to: "nested/Child.md", in: libRoot)
        try writeUTF8("# Excluded Locked\n", to: "node_modules/locked/Ignore.md", in: libRoot)

        // Broken symlink inside library must still be skipped safely without failing scans.
        let brokenLink = libRoot.appendingPathComponent("broken-link.md")
        try FileManager.default.createSymbolicLink(
            at: brokenLink,
            withDestinationURL: libRoot.appendingPathComponent("does-not-exist.md")
        )

        // An unreadable excluded directory must not break normal library scans.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: excludedLockedDir.path)

        let library = LibraryRecord(displayName: "NestedPerms", rootPath: libRoot.path)
        let rootID = DocumentID(libraryID: library.id, relativePath: "Root.md")
        let childID = DocumentID(libraryID: library.id, relativePath: "nested/Child.md")

        let monitor = makeFastMonitor(debounceMs: 80)
        let recorder = await EventRecorder.start(stream: monitor.events(for: library.id))

        let baselineOutcome = try await monitor.startMonitoring(library).get()
        XCTAssertEqual(Set(baselineOutcome.snapshot.documents.keys), [rootID, childID])
        _ = await nextEvent(from: recorder) // drain `.baseline`

        // 1. Make nested directory unreadable (0o000 -> enumerator errorHandler EACCES).
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: nestedDir.path)

        if case .failure(.unreadable) = LibraryFileSystem.scanLibrary(library) {
            // expected
        } else {
            XCTFail("Expected LibraryFileSystem.scanLibrary to fail with .unreadable for chmod 000 nested directory")
        }

        let lockedRescan = await monitor.rescan(libraryID: library.id)
        if case .failure(.unreadable) = lockedRescan {
            // expected
        } else {
            XCTFail("Expected monitor.rescan to fail with .unreadable, got \(lockedRescan)")
        }

        let lockedUnavail = await nextEventCollectingSkipped(from: recorder, timeout: .seconds(3)) { event in
            if case .unavailable(let libID, .unreadable) = event {
                return libID == library.id
            }
            return false
        }
        XCTAssertNotNil(lockedUnavail.event, "Expected .unavailable(.unreadable) when nested directory is unreadable")
        for event in lockedUnavail.skipped {
            if let rec = event.reconciliation {
                XCTAssertTrue(rec.removed.isEmpty, "Unreadable nested folder must never emit deletion: \(event)")
            }
        }

        // Previous successful snapshot must be preserved intact (neither child nor root deleted).
        let preservedAfter000 = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preservedAfter000.map { Set($0.documents.keys) }, [rootID, childID])

        // 2. Make nested directory readable but non-searchable (0o444 -> resourceValues EACCES on child).
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: nestedDir.path)

        if case .failure(.unreadable) = LibraryFileSystem.scanLibrary(library) {
            // expected
        } else {
            XCTFail("Expected LibraryFileSystem.scanLibrary to fail with .unreadable for chmod 444 nested directory")
        }

        let noSearchRescan = await monitor.rescan(libraryID: library.id)
        if case .failure(.unreadable) = noSearchRescan {
            // expected
        } else {
            XCTFail("Expected monitor.rescan to fail with .unreadable for chmod 444 nested directory, got \(noSearchRescan)")
        }

        let preservedAfter444 = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preservedAfter444.map { Set($0.documents.keys) }, [rootID, childID])

        // Confirm the chmod 444 rescan emitted `.unavailable` without any prior deletion event.
        let noSearchUnavail = await nextEventCollectingSkipped(from: recorder, timeout: .seconds(3)) { event in
            if case .unavailable(let libID, .unreadable) = event {
                return libID == library.id
            }
            return false
        }
        XCTAssertNotNil(noSearchUnavail.event, "Expected .unavailable(.unreadable) when nested directory is non-searchable")
        for event in noSearchUnavail.skipped {
            if let rec = event.reconciliation {
                XCTAssertTrue(rec.removed.isEmpty, "Unreadable nested folder must never emit deletion: \(event)")
            }
        }

        // 3. Restore permissions (0o755) -> monitor recovers with zero false deletions.
        // Inspect every event delivered through recovery to confirm no deletion was ever emitted while locked.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nestedDir.path)

        let recovery = await nextEventCollectingSkipped(from: recorder, timeout: .seconds(5)) { event in
            if case .updated(let snap, let rec) = event {
                return Set(snap.documents.keys) == [rootID, childID] && rec.removed.isEmpty
            }
            return false
        }
        for event in recovery.skipped {
            if let rec = event.reconciliation {
                XCTAssertTrue(rec.removed.isEmpty, "Unreadable nested folder must never emit deletion: \(event)")
            }
        }
        XCTAssertNotNil(recovery.event, "Expected automatic recovery .updated event once nested permissions return")

        let recoveredError = await monitor.unavailableError(for: library.id)
        XCTAssertNil(recoveredError)

        // Confirm live edits to the previously inaccessible child work again after recovery.
        try writeUTF8("# Tracked Child Revised\n", to: "nested/Child.md", in: libRoot, atomic: true)
        let postRecoveryEdit = await nextEvent(from: recorder, timeout: .seconds(5)) { event in
            if case .updated(_, let rec) = event {
                return rec.modified == [childID] && rec.removed.isEmpty
            }
            return false
        }
        XCTAssertNotNil(postRecoveryEdit, "Expected live update for child after permission recovery")

        await monitor.shutdown()
        await recorder.stop()
    }

    func testUnreadableNestedFileNeverDeletesOnLiveOrColdStartAndRecovers() async throws {
        if geteuid() == 0 {
            throw XCTSkip("Skipping chmod permission regression test when running as root.")
        }

        let workspace = try makeTempDirectory(prefix: "UnreadableNestedFile")
        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let childURL = try writeUTF8("# Child v1\n", to: "nested/Child.md", in: libRoot)
        try writeUTF8("# Root\n", to: "Root.md", in: libRoot)

        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: childURL.path)
            try? FileManager.default.removeItem(at: workspace)
        }

        let library = LibraryRecord(displayName: "FilePerms", rootPath: libRoot.path)
        let rootID = DocumentID(libraryID: library.id, relativePath: "Root.md")
        let childID = DocumentID(libraryID: library.id, relativePath: "nested/Child.md")

        let scanner = LibrarySnapshotScanner()
        let initialSnapshot = try await scanner.scanSnapshot(for: library).get()
        let savedBaseline = initialSnapshot.baseline

        // Lock child file permissions (0o000).
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: childURL.path)

        // Cold-start scan against saved baseline must fail with .unreadable rather than deleting Child.md.
        let coldResult = await scanner.scanAndReconcile(library, against: savedBaseline)
        if case .failure(.unreadable) = coldResult {
            // expected
        } else {
            XCTFail("Expected cold-start scanAndReconcile to fail with .unreadable, got \(coldResult)")
        }

        // Restore permissions and confirm full recovery with zero deletions.
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: childURL.path)
        let recovered = try await scanner.scanAndReconcile(library, against: savedBaseline).get()
        XCTAssertEqual(Set(recovered.snapshot.documents.keys), [rootID, childID])
        XCTAssertEqual(recovered.reconciliation?.isEmpty, true)
    }
}
