import CoreServices
import Foundation
@testable import NeonInkCore
import Synchronization
import XCTest

final class LibraryChangeMonitorReliabilityTests: XCTestCase {
    private func receive<Element: Sendable>(
        _ stream: AsyncStream<Element>, count: Int = 1, timeout: Duration = .seconds(5)
    ) async throws -> [Element] {
        try await withThrowingTaskGroup(of: [Element].self) { group in
            group.addTask {
                var result = [Element]()
                for await event in stream {
                    result.append(event)
                    if result.count == count { break }
                }
                return result
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for \(count) monitor events"])
            }
            defer { group.cancelAll() }
            return try await group.next() ?? []
        }
    }

    func testLiveRootAndParentMovesDisconnectThenObserveVerifiedReconnect() async throws {
        for moveParent in [false, true] {
            let workspace = try makeAutoCleaningTempDirectory()
            let parent = workspace.appending(path: "Projects")
            let root = parent.appending(path: "Notes")
            try writeUTF8("original", to: "One.md", in: root)
            var library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
            let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .milliseconds(50), fsEventsLatency: 0.02))
            _ = try await monitor.startMonitoring(library).get()
            let events = await monitor.events(for: library.id, replayLatest: false)
            // Positive control on the same stream, without an explicit rescan.
            try writeUTF8("edited", to: "One.md", in: root)
            let edit = try await receive(events).first
            XCTAssertEqual(edit?.snapshot?.documents.values.first?.revision, sha256("edited"))

            let moved = workspace.appending(path: "Moved")
            try FileManager.default.moveItem(at: moveParent ? parent : root, to: moved)
            let offline = try await receive(events).first
            XCTAssertEqual(offline, .unavailable(libraryID: library.id, error: .folderUnavailable(root.path)))
            let preserved = await monitor.snapshot(for: library.id)
            XCTAssertEqual(preserved?.baseline, edit?.snapshot?.baseline)

            let destination = moveParent ? moved.appending(path: "Notes") : moved
            library.rootPath = destination.path
            _ = try await monitor.reconnectLibrary(library).get()
            let online = try await receive(events).first
            XCTAssertTrue(online?.reconciliation?.removed.isEmpty == true)
            try writeUTF8("after reconnect", to: "One.md", in: destination)
            let next = try await receive(events).first
            XCTAssertEqual(next?.snapshot?.documents.values.first?.revision, sha256("after reconnect"))
            await monitor.shutdown()
        }
    }

    func testCoalescedMoveOrUnmountRetiresOnlyTheAffectedRoot() {
        for flag in [kFSEventStreamEventFlagItemRenamed, kFSEventStreamEventFlagItemRemoved, kFSEventStreamEventFlagUnmount] {
            func classify(_ path: String) -> LibraryInvalidation {
                FSEventsEventClassifier.classify(
                    events: [.init(path: path, flags: UInt32(flag | kFSEventStreamEventFlagMustScanSubDirs))],
                    canonicalRootPath: "/Projects/Notes", normalizedExclusions: []
                )
            }
            XCTAssertEqual(classify("/Projects/Notes"), .fullRescan(rootChanged: true))
            XCTAssertEqual(classify("/Projects"), .fullRescan(rootChanged: true))
            XCTAssertEqual(classify("/Projects/Notes/Child"), .fullRescan(rootChanged: false))
            XCTAssertEqual(classify("/Project"), .fullRescan(rootChanged: false))
        }
    }

    func testBoundAndInitiallyUnboundRootSwapsNeverScanTheReplacement() async throws {
        for bound in [true, false] {
            let workspace = try makeAutoCleaningTempDirectory()
            let root = workspace.appending(path: "Notes")
            let original = workspace.appending(path: "Original")
            try writeUTF8("original", to: "One.md", in: root)
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: bound ? LibraryRootIdentity.capture(at: root) : nil)
            let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { path in XCTAssertEqual(path, "One.md") })
            let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
            let first = try await monitor.startMonitoring(library).get().snapshot
            try FileManager.default.moveItem(at: root, to: original)
            try writeUTF8("unrelated", to: "Impostor.md", in: root)
            let result = await monitor.rescan(libraryID: library.id, forceFullHash: false)
            XCTAssertEqual(result, .failure(.folderUnavailable(root.path)))
            let preserved = await monitor.snapshot(for: library.id)
            XCTAssertEqual(preserved, first)
            var forged = library
            forged.rootIdentity = LibraryRootIdentity.capture(at: root)
            let reconnected = await monitor.reconnectLibrary(forged)
            XCTAssertEqual(reconnected, .failure(.folderUnavailable(root.path)))
            var moved = library
            moved.rootPath = original.path
            let restored = try await monitor.reconnectLibrary(moved).get()
            XCTAssertEqual(restored.snapshot.documents, first.documents)
            await monitor.shutdown()
        }
    }

    func testLastDroppedEventStillWakesEachStalledLibraryWithoutAnotherEdit() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let monitor = LibraryChangeMonitor(configuration: .init(eventBufferLimit: 64), eventSource: nil)
        let stalled = await monitor.events()
        let libraries = (0..<80).map { LibraryRecord(displayName: "Notes", rootPath: workspace.appending(path: "Notes-\($0)").path) }
        let independent = await monitor.events(for: libraries[0].id)
        for library in libraries {
            try writeUTF8("first", to: "One.md", in: library.rootURL)
            _ = try await monitor.startMonitoring(library).get()
        }
        let first = try await receive(independent).first
        XCTAssertEqual(first?.libraryID, libraries[0].id)
        let events = try await receive(stalled, count: libraries.count)
        XCTAssertEqual(Set(events.map(\.libraryID)), Set(libraries.map(\.id)))
        XCTAssertTrue(events.allSatisfy { $0.snapshot?.documents.values.first?.revision == sha256("first") })
        // Now stall the same subscriber across a real edit to every library.
        // Even the last library to overflow has no second edit to wake it.
        for library in libraries {
            try writeUTF8("second", to: "One.md", in: library.rootURL)
            _ = try await monitor.rescan(libraryID: library.id).get()
        }
        let independentEdit = try await receive(independent).first
        XCTAssertEqual(independentEdit?.reconciliation?.modified.map(\.relativePath), ["One.md"])
        let edited = try await receive(stalled, count: libraries.count)
        XCTAssertEqual(Set(edited.map(\.libraryID)), Set(libraries.map(\.id)))
        XCTAssertTrue(edited.allSatisfy { $0.reconciliation?.modified.map(\.relativePath) == ["One.md"] })
        let late = try await receive(monitor.events(), count: libraries.count)
        XCTAssertEqual(Set(late.map(\.libraryID)), Set(libraries.map(\.id)))
        XCTAssertTrue(late.allSatisfy { $0.reconciliation == nil && $0.snapshot?.documents.values.first?.revision == sha256("second") })
        await monitor.shutdown()
    }
}

