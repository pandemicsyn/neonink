import Foundation
@testable import NeonInk
@testable import NeonInkCore
import os
import XCTest

@MainActor
final class ReadingPositionLifecycleTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private func library(at folder: URL, files: [String] = ["One.md", "Two.md"]) throws -> LibraryRecord {
        for file in files { try writeUTF8("# \(file)\n\nFirst paragraph.\n\nSecond paragraph.\n\nEnd.", to: file, in: folder) }
        return LibraryRecord(displayName: folder.lastPathComponent, rootPath: folder.path, rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: folder)))
    }

    func testSourceProjectionBoundsMutatedReadingFractions() {
        let snapshot = AnchorDocumentSnapshot.markdownSource("abc")
        var anchor = ReadingAnchor()
        for (fraction, offset) in [(1e30, 2), (-1e30, 0), (0.5, 1), (Double.nan, 0)] {
            anchor.scrollFraction = fraction
            XCTAssertEqual(snapshot.sourceOffset(for: anchor, rendered: nil, revision: nil), offset)
        }
    }

    func testDebounceUpdatesOnlyTheAnchorAndNeverInvokesWorkspaceSave() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(at: root.appendingPathComponent("Notes"))
        let note = DocumentID(libraryID: library.id, relativePath: "One.md")
        let url = root.appendingPathComponent("Support/state.json")
        let saves = OSAllocatedUnfairLock(initialState: 0)
        let persistence = PersistenceStore(fileURL: url, beforeRememberingForTesting: { saves.withLock { $0 += 1 } })
        try persistence.save(AppStateSnapshot(libraries: [library]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false, currentAppVersion: nil)
        defer { store.shutdownMonitoring() }
        store.openDocument(note, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id, note)
        let previous = saves.withLock { $0 }
        let workspace = try Data(contentsOf: url)
        let registered = store.libraries
        for offset in 1...18 {
            store.reportReadingPosition(characterOffset: offset, scrollFraction: Double(offset) / 20)
        }
        let last = store.currentLiveAnchor
        XCTAssertEqual(last.characterOffset, 18)
        XCTAssertEqual(last.scrollFraction, 0.9)
        XCTAssertFalse(FileManager.default.fileExists(atPath: persistence.positionsDatabaseURL.path))
        let cached = try await store.readingPositions.anchor(for: note)
        XCTAssertEqual(cached, last)
        let reader = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
        let saved = await waitUntil { await (try? reader.anchor(for: note)) == last }
        XCTAssertTrue(saved)
        XCTAssertEqual(store.libraries, registered)
        XCTAssertEqual(saves.withLock { $0 }, previous, "Even an unchanged workspace save would traverse unrelated state.")
        XCTAssertEqual(try Data(contentsOf: url), workspace)
        XCTAssertFalse(String(decoding: workspace, as: UTF8.self).contains("readingPositions"))
    }

    func testRapidSwitchAndQuitFlushEachLibraryAndRestoreOnDemand() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let alpha = try library(at: root.appendingPathComponent("Alpha"))
        let beta = try library(at: root.appendingPathComponent("Beta"))
        let a = DocumentID(libraryID: alpha.id, relativePath: "One.md")
        let b = DocumentID(libraryID: alpha.id, relativePath: "Two.md")
        let c = DocumentID(libraryID: beta.id, relativePath: "One.md")
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [alpha, beta])
        let reader = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
        var expected: [DocumentID: ReadingAnchor] = [:]
        for (index, id) in [a, b, c, a].enumerated() {
            store.openDocument(id, recordHistory: false, userInitiated: false)
            await flushDocumentWork(store)
            XCTAssertEqual(store.loadedDocument?.id, id)
            if let previous = expected[id] { XCTAssertEqual(store.currentLiveAnchor, previous) }
            let fraction = 0.2 + Double(index) / 10
            store.reportReadingPosition(characterOffset: 6 + index * 3, scrollFraction: fraction)
            XCTAssertEqual(store.currentLiveAnchor.characterOffset, 6 + index * 3)
            XCTAssertEqual(store.currentLiveAnchor.scrollFraction, fraction)
            expected[id] = store.currentLiveAnchor
        }
        let beforeQuit = try await store.readingPositions.database.anchor(for: c)
        XCTAssertEqual(beforeQuit, expected[c], "Switching notes must submit the preceding note without waiting for the debounce.")
        store.shutdownMonitoring()
        let final = try await reader.anchor(for: a)
        XCTAssertEqual(final, expected[a])
        let reopened = AppStore(persistence: PersistenceStore(fileURL: persistence.fileURL), autoLaunchRestore: false)
        defer { reopened.shutdownMonitoring() }
        for id in [a, c, b] {
            reopened.openDocument(id, recordHistory: false, userInitiated: false)
            await flushDocumentWork(reopened)
            XCTAssertEqual(reopened.loadedDocument?.id, id)
            XCTAssertEqual(reopened.currentLiveAnchor, expected[id])
        }
    }

    func testDelayedLookupCannotReplaceANewerSelection() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let alpha = try library(at: root.appendingPathComponent("Alpha"))
        let beta = try library(at: root.appendingPathComponent("Beta"))
        let a = DocumentID(libraryID: alpha.id, relativePath: "One.md")
        let b = DocumentID(libraryID: beta.id, relativePath: "One.md")
        let (store, _, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [alpha, beta])
        defer { store.shutdownMonitoring() }
        let expected = ReadingAnchor(snippet: "Second paragraph", characterOffset: 26)
        try await store.readingPositions.database.save([a: ReadingAnchor(snippet: "First paragraph"), b: expected])
        store.readingPositions.beginMove([a: DocumentID(libraryID: alpha.id, relativePath: "Two.md")], in: alpha.id)
        defer { store.readingPositions.endMove(in: alpha.id) }
        let delayed = try await openBlockedByMove(a, in: store)
        store.openDocument(b, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id, b)
        XCTAssertEqual(store.currentLiveAnchor, expected)
        XCTAssertEqual(try lookupsWaitingForMove(in: store), 1, "The cancelled lookup must still be waiting for the move.")
        store.readingPositions.endMove(in: alpha.id)
        await delayed.value
        XCTAssertEqual(store.loadedDocument?.id, b)
        XCTAssertEqual(store.currentLiveAnchor, expected)
    }

    func testFailedReadStillOpensTheNoteWithoutOverwritingItsSavedPlace() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(at: root.appendingPathComponent("Notes"))
        let a = DocumentID(libraryID: library.id, relativePath: "One.md")
        let b = DocumentID(libraryID: library.id, relativePath: "Two.md")
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let url = persistence.positionsDatabaseURL
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        store.openDocument(a, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id, a)
        XCTAssertEqual(store.currentLiveAnchor, ReadingAnchor())
        try FileManager.default.removeItem(at: url)
        let original = ReadingAnchor(snippet: "First paragraph", characterOffset: 9)
        try await ReadingPositionStore(databaseURL: url).save([a: original])
        for id in [b, a] {
            store.openDocument(id, recordHistory: false, userInitiated: false)
            await flushDocumentWork(store)
        }
        XCTAssertEqual(store.currentLiveAnchor, original)
        let saved = try await store.readingPositions.database.anchor(for: a)
        XCTAssertEqual(saved, original)
    }

    func testSwapWithDelayedWriteAndRepeatedScanDoesNotReversePositions() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        let library = try library(at: folder)
        let a = DocumentID(libraryID: library.id, relativePath: "One.md")
        let b = DocumentID(libraryID: library.id, relativePath: "Two.md")
        let (store, persistence, inbox) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let initial = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        let first = ReadingAnchor(snippet: "One", characterOffset: 3)
        let second = ReadingAnchor(snippet: "Two", characterOffset: 9)
        try await store.readingPositions.database.save([b: second])
        store.readingPositions.record(first, for: a)
        for (from, to) in [("One.md", "temporary"), ("Two.md", "One.md"), ("temporary", "Two.md")] {
            try FileManager.default.moveItem(at: folder.appendingPathComponent(from), to: folder.appendingPathComponent(to))
        }
        let after = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: initial, current: after)
        XCTAssertEqual(delta.renamed, [a: b, b: a])
        await store.applySuccessfulSnapshot(after, reconciliation: delta, isInitialBaseline: false)
        let pending = await inbox.pendingRename(for: library.id)
        XCTAssertNil(pending)
        // A scan checkpoint can lag behind already committed Inbox and position moves.
        await store.applySuccessfulSnapshot(after, reconciliation: delta, isInitialBaseline: false)
        let reader = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
        let movedA = try await reader.anchor(for: a)
        let movedB = try await reader.anchor(for: b)
        XCTAssertEqual(movedA, second)
        XCTAssertEqual(movedB, first)
    }

    func testInterruptedRenameKeepsReceiptUntilPositionMoveCanCommit() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        let library = try library(at: folder)
        let (store, persistence, inbox) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let initial = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        let a = DocumentID(libraryID: library.id, relativePath: "One.md")
        let b = DocumentID(libraryID: library.id, relativePath: "Moved.md")
        let anchor = ReadingAnchor(snippet: "Travel")
        try await store.readingPositions.database.save([a: anchor])
        let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
        try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
        try FileManager.default.moveItem(at: folder.appendingPathComponent(a.relativePath), to: folder.appendingPathComponent(b.relativePath))
        let after = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: initial, current: after)
        await store.applySuccessfulSnapshot(after, reconciliation: delta, isInitialBaseline: false)
        let interrupted = await inbox.pendingRename(for: library.id)
        XCTAssertNotNil(interrupted?.renameOperationID)
        try sql.run("DROP TRIGGER interrupt")
        let resumed = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { resumed.shutdownMonitoring() }
        // Launch restores the selection before the monitor publishes its first scan.
        resumed.openDocument(b, recordHistory: false, userInitiated: false)
        await flushDocumentWork(resumed)
        XCTAssertEqual(resumed.currentLiveAnchor, anchor)
        await resumed.applySuccessfulSnapshot(after, reconciliation: nil, isInitialBaseline: true)
        let pending = await resumed.reviewInboxStore?.pendingRename(for: library.id)
        XCTAssertNil(pending)
        let restored = try await resumed.readingPositions.database.anchor(for: b)
        let vacated = try await resumed.readingPositions.database.anchor(for: a)
        XCTAssertEqual(restored, anchor)
        XCTAssertNil(vacated)
    }

    func testFlushDuringPublicationProtectsSwappedRowsAndSavesOtherNotes() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let positions = ReadingPositions(persistence: persistence)
        let library = UUID()
        let a = DocumentID(libraryID: library, relativePath: "One.md")
        let b = DocumentID(libraryID: library, relativePath: "Two.md")
        let c = DocumentID(libraryID: library, relativePath: "Three.md")
        let moves = [a: b, b: a]
        let original = ReadingAnchor(snippet: "Original")
        let newer = ReadingAnchor(snippet: "After swap")
        let other = ReadingAnchor(snippet: "Unrelated")
        try await positions.database.save([b: original])
        positions.beginMove(moves, in: library)
        defer { positions.endMove(in: library) }
        positions.record(newer, for: b)
        positions.record(other, for: c)
        positions.flush()
        positions.database.waitForWrites()
        let reader = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
        let before = try await reader.anchor(for: b)
        let unrelated = try await reader.anchor(for: c)
        XCTAssertEqual(before, original)
        XCTAssertEqual(unrelated, other)
        try await positions.applyRenames(moves, in: library, operationID: UUID(), stagedAt: nil)
        positions.database.waitForWrites()
        let swapped = try await reader.anchor(for: a)
        let latest = try await reader.anchor(for: b)
        XCTAssertEqual(swapped, original)
        XCTAssertEqual(latest, newer)
    }

    func testMissingInboxReceiptKeepsBothSidesUntilReconciliationRetries() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let positions = ReadingPositions(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")))
        let library = UUID()
        let a = DocumentID(libraryID: library, relativePath: "One.md")
        let b = DocumentID(libraryID: library, relativePath: "Two.md")
        let moves = [a: b, b: a]
        let old = ReadingAnchor(snippet: "Original B")
        let later = ReadingAnchor(snippet: "Read at B after the move")
        try await positions.database.save([b: old])
        positions.beginMove(moves, in: library)
        positions.holdChanges(moves, in: library)
        positions.endMove(in: library)
        positions.record(later, for: b)
        positions.flush()
        let before = try await positions.database.anchor(for: b)
        XCTAssertEqual(before, old)
        try await positions.applyRenames(moves, in: library, operationID: UUID(), stagedAt: nil)
        let moved = try await positions.database.anchor(for: a)
        let latest = try await positions.database.anchor(for: b)
        XCTAssertEqual(moved, old)
        XCTAssertEqual(latest, later)
    }

    func testScrollAfterFailedSwapCannotOverwriteTheOtherNotesPosition() async throws {
        try await retryFailedSwapOnQuit(false)
    }

    func testQuitRetriesFailedSwapBeforeSavingSubsequentScrolls() async throws {
        try await retryFailedSwapOnQuit(true)
    }

    private func retryFailedSwapOnQuit(_ quit: Bool) async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        let positions = ReadingPositions(persistence: persistence)
        let library = UUID()
        let a = DocumentID(libraryID: library, relativePath: "One.md")
        let b = DocumentID(libraryID: library, relativePath: "Two.md")
        let operation = UUID()
        let one = ReadingAnchor(snippet: "First")
        let two = ReadingAnchor(snippet: "Second")
        let later = ReadingAnchor(snippet: "New position after the swap")
        try await positions.database.save([a: one, b: two])
        let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
        try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
        let staged = Date()
        do {
            try await positions.applyRenames([a: b, b: a], in: library, operationID: operation, stagedAt: staged)
            XCTFail("An interrupted swap must remain retryable.")
        } catch is SearchDatabaseError {}
        positions.record(later, for: b)
        positions.flush()
        let protected = try await positions.database.anchor(for: b)
        XCTAssertEqual(protected, two)
        try sql.run("DROP TRIGGER interrupt")
        if quit {
            positions.finishWriting()
        } else {
            try await positions.applyRenames([a: b, b: a], in: library, operationID: operation, stagedAt: staged)
            positions.database.waitForWrites()
        }
        let reader = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
        let restored = try await reader.anchor(for: a)
        let latest = try await reader.anchor(for: b)
        XCTAssertEqual(restored, two)
        XCTAssertEqual(latest, later)
    }

    func testRemovalDoesNotResurrectDebouncedOrQueuedWrites() async throws {
        try await assertPurgeClearsEveryCopy(queryRemovedFirst: true)
    }

    func testCleanReplacementDoesNotResurrectDebouncedOrQueuedWrites() async throws {
        try await assertPurgeClearsEveryCopy(queryRemovedFirst: false)
    }

    /// Only the last recorded note stays in the one-entry cache, and reading another
    /// note replaces it. Record the target last and read it first.
    private func assertPurgeClearsEveryCopy(queryRemovedFirst: Bool) async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let removed = try library(at: root.appendingPathComponent("Removed"))
        let replaced = try library(at: root.appendingPathComponent("Replaced"))
        let replacement = try library(at: root.appendingPathComponent("Replacement"))
        let a = DocumentID(libraryID: removed.id, relativePath: "One.md")
        let b = DocumentID(libraryID: replaced.id, relativePath: "One.md")
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [removed, replaced])
        defer { store.shutdownMonitoring() }
        store.readingPositions.record(ReadingAnchor(snippet: "Queued A"), for: a)
        store.readingPositions.record(ReadingAnchor(snippet: "Queued B"), for: b)
        store.flushReadingPositions()
        let target = queryRemovedFirst ? a : b
        let other = queryRemovedFirst ? b : a
        for id in [other, target] {
            store.readingPositions.record(ReadingAnchor(snippet: "Debounced \(id == a ? "A" : "B")"), for: id)
        }
        store.removeLibrary(id: removed.id)
        await store.lastRemoveLibraryTask?.value
        XCTAssertNil(store.library(for: removed.id))
        store.reconnectLibrary(id: replaced.id, to: replacement.rootURL)
        await store.cleanReplacementResetTasks[replaced.id]?.value
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.library(for: replaced.id)?.rootIdentity, replacement.rootIdentity)
        XCTAssertNil(store.library(for: replaced.id)?.pendingReviewReset)
        store.flushReadingPositions()
        store.readingPositions.database.waitForWrites()
        let reader = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
        for id in [target, other] {
            let saved = try await reader.anchor(for: id)
            let cached = try await store.readingPositions.anchor(for: id)
            XCTAssertNil(saved)
            XCTAssertNil(cached)
        }
    }

    func testRejectedReplacementAndMovingTheOriginalFolderPreservePositions() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try library(at: root.appendingPathComponent("Original"))
        let replacement = try library(at: root.appendingPathComponent("Replacement"))
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [original])
        defer { store.shutdownMonitoring() }
        let id = DocumentID(libraryID: original.id, relativePath: "One.md")
        let anchor = ReadingAnchor(snippet: "First paragraph", characterOffset: 8)
        try await store.readingPositions.database.save([id: anchor])

        let backup = root.appendingPathComponent("Saved state")
        try FileManager.default.moveItem(at: persistence.fileURL, to: backup)
        try FileManager.default.createDirectory(at: persistence.fileURL, withIntermediateDirectories: false)
        store.reconnectLibrary(id: original.id, to: replacement.rootURL)
        XCTAssertEqual(store.library(for: original.id)?.rootIdentity, original.rootIdentity)
        let kept = try await store.readingPositions.database.anchor(for: id)
        XCTAssertEqual(kept, anchor)
        try FileManager.default.removeItem(at: persistence.fileURL)
        try FileManager.default.moveItem(at: backup, to: persistence.fileURL)

        let moved = root.appendingPathComponent("Moved")
        try FileManager.default.moveItem(at: original.rootURL, to: moved)
        store.reconnectLibrary(id: original.id, to: moved)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.library(for: original.id)?.rootIdentity, original.rootIdentity)
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id, id)
        XCTAssertEqual(store.currentLiveAnchor, anchor)
    }

    func testInterruptedReplacementQuarantinesOldPositionsUntilRelaunch() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try library(at: root.appendingPathComponent("Original"))
        let replacement = try library(at: root.appendingPathComponent("Replacement"))
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [original])
        let id = DocumentID(libraryID: original.id, relativePath: "One.md")
        let anchor = ReadingAnchor(snippet: "Private position in the old root")
        try await store.readingPositions.database.save([id: anchor])
        let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
        try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
        store.reconnectLibrary(id: original.id, to: replacement.rootURL)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.library(for: original.id)?.rootIdentity, replacement.rootIdentity)
        XCTAssertNotNil(persistence.load().libraries.first?.pendingReviewReset)
        store.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertNil(store.loadedDocument)
        XCTAssertNotEqual(store.currentLiveAnchor, anchor)
        store.shutdownMonitoring()

        try sql.run("DROP TRIGGER interrupt")
        let relaunched = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { relaunched.shutdownMonitoring() }
        await relaunched.cleanReplacementResetTasks[original.id]?.value
        let saved = try XCTUnwrap(persistence.load().libraries.first { $0.id == original.id })
        XCTAssertEqual(saved.rootIdentity, replacement.rootIdentity)
        XCTAssertNil(saved.pendingReviewReset)
        let remaining = try await relaunched.readingPositions.database.contains(id)
        XCTAssertFalse(remaining)
        relaunched.openDocument(id, recordHistory: false, userInitiated: false)
        await flushDocumentWork(relaunched)
        XCTAssertEqual(relaunched.loadedDocument?.id, id)
        XCTAssertEqual(relaunched.currentLiveAnchor, ReadingAnchor())
    }

    func testCreationAndMoveCheckSavedAndPendingHistoryAndFailClosed() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        let library = try library(at: folder)
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let initial = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        let target = DocumentID(libraryID: library.id, relativePath: "Missing.md")
        let move = try LibraryItemPlan(library: library, source: "One.md", action: .move, destination: target.relativePath)
        try FileManager.default.createDirectory(at: persistence.positionsDatabaseURL, withIntermediateDirectories: false)
        do {
            _ = try await store.hasNoteHistory(target, library: library)
            XCTFail("A failed history check must not make a name available.")
        } catch ItemOperationError.unavailable {}
        store.readingPositions.record(ReadingAnchor(snippet: "Saved"), for: target)
        let occupied = try await store.hasNoteHistory(target, library: library)
        XCTAssertTrue(occupied)
        store.flushReadingPositions()
        store.readingPositions.database.waitForWrites()
        try FileManager.default.removeItem(at: persistence.positionsDatabaseURL)
        store.flushReadingPositions()
        store.readingPositions.database.waitForWrites()
        let persisted = try await ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL).contains(target)
        XCTAssertTrue(persisted)
        store.readingPositions.invalidate(in: library.id)
        do {
            try await store.checkHistory(move)
            XCTFail("A destination with reading history must be unavailable.")
        } catch is ItemHistoryConflict {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent(target.relativePath).path))
    }

    func testFailedPurgeRetainsRemovalForRelaunch() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try library(at: root.appendingPathComponent("Notes"))
        let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        let id = DocumentID(libraryID: library.id, relativePath: "One.md")
        try await store.readingPositions.database.save([id: ReadingAnchor(snippet: "Private")])
        let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
        try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
        store.removeLibrary(id: library.id)
        XCTAssertEqual(store.statusBanner?.message, "Removed “\(library.displayName)” from Neon Ink. Your files and folders are unchanged.")
        await store.lastRemoveLibraryTask?.value
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(store.statusBanner?.message.contains("couldn’t clear this library’s reading positions") == true)
        store.shutdownMonitoring()
        XCTAssertTrue(persistence.hasPendingRemoval(library.id))
        try sql.run("DROP TRIGGER interrupt")
        let reopened = AppStore(persistence: persistence)
        defer { reopened.shutdownMonitoring() }
        await reopened.restoreOnLaunchTask?.value
        XCTAssertFalse(persistence.hasPendingRemoval(library.id))
        let remaining = try await reopened.readingPositions.database.contains(id)
        XCTAssertFalse(remaining)
    }
}
