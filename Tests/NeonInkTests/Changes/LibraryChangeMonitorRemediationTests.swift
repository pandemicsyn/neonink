import CoreServices
import Darwin
import Foundation
@testable import NeonInkCore
import Synchronization
import XCTest

final class LibraryChangeMonitorRemediationTests: XCTestCase {
    // MARK: - Helpers

    /// Overwrites an existing file IN PLACE (preserving inode and exact byte count) and restores its
    /// exact original `(atime, mtime)` timestamps down to the nanosecond via `utimensat`.
    private func overwriteInPlacePreservingSizeAndMtime(
        at url: URL,
        newContent: String
    ) throws {
        var beforeStat = stat()
        XCTAssertEqual(Darwin.lstat(url.path, &beforeStat), 0, "lstat failed before overwrite")

        let data = Data(newContent.utf8)
        XCTAssertEqual(Int64(data.count), Int64(beforeStat.st_size), "New content must have identical byte size")

        let fd = Darwin.open(url.path, O_WRONLY)
        XCTAssertGreaterThanOrEqual(fd, 0, "open(O_WRONLY) failed with errno \(errno)")
        defer { _ = Darwin.close(fd) }

        let written = data.withUnsafeBytes { rawBuffer -> Int in
            guard let base = rawBuffer.baseAddress else { return 0 }
            return Darwin.pwrite(fd, base, rawBuffer.count, 0)
        }
        XCTAssertEqual(written, data.count)

        var times = [beforeStat.st_atimespec, beforeStat.st_mtimespec]
        XCTAssertEqual(Darwin.utimensat(AT_FDCWD, url.path, &times, 0), 0, "utimensat failed with errno \(errno)")

        var afterStat = stat()
        XCTAssertEqual(Darwin.lstat(url.path, &afterStat), 0, "lstat failed after overwrite")
        XCTAssertEqual(afterStat.st_dev, beforeStat.st_dev)
        XCTAssertEqual(afterStat.st_ino, beforeStat.st_ino)
        XCTAssertEqual(afterStat.st_size, beforeStat.st_size)
        XCTAssertEqual(afterStat.st_mtimespec.tv_sec, beforeStat.st_mtimespec.tv_sec)
        XCTAssertEqual(afterStat.st_mtimespec.tv_nsec, beforeStat.st_mtimespec.tv_nsec)
    }

    /// Shows that a rescan misses the edit until its invalidation is queued. With a fixed write
    /// generation and no live events, a later rescan can only find it through that queue.
    private func assertRescanMissesUnqueuedEdit(
        _ documentID: DocumentID,
        savedText: String,
        in monitor: LibraryChangeMonitor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let outcome = try await monitor.rescan(libraryID: documentID.libraryID, forceFullHash: false).get()
        XCTAssertEqual(
            outcome.snapshot.documents[documentID]?.revision,
            DocumentRevisionHasher.sha256Hex(data: Data(savedText.utf8)),
            "The scanner found the edit without a queued invalidation",
            file: file,
            line: line
        )
        XCTAssertEqual(outcome.reconciliation?.modified, [], file: file, line: line)
    }