extension LibraryChangeMonitorReliabilityTests {
    func testGapRecoversFromEachSubscribersOwnPredecessorAndNeverReplaysARename() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appending(path: "Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let c = DocumentID(libraryID: library.id, relativePath: "C.md")
        let one = try writeUTF8("original", to: a.relativePath, in: root)
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .seconds(60), eventBufferLimit: 1), eventSource: nil)
        let baseline = try await monitor.startMonitoring(library).get().snapshot
        let stalled = await monitor.events(replayLatest: false)
        let prompt = await monitor.updates(for: library.id, replayLatest: false)
        let neighbor = LibraryRecord(displayName: "Other", rootPath: workspace.appending(path: "Other").path)
        try writeUTF8("other", to: "Other.md", in: neighbor.rootURL)
        _ = try await monitor.startMonitoring(neighbor).get()

        let two = root.appending(path: b.relativePath)
        try FileManager.default.moveItem(at: one, to: two)
        let intermediate = try await monitor.rescan(libraryID: library.id).get().snapshot
        let firstDelivery = try await receive(prompt)
        let first = try XCTUnwrap(firstDelivery.first)
        XCTAssertEqual(first.version, intermediate.monitorVersion)
        XCTAssertEqual(first.version.number, 2)
        XCTAssertEqual(first.predecessor, baseline.monitorVersion)
        XCTAssertFalse(first.isRecovery)
        let moved = await first.event(after: baseline)
        XCTAssertEqual(moved?.reconciliation?.renamed, [a: b])

        try FileManager.default.moveItem(at: two, to: root.appending(path: c.relativePath))
        try writeUTF8("fresh", to: a.relativePath, in: root)
        let current = try await monitor.rescan(libraryID: library.id).get().snapshot
        let secondDelivery = try await receive(prompt)
        let second = try XCTUnwrap(secondDelivery.first)
        XCTAssertEqual(second.predecessor, first.version)
        XCTAssertEqual(second.version.number, 3)
        XCTAssertFalse(second.isRecovery)
        let promptChange = await second.event(after: intermediate)
        XCTAssertEqual(promptChange?.reconciliation?.renamed, [b: c])

        // No further event is available to flush a recovery. The missed middle
        // rename must be recomputed from A directly to C, never from B to C.
        let caughtUp = try await receive(stalled, count: 2)
        XCTAssertEqual(caughtUp.map(\.libraryID), [neighbor.id, library.id])
        XCTAssertEqual(caughtUp.last?.reconciliation?.renamed, [a: c])
        XCTAssertEqual(caughtUp.last?.reconciliation?.added, [a])
        let rejectedFirst = await second.event(after: baseline)
        XCTAssertEqual(rejectedFirst, caughtUp.last)
        let stale = await first.event(after: current)
        let duplicate = await second.event(after: current)
        XCTAssertNil(stale)
        XCTAssertNil(duplicate)

        let replay = try await receive(monitor.events(for: library.id))
        XCTAssertEqual(replay, [.baseline(current)])
        let recovered = try await receive(monitor.updates(for: library.id))
        let replayed = try XCTUnwrap(recovered.first)
        XCTAssertTrue(replayed.isRecovery)
        let alreadyApplied = await replayed.event(after: current)
        let fromDisk = await replayed.event(after: nil, baseline: baseline.baseline)
        XCTAssertNil(alreadyApplied)
        XCTAssertEqual(fromDisk?.reconciliation?.renamed, [a: c])

        let restarted = try await monitor.reconnectLibrary(library).get().snapshot
        XCTAssertNotEqual(restarted.monitorVersion?.sessionID, second.version.sessionID)
        XCTAssertEqual(restarted.monitorVersion?.number, 1)
        let retired = await second.event(after: baseline)
        XCTAssertNil(retired)
        let newSession = try await receive(prompt)
        XCTAssertEqual(newSession.first?.version, restarted.monitorVersion)
        await monitor.shutdown()
    }

    func testRecoveryRecognizesTheVerifiedVolumeAfterRemountAndRejectsOtherRoots() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let file = try writeUTF8("original", to: "Before.md", in: root)
        let live = try XCTUnwrap(LibraryRootIdentity.capture(at: root))
        guard let volume = live.volumeUUID else { throw XCTSkip("Remount recognition needs a volume UUID") }
        let original = LibraryRootIdentity(systemNumber: live.systemNumber &+ 1, fileNumber: live.fileNumber, volumeUUID: volume)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: original)
        let old = DocumentID(libraryID: library.id, relativePath: "Before.md")
        let new = DocumentID(libraryID: library.id, relativePath: "After.md")
        let monitor = LibraryChangeMonitor(eventSource: nil)
        let first = try await monitor.startMonitoring(library).get().snapshot
        XCTAssertEqual(first.verifiedRootIdentity, live)
        let note = try XCTUnwrap(first.documents[old])
        try FileManager.default.moveItem(at: file, to: root.appending(path: new.relativePath))
        let current = try await monitor.reconnectLibrary(library).get().snapshot
        XCTAssertEqual(current.verifiedRootIdentity, live)
        let updates = try await receive(monitor.updates(for: library.id))
        let replay = try XCTUnwrap(updates.first)

        // Simulate the subscriber's last delivery on the prior mount. The
        // file's device changed too, so its unique revision confirms the move.
        let inode = try XCTUnwrap(note.filesystemIdentity?.fileNumber)
        func previous(_ identity: LibraryRootIdentity, verified: Bool = true) -> LibrarySnapshot {
            let prior = DocumentSnapshot(item: note.item, revision: note.revision,
                                         filesystemIdentity: .init(systemNumber: identity.systemNumber, fileNumber: inode))
            var snapshot = LibrarySnapshot(libraryID: library.id, rootPath: first.rootPath, capturedAt: first.capturedAt,
                                           documents: [old: prior], scannedRootIdentity: identity.filesystemIdentity)
            snapshot.monitorVersion = first.monitorVersion
            if verified { snapshot.verifiedRootIdentity = identity }
            return snapshot
        }
        let recovered = await replay.event(after: previous(original))
        XCTAssertEqual(recovered?.reconciliation?.renamed, [old: new])
        XCTAssertEqual(recovered?.reconciliation?.removed, [])
        let otherVolume = LibraryRootIdentity(filesystemIdentity: live.filesystemIdentity, volumeUUID: UUID().uuidString)
        let otherFolder = LibraryRootIdentity(systemNumber: live.systemNumber, fileNumber: live.fileNumber &+ 1, volumeUUID: volume)
        for unrelated in [previous(otherVolume), previous(otherFolder), previous(original, verified: false)] {
            let event = await replay.event(after: unrelated)
            XCTAssertEqual(event, .baseline(current))
        }
        await monitor.shutdown()
    }

    func testPermissionRestorationRecoversACompleteColdAndLiveScanWithoutAWatcherCallback() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires permissions to be enforced") }
        for coldStart in [true, false] {
            let root = try makeAutoCleaningTempDirectory()
            let nested = root.appending(path: "Nested")
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nested.path) }
            try writeUTF8("must survive", to: "Nested/Child.md", in: root)
            try writeUTF8("old", to: "Sibling.md", in: root)
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let sibling = DocumentID(libraryID: library.id, relativePath: "Sibling.md")
            let scanner = LibrarySnapshotScanner()
            let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
            let before: LibrarySnapshot
            if coldStart {
                before = try await scanner.scanSnapshot(for: library).get()
            } else {
                before = try await monitor.startMonitoring(library).get().snapshot
            }
            let events = await monitor.events(for: library.id, replayLatest: false)
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: nested.path)
            try writeUTF8("new", to: sibling.relativePath, in: root)
            let failed = if coldStart {
                await monitor.startMonitoring(library, baseline: before.baseline)
            } else {
                await monitor.rescan(libraryID: library.id)
            }
            guard case .failure(.unreadable) = failed else { return XCTFail("Incomplete inventory was accepted") }
            let preserved = await monitor.baseline(for: library.id)
            XCTAssertEqual(preserved, before.baseline)
            let offline = try await receive(events).first
            guard case .unavailable(_, .unreadable) = offline else { return XCTFail("Expected permission failure") }
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: nested.path)
            let recovered = try await receive(events).first
            XCTAssertEqual(recovered?.reconciliation?.modified, [sibling])
            XCTAssertEqual(recovered?.reconciliation?.removed, [])
            XCTAssertEqual(recovered?.snapshot?.documents.count, 2)
            XCTAssertEqual(recovered?.snapshot?.documents[sibling]?.revision, sha256("new"))
            if coldStart {
                guard case .coldStart = recovered else { return XCTFail("Lost the cold-start baseline") }
            }
            await monitor.shutdown()
        }
    }

    func testRetriesProbeTheDeniedFileBeforeHashingReadableSiblingsAgain() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires permissions to be enforced") }
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let siblings = (0..<32).map { "Note-\($0).md" }
        for path in siblings { try writeUTF8("old", to: path, in: root) }
        let denied = try writeUTF8("protected", to: "Z/Last.md", in: root)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: denied.path) }

        let discoveries = Mutex(0)
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(afterDiscoveryForTesting: { discoveries.withLock { $0 += 1 } },
                                             beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let before = try await monitor.startMonitoring(library).get().snapshot
        let events = await monitor.events(for: library.id, replayLatest: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
        hashes.withLock { $0.removeAll() }
        let failed = await monitor.rescan(libraryID: library.id)
        guard case .failure(.unreadable) = failed else { return XCTFail("Expected a failed scan") }
        XCTAssertEqual(hashes.withLock { $0 }, siblings)
        let failure = try await receive(events).first
        guard case .unavailable(_, .unreadable) = failure else { return XCTFail("Missing permission failure") }

        discoveries.withLock { $0 = 0 }
        hashes.withLock { $0.removeAll() }
        try writeUTF8("changed", to: siblings[0], in: root)
        for _ in 0..<3 { await monitor.retryNowForTesting(libraryID: library.id) }
        XCTAssertEqual(discoveries.withLock { $0 }, 0)
        XCTAssertEqual(hashes.withLock { $0 }, [])
        let preserved = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preserved, before)

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: denied.path)
        await monitor.retryNowForTesting(libraryID: library.id)
        let recovered = try await receive(events).first
        XCTAssertEqual(discoveries.withLock { $0 }, 1)
        XCTAssertEqual(hashes.withLock { $0 }, siblings + ["Z/Last.md"])
        XCTAssertEqual(recovered?.reconciliation?.modified.map(\.relativePath), [siblings[0]])
        XCTAssertEqual(recovered?.reconciliation?.removed, [])
        await monitor.shutdown()
    }

    func testRetriesProbeOnlyTheFileThatFailedDuringHashing() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let siblings = (0..<16).map { "Note-\($0).md" }
        let last = "Z/Last.md"
        for name in siblings + [last] { try writeUTF8("old", to: name, in: root) }

        let failing = Mutex(false)
        let scans = Mutex(0)
        let reads = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeOpenRootForTesting: { scans.withLock { $0 += 1 } }, beforeHashForTesting: { path in
            reads.withLock { $0.append(path) }
            if path == last, failing.withLock({ $0 }) { throw POSIXError(.EIO) }
        })
        let monitor = LibraryChangeMonitor(scanner: scanner, eventSource: Source())
        let first = try await monitor.startMonitoring(library).get().snapshot
        let events = await monitor.events(for: library.id, replayLatest: false)
        failing.withLock { $0 = true }
        guard case .failure(.unreadable) = await monitor.rescan(libraryID: library.id) else {
            return XCTFail("A read failure must preserve the complete inventory")
        }
        let unavailable = try await receive(events).first
        guard case .unavailable(_, .unreadable) = unavailable else { return XCTFail("Expected a read failure") }

        try writeUTF8("changed", to: siblings[0], in: root)
        scans.withLock { $0 = 0 }
        reads.withLock { $0.removeAll() }
        for _ in 0..<4 { await monitor.retryNowForTesting(libraryID: library.id) }
        XCTAssertEqual(scans.withLock { $0 }, 0)
        XCTAssertEqual(reads.withLock { $0 }, Array(repeating: last, count: 4))
        let preserved = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preserved, first)

        failing.withLock { $0 = false }
        reads.withLock { $0.removeAll() }
        await monitor.retryNowForTesting(libraryID: library.id)
        let recovered = try await receive(events).first
        XCTAssertEqual(scans.withLock { $0 }, 1)
        // The first read probes the failed chunk. The full scan then verifies every revision.
        XCTAssertEqual(reads.withLock { $0 }, [last] + siblings + [last])
        XCTAssertEqual(recovered?.reconciliation?.modified.map(\.relativePath), [siblings[0]])
        XCTAssertEqual(recovered?.reconciliation?.removed, [])
        await monitor.shutdown()
    }

    func testManualRefreshCancelsAnInFlightReadProbe() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("old", to: "Note.md", in: root)
        let started = expectation(description: "Automatic retry reached the failed read")
        let cancelled = expectation(description: "The new scan cancelled the probe")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let attempts = Mutex(0)
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { _ in
            let attempt = attempts.withLock { $0 += 1; return $0 }
            if attempt == 1 { throw POSIXError(.EIO) }
            if attempt == 2 {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                XCTAssertTrue(Task.isCancelled)
                cancelled.fulfill()
                throw POSIXError(.EIO)
            }
        })
        let monitor = LibraryChangeMonitor(scanner: scanner, eventSource: Source())
        guard case .failure(.unreadable) = await monitor.startMonitoring(library) else {
            return XCTFail("Expected a failed initial scan")
        }
        await fulfillment(of: [started], timeout: 5)
        try writeUTF8("new", to: "Note.md", in: root)
        let refreshed = try await monitor.rescan(libraryID: library.id).get().snapshot
        release.signal()
        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertEqual(refreshed.documents.values.first?.revision, sha256("new"))
        let error = await monitor.unavailableError(for: library.id)
        XCTAssertNil(error)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
        await monitor.shutdown()
    }

    func testDeniedLookupSkipsDiscoveryUntilTheParentIsSearchableAgain() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires permissions to be enforced") }
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let file = try writeUTF8("protected", to: "Nested/Last.md", in: root)
        let directory = file.deletingLastPathComponent()
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        let scans = Mutex(0)
        let scanner = LibrarySnapshotScanner(beforeOpenRootForTesting: { scans.withLock { $0 += 1 } })
        let monitor = LibraryChangeMonitor(scanner: scanner, eventSource: Source())
        let first = try await monitor.startMonitoring(library).get().snapshot
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        guard case .failure(.unreadable) = await monitor.rescan(libraryID: library.id) else {
            return XCTFail("Expected a denied leaf")
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: directory.path)
        var info = stat()
        let result = lstat(file.path, &info)
        let code = errno
        XCTAssertEqual(result, -1)
        XCTAssertTrue(code == EACCES || code == EPERM)
        scans.withLock { $0 = 0 }
        for _ in 0..<3 { await monitor.retryNowForTesting(libraryID: library.id) }
        XCTAssertEqual(scans.withLock { $0 }, 0)
        let preserved = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preserved, first)

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        try FileManager.default.removeItem(at: file)
        await monitor.retryNowForTesting(libraryID: library.id)
        XCTAssertEqual(scans.withLock { $0 }, 1)
        let error = await monitor.unavailableError(for: library.id)
        let current = await monitor.snapshot(for: library.id)
        XCTAssertNil(error)
        XCTAssertTrue(current?.documents.isEmpty == true)
        await monitor.shutdown()
    }

    func testFailedReadProbeRechecksAConcurrentRemovalEvictionOrRootSwap() async throws {
        enum Change { case removal, eviction, rootSwap }
        for change in [Change.removal, .eviction, .rootSwap] {
            let workspace = try makeAutoCleaningTempDirectory()
            let root = workspace.appending(path: "Notes")
            let file = try writeUTF8("original", to: "Test.md", in: root)
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let failing = Mutex(false)
            let probing = Mutex(false)
            let evicted = Mutex(false)
            let drive = ICloudDrive(metadata: { url in
                let offloaded = url.lastPathComponent == "Test.md" && evicted.withLock { $0 }
                return ICloudMetadata(isUbiquitous: true, availability: offloaded ? .cloudOnly : .local)
            }, startDownload: { _ in XCTFail("A retry must never request a download") })
            let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
                XCTAssertEqual(path, "Test.md")
                guard failing.withLock({ $0 }) else { return }
                if probing.withLock({ $0 }) {
                    switch change {
                    case .removal: try FileManager.default.removeItem(at: file)
                    case .eviction: evicted.withLock { $0 = true }
                    case .rootSwap:
                        try FileManager.default.moveItem(at: root, to: workspace.appending(path: "Away"))
                        try writeUTF8("replacement", to: "Other.md", in: root)
                    }
                }
                throw POSIXError(.EIO)
            })
            let monitor = LibraryChangeMonitor(scanner: scanner, eventSource: Source())
            let first = try await monitor.startMonitoring(library).get().snapshot
            failing.withLock { $0 = true }
            guard case .failure(.unreadable) = await monitor.rescan(libraryID: library.id) else {
                return XCTFail("Expected a failed scan")
            }
            probing.withLock { $0 = true }
            await ICloudDrive.$current.withValue(drive) { await monitor.retryNowForTesting(libraryID: library.id) }
            let error = await monitor.unavailableError(for: library.id)
            let current = await monitor.snapshot(for: library.id)
            switch change {
            case .removal:
                XCTAssertNil(error)
                XCTAssertTrue(current?.documents.isEmpty == true)
                XCTAssertTrue(current?.pendingPaths.isEmpty == true)
            case .eviction:
                XCTAssertNil(error)
                XCTAssertEqual(current?.pendingPaths["Test.md"]?.lastRevision, sha256("original"))
            case .rootSwap:
                XCTAssertEqual(error, .folderUnavailable(root.path))
                XCTAssertEqual(current, first)
            }
            await monitor.shutdown()
        }
    }

    func testRetryDiscoversAnOffloadedFileOrAncestorWithoutOpeningTheDeniedFile() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires permissions to be enforced") }
        for offloaded in ["Last.md", "Nested"] {
            let root = try makeAutoCleaningTempDirectory()
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let denied = try writeUTF8("protected", to: "Nested/Last.md", in: root)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: denied.path) }
            try writeUTF8("readable", to: "Local.md", in: root)
            let opens = Mutex<[String]>([])
            let scanner = LibrarySnapshotScanner(beforeOpenFileForTesting: { path in opens.withLock { $0.append(path) } })
            let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
            _ = try await monitor.startMonitoring(library).get()
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: denied.path)
            guard case .failure(.unreadable) = await monitor.rescan(libraryID: library.id) else {
                return XCTFail("Expected a failed scan")
            }
            opens.withLock { $0.removeAll() }
            let drive = ICloudDrive(metadata: { url in
                ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == offloaded ? .cloudOnly : .local)
            }, startDownload: { _ in XCTFail("A retry must never request a download") })
            await ICloudDrive.$current.withValue(drive) { await monitor.retryNowForTesting(libraryID: library.id) }
            let error = await monitor.unavailableError(for: library.id)
            let recovered = await monitor.snapshot(for: library.id)
            XCTAssertNil(error)
            XCTAssertEqual(opens.withLock { $0 }, ["Local.md"])
            XCTAssertEqual(recovered?.pendingPaths["Nested/Last.md"]?.lastRevision, sha256("protected"))
            await monitor.shutdown()
        }
    }

    func testRetryCannotFollowTheDeniedPathThroughANewRootOrSymlink() async throws {
        guard geteuid() != 0 else { throw XCTSkip("Requires permissions to be enforced") }
        for swapRoot in [false, true] {
            let workspace = try makeAutoCleaningTempDirectory()
            let root = workspace.appending(path: "Notes")
            let nested = root.appending(path: "Nested")
            let away = workspace.appending(path: "Moved")
            let file = try writeUTF8("private", to: "Nested/Note.md", in: root)
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let monitor = LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false)
            let before = try await monitor.startMonitoring(library).get().snapshot
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
            guard case .failure(.unreadable) = await monitor.rescan(libraryID: library.id) else {
                return XCTFail("Expected a failed scan")
            }
            try FileManager.default.moveItem(at: swapRoot ? root : nested, to: away)
            if swapRoot {
                try writeUTF8("unrelated", to: "Nested/Note.md", in: root)
            } else {
                try FileManager.default.createSymbolicLink(at: nested, withDestinationURL: away)
            }
            let drive = ICloudDrive { url in
                XCTAssertNotEqual(url.lastPathComponent, "Note.md", "The probe inspected an unauthorized file")
                return ICloudMetadata(isUbiquitous: false, availability: .local)
            }
            await ICloudDrive.$current.withValue(drive) { await monitor.retryNowForTesting(libraryID: library.id) }
            let error = await monitor.unavailableError(for: library.id)
            let current = await monitor.snapshot(for: library.id)
            if swapRoot {
                XCTAssertEqual(error, .folderUnavailable(root.path))
                XCTAssertEqual(current, before)
            } else {
                XCTAssertNil(error)
                XCTAssertTrue(current?.documents.isEmpty == true)
            }
            await monitor.shutdown()
        }
    }

    func testDroppedHistoryForcesFullVerificationAndAnOfflineReturnReattachesWithoutAnEdit() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appending(path: "Notes")
        let original = workspace.appending(path: "Away")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let path = "One.md"
        let file = try writeUTF8("old", to: path, in: root)
        try writeUTF8("other", to: "Other.md", in: root)
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .zero), scanner: scanner, deliverLiveEvents: false)
        _ = try await monitor.startMonitoring(library).get()
        let events = await monitor.events(for: library.id, replayLatest: false)
        for (flag, text) in [(kFSEventStreamEventFlagKernelDropped, "two"), (kFSEventStreamEventFlagUserDropped, "end")] {
            var info = stat()
            XCTAssertEqual(lstat(file.path, &info), 0)
            hashes.withLock { $0.removeAll() }
            try Data(text.utf8).write(to: file)
            var times = [info.st_atimespec, info.st_mtimespec]
            XCTAssertEqual(utimensat(AT_FDCWD, file.path, &times, 0), 0)
            await monitor.ingestRawFSEventsForTesting([.init(path: root.path, flags: UInt32(flag))], libraryID: library.id)
            let changed = try await receive(events).first
            XCTAssertEqual(changed?.reconciliation?.modified.map(\.relativePath), [path])
            XCTAssertEqual(hashes.withLock { $0.sorted() }, ["One.md", "Other.md"])
        }
        try FileManager.default.moveItem(at: root, to: original)
        await monitor.ingestForTesting(libraryID: library.id) { _, _ in .fullRescan(rootChanged: true) }
        let offline = try await receive(events).first
        XCTAssertEqual(offline, .unavailable(libraryID: library.id, error: .folderUnavailable(root.path)))
        try FileManager.default.moveItem(at: original, to: root)
        let online = try await receive(events).first
        XCTAssertEqual(online?.reconciliation, .empty(libraryID: library.id))
        try writeUTF8("back", to: path, in: root)
        await monitor.ingestForTesting(libraryID: library.id) { _, _ in .rescanPaths([path]) }
        let resumed = try await receive(events).first
        XCTAssertEqual(resumed?.reconciliation?.modified.map(\.relativePath), [path])
        await monitor.shutdown()
    }
}

extension LibraryChangeMonitorReliabilityTests {
    private final class Source: LibraryEventSource {
        final class Observation: LibraryObservation {
            let stopped = Mutex(false)
            let callback: @Sendable (LibraryInvalidation) -> Void
            init(_ callback: @escaping @Sendable (LibraryInvalidation) -> Void) { self.callback = callback }
            func stop() { stopped.withLock { $0 = true } }
        }

        let observations = Mutex<[Observation]>([])
        let attach: @Sendable (Int) -> Bool
        let eventID: UInt64?

        init(eventID: UInt64? = 42, attach: @escaping @Sendable (Int) -> Bool = { _ in true }) {
            self.eventID = eventID
            self.attach = attach
        }

        func currentEventID() -> UInt64? { eventID }

        func observe(
            rootPath: String, libraryID: UUID, normalizedExclusions: [String], sinceEventID: UInt64?,
            onChange: @escaping @Sendable (LibraryInvalidation) -> Void
        ) -> (any LibraryObservation)? {
            XCTAssertEqual(sinceEventID, eventID)
            let observation = Observation(onChange)
            let attempt = observations.withLock { $0.append(observation); return $0.count }
            return attach(attempt) ? observation : nil
        }
    }

    func testRootSwapDuringSubscriptionInvalidatesTheNewWatcherBeforePublication() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appending(path: "Notes")
        let previous = workspace.appending(path: "Moved")
        try writeUTF8("original", to: "One.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let source = Source { attempt in
            if attempt == 1 {
                do {
                    try FileManager.default.moveItem(at: root, to: previous)
                    try writeUTF8("other", to: "New.md", in: root)
                } catch { XCTFail(error.localizedDescription) }
            }
            return true
        }
        let monitor = LibraryChangeMonitor(eventSource: source)
        let baseline = try await LibrarySnapshotScanner().scanSnapshot(for: library).get().baseline
        let result = await monitor.startMonitoring(library, baseline: baseline)
        XCTAssertEqual(result, .failure(.folderUnavailable(root.path)))
        let latest = await monitor.snapshot(for: library.id)
        let saved = await monitor.baseline(for: library.id)
        XCTAssertNil(latest)
        XCTAssertEqual(saved, baseline)
        XCTAssertTrue(source.observations.withLock { $0.first?.stopped.withLock { $0 } == true })
        await monitor.shutdown()
    }

    func testFailedObservationAndSourceWithoutHistoryBothVerifyTheSubscriptionGap() async throws {
        for canReplay in [true, false] {
            let root = try makeAutoCleaningTempDirectory()
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            try writeUTF8("before", to: "One.md", in: root)
            let source = Source(eventID: canReplay ? 42 : nil) { attempt in
                if attempt == 1 {
                    do { try writeUTF8("during subscription", to: "One.md", in: root) }
                    catch { XCTFail(error.localizedDescription) }
                }
                return !canReplay || attempt > 1
            }
            let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .zero), eventSource: source)
            let events = await monitor.events(for: library.id)
            _ = try await monitor.startMonitoring(library).get()
            let delivered = try await receive(events, count: 2)
            XCTAssertEqual(delivered.first?.snapshot?.documents.values.first?.revision, sha256("before"))
            XCTAssertEqual(delivered.last?.snapshot?.documents.values.first?.revision, sha256("during subscription"))
            XCTAssertEqual(source.observations.withLock { $0.count }, canReplay ? 2 : 1)
            await monitor.shutdown()
        }
    }

    func testFailedWatcherStartsRetryAttachmentBeforeOneFullVerification() async throws {
        for canReplay in [true, false] {
            let root = try makeAutoCleaningTempDirectory()
            let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
            let paths = ["A.md", "B.md", "C.md"]
            for path in paths { try writeUTF8("original", to: path, in: root) }
            let source = Source(eventID: canReplay ? 42 : nil) { attempt in
                guard attempt == 5 else { return false }
                do { try writeUTF8("during attachment", to: "B.md", in: root) }
                catch { XCTFail(error.localizedDescription) }
                return true
            }
            let scans = Mutex(0)
            let hashes = Mutex<[String]>([])
            let scanner = LibrarySnapshotScanner(afterDiscoveryForTesting: { scans.withLock { $0 += 1 } },
                                                 beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
            let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .zero), scanner: scanner, eventSource: source)
            let first = try await monitor.startMonitoring(library).get().snapshot
            let events = await monitor.events(for: library.id, replayLatest: false)
            try writeUTF8("while unwatched", to: "A.md", in: root)
            scans.withLock { $0 = 0 }
            hashes.withLock { $0.removeAll() }
            for _ in 0..<3 { await monitor.retryNowForTesting(libraryID: library.id) }
            XCTAssertEqual(source.observations.withLock { $0.count }, 4)
            XCTAssertEqual(scans.withLock { $0 }, 0)
            XCTAssertEqual(hashes.withLock { $0 }, [])
            let preserved = await monitor.snapshot(for: library.id)
            XCTAssertEqual(preserved, first)

            // Even when a poll is due, attach before scanning so a source with
            // no history needs just one verification of the unwatched interval.
            await monitor.retryNowForTesting(libraryID: library.id, now: canReplay ? .now : .now + .seconds(61))
            let verified = try await receive(events).first
            XCTAssertEqual(verified?.reconciliation?.modified.map(\.relativePath), ["A.md", "B.md"])
            XCTAssertEqual(scans.withLock { $0 }, 1)
            XCTAssertEqual(hashes.withLock { $0 }, paths)
            await monitor.retryNowForTesting(libraryID: library.id, now: .now + .seconds(120))
            XCTAssertEqual(source.observations.withLock { $0.count }, 5)
            XCTAssertEqual(scans.withLock { $0 }, 1)

            let watcher = try XCTUnwrap(source.observations.withLock { $0.last })
            try writeUTF8("watched", to: "C.md", in: root)
            watcher.callback(.rescanPaths(["C.md"]))
            let watched = try await receive(events).first
            XCTAssertEqual(watched?.reconciliation?.modified.map(\.relativePath), ["C.md"])
            await monitor.shutdown()
        }
    }

    func testExtendedWatcherOutagePollsForChangesAndChecksTheRootOnEveryRetry() async throws {
        let workspace = try makeAutoCleaningTempDirectory()
        let root = workspace.appending(path: "Notes")
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("old", to: "A.md", in: root)
        try writeUTF8("other", to: "B.md", in: root)
        let source = Source { _ in false }
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
        let monitor = LibraryChangeMonitor(scanner: scanner, eventSource: source)
        _ = try await monitor.startMonitoring(library).get()
        let events = await monitor.events(for: library.id, replayLatest: false)
        for value in ["new", "end"] {
            try writeUTF8(value, to: "A.md", in: root)
            hashes.withLock { $0.removeAll() }
            await monitor.retryNowForTesting(libraryID: library.id)
            XCTAssertEqual(hashes.withLock { $0 }, [])
            await monitor.retryNowForTesting(libraryID: library.id, now: .now + .seconds(61))
            let polled = try await receive(events).first
            XCTAssertEqual(polled?.reconciliation?.modified.map(\.relativePath), ["A.md"])
            XCTAssertEqual(hashes.withLock { $0 }, ["A.md", "B.md"])
        }
        let last = await monitor.snapshot(for: library.id)
        let attempts = source.observations.withLock { $0.count }
        XCTAssertEqual(attempts, 5, "A due poll should not attempt to start the same watcher twice")
        try FileManager.default.moveItem(at: root, to: workspace.appending(path: "Moved"))
        try writeUTF8("unrelated", to: "Other.md", in: root)
        hashes.withLock { $0.removeAll() }
        await monitor.retryNowForTesting(libraryID: library.id)
        let offline = try await receive(events).first
        XCTAssertEqual(offline, .unavailable(libraryID: library.id, error: .folderUnavailable(root.path)))
        XCTAssertEqual(source.observations.withLock { $0.count }, attempts)
        XCTAssertEqual(hashes.withLock { $0 }, [])
        let preserved = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preserved, last)
        await monitor.shutdown()
    }

    func testRetiredWatcherCannotInvalidateItsSuccessorWithinOneSession() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("one", to: "One.md", in: root)
        let source = Source()
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .milliseconds(20)), eventSource: source)
        let baseline = try await monitor.startMonitoring(library).get().snapshot
        let original = try XCTUnwrap(source.observations.withLock { $0.first })
        let events = await monitor.events(for: library.id, replayLatest: false)
        try writeUTF8("two", to: "One.md", in: root)
        original.callback(.fullRescan(rootChanged: true))
        let replacement = try await receive(events).first
        XCTAssertEqual(replacement?.snapshot?.monitorVersion?.sessionID, baseline.monitorVersion?.sessionID)
        XCTAssertTrue(original.stopped.withLock { $0 })
        let successor = try XCTUnwrap(source.observations.withLock { $0.last })
        XCTAssertFalse(successor === original)
        try writeUTF8("three", to: "One.md", in: root)
        original.callback(.fullRescan(rootChanged: true))
        successor.callback(.rescanPaths(["One.md"]))
        let current = try await receive(events).first
        XCTAssertEqual(current?.snapshot?.documents.values.first?.revision, sha256("three"))
        XCTAssertEqual(source.observations.withLock { $0.count }, 2)
        XCTAssertFalse(successor.stopped.withLock { $0 })
        await monitor.shutdown()
        XCTAssertTrue(successor.stopped.withLock { $0 })
    }

    func testCancelledSubscriberDoesNotConsumeAnotherSubscribersRecoveryOrStop() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        try writeUTF8("before", to: "One.md", in: root)
        let monitor = LibraryChangeMonitor(configuration: .init(eventBufferLimit: 1), eventSource: nil)
        let survivor = await monitor.events()
        let cancelled = await monitor.events()
        let registered = await monitor.subscriberCountForTesting
        XCTAssertEqual(registered, 2)
        let waiting = Task {
            var iterator = cancelled.makeAsyncIterator()
            return await iterator.next()
        }
        waiting.cancel()
        let result = await waiting.value
        XCTAssertNil(result)
        // A cancelled waiter and a stream released without being read should not
        // retain snapshots or force verification for a phantom slow subscriber.
        _ = await monitor.updates()
        let deadline = ContinuousClock.now + .seconds(3)
        while await monitor.subscriberCountForTesting != 1, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let remaining = await monitor.subscriberCountForTesting
        XCTAssertEqual(remaining, 1, "Only the survivor should still be registered")
        _ = try await monitor.startMonitoring(library).get()
        try writeUTF8("after", to: "One.md", in: root)
        _ = try await monitor.rescan(libraryID: library.id).get()
        let events = try await receive(survivor, count: 2)
        XCTAssertEqual(events.last?.snapshot?.documents.values.first?.revision, sha256("after"))
        await monitor.shutdown()
        let ending = try await receive(survivor, count: 2)
        XCTAssertEqual(ending, [.stopped(libraryID: library.id)])
    }
}