    private func assertSymbolicLink(
        at link: URL, pointsTo target: URL, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path, file: file, line: line
        )
    }

    private func collectEvents(
        count: Int,
        from stream: AsyncStream<LibraryChangeEvent>,
        timeout: Duration = .seconds(3)
    ) async -> [LibraryChangeEvent] {
        await withTaskGroup(of: [LibraryChangeEvent].self) { group in
            group.addTask {
                var collected: [LibraryChangeEvent] = []
                var iterator = stream.makeAsyncIterator()
                while collected.count < count, let event = await iterator.next() {
                    collected.append(event)
                }
                return collected
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
    }

    // MARK: - Cold-start revision reuse

    func testReplacementFallbackRehashesRelocatedRootBehindSymlink() async throws {
        let workspace = try makeTempDirectory(prefix: "RelocatedRoot")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let moved = workspace.appendingPathComponent("Moved", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("saved", to: "A.md", in: root)
        try writeUTF8("before", to: "B.md", in: root)
        let previous = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()

        try FileManager.default.moveItem(at: root, to: moved)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: moved)
        try overwriteInPlacePreservingSizeAndMtime(at: moved.appendingPathComponent("B.md"), newContent: "edited")
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: "A.md")).get()

        XCTAssertEqual(current.scannedRootIdentity, previous.scannedRootIdentity)
        XCTAssertNotEqual(current.rootPath, previous.rootPath)
        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["A.md", "B.md"])
        let sibling = DocumentID(libraryID: library.id, relativePath: "B.md")
        XCTAssertEqual(current.documents[sibling]?.revision, DocumentRevisionHasher.sha256Hex(data: Data("edited".utf8)))
    }

    func testReplacementFallbackRehashesHardLinkSiblingsOnly() async throws {
        let root = try makeTempDirectory(prefix: "HardLinkSiblings")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let file = try writeUTF8("before", to: "A.md", in: root)
        try FileManager.default.linkItem(at: file, to: root.appendingPathComponent("B.md"))
        try writeUTF8("unchanged", to: "C.md", in: root)
        let previous = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()

        try overwriteInPlacePreservingSizeAndMtime(at: file, newContent: "edited")
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
        let current = try await scanner.scanSnapshot(for: library, reusing: .replacement(previous, path: "A.md")).get()

        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["A.md", "B.md"])
        for path in ["A.md", "B.md"] {
            let id = DocumentID(libraryID: library.id, relativePath: path)
            XCTAssertEqual(current.documents[id]?.revision, DocumentRevisionHasher.sha256Hex(data: Data("edited".utf8)))
        }
    }

    func testColdStartOnlyHashesChangedFilesAndExplicitRefreshStillHashesAll() async throws {
        let root = try makeTempDirectory(prefix: "LaunchCache")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("same", to: "Keep.md", in: root)
        let touched = try writeUTF8("same", to: "Touch.md", in: root)
        let replaced = try writeUTF8("old", to: "Replace.md", in: root)
        let removed = try writeUTF8("remove", to: "Gone.md", in: root)

        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(
            beforeHashForTesting: { path in hashes.withLock { $0.append(path) } },
            readWriteGeneration: { _ in 42 }
        )
        let first = try await scanner.scanSnapshot(for: library).get()
        let encoded = try JSONEncoder().encode(first.baseline)
        let baseline = try JSONDecoder().decode(LibraryBaseline.self, from: encoded)
        XCTAssertEqual(baseline, first.baseline)
        XCTAssertEqual(hashes.withLock { $0.count }, 4)
        hashes.withLock { $0.removeAll() }

        // Keep the write counter fixed to exercise the independent mtime and identity checks.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)], ofItemAtPath: touched.path)
        var original = stat()
        XCTAssertEqual(Darwin.lstat(replaced.path, &original), 0)
        try writeUTF8("new", to: "Replace.md", in: root)
        var times = [original.st_atimespec, original.st_mtimespec]
        XCTAssertEqual(Darwin.utimensat(AT_FDCWD, replaced.path, &times, 0), 0)
        try FileManager.default.removeItem(at: removed)
        try writeUTF8("<p>New</p>", to: "New.html", in: root)

        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let launch = try await monitor.startMonitoring(library, baseline: baseline).get()
        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["New.html", "Replace.md", "Touch.md"])
        let changes = try XCTUnwrap(launch.reconciliation)
        XCTAssertEqual(changes.modified.map(\.relativePath), ["Replace.md"])
        XCTAssertEqual(changes.added.map(\.relativePath), ["New.html"])
        XCTAssertEqual(changes.removed.map(\.relativePath), ["Gone.md"])
        hashes.withLock { $0.removeAll() }
        let refreshed = try await monitor.rescan(libraryID: library.id).get()
        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["Keep.md", "New.html", "Replace.md", "Touch.md"])
        XCTAssertEqual(refreshed.snapshot.baseline, launch.snapshot.baseline)
        await monitor.shutdown()
    }

    func testColdStartDetectsSameSizeSameMtimeEditAndFallsBackWithoutReliableEvidence() async throws {
        let root = try makeTempDirectory(prefix: "LaunchCounter")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let url = try writeUTF8("[a](a.md)", to: "Doc.md", in: root)
        let id = DocumentID(libraryID: library.id, relativePath: "Doc.md")
        let hashes = Mutex(0)
        let counter = Mutex<UInt32?>(10)
        let scanner = LibrarySnapshotScanner(
            beforeHashForTesting: { _ in hashes.withLock { $0 += 1 } },
            readWriteGeneration: { _ in counter.withLock { $0 } }
        )
        let first = try await scanner.scanSnapshot(for: library).get()
        let saved = try XCTUnwrap(first.baseline.documents[id])
        try overwriteInPlacePreservingSizeAndMtime(at: url, newContent: "[b](b.md)")
        let expected = DocumentRevisionHasher.sha256Hex(data: Data("[b](b.md)".utf8))

        // Discovery can run before this file's own event arrives. Even a path
        // outside the dirty set needs a matching counter before reusing its digest.
        counter.withLock { $0 = 11 }
        let discovered = try await scanner.scanSnapshot(
            for: library, reusing: .live(first, dirtyPaths: ["Other.md"])
        ).get()
        XCTAssertEqual(discovered.documents[id]?.revision, expected)
        XCTAssertEqual(discovered.baseline.documents[id]?.fileVersion?.writeGeneration, 11)
        XCTAssertEqual(hashes.withLock { $0 }, 2)
        for generation: UInt32? in [11, 0, nil] {
            counter.withLock { $0 = generation }
            let result = try await scanner.scanAndReconcile(library, against: first.baseline).get()
            XCTAssertEqual(result.reconciliation?.modified, [id])
            XCTAssertEqual(result.snapshot.documents[id]?.revision, expected)
            if (generation ?? 0) == 0 {
                XCTAssertNil(result.snapshot.baseline.documents[id]?.fileVersion)
            }
        }

        // Legacy state has an identity, size, date and hash but no precise file version.
        let legacy = DocumentRevisionMetadata(
            documentID: id, revision: saved.revision, filesystemIdentity: saved.filesystemIdentity,
            fileSize: saved.fileSize, modifiedAt: saved.modifiedAt
        )
        counter.withLock { $0 = 10 }
        let baseline = LibraryBaseline(libraryID: library.id, metadata: [legacy])
        let upgraded = try await scanner.scanAndReconcile(library, against: baseline).get()
        XCTAssertEqual(upgraded.snapshot.documents[id]?.revision, expected)
        XCTAssertNotNil(upgraded.snapshot.baseline.documents[id]?.fileVersion)
        _ = try await scanner.scanAndReconcile(library, against: upgraded.snapshot.baseline).get()
        XCTAssertEqual(hashes.withLock { $0 }, 6)

        // A damaged digest must be repaired even when the filesystem evidence matches.
        var damaged = DocumentRevisionMetadata(
            documentID: id, revision: "invalid", filesystemIdentity: saved.filesystemIdentity,
            fileSize: saved.fileSize, modifiedAt: saved.modifiedAt
        )
        damaged.fileVersion = saved.fileVersion
        let repaired = try await scanner.scanAndReconcile(
            library, against: LibraryBaseline(libraryID: library.id, metadata: [damaged])
        ).get()
        XCTAssertEqual(repaired.snapshot.documents[id]?.revision, expected)
        XCTAssertEqual(hashes.withLock { $0 }, 7)
    }

    func testChangingGenerationDuringBothHashAttemptsNeverSeedsTheNextLaunch() async throws {
        let root = try makeTempDirectory(prefix: "UnstableLaunch")
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("text", to: "Doc.md", in: root)
        let calls = Mutex<UInt32>(0)
        let scanner = LibrarySnapshotScanner(readWriteGeneration: { _ in
            calls.withLock { $0 += 1; return $0 }
        })
        let snapshot = try await scanner.scanSnapshot(for: library).get()
        XCTAssertEqual(calls.withLock { $0 }, 3)
        XCTAssertNil(try XCTUnwrap(snapshot.documents.values.first).fileVersion)
        XCTAssertNil(try XCTUnwrap(snapshot.baseline.documents.values.first).fileVersion)
        XCTAssertNil(snapshot.scanGeneration)
    }

    // MARK: - B4: Late Subscription & Startup Ordering

    func testLateSubscriberReceivesReplayedBaselineColdStartAndUnavailableEventsDeterministically() async throws {
        let workspace = try makeTempDirectory(prefix: "LateSubscribe")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let emptyRoot = workspace.appendingPathComponent("EmptyLib", isDirectory: true)
        let coldRoot = workspace.appendingPathComponent("ColdLib", isDirectory: true)
        let missingRoot = workspace.appendingPathComponent("MissingLib", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyRoot, withIntermediateDirectories: true)
        try writeUTF8("# Revised Offline\n", to: "Doc.md", in: coldRoot)

        let emptyLib = LibraryRecord(displayName: "Empty", rootPath: emptyRoot.path)
        let coldLib = LibraryRecord(displayName: "Cold", rootPath: coldRoot.path)
        let missingLib = LibraryRecord(displayName: "Missing", rootPath: missingRoot.path)

        let coldDocID = DocumentID(libraryID: coldLib.id, relativePath: "Doc.md")
        let priorBaseline = LibraryBaseline(
            libraryID: coldLib.id,
            metadata: [
                DocumentRevisionMetadata(
                    documentID: coldDocID,
                    revision: DocumentRevisionHasher.sha256Hex(data: Data("# Original\n".utf8)),
                    filesystemIdentity: nil,
                    fileSize: 11,
                    modifiedAt: nil
                )
            ]
        )

        // Deliberately use eventBufferLimit = 1 to verify replay across 3 libraries does not drop any initial event.
        let monitor = LibraryChangeMonitor(
            configuration: LibraryChangeMonitorConfiguration(
                debounceInterval: .milliseconds(80),
                fsEventsLatency: 0.02,
                hashChunkSize: 4096,
                eventBufferLimit: 1
            )
        )

        // Complete all three scans BEFORE any subscriber attaches.
        let emptyOutcome = try await monitor.startMonitoring(emptyLib, baseline: nil).get()
        let coldOutcome = try await monitor.startMonitoring(coldLib, baseline: priorBaseline).get()
        let missingResult = await monitor.startMonitoring(missingLib, baseline: nil)
        guard case .failure(.folderUnavailable) = missingResult else {
            XCTFail("Expected missing library scan to fail with .folderUnavailable, got \(missingResult)")
            await monitor.shutdown()
            return
        }

        // Late global subscriber must receive all three latest events in deterministic chronological order.
        let globalStream = await monitor.events()
        let replayedAll = await collectEvents(count: 3, from: globalStream, timeout: .seconds(2))
        guard replayedAll.count == 3 else {
            await monitor.shutdown()
            return XCTFail("Expected three replayed events, got \(replayedAll.count)")
        }
        XCTAssertEqual(replayedAll[0], .baseline(emptyOutcome.snapshot))
        XCTAssertEqual(
            replayedAll[1],
            .coldStart(
                snapshot: coldOutcome.snapshot,
                reconciliation: try XCTUnwrap(coldOutcome.reconciliation)
            )
        )
        if case .unavailable(let libID, .folderUnavailable) = replayedAll[2] {
            XCTAssertEqual(libID, missingLib.id)
        } else {
            XCTFail("Expected third replayed event to be .unavailable for missingLib, got \(replayedAll[2])")
        }

        // Per-library late subscriber receives only that library's latest event.
        let perLibStream = await monitor.events(for: emptyLib.id)
        let replayedSingle = await nextLibraryEvent(from: perLibStream, timeout: .seconds(2))
        XCTAssertEqual(replayedSingle, .baseline(emptyOutcome.snapshot))

        // Explicit replayLatest: false receives no past events, only future ones.
        let noReplayGlobalStream = await monitor.events(replayLatest: false)
        let noReplayStream = await monitor.events(for: emptyLib.id, replayLatest: false)

        // Stopping a library delivers `.stopped` as the first event on both non-replaying streams
        // (proving no prior replay was buffered) and removes it from future late-subscriber replays.
        await monitor.stopMonitoring(libraryID: emptyLib.id)
        let firstNoReplayGlobalEvent = await nextLibraryEvent(from: noReplayGlobalStream, timeout: .seconds(2))
        XCTAssertEqual(
            firstNoReplayGlobalEvent,
            .stopped(libraryID: emptyLib.id),
            "Global replayLatest: false must not replay prior events and must deliver future events"
        )
        let firstNoReplayEvent = await nextLibraryEvent(from: noReplayStream, timeout: .seconds(2))
        XCTAssertEqual(
            firstNoReplayEvent,
            .stopped(libraryID: emptyLib.id),
            "Per-library replayLatest: false must not replay prior events and must deliver future events"
        )

        let postStopStream = await monitor.events(for: emptyLib.id)
        await monitor.shutdown()
        let postStopEvent = await nextLibraryEvent(from: postStopStream, timeout: .seconds(2))
        XCTAssertNil(postStopEvent, "Stopped library must not replay to new late subscribers")
    }

    func testConcurrentStartupAndSubscriptionNeverDropsOrDuplicatesBaselineAcross25Iterations() async throws {
        let workspace = try makeTempDirectory(prefix: "StartupRace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        for iteration in 0..<25 {
            let libRoot = workspace.appendingPathComponent("Iter-\(iteration)", isDirectory: true)
            try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
            let hasFile = (iteration % 2 == 1)
            if hasFile {
                try writeUTF8("# Iteration \(iteration)\n", to: "Note.md", in: libRoot)
            }

            let library = LibraryRecord(displayName: "Iter-\(iteration)", rootPath: libRoot.path)
            let monitor = LibraryChangeMonitor(
                configuration: LibraryChangeMonitorConfiguration(
                    debounceInterval: .seconds(60),
                    fsEventsLatency: 0.05,
                    hashChunkSize: 4096,
                    eventBufferLimit: 16
                )
            )

            // Race subscription creation and startMonitoring in separate unstructured tasks,
            // mirroring the B4 startup interleaving.
            let subscribeTask = Task {
                await monitor.events()
            }
            let startTask = Task {
                await monitor.startMonitoring(library, baseline: nil)
            }

            let stream = await subscribeTask.value
            let startResult = await startTask.value
            let expectedSnapshot = try startResult.get().snapshot
            XCTAssertEqual(expectedSnapshot.documents.count, hasFile ? 1 : 0)

            let firstEvent = await nextLibraryEvent(from: stream, timeout: .seconds(2))
            XCTAssertEqual(
                firstEvent,
                .baseline(expectedSnapshot),
                "Iteration \(iteration) dropped or mismatched .baseline event"
            )

            // Verify no duplicate .baseline event was queued and subsequent rescans still deliver.
            try writeUTF8("# FollowUp \(iteration)\n", to: "Added.md", in: libRoot)
            let rescanOutcome = try await monitor.rescan(libraryID: library.id, forceFullHash: true).get()
            let secondEvent = await nextLibraryEvent(from: stream, timeout: .seconds(2))
            XCTAssertEqual(
                secondEvent,
                .updated(
                    snapshot: rescanOutcome.snapshot,
                    reconciliation: try XCTUnwrap(rescanOutcome.reconciliation)
                ),
                "Iteration \(iteration) should deliver .updated immediately after single .baseline (no duplicate baseline)"
            )

            await monitor.shutdown()
        }
    }

    // MARK: - B5: Preservation of Pending Dirty Paths & Full-Scan Flags Across rescan(forceFullHash: false)

    func testRescanWithoutForceFullHashPreservesQueuedDirtyPathForSameSizeSameMtimeEdit() async throws {
        let workspace = try makeTempDirectory(prefix: "RescanDirtyPath")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)

        let docURL = try writeUTF8("alpha-1111", to: "Doc.md", in: libRoot)
        try writeUTF8("bravo-2222", to: "Untouched.md", in: libRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "Doc.md")

        // Use a 60s debounce interval so queued FSEvents remain pending until rescan() runs.
        let hashes = Mutex<[String]>([])
        let monitor = LibraryChangeMonitor(
            configuration: LibraryChangeMonitorConfiguration(
                debounceInterval: .seconds(60),
                fsEventsLatency: 0.05,
                hashChunkSize: 4096,
                eventBufferLimit: 16
            ),
            scanner: LibrarySnapshotScanner(
                chunkSize: 4096,
                beforeHashForTesting: { path in hashes.withLock { $0.append(path) } },
                readWriteGeneration: { _ in 42 }
            ),
            deliverLiveEvents: false
        )

        let stream = await monitor.events(for: library.id)
        let initial = try await monitor.startMonitoring(library).get()
        let baselineEvent = await nextLibraryEvent(from: stream)
        XCTAssertEqual(baselineEvent, .baseline(initial.snapshot))

        let initialRevision = initial.snapshot.documents[docID]?.revision
        XCTAssertEqual(initialRevision, DocumentRevisionHasher.sha256Hex(data: Data("alpha-1111".utf8)))

        // Mutate Doc.md in place with identical size and exact restored mtime.
        try overwriteInPlacePreservingSizeAndMtime(at: docURL, newContent: "alpha-9999")
        hashes.withLock { $0.removeAll() }
        try await assertRescanMissesUnqueuedEdit(docID, savedText: "alpha-1111", in: monitor)
        XCTAssertEqual(hashes.withLock { $0 }, [])
        let updates = await monitor.events(for: library.id, replayLatest: false)

        // Queue a dirty-path FSEvent before debounce fires. The path is pending once this call returns.
        let canonicalDocPath = FSEventsEventClassifier.realPath(of: docURL.path)
        await monitor.ingestRawFSEventsForTesting(
            [
                RawFileSystemEvent(
                    path: canonicalDocPath,
                    flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
                )
            ],
            libraryID: library.id
        )

        // Calling rescan(forceFullHash: false) must preserve the queued dirty path and rehash Doc.md.
        let rescanOutcome = try await monitor.rescan(libraryID: library.id, forceFullHash: false).get()
        let expectedNewRevision = DocumentRevisionHasher.sha256Hex(data: Data("alpha-9999".utf8))

        XCTAssertEqual(rescanOutcome.snapshot.documents[docID]?.revision, expectedNewRevision)
        XCTAssertEqual(rescanOutcome.reconciliation?.modified, [docID])
        XCTAssertEqual(hashes.withLock { $0 }, ["Doc.md"], "Only the queued path needs another hash")

        let updatedEvent = await nextLibraryEvent(from: updates)
        XCTAssertEqual(
            updatedEvent,
            .updated(
                snapshot: rescanOutcome.snapshot,
                reconciliation: try XCTUnwrap(rescanOutcome.reconciliation)
            )
        )

        await monitor.shutdown()
    }

    func testRescanWithoutForceFullHashPreservesQueuedFullScanFlagsForSameSizeSameMtimeEdit() async throws {
        let fullScanTriggerFlags: [(name: String, flags: UInt32, relativePath: String)] = [
            ("UserDropped", UInt32(kFSEventStreamEventFlagUserDropped), "Doc.md"),
            ("KernelDropped", UInt32(kFSEventStreamEventFlagKernelDropped), "Doc.md"),
            ("DirectoryEvent", UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemModified), "sub")
        ]

        let workspace = try makeTempDirectory(prefix: "RescanFullScanFlag")
        defer { try? FileManager.default.removeItem(at: workspace) }

        for (index, trigger) in fullScanTriggerFlags.enumerated() {
            let libRoot = workspace.appendingPathComponent("Lib-\(trigger.name)-\(index)", isDirectory: true)

            let docURL = try writeUTF8("delta-1111", to: "sub/Doc.md", in: libRoot)
            try writeUTF8("echo-2222", to: "Other.md", in: libRoot)
            let library = LibraryRecord(displayName: trigger.name, rootPath: libRoot.path)
            let docID = DocumentID(libraryID: library.id, relativePath: "sub/Doc.md")

            let hashes = Mutex<[String]>([])
            let monitor = LibraryChangeMonitor(
                configuration: LibraryChangeMonitorConfiguration(
                    debounceInterval: .seconds(60),
                    fsEventsLatency: 0.05,
                    hashChunkSize: 4096,
                    eventBufferLimit: 16
                ),
                scanner: LibrarySnapshotScanner(
                    chunkSize: 4096,
                    beforeHashForTesting: { path in hashes.withLock { $0.append(path) } },
                    readWriteGeneration: { _ in 42 }
                ),
                deliverLiveEvents: false
            )

            _ = try await monitor.startMonitoring(library).get()

            try overwriteInPlacePreservingSizeAndMtime(at: docURL, newContent: "delta-7777")
            hashes.withLock { $0.removeAll() }
            try await assertRescanMissesUnqueuedEdit(docID, savedText: "delta-1111", in: monitor)
            XCTAssertEqual(hashes.withLock { $0 }, [], trigger.name)

            let eventPath = FSEventsEventClassifier.realPath(
                of: libRoot.appendingPathComponent(trigger.relativePath).path
            )
            await monitor.ingestRawFSEventsForTesting(
                [RawFileSystemEvent(path: eventPath, flags: trigger.flags)],
                libraryID: library.id
            )

            let outcome = try await monitor.rescan(libraryID: library.id, forceFullHash: false).get()
            let expectedRevision = DocumentRevisionHasher.sha256Hex(data: Data("delta-7777".utf8))
            XCTAssertEqual(
                outcome.snapshot.documents[docID]?.revision,
                expectedRevision,
                "rescan(forceFullHash: false) dropped pending full-scan flag for \(trigger.name)"
            )
            XCTAssertEqual(outcome.reconciliation?.modified, [docID])
            XCTAssertEqual(hashes.withLock { $0.sorted() }, ["Other.md", "sub/Doc.md"], "\(trigger.name) needs a full scan")

            await monitor.shutdown()
        }
    }

    func testRescanWithoutForceFullHashPreservesInvalidationsFromSupersededAndCancelledScans() async throws {
        let workspace = try makeTempDirectory(prefix: "RescanInFlightPreserve")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)

        let docURL = try writeUTF8("gamma-1111", to: "Doc.md", in: libRoot)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "Doc.md")

        // The scanner's synchronous hook runs on a detached worker. Only that
        // worker pauses, and only until cancellation reaches the actual scan.
        let nextPause = Mutex<XCTestExpectation?>(nil)
        let scanner = LibrarySnapshotScanner(chunkSize: 4096, beforeOpenFileForTesting: { _ in
            let entered = nextPause.withLock { expectation in
                defer { expectation = nil }
                return expectation
            }
            guard let entered else { return }
            entered.fulfill()
            let deadline = ContinuousClock.now + .seconds(5)
            while !Task.isCancelled, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            XCTAssertTrue(Task.isCancelled, "The paused worker was never cancelled")
        }, readWriteGeneration: { _ in 42 })
        let monitor = LibraryChangeMonitor(
            configuration: LibraryChangeMonitorConfiguration(
                debounceInterval: .milliseconds(20),
                fsEventsLatency: 0.05,
                hashChunkSize: 4096,
                eventBufferLimit: 16
            ),
            scanner: scanner,
            deliverLiveEvents: false
        )

        _ = try await monitor.startMonitoring(library).get()

        // Part 1: Superseded in-flight scan's dirty path must be inherited by rescan(forceFullHash: false).
        try overwriteInPlacePreservingSizeAndMtime(at: docURL, newContent: "gamma-2222")
        try await assertRescanMissesUnqueuedEdit(docID, savedText: "gamma-1111", in: monitor)
        let debounced = expectation(description: "Debounced scan entered scanner")
        nextPause.withLock { $0 = debounced }

        let canonicalDocPath = FSEventsEventClassifier.realPath(of: docURL.path)
        await monitor.ingestRawFSEventsForTesting(
            [
                RawFileSystemEvent(
                    path: canonicalDocPath,
                    flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
                )
            ],
            libraryID: library.id
        )

        await fulfillment(of: [debounced], timeout: 5)
        let supersededOutcome = try await monitor.rescan(libraryID: library.id, forceFullHash: false).get()
        XCTAssertEqual(
            supersededOutcome.snapshot.documents[docID]?.revision,
            DocumentRevisionHasher.sha256Hex(data: Data("gamma-2222".utf8))
        )
        XCTAssertEqual(supersededOutcome.reconciliation?.modified, [docID])

        // Part 2: Externally cancelled full rescan must preserve full-scan invalidation for the next incremental rescan.
        try overwriteInPlacePreservingSizeAndMtime(at: docURL, newContent: "gamma-3333")
        try await assertRescanMissesUnqueuedEdit(docID, savedText: "gamma-2222", in: monitor)
        let full = expectation(description: "Full rescan entered scanner")
        nextPause.withLock { $0 = full }

        let cancelledScanTask = Task {
            await monitor.rescan(libraryID: library.id, forceFullHash: true)
        }
        await fulfillment(of: [full], timeout: 5)
        cancelledScanTask.cancel()

        let cancelledResult = await cancelledScanTask.value
        XCTAssertEqual(cancelledResult, .failure(.cancelled))

        // Next incremental rescan must inherit the preserved full-scan invalidation and detect gamma-3333.
        let followUpOutcome = try await monitor.rescan(libraryID: library.id, forceFullHash: false).get()
        XCTAssertEqual(
            followUpOutcome.snapshot.documents[docID]?.revision,
            DocumentRevisionHasher.sha256Hex(data: Data("gamma-3333".utf8))
        )
        XCTAssertEqual(followUpOutcome.reconciliation?.modified, [docID])

        await monitor.shutdown()
    }

    // MARK: - F1: Safe File Handling (TOCTOU, Symlink Swaps, FIFOs, FD-Bound Stat+Hash)

    func testScannerSkipsLeafSymlinkSwappedBetweenDiscoveryAndOpenWithoutReadingOutsideTarget() async throws {
        let workspace = try makeTempDirectory(prefix: "LeafSymlinkSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("Outside", isDirectory: true)

        let outsideSecret = try writeUTF8("TOP-SECRET-OUTSIDE-CONTENT", to: "secret.md", in: outsideDir)
        let targetNote = try writeUTF8("# Safe Before Swap\n", to: "Note.md", in: libRoot)
        try writeUTF8("# Untouched Safe\n", to: "Safe.md", in: libRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let safeID = DocumentID(libraryID: library.id, relativePath: "Safe.md")
        let noteID = DocumentID(libraryID: library.id, relativePath: "Note.md")

        let swap = MidScanSwap()
        let scanner = LibrarySnapshotScanner(
            chunkSize: 4096,
            beforeOpenFileForTesting: { relativePath in
                guard relativePath == "Note.md" else { return }
                swap.perform {
                    try FileManager.default.removeItem(at: targetNote)
                    try FileManager.default.createSymbolicLink(atPath: targetNote.path, withDestinationPath: outsideSecret.path)
                }
            }
        )

        let snapshot = try await scanner.scanSnapshot(for: library).get()
        try swap.requireCompletedOnce()
        try assertSymbolicLink(at: targetNote, pointsTo: outsideSecret)
        XCTAssertEqual(Set(snapshot.documents.keys), [safeID])
        XCTAssertNil(snapshot.documents[noteID], "Leaf symlink swapped mid-scan must be skipped")
        let outsideHash = DocumentRevisionHasher.sha256Hex(data: Data("TOP-SECRET-OUTSIDE-CONTENT".utf8))
        XCTAssertFalse(snapshot.documents.values.contains { $0.revision == outsideHash })
    }

    func testScannerSkipsIntermediateDirectorySymlinkSwappedBetweenDiscoveryAndOpen() async throws {
        let workspace = try makeTempDirectory(prefix: "DirSymlinkSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let outsideDir = workspace.appendingPathComponent("OutsideDir", isDirectory: true)

        try writeUTF8("ESCAPED-DIRECTORY-SECRET", to: "Note.md", in: outsideDir)
        try writeUTF8("# Nested Safe Before Swap\n", to: "nested/Note.md", in: libRoot)
        try writeUTF8("# Root Safe\n", to: "Safe.md", in: libRoot)

        let nestedDir = libRoot.appendingPathComponent("nested", isDirectory: true)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let safeID = DocumentID(libraryID: library.id, relativePath: "Safe.md")
        let nestedID = DocumentID(libraryID: library.id, relativePath: "nested/Note.md")

        let swap = MidScanSwap()
        let scanner = LibrarySnapshotScanner(
            chunkSize: 4096,
            beforeOpenFileForTesting: { relativePath in
                guard relativePath == "nested/Note.md" else { return }
                swap.perform {
                    try FileManager.default.removeItem(at: nestedDir)
                    try FileManager.default.createSymbolicLink(atPath: nestedDir.path, withDestinationPath: outsideDir.path)
                }
            }
        )

        let snapshot = try await scanner.scanSnapshot(for: library).get()
        try swap.requireCompletedOnce()
        try assertSymbolicLink(at: nestedDir, pointsTo: outsideDir)
        XCTAssertEqual(Set(snapshot.documents.keys), [safeID])
        XCTAssertNil(snapshot.documents[nestedID], "Intermediate directory symlink swapped mid-scan must be skipped")
        let outsideHash = DocumentRevisionHasher.sha256Hex(data: Data("ESCAPED-DIRECTORY-SECRET".utf8))
        XCTAssertFalse(snapshot.documents.values.contains { $0.revision == outsideHash })
    }

    /// An absent path produces the same scan as a rejected substitution. The swap check has to tell them apart.
    func testMidScanSwapCheckRejectsAHalfFinishedSubstitution() async throws {
        let workspace = try makeTempDirectory(prefix: "HalfSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let targetNote = try writeUTF8("# Before\n", to: "Note.md", in: workspace)
        try writeUTF8("# Safe\n", to: "Safe.md", in: workspace)
        let library = LibraryRecord(displayName: "Lib", rootPath: workspace.path)
        let safeID = DocumentID(libraryID: library.id, relativePath: "Safe.md")

        let swap = MidScanSwap()
        XCTAssertThrowsError(try swap.requireCompletedOnce(), "A hook that never ran must not count")
        let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { relativePath in
            guard relativePath == "Note.md" else { return }
            swap.perform {
                try FileManager.default.removeItem(at: targetNote)
                try FileManager.default.createSymbolicLink(
                    atPath: workspace.appendingPathComponent("missing/Note.md").path, withDestinationPath: "/"
                )
            }
        })

        let snapshot = try await scanner.scanSnapshot(for: library).get()
        XCTAssertEqual(Set(snapshot.documents.keys), [safeID])
        XCTAssertThrowsError(try swap.requireCompletedOnce())
    }

    func testScannerSkipsFIFOSwappedMidScanWithoutBlocking() async throws {
        let workspace = try makeTempDirectory(prefix: "FIFOSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)

        let targetNote = try writeUTF8("# Regular Before FIFO\n", to: "Note.md", in: libRoot)
        try writeUTF8("# Safe\n", to: "Safe.md", in: libRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let safeID = DocumentID(libraryID: library.id, relativePath: "Safe.md")
        let noteID = DocumentID(libraryID: library.id, relativePath: "Note.md")

        let swap = MidScanSwap()
        let scanner = LibrarySnapshotScanner(
            chunkSize: 4096,
            beforeOpenFileForTesting: { relativePath in
                guard relativePath == "Note.md" else { return }
                swap.perform {
                    try FileManager.default.removeItem(at: targetNote)
                    guard Darwin.mkfifo(targetNote.path, 0o600) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                }
            }
        )

        // An expectation can be waited on once, so each bounded wait gets its own.
        let finished = (0..<3).map { XCTestExpectation(description: "Scan finished, wait \($0)") }
        let scan = Task {
            let result = await scanner.scanSnapshot(for: library)
            for expectation in finished { expectation.fulfill() }
            return result
        }
        guard await XCTWaiter().fulfillment(of: [finished[0]], timeout: 5) == .completed else {
            // Keep a writer open to release a blocked open, then close it to end a blocked read.
            // Never await the scan here, because it may still be stuck.
            let writer = Darwin.open(targetNote.path, O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            _ = await XCTWaiter().fulfillment(of: [finished[1]], timeout: 2)
            if writer >= 0 { _ = Darwin.close(writer) }
            _ = await XCTWaiter().fulfillment(of: [finished[2]], timeout: 2)
            return XCTFail("Scanner blocked on a FIFO swapped mid-scan")
        }

        let snapshot = try await scan.value.get()
        try swap.requireCompletedOnce()
        var info = stat()
        XCTAssertEqual(Darwin.lstat(targetNote.path, &info), 0)
        XCTAssertEqual(info.st_mode & S_IFMT, S_IFIFO)
        XCTAssertEqual(Set(snapshot.documents.keys), [safeID])
        XCTAssertNil(snapshot.documents[noteID], "FIFO swapped mid-scan must be skipped")
    }

    func testScannerBindsStatAndHashToSameOpenedFileDescriptorWhenReplacedBeforeOpen() async throws {
        let workspace = try makeTempDirectory(prefix: "FDBoundStatHash")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)

        let noteURL = try writeUTF8("short\n", to: "Note.md", in: libRoot)
        let replacementContent = "much longer atomic replacement content with a new inode\n"

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let noteID = DocumentID(libraryID: library.id, relativePath: "Note.md")

        let scanner = LibrarySnapshotScanner(
            chunkSize: 4096,
            beforeOpenFileForTesting: { relativePath in
                guard relativePath == "Note.md" else { return }
                try? Data(replacementContent.utf8).write(to: noteURL, options: .atomic)
            }
        )

        let snapshot = try await scanner.scanSnapshot(for: library).get()
        let docSnapshot = try XCTUnwrap(snapshot.documents[noteID])

        let expectedIdentity = LibraryFileSystem.fileIdentity(of: noteURL)
        let expectedHash = DocumentRevisionHasher.sha256Hex(data: Data(replacementContent.utf8))
        XCTAssertEqual(docSnapshot.revision, expectedHash)
        XCTAssertEqual(docSnapshot.item.fileSize, Int64(replacementContent.utf8.count))
        XCTAssertEqual(docSnapshot.filesystemIdentity, expectedIdentity)
    }

    func testDocumentRevisionHasherRejectsSymlinksDirectoriesAndFIFOsWithoutBlocking() throws {
        let workspace = try makeTempDirectory(prefix: "HasherSafeOpen")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let regularURL = try writeUTF8("# Regular\n", to: "regular.md", in: workspace)
        let symlinkURL = workspace.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: regularURL)

        let dirURL = workspace.appendingPathComponent("subdir", isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let fifoURL = workspace.appendingPathComponent("pipe.md")
        XCTAssertEqual(Darwin.mkfifo(fifoURL.path, 0o600), 0)

        XCTAssertEqual(
            try DocumentRevisionHasher.sha256Hex(ofFileAt: regularURL),
            DocumentRevisionHasher.sha256Hex(data: Data("# Regular\n".utf8))
        )

        XCTAssertThrowsError(try DocumentRevisionHasher.sha256Hex(ofFileAt: symlinkURL)) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsError.code, Int(ELOOP))
        }

        XCTAssertThrowsError(try DocumentRevisionHasher.sha256Hex(ofFileAt: dirURL)) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsError.code, Int(EISDIR))
        }

        // FIFO is rejected immediately with EINVAL (does not block).
        XCTAssertThrowsError(try DocumentRevisionHasher.sha256Hex(ofFileAt: fifoURL)) { error in
            let nsError = error as NSError
            XCTAssertEqual(nsError.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(nsError.code, Int(EINVAL))
        }
    }

    // MARK: - Root Replacement & Canonicalized Root Coverage

    func testScannerRejectsRootReplacedByDifferentDirectoryMidScanBeforePublishingSnapshot() async throws {
        let workspace = try makeTempDirectory(prefix: "RootDirReplaced")
        defer { try? FileManager.default.removeItem(at: workspace) }

        // Case 1: Root with documents is swapped for a different readable directory while opening files.
        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let movedAside = workspace.appendingPathComponent("LibMovedAside", isDirectory: true)
        let replacementRoot = workspace.appendingPathComponent("Replacement", isDirectory: true)

        try writeUTF8("# Original Note\n", to: "Note.md", in: libRoot)
        try writeUTF8("# Replacement Note\n", to: "Note.md", in: replacementRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let replacementIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: replacementRoot))
        let swap = MidScanSwap()
        let midFileScanner = LibrarySnapshotScanner(
            chunkSize: 4096,
            beforeOpenFileForTesting: { relativePath in
                guard relativePath == "Note.md" else { return }
                swap.perform {
                    try FileManager.default.moveItem(at: libRoot, to: movedAside)
                    try FileManager.default.moveItem(at: replacementRoot, to: libRoot)
                }
            }
        )

        let midFileResult = await midFileScanner.scanSnapshot(for: library)
        try swap.requireCompletedOnce()
        XCTAssertEqual(LibraryRootIdentity.capture(at: libRoot), replacementIdentity)
        XCTAssertEqual(
            midFileResult,
            .failure(.folderUnavailable(library.rootPath)),
            "Replacing library root with a different directory mid-scan must fail before publishing a snapshot"
        )

        // Case 2: Empty root replaced with a different directory right after discovery.
        let emptyRoot = workspace.appendingPathComponent("EmptyLib", isDirectory: true)
        let emptyMovedAside = workspace.appendingPathComponent("EmptyMovedAside", isDirectory: true)
        let emptyReplacement = workspace.appendingPathComponent("EmptyReplacement", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyRoot, withIntermediateDirectories: true)
        try writeUTF8("# Unexpected File\n", to: "Sneaky.md", in: emptyReplacement)

        let emptyLibrary = LibraryRecord(displayName: "EmptyLib", rootPath: emptyRoot.path)
        let emptyReplacementIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: emptyReplacement))
        let emptySwap = MidScanSwap()
        let afterDiscoveryScanner = LibrarySnapshotScanner(
            chunkSize: 4096,
            afterDiscoveryForTesting: {
                emptySwap.perform {
                    try FileManager.default.moveItem(at: emptyRoot, to: emptyMovedAside)
                    try FileManager.default.moveItem(at: emptyReplacement, to: emptyRoot)
                }
            }
        )

        let afterDiscoveryResult = await afterDiscoveryScanner.scanSnapshot(for: emptyLibrary)
        try emptySwap.requireCompletedOnce()
        XCTAssertEqual(LibraryRootIdentity.capture(at: emptyRoot), emptyReplacementIdentity)
        XCTAssertEqual(
            afterDiscoveryResult,
            .failure(.folderUnavailable(emptyLibrary.rootPath)),
            "Replacing an empty library root after discovery must fail before publishing a snapshot"
        )
    }

    func testScannerRejectsRootReplacedBySymlinkBeforeOpenAfterDiscoveryAndMidScan() async throws {
        let workspace = try makeTempDirectory(prefix: "RootSymlinkSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let outsideRoot = workspace.appendingPathComponent("OutsideSecret", isDirectory: true)
        try writeUTF8("OUTSIDE-ROOT-SECRET", to: "Note.md", in: outsideRoot)

        enum SwapStage: String, CaseIterable {
            case beforeOpenRoot
            case afterDiscovery
            case beforeOpenFile
        }

        for stage in SwapStage.allCases {
            let libRoot = workspace.appendingPathComponent("Lib-\(stage.rawValue)", isDirectory: true)
            let movedAside = workspace.appendingPathComponent("Aside-\(stage.rawValue)", isDirectory: true)
            try writeUTF8("# Safe Original\n", to: "Note.md", in: libRoot)

            let swap = MidScanSwap()
            let swapToOutsideSymlink: @Sendable () -> Void = {
                swap.perform {
                    try FileManager.default.moveItem(at: libRoot, to: movedAside)
                    try FileManager.default.createSymbolicLink(atPath: libRoot.path, withDestinationPath: outsideRoot.path)
                }
            }

            let scanner: LibrarySnapshotScanner
            switch stage {
            case .beforeOpenRoot:
                scanner = LibrarySnapshotScanner(
                    chunkSize: 4096,
                    beforeOpenRootForTesting: swapToOutsideSymlink
                )
            case .afterDiscovery:
                scanner = LibrarySnapshotScanner(
                    chunkSize: 4096,
                    afterDiscoveryForTesting: swapToOutsideSymlink
                )
            case .beforeOpenFile:
                scanner = LibrarySnapshotScanner(
                    chunkSize: 4096,
                    beforeOpenFileForTesting: { relativePath in
                        guard relativePath == "Note.md" else { return }
                        swapToOutsideSymlink()
                    }
                )
            }

            let library = LibraryRecord(displayName: stage.rawValue, rootPath: libRoot.path)
            let result = await scanner.scanSnapshot(for: library)
            try swap.requireCompletedOnce()
            try assertSymbolicLink(at: libRoot, pointsTo: outsideRoot)
            XCTAssertEqual(
                result,
                .failure(.folderUnavailable(library.rootPath)),
                "Swapping library root to a symlink at stage \(stage.rawValue) must fail without publishing a snapshot"
            )
        }
    }

    func testScannerSupportsLegitimateCanonicalizedSymlinkedLibraryAndRejectsMidScanRetargeting() async throws {
        let workspace = try makeTempDirectory(prefix: "CanonicalSymlinkRoot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let realNotesA = workspace.appendingPathComponent("RealNotesA", isDirectory: true)
        let realNotesB = workspace.appendingPathComponent("RealNotesB", isDirectory: true)

        try writeUTF8("# Guide A\n", to: "Guide.md", in: realNotesA)
        try writeUTF8("# Nested A\n", to: "nested/Sub.md", in: realNotesA)
        try writeUTF8("# Guide B\n", to: "Guide.md", in: realNotesB)

        let symlinkRoot = workspace.appendingPathComponent("LinkToNotes", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkRoot, withDestinationURL: realNotesA)

        let library = LibraryRecord(displayName: "LinkedNotes", rootPath: symlinkRoot.path)
        let scanner = LibrarySnapshotScanner(chunkSize: 4096)

        // Legitimate canonicalized symlinked library must scan cleanly.
        let snapshot = try await scanner.scanSnapshot(for: library).get()
        XCTAssertEqual(
            snapshot.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: realNotesA).path
        )
        let guideID = DocumentID(libraryID: library.id, relativePath: "Guide.md")
        let nestedID = DocumentID(libraryID: library.id, relativePath: "nested/Sub.md")
        XCTAssertEqual(Set(snapshot.documents.keys), [guideID, nestedID])
        XCTAssertEqual(
            snapshot.documents[guideID]?.revision,
            DocumentRevisionHasher.sha256Hex(data: Data("# Guide A\n".utf8))
        )
        XCTAssertEqual(
            snapshot.documents[nestedID]?.revision,
            DocumentRevisionHasher.sha256Hex(data: Data("# Nested A\n".utf8))
        )

        // Retargeting the symlinked library path mid-scan to a different directory must be rejected.
        let swap = MidScanSwap()
        let retargetingScanner = LibrarySnapshotScanner(
            chunkSize: 4096,
            beforeOpenFileForTesting: { relativePath in
                guard relativePath == "Guide.md" else { return }
                swap.perform {
                    try FileManager.default.removeItem(at: symlinkRoot)
                    try FileManager.default.createSymbolicLink(atPath: symlinkRoot.path, withDestinationPath: realNotesB.path)
                }
            }
        )

        let retargetedResult = await retargetingScanner.scanSnapshot(for: library)
        try swap.requireCompletedOnce()
        try assertSymbolicLink(at: symlinkRoot, pointsTo: realNotesB)
        XCTAssertEqual(
            retargetedResult,
            .failure(.folderUnavailable(library.rootPath)),
            "Retargeting a symlinked library root mid-scan must fail before publishing a snapshot"
        )
    }
}

/// Records a substitution made inside a scanner hook. The scanner also skips a path that merely
/// vanished, so a test must confirm every step succeeded before trusting the scan.
private final class MidScanSwap: Sendable {
    private let outcomes = Mutex<[Result<Void, any Error>]>([])

    func perform(_ steps: () throws -> Void) {
        let outcome = Result<Void, any Error> { try steps() }
        outcomes.withLock { $0.append(outcome) }
    }

    func requireCompletedOnce() throws {
        let recorded = outcomes.withLock { $0 }
        guard recorded.count == 1 else { throw UnexpectedRunCount(count: recorded.count) }
        try recorded[0].get()
    }

    struct UnexpectedRunCount: Error {
        let count: Int
    }
}

func nextLibraryEvent(
    from stream: AsyncStream<LibraryChangeEvent>,
    timeout: Duration = .seconds(3)
) async -> LibraryChangeEvent? {
    await withTaskGroup(of: LibraryChangeEvent?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try? await Task.sleep(for: timeout)
            return nil
        }
        let first = await group.next() ?? nil
        group.cancelAll()
        return first
    }
}