extension LibraryChangeMonitorReliabilityTests {
    func testDirectoryEventDuringAnUnchangedRefreshReturnsTheFullPassWithoutPublishingAnEcho() async throws {
        let root = try makeAutoCleaningTempDirectory()
        try writeUTF8("one", to: "A.md", in: root)
        try writeUTF8("two", to: "Nested/B.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let started = expectation(description: "The incremental refresh completed discovery")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let pause = Mutex(false)
        let hashes = Mutex<[String]>([])
        let scanner = LibrarySnapshotScanner(afterDiscoveryForTesting: {
            if pause.withLock({ requested in defer { requested = false }; return requested }) {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        }, beforeHashForTesting: { path in hashes.withLock { $0.append(path) } })
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .seconds(60)), scanner: scanner, deliverLiveEvents: false)
        let first = try await monitor.startMonitoring(library).get().snapshot
        hashes.withLock { $0.removeAll() }
        pause.withLock { $0 = true }
        let refresh = Task { await monitor.rescan(libraryID: library.id, forceFullHash: false) }
        await fulfillment(of: [started], timeout: 5)
        await monitor.ingestRawFSEventsForTesting(
            [.init(path: root.appending(path: "Nested").path, flags: UInt32(kFSEventStreamEventFlagItemIsDir))],
            libraryID: library.id
        )
        release.signal()
        let result = try await refresh.value.get()
        XCTAssertEqual(result.reconciliation, .empty(libraryID: library.id))
        XCTAssertEqual(result.snapshot.monitorVersion, first.monitorVersion)
        XCTAssertEqual(hashes.withLock { $0.sorted() }, ["A.md", "Nested/B.md"])
        XCTAssertFalse(result.snapshot.scanGeneration === first.scanGeneration)
        XCTAssertTrue(result.snapshot.inventoryGeneration === first.inventoryGeneration)

        // The caller and the subscriber can both accept the next verified batch.
        try writeUTF8("new", to: "A.md", in: root)
        let edited = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]).get()
        for previous in [first, result.snapshot] {
            XCTAssertEqual(edited.reconciliation?.verifiedReplacementIDs(from: previous, to: edited.snapshot),
                           [DocumentID(libraryID: library.id, relativePath: "A.md")])
        }
        await monitor.shutdown()
    }

    func testHistoryDropDuringAReplacementOnlyPublishesTheFullyVerifiedInventory() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let started = expectation(description: "A replacement is hashing the reported path")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let pause = Mutex(false)
        let scanner = LibrarySnapshotScanner(beforeHashForTesting: { path in
            if path == "A.md", pause.withLock({ requested in defer { requested = false }; return requested }) {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            }
        })
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .zero), scanner: scanner, deliverLiveEvents: false)
        try writeUTF8("old A", to: "A.md", in: root)
        try writeUTF8("old B", to: "B.md", in: root)
        let first = try await monitor.startMonitoring(library).get().snapshot
        let stream = await monitor.events(replayLatest: false)
        try writeUTF8("new A", to: "A.md", in: root)
        pause.withLock { $0 = true }
        let save = Task { await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]) }
        await fulfillment(of: [started], timeout: 5)
        try writeUTF8("new B", to: "B.md", in: root)
        await monitor.ingestRawFSEventsForTesting([.init(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped))],
                                                  libraryID: library.id)
        let unchanged = await monitor.snapshot(for: library.id)
        XCTAssertEqual(unchanged, first)
        release.signal()
        let verified = try await save.value.get()
        XCTAssertFalse(try XCTUnwrap(verified.reconciliation).isReplacement)
        let recovered = try await receive(stream).first
        XCTAssertEqual(recovered?.snapshot, verified.snapshot)
        XCTAssertEqual(recovered?.reconciliation?.modified.map(\.relativePath), ["A.md", "B.md"])
        XCTAssertEqual(recovered?.snapshot?.monitorVersion?.number, 2)
        await monitor.shutdown()
    }

    func testColdStartRenameOnlyAppliesToTheExpectedCheckpoint() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let old = try writeUTF8("old", to: "A.md", in: root)
        let before = try await LibrarySnapshotScanner().scanSnapshot(for: library).get().baseline
        try FileManager.default.moveItem(at: old, to: root.appending(path: "B.md"))
        try writeUTF8("new", to: "A.md", in: root)
        let monitor = LibraryChangeMonitor(eventSource: nil)
        let updates = await monitor.updates()
        let outcome = try await monitor.startMonitoring(library, baseline: before).get()
        let delivery = try await receive(updates)
        let update = try XCTUnwrap(delivery.first)
        let accepted = await update.event(after: nil, baseline: before)
        XCTAssertEqual(accepted?.reconciliation?.renamed.count, 1)
        let current = await update.event(after: nil, baseline: outcome.snapshot.baseline)
        XCTAssertEqual(current?.reconciliation, .empty(libraryID: library.id))
        let late = try await receive(monitor.events())
        XCTAssertEqual(late, [.baseline(outcome.snapshot)])
        await monitor.shutdown()
    }

    func testOverflowVerifiesUnreportedBytesWhileSubscriberIsStillStalled() async throws {
        let root = try makeAutoCleaningTempDirectory()
        try writeUTF8("one", to: "A.md", in: root)
        try writeUTF8("old", to: "B.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let monitor = LibraryChangeMonitor(configuration: .init(debounceInterval: .zero, eventBufferLimit: 1),
                                           scanner: LibrarySnapshotScanner(), deliverLiveEvents: false)
        let events = await monitor.events()
        _ = try await monitor.startMonitoring(library).get()
        // A second edit overflows the same slot again after the first recovery
        // has finished. Neither edit leaves another event to wake the consumer.
        for (reported, old, unreported) in [("two", "old", "unreported"), ("three", "unreported", "last")] {
            try writeUTF8(reported, to: "A.md", in: root)
            try writeUTF8(unreported, to: "B.md", in: root)
            let save = try await monitor.reconcileEditorSave(libraryID: library.id, dirtyRelativePaths: ["A.md"]).get()
            XCTAssertEqual(save.snapshot.documents[b]?.revision, sha256(old))
            let deadline = ContinuousClock.now + .seconds(5)
            while await monitor.snapshot(for: library.id)?.documents[b]?.revision != sha256(unreported), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let verified = await monitor.snapshot(for: library.id)
            XCTAssertEqual(verified?.documents[b]?.revision, sha256(unreported))
        }
        let recovered = try await receive(events, count: 2)
        XCTAssertEqual(recovered.last?.snapshot?.documents[b]?.revision, sha256("last"))
        XCTAssertEqual(recovered.last?.reconciliation?.modified.map(\.relativePath), ["A.md", "B.md"])
        await monitor.shutdown()
    }

    func testCancelledScanRetainsTheDirtyLibraryAndRetriesWithoutAnotherEdit() async throws {
        let root = try makeAutoCleaningTempDirectory()
        try writeUTF8("before", to: "Note.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let cancelNext = Mutex(false)
        let scanner = LibrarySnapshotScanner(afterDiscoveryForTesting: {
            if cancelNext.withLock({ value in defer { value = false }; return value }) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        })
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)
        let before = try await monitor.startMonitoring(library).get().snapshot
        let events = await monitor.events(replayLatest: false)
        try writeUTF8("after", to: "Note.md", in: root)
        cancelNext.withLock { $0 = true }
        let cancelled = await monitor.rescan(libraryID: library.id)
        XCTAssertEqual(cancelled, .failure(.cancelled))
        let preserved = await monitor.snapshot(for: library.id)
        XCTAssertEqual(preserved, before)
        let retried = try await receive(events).first
        XCTAssertEqual(retried?.snapshot?.documents.values.first?.revision, sha256("after"))
        XCTAssertEqual(retried?.reconciliation?.removed, [])
        await monitor.shutdown()
    }

    func testUnlistedCloudFolderMoveUsesTheSubscribersOwnPriorIdentity() async throws {
        let root = try makeAutoCleaningTempDirectory()
        try writeUTF8("local", to: "First/Note.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let monitor = LibraryChangeMonitor(eventSource: nil)
        let local = try await monitor.startMonitoring(library).get().snapshot
        let drive = ICloudDrive(metadata: { url in
            let deferred = ["First", "Middle", "Last"].contains(url.lastPathComponent)
            return ICloudMetadata(isUbiquitous: true, availability: deferred ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Observation must never download content") })
        let original = DocumentID(libraryID: library.id, relativePath: "First/Note.md")
        let final = DocumentID(libraryID: library.id, relativePath: "Last/Note.md")
        let before = try await ICloudDrive.$current.withValue(drive) {
            try await monitor.rescan(libraryID: library.id).get().snapshot
        }
        for (previous, next) in [("First", "Middle"), ("Middle", "Last")] {
            try FileManager.default.moveItem(at: root.appending(path: previous), to: root.appending(path: next))
            _ = try await ICloudDrive.$current.withValue(drive) {
                try await monitor.rescan(libraryID: library.id).get()
            }
        }
        let replay = try await receive(monitor.updates())
        for prior in [local, before] {
            let recovered = await replay.first?.event(after: prior)
            XCTAssertEqual(recovered?.reconciliation?.renamed, [original: final])
            XCTAssertEqual(recovered?.reconciliation?.removed, [])
            XCTAssertTrue(recovered?.snapshot?.isAwaitingContent(final) == true)
            XCTAssertEqual(recovered?.snapshot?.baseline.pendingPaths[final.relativePath]?.lastRevision, sha256("local"))
        }
        await monitor.shutdown()
    }

    func testSubscriberSpecificCloudHistorySurvivesUntilTheFolderCanBeListed() async throws {
        let root = try makeAutoCleaningTempDirectory()
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let child = DocumentID(libraryID: library.id, relativePath: "Trips/Note.md")
        try writeUTF8("first", to: child.relativePath, in: root)
        let prior = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let drive = ICloudDrive(metadata: { url in
            ICloudMetadata(isUbiquitous: true, availability: url.lastPathComponent == "Trips" ? .cloudOnly : .local)
        }, startDownload: { _ in XCTFail("Recovery must never download content") })
        try writeUTF8("second", to: child.relativePath, in: root)
        // Only the subscriber ever saw the first revision. The monitor knows
        // either no child at all or only the undelivered second revision.
        for sawEdit in [false, true] {
            let monitor = LibraryChangeMonitor(eventSource: nil)
            if sawEdit { _ = try await monitor.startMonitoring(library).get() }
            let first = try await ICloudDrive.$current.withValue(drive) {
                if sawEdit { return try await monitor.rescan(libraryID: library.id).get().snapshot }
                return try await monitor.startMonitoring(library).get().snapshot
            }
            XCTAssertEqual(first.pendingPaths[child.relativePath]?.lastRevision, sawEdit ? sha256("second") : nil)
            let stream = await monitor.updates()
            let initial = try await receive(stream)
            let recovered = await initial.first?.event(after: prior)
            let deferred = try XCTUnwrap(recovered?.snapshot)
            XCTAssertEqual(recovered?.reconciliation?.removed, [])
            XCTAssertEqual(deferred.pendingPaths[child.relativePath]?.lastRevision, sha256("first"))
            let returned = try await monitor.rescan(libraryID: library.id).get()
            XCTAssertEqual(returned.reconciliation?.modified, [])
            let next = try await receive(stream)
            XCTAssertEqual(next.first?.predecessor, deferred.monitorVersion)
            let resolved = await next.first?.event(after: deferred)
            XCTAssertEqual(resolved?.reconciliation?.modified, [child])
            XCTAssertEqual(resolved?.reconciliation?.added, [])
            XCTAssertEqual(resolved?.snapshot, returned.snapshot)
            await monitor.shutdown()
        }
    }
}
