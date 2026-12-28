import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import os
import XCTest

private extension ReviewInboxStore {
    func pausePositionLookups(entered: AsyncStream<Void>.Continuation, until release: DispatchSemaphore) {
        entered.yield()
        // Outlast the callers' bounded waits so an expired gate is a test failure.
        XCTAssertEqual(release.wait(timeout: .now() + 60), .success, "The test never released the Inbox.")
    }
}

@MainActor
final class ReadingPositionRecoveryTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private func workspace() throws -> (AppStore, PersistenceStore, ReviewInboxStore, LibraryRecord) {
        let root = try makeTempDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Notes")
        try writeUTF8((1...100).map { "Paragraph \($0) by the lagoon.\n\n" }.joined(), to: "A.md", in: folder)
        try writeUTF8("A separate note.\n", to: "Other.md", in: folder)
        let library = LibraryRecord(displayName: "Notes", rootPath: folder.path,
                                    rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: folder)))
        let (store, persistence, inbox) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        return (store, persistence, inbox, library)
    }

    func testSecondMoveCommitsPositionsWhileAnEarlierDraftCannotMove() async throws {
        let (store, persistence, inbox, library) = try workspace()
        defer { store.shutdownMonitoring() }
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
        let a = id("A"), b = id("B"), c = id("C")
        var previous = try await reconcileLibrary(library, into: store)
        let saved = ReadingAnchor(snippet: "Paragraph 24", characterOffset: 510)
        try await store.readingPositions.database.save([a: saved])
        _ = try await store.editorDraftStore.save(EditorDraft(documentID: a, baseRawData: Data(), editedText: "A draft", version: 1))
        let blocked = store.editorDraftStore.draftFileURL(for: b)
        try Data("Invalid draft".utf8).write(to: blocked)

        for (source, target) in [(a, b), (b, c)] {
            try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(source.relativePath),
                                             to: library.rootURL.appendingPathComponent(target.relativePath))
            if source == b { try writeUTF8("Replacement", to: b.relativePath, in: library.rootURL) }
            let scan = try await scanSnapshot(for: library)
            let delta = LibraryReconciler.reconcile(previous: previous, current: scan)
            XCTAssertEqual(delta.renamed, [source: target])
            await store.applySuccessfulSnapshot(scan, reconciliation: delta, isInitialBaseline: false)
            previous = scan
        }

        let receipts = await inbox.pendingRenames(for: library.id)
        XCTAssertEqual(receipts.flatMap(\.renamedDocuments).map(\.to), [b, c])
        let carried = try await store.readingPositions.database.anchor(for: c)
        XCTAssertEqual(carried, saved, "The draft at the head must not block the next position move.")
        let replacement = ReadingAnchor(snippet: "Replacement")
        store.readingPositions.record(replacement, for: b)
        store.flushReadingPositions()
        store.readingPositions.database.waitForWrites()
        let resumed = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { resumed.shutdownMonitoring() }
        for (note, expected) in [(c, saved), (b, replacement)] {
            resumed.openDocument(note, recordHistory: false, userInitiated: false)
            await flushDocumentWork(resumed)
            XCTAssertEqual(resumed.currentLiveAnchor, expected)
        }
    }

    func testCancelledPublicationAndColdLaunchRecoverTheWholeQueueBeforeReusingAPath() async throws {
        let (store, persistence, inbox, library) = try workspace()
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
        let a = id("A"), b = id("B"), c = id("C")
        let saved = ReadingAnchor(snippet: "Paragraph 31", characterOffset: 710)
        try await store.readingPositions.database.save([a: saved])
        let initial = try await reconcileLibrary(library, into: store)
        var previous = initial
        for (source, target) in [(a, b), (b, c)] {
            store.readingPositions.beginMove([source: target], in: library.id)
            try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(source.relativePath),
                                             to: library.rootURL.appendingPathComponent(target.relativePath))
            if source == b { try writeUTF8("Replacement", to: b.relativePath, in: library.rootURL) }
            let current = try await scanSnapshot(for: library)
            let delta = LibraryReconciler.reconcile(previous: previous, current: current)
            let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: current, reconciliation: delta), stageRenames: true)
            _ = await store.reconcileM4Stores(for: current, reconciliation: delta, reviewSummary: summary,
                                              isInitialBaseline: false, activeExclusions: [], isCurrent: { false })
            store.readingPositions.endMove(in: library.id)
            previous = current
        }
        let replacement = ReadingAnchor(snippet: "Replacement at B")
        store.readingPositions.record(replacement, for: b)
        store.flushReadingPositions()
        let untouched = try await store.readingPositions.database.anchor(for: b)
        XCTAssertNil(untouched)
        store.shutdownMonitoring()

        let restarted = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { restarted.shutdownMonitoring() }
        restarted.openDocument(b, recordHistory: false, userInitiated: false)
        await flushDocumentWork(restarted)
        XCTAssertEqual(restarted.currentLiveAnchor, replacement)
        let carried = try await restarted.readingPositions.database.anchor(for: c)
        XCTAssertEqual(carried, saved)
        let original = try await restarted.readingPositions.database.anchor(for: a)
        XCTAssertNil(original)
    }

    func testFailedMoveDoesNotSuppressAnotherNotesRestoreAndRetriesOnNextRead() async throws {
        let (store, persistence, inbox, library) = try workspace()
        defer { store.shutdownMonitoring() }
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let other = DocumentID(libraryID: library.id, relativePath: "Other.md")
        let saved = ReadingAnchor(snippet: "Paragraph", characterOffset: 120)
        let unrelated = ReadingAnchor(snippet: "separate", characterOffset: 2)
        try await store.readingPositions.database.save([a: saved, other: unrelated])
        let initial = try await reconcileLibrary(library, into: store)
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(a.relativePath),
                                         to: library.rootURL.appendingPathComponent(b.relativePath))
        let after = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: initial, current: after)
        let summary = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: after, reconciliation: delta), stageRenames: true)
        let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
        try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
        store.readingPositions.setDeferred([summary], in: library.id)
        store.openDocument(other, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentLiveAnchor, unrelated)
        store.openDocument(b, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertTrue(store.readingPositionUnresolved)
        XCTAssertNil(store.navigationEntry(b).anchor)
        try sql.run("DROP TRIGGER interrupt")
        store.openDocument(other, userInitiated: false)
        await flushDocumentWork(store)
        store.goBack()
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id, b)
        XCTAssertEqual(store.currentLiveAnchor, saved)
        XCTAssertFalse(store.readingPositionUnresolved)
        let occupied = try await store.readingPositions.contains(a)
        XCTAssertFalse(occupied, "The committed operation must release its source path.")
    }

    func testScrollInThePublishedReaderBeforeRenameReloadUsesTheNewID() async throws {
        let (store, _, _, library) = try workspace()
        defer { store.shutdownMonitoring() }
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let initial = try await reconcileLibrary(library, into: store)
        store.openDocument(a, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        _ = try await store.editorDraftStore.save(EditorDraft(documentID: a, baseRawData: Data(), editedText: "A draft", version: 1))
        let paused = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        await store.editorDraftStore.setBeforeRenameUnlinkForTesting {
            paused.withLock { $0 = true }
            XCTAssertEqual(release.wait(timeout: .now() + 60), .success, "The test never released the draft rename.")
        }
        defer { release.signal() }
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(a.relativePath),
                                         to: library.rootURL.appendingPathComponent(b.relativePath))
        let after = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: initial, current: after)
        let applying = Task { await store.applySuccessfulSnapshot(after, reconciliation: delta, isInitialBaseline: false) }
        let ready = await waitUntil { paused.withLock { $0 } }
        XCTAssertTrue(ready)
        XCTAssertEqual(store.currentDocumentID, b)
        XCTAssertEqual(store.loadedDocument?.id, a)
        store.reportReadingPosition(characterOffset: 256, scrollFraction: 0.3)
        let visited = store.currentLiveAnchor
        XCTAssertEqual(visited.characterOffset, 256)
        store.flushReadingPositions()
        let moved = try await store.readingPositions.database.anchor(for: b)
        let vacated = try await store.readingPositions.database.anchor(for: a)
        XCTAssertEqual(moved, visited)
        XCTAssertNil(vacated)
        release.signal()
        await applying.value
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id, b)
        XCTAssertEqual(store.currentLiveAnchor.characterOffset, visited.characterOffset)
    }

    func testDeferredMoveProtectsBothPathsBeforeTheFirstScanAndRetiresAnAcknowledgedCopy() async throws {
        let (store, persistence, inbox, library) = try workspace()
        defer { store.shutdownMonitoring() }
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let initial = try await reconcileLibrary(library, into: store)
        let before = ReadingAnchor(snippet: "Original A")
        try await store.readingPositions.database.save([a: before])
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(a.relativePath),
                                         to: library.rootURL.appendingPathComponent(b.relativePath))
        let after = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: initial, current: after)
        let operation = UUID()
        var receipt = WorkspaceMoveReceipt(generation: nil)
        receipt.deferChanges(delta, in: after, operation: operation, at: Date())

        let positions = ReadingPositions(persistence: persistence)
        positions.setDeferred(receipt.deferred, in: library.id)
        try await positions.recoverIfNeeded(in: library.id, inbox: inbox)
        let protected = try await positions.contains(b)
        XCTAssertTrue(protected)
        let replacement = ReadingAnchor(snippet: "New file at A")
        positions.record(replacement, for: a)
        positions.flush()
        let original = try await positions.database.anchor(for: a)
        XCTAssertEqual(original, before)
        try await inbox.stageDeferredChanges(receipt.deferred, in: library.id)
        try await positions.recoverIfNeeded(in: library.id, inbox: inbox)
        try await inbox.finishRename(operation, for: library.id)

        // Simulate a stop before the registry removed its copy.
        let restarted = ReadingPositions(persistence: persistence)
        restarted.setDeferred(receipt.deferred, in: library.id)
        try await restarted.recoverIfNeeded(in: library.id, inbox: inbox)
        let reused = try await restarted.anchor(for: a)
        let carried = try await restarted.anchor(for: b)
        XCTAssertEqual(reused, replacement)
        XCTAssertEqual(carried, before)
    }

    func testAConcurrentSampleDoesNotSkipLaunchRecovery() async throws {
        let (store, _, inbox, library) = try workspace()
        defer { store.shutdownMonitoring() }
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let other = DocumentID(libraryID: library.id, relativePath: "Other.md")
        let saved = ReadingAnchor(snippet: "Paragraph 42", characterOffset: 1000)
        let positions = store.readingPositions
        try await positions.database.save([a: saved])
        _ = try await reconcileLibrary(library, into: store)
        try FileManager.default.moveItem(at: library.rootURL.appendingPathComponent(a.relativePath),
                                         to: library.rootURL.appendingPathComponent(b.relativePath))
        let after = try await scanSnapshot(for: library)
        try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: after), stageRenames: true)
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let blocker = Task { await inbox.pausePositionLookups(entered: entered.continuation, until: release) }
        var waiting = entered.stream.makeAsyncIterator()
        _ = await waiting.next()
        let started = AsyncStream<Void>.makeStream()
        let lookup = Task {
            started.continuation.yield()
            try await positions.recoverIfNeeded(in: library.id, inbox: inbox)
            return try await positions.anchor(for: b)
        }
        var recovering = started.stream.makeAsyncIterator()
        _ = await recovering.next()
        positions.record(ReadingAnchor(snippet: "Another note"), for: other)
        release.signal()
        await blocker.value
        let restored = try await lookup.value
        XCTAssertEqual(restored, saved)
    }

    func testHeldSamplesFollowOnlyPublishedMovesWhenTheFirstReceiptFails() async throws {
        let (store, persistence, _, library) = try workspace()
        defer { store.shutdownMonitoring() }
        let positions = store.readingPositions
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
        let a = id("A"), b = id("B"), c = id("C")
        let original = ReadingAnchor(snippet: "Old")
        let later = ReadingAnchor(snippet: "Scroll under B")
        let first = UUID(), second = UUID()
        try await positions.database.save([a: original])
        let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
        try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
        positions.beginMove([a: b], in: library.id, operationID: first)
        do {
            try await positions.applyRenames([a: b], in: library.id, operationID: first, stagedAt: Date())
            XCTFail("The first move should still need recovery.")
        } catch is SearchDatabaseError {}
        positions.endMove(in: library.id)
        positions.record(later, for: b)
        let swap = [b: c, c: b]
        positions.beginMove(swap, in: library.id, operationID: second)
        try sql.run("DROP TRIGGER interrupt")
        try await positions.applyRenames([a: b], in: library.id, operationID: first, stagedAt: Date())
        try await positions.applyRenames(swap, in: library.id, operationID: second, stagedAt: Date())
        positions.endMove(in: library.id)
        let final = try await positions.database.anchor(for: c)
        XCTAssertEqual(final, later)
        for path in [a, b] {
            let old = try await positions.database.anchor(for: path)
            XCTAssertNil(old)
        }
    }

    func testReplayedPublicationReleasesBothPathsWithoutMovingAPositionTwice() async throws {
        let (store, _, inbox, library) = try workspace()
        defer { store.shutdownMonitoring() }
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let original = ReadingAnchor(snippet: "Original paragraph", characterOffset: 400)
        let initial = try await reconcileLibrary(library, into: store)
        try await store.readingPositions.database.save([a: original])
        try FileManager.default.moveItem(at: library.rootURL.appending(path: a.relativePath), to: library.rootURL.appending(path: b.relativePath))
        let moved = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: initial, current: moved)
        XCTAssertEqual(delta.renamed, [a: b])
        // The Inbox and positions survived an exit before the checkpoint.
        let snapshot = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: moved, reconciliation: delta)
        let committed = try await inbox.reconcile(snapshot, stageRenames: true)
        _ = await store.reconcileM4Stores(for: moved, reconciliation: delta, reviewSummary: committed,
                                          isInitialBaseline: false, activeExclusions: [], isCurrent: { true })
        let saved = try await store.readingPositions.database.anchor(for: b)
        XCTAssertEqual(saved, original)
        await store.applySuccessfulSnapshot(moved, reconciliation: delta, isInitialBaseline: false)
        let occupied = try await store.hasReadingPosition(a)
        let restored = try await store.readingPositions.anchor(for: b)
        XCTAssertFalse(occupied)
        XCTAssertEqual(restored, original)
        let latest = ReadingAnchor(snippet: "Second visit", characterOffset: 450)
        store.readingPositions.record(latest, for: b)
        store.readingPositions.finishWriting()
        let stored = try await store.readingPositions.database.anchor(for: b)
        let remaining = try await store.readingPositions.database.heldMoves(in: library.id)
        XCTAssertEqual(stored, latest)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testPlaceholderWithoutInboxRecordAcknowledgesHeldScrollWithoutErasingHistory() async throws {
        let (store, persistence, inbox, library) = try workspace()
        let a = DocumentID(libraryID: library.id, relativePath: "Cloud.md")
        let b = DocumentID(libraryID: library.id, relativePath: "Remote.md")
        let operation = UUID()
        let move = [a: b]
        let latest = ReadingAnchor(snippet: "Downloaded in the meantime")
        try await inbox.reconcile(.init(libraryID: library.id, documents: [], pendingDocumentIDs: [a]))
        store.readingPositions.beginMove(move, in: library.id, operationID: operation)
        store.readingPositions.record(latest, for: b)
        store.shutdownMonitoring()
        let summary = try await inbox.reconcile(
            .init(libraryID: library.id, documents: [], renames: move, pendingDocumentIDs: [b]),
            stageRenames: true, initialChanges: .init(libraryID: library.id, renamed: move), previous: nil, operation: operation
        )
        XCTAssertEqual(summary.renameOperationID, operation)
        XCTAssertTrue(summary.renamedDocuments.isEmpty)
        let resumed = ReadingPositions(persistence: persistence)
        let reopened = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        try await resumed.recoverIfNeeded(in: library.id, inbox: reopened)
        let occupied = try await resumed.contains(a)
        let saved = try await resumed.database.anchor(for: b)
        let held = try await resumed.database.heldMoves(in: library.id)
        XCTAssertFalse(occupied)
        XCTAssertEqual(saved, latest)
        XCTAssertTrue(held.isEmpty)
    }

    func testQuitDuringPublicationPersistsTheOperationBeforeTheInboxCanStageIt() async throws {
        let (store, persistence, inbox, library) = try workspace()
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
        let a = id("A"), b = id("B"), c = id("C")
        let initial = try await reconcileLibrary(library, into: store)
        try await store.readingPositions.database.save([a: ReadingAnchor(snippet: "Earlier visit")])
        try FileManager.default.moveItem(at: library.rootURL.appending(path: a.relativePath), to: library.rootURL.appending(path: b.relativePath))
        let moved = try await scanSnapshot(for: library)
        let delta = LibraryReconciler.reconcile(previous: initial, current: moved)
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let blocker = Task { await inbox.pausePositionLookups(entered: entered.continuation, until: release) }
        var waiting = entered.stream.makeAsyncIterator()
        _ = await waiting.next()
        let turn = Task { await store.applySuccessfulSnapshot(moved, reconciliation: delta, isInitialBaseline: false) }
        let published = await waitUntil { store.workspaceMoves[library.id] != nil }
        XCTAssertTrue(published)
        let latest = ReadingAnchor(snippet: "After moving")
        store.readingPositions.record(latest, for: b)
        store.saveImmediately()
        let atQuit = persistence.load()
        store.shutdownMonitoring()
        release.signal()
        await blocker.value
        await turn.value
        // No cancelled task could have saved a second time after a real exit.
        try persistence.save(atQuit)
        let pending = try XCTUnwrap(atQuit.workspaceMoves[library.id]?.deferred.first?.renameOperationID)
        let held = try await store.readingPositions.database.heldMoves(in: library.id)
        XCTAssertEqual(held.map(\.operationID), [pending])
        let resumed = AppStore(persistence: persistence, changeMonitor: LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false),
                               autoLaunchRestore: false)
        defer { resumed.shutdownMonitoring() }
        await resumed.ensureMonitoringEventLoopStarted().value
        await resumed.applySuccessfulSnapshot(moved, reconciliation: delta, isInitialBaseline: false)
        let cleared = try await resumed.readingPositions.database.heldMoves(in: library.id)
        XCTAssertTrue(cleared.isEmpty)
        try FileManager.default.moveItem(at: library.rootURL.appending(path: b.relativePath), to: library.rootURL.appending(path: c.relativePath))
        let next = try await scanSnapshot(for: library)
        await resumed.applySuccessfulSnapshot(next, reconciliation: LibraryReconciler.reconcile(previous: moved, current: next), isInitialBaseline: false)
        let carried = try await resumed.readingPositions.anchor(for: c)
        let vacant = try await resumed.hasReadingPosition(b)
        XCTAssertEqual(carried, latest)
        XCTAssertFalse(vacant)
    }

    func testQuitBeforeReceiptOrAfterFailedMovePreservesSwapAndFollowsLaterMove() async throws {
        for hasReceipt in [false, true] {
            let (store, persistence, _, library) = try workspace()
            let positions = store.readingPositions
            func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
            let a = id("A"), b = id("B"), c = id("C")
            let original = ReadingAnchor(snippet: "Original B")
            let latest = ReadingAnchor(snippet: "After the swap")
            let swap = [a: b, b: a]
            let operation = UUID()
            try await positions.database.save([a: ReadingAnchor(snippet: "Original A"), b: original])
            let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
            try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
            positions.beginMove(swap, in: library.id, operationID: operation)
            let staged = Date()
            if hasReceipt {
                do {
                    try await positions.applyRenames(swap, in: library.id, operationID: operation, stagedAt: staged)
                    XCTFail("The swap should still need recovery.")
                } catch is SearchDatabaseError {}
                positions.endMove(in: library.id)
            }
            positions.record(latest, for: b)
            store.shutdownMonitoring()
            let before = try await positions.database.anchor(for: b)
            XCTAssertEqual(before, original)
            try sql.run("DROP TRIGGER interrupt")
            let resumed = ReadingPositions(persistence: persistence)
            try await resumed.recoverIfNeeded(in: library.id, inbox: nil)
            let held = try await resumed.anchor(for: b)
            XCTAssertEqual(held, latest)
            try await resumed.applyRenames(swap, in: library.id, operationID: operation, stagedAt: staged)
            try await resumed.applyRenames([b: c], in: library.id, operationID: UUID(), stagedAt: Date())
            let other = try await resumed.database.anchor(for: a)
            let vacated = try await resumed.database.anchor(for: b)
            let carried = try await resumed.database.anchor(for: c)
            XCTAssertEqual(other, original)
            XCTAssertNil(vacated)
            XCTAssertEqual(carried, latest)
            let stillHeld = try await resumed.database.heldMoves(in: library.id)
            XCTAssertTrue(stillHeld.isEmpty)
        }
    }

    func testRelaunchAppliesAFailedSwapFromTheInboxOnceBeforeALaterMove() async throws {
        let (store, persistence, inbox, library) = try workspace()
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
        func rename(_ source: String, _ target: String) throws {
            try FileManager.default.moveItem(at: library.rootURL.appending(path: source), to: library.rootURL.appending(path: target))
        }
        let a = id("A"), b = id("Other"), c = id("C")
        let original = ReadingAnchor(snippet: "Original Other")
        let latest = ReadingAnchor(snippet: "After the swap")
        let initial = try await reconcileLibrary(library, into: store)
        let positions = store.readingPositions
        try await positions.database.save([a: ReadingAnchor(snippet: "Original A"), b: original])

        try rename("A.md", "temporary")
        try rename("Other.md", "A.md")
        try rename("temporary", "Other.md")
        let swapped = try await scanSnapshot(for: library)
        let swap = LibraryReconciler.reconcile(previous: initial, current: swapped)
        XCTAssertEqual(swap.renamed, [a: b, b: a])
        positions.beginMove(swap.renamed, in: library.id)
        let first = try await inbox.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: swapped, reconciliation: swap), stageRenames: true
        )
        let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
        try sql.run("CREATE TRIGGER interrupt BEFORE DELETE ON positions BEGIN SELECT RAISE(ABORT, 'test'); END")
        do {
            try await positions.recoverIfNeeded(in: library.id, inbox: inbox, reconciling: first)
            XCTFail("The swap should still need recovery.")
        } catch is SearchDatabaseError {}
        positions.endMove(in: library.id)
        positions.record(latest, for: b)
        store.shutdownMonitoring()
        let protected = try await positions.database.anchor(for: b)
        XCTAssertEqual(protected, original)
        try sql.run("DROP TRIGGER interrupt")

        try rename("Other.md", "C.md")
        let moved = try await scanSnapshot(for: library)
        let next = LibraryReconciler.reconcile(previous: swapped, current: moved)
        XCTAssertEqual(next.renamed, [b: c])
        let second = try await inbox.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: moved, reconciliation: next), stageRenames: true
        )
        let operations = await inbox.pendingRenames(for: library.id).map(\.renameOperationID)
        XCTAssertEqual(operations, [first.renameOperationID, second.renameOperationID])

        // A publication drains the older receipt before its own, then a further launch replays both.
        let resumed = ReadingPositions(persistence: persistence)
        resumed.beginMove(next.renamed, in: library.id, operationID: second.renameOperationID)
        try await resumed.recoverIfNeeded(in: library.id, inbox: inbox, reconciling: first, recovering: true)
        resumed.endMove(in: library.id)
        let replayed = ReadingPositions(persistence: persistence)
        try await replayed.recoverIfNeeded(in: library.id, inbox: inbox)
        for reader in [resumed, replayed] {
            let carried = try await reader.anchor(for: c)
            let vacated = try await reader.anchor(for: b)
            let other = try await reader.anchor(for: a)
            let held = try await reader.database.heldMoves(in: library.id)
            XCTAssertEqual(carried, latest)
            XCTAssertNil(vacated)
            XCTAssertEqual(other, original)
            XCTAssertTrue(held.isEmpty)
        }
    }

    func testTwoQuitsWithAReusedPathKeepBothVisitsUntilTheirOwnMoveCommits() async throws {
        let (store, persistence, inbox, library) = try workspace()
        func id(_ name: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: name + ".md") }
        let a = id("A"), b = id("B"), c = id("C")
        let original = ReadingAnchor(snippet: "A, now at B")
        let replacement = ReadingAnchor(snippet: "A different note at B")
        var receipt = WorkspaceMoveReceipt(generation: nil)
        let first = UUID()
        try FileManager.default.moveItem(at: library.rootURL.appending(path: a.relativePath), to: library.rootURL.appending(path: b.relativePath))
        let moved = try await scanSnapshot(for: library)
        receipt.deferChanges(.init(libraryID: library.id, renamed: [a: b]), in: moved, operation: first, at: Date())
        store.readingPositions.beginMove([a: b], in: library.id, operationID: first)
        store.readingPositions.record(original, for: b)
        store.shutdownMonitoring()

        try FileManager.default.moveItem(at: library.rootURL.appending(path: b.relativePath), to: library.rootURL.appending(path: c.relativePath))
        try writeUTF8("A different note at B", to: b.relativePath, in: library.rootURL)
        let reusedPaths = try await scanSnapshot(for: library)
        receipt.deferChanges(LibraryReconciler.reconcile(previous: moved, current: reusedPaths), in: reusedPaths, previous: moved.baseline,
                             operation: UUID(), at: Date())
        XCTAssertEqual(receipt.deferred.flatMap(\.renamedDocuments).map(\.to), [b, c])
        let offline = ReadingPositions(persistence: persistence)
        offline.setDeferred(receipt.deferred, in: library.id)
        try await offline.recoverIfNeeded(in: library.id, inbox: nil)
        do {
            _ = try await offline.anchor(for: b)
            XCTFail("A held visit from a previous move must not restore in the replacement.")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadUnknown)
        }
        offline.record(replacement, for: b)
        offline.finishWriting()

        try await inbox.stageDeferredChanges(receipt.deferred, in: library.id)
        let resumed = ReadingPositions(persistence: persistence)
        try await resumed.recoverIfNeeded(in: library.id, inbox: inbox)
        let carried = try await resumed.anchor(for: c)
        let reused = try await resumed.anchor(for: b)
        let remaining = try await resumed.database.heldMoves(in: library.id)
        XCTAssertEqual(carried, original)
        XCTAssertEqual(reused, replacement)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testBackDuringAnOutstandingLookupRetriesTheSavedAnchor() async throws {
        let (store, _, _, library) = try workspace()
        defer { store.shutdownMonitoring() }
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let other = DocumentID(libraryID: library.id, relativePath: "Other.md")
        let original = ReadingAnchor(snippet: "Paragraph 24", characterOffset: 511)
        try await store.readingPositions.database.save([b: original])
        let move = [b: a]
        store.readingPositions.beginMove(move, in: library.id)
        defer { store.readingPositions.endMove(in: library.id) }
        let oldLoad = try await openBlockedByMove(a, in: store)
        store.openDocument(other, userInitiated: false)
        await flushDocumentWork(store)
        XCTAssertEqual(store.backHistory.last?.documentID, a)
        XCTAssertNil(store.backHistory.last?.anchor)
        XCTAssertEqual(store.loadedDocument?.id, other)
        let otherAnchor = store.currentLiveAnchor
        XCTAssertEqual(try lookupsWaitingForMove(in: store), 1, "The cancelled lookup must still be waiting for the move.")
        try await store.readingPositions.applyRenames(move, in: library.id, operationID: UUID(), stagedAt: Date())
        store.readingPositions.endMove(in: library.id)
        await oldLoad.value
        XCTAssertEqual(store.loadedDocument?.id, other)
        XCTAssertEqual(store.currentLiveAnchor, otherAnchor)
        store.goBack()
        await flushDocumentWork(store)
        XCTAssertEqual(store.loadedDocument?.id, a)
        XCTAssertEqual(store.currentLiveAnchor, original)
    }

    func testMountedReaderAndSourceIgnoreDelayedFallbackUntilTheReaderScrolls() async throws {
        _ = NSApplication.shared
        for source in [false, true] {
            let (store, persistence, _, library) = try workspace()
            defer { store.shutdownMonitoring() }
            let a = DocumentID(libraryID: library.id, relativePath: "A.md")
            let saved = ReadingAnchor(snippet: "Paragraph 62", characterOffset: 1450)
            try await store.readingPositions.database.save([a: saved])
            let sql = try SearchDatabase(url: persistence.positionsDatabaseURL)
            try sql.run("UPDATE positions SET anchor = 'broken'")
            store.openDocument(a, recordHistory: false, userInitiated: false)
            await flushDocumentWork(store)
            let loaded = try XCTUnwrap(store.loadedDocument)
            XCTAssertTrue(store.readingPositionUnresolved)
            if source { _ = store.setShowSourceView(true) }
            XCTAssertEqual(store.showSourceView, source)
            try await store.readingPositions.database.save([a: saved])
            var reports = 0
            let view = SelectableReaderView(
                documentID: a, renderedDocument: source ? nil : store.renderedDocument,
                sourceText: loaded.sourceText, sourceRevision: loaded.contentRevision,
                documentFormat: .markdown, isSourceMode: source, themeSnapshot: store.activeThemeSnapshot,
                findMatches: [], activeFindMatchIndex: 0, findRevision: 0,
                scrollTarget: store.pendingScrollTarget, scrollRequestRevision: store.scrollRequestRevision,
                passageSelectionController: store.passageSelection, onContentWidthChange: { _ in },
                onReadingInteraction: { [token = store.activeLoadToken] in
                    store.readerDidScroll(a, token: token, source: source)
                }, onReadingPositionChange: { offset, fraction in
                    reports += 1
                    store.reportReadingPosition(characterOffset: offset, scrollFraction: fraction)
                }, onLinkTap: { _ in }
            )
            let coordinator = view.makeCoordinator()
            let scroll = coordinator.makeScrollView()
            scroll.frame = NSRect(x: 0, y: 0, width: 540, height: 320)
            let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = scroll
            defer {
                SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator)
                window.contentView = nil
            }
            scroll.layoutSubtreeIfNeeded()
            coordinator.applyRepresentableUpdate(view)
            let fallbackReported = await waitUntil { reports > 0 }
            XCTAssertTrue(fallbackReported, "Exercise the actual delayed programmatic callback.")
            store.flushReadingPositions(leavingDocument: true)
            let preserved = try await store.readingPositions.database.anchor(for: a)
            XCTAssertEqual(preserved, saved)
            let entry = store.navigationEntry(a)
            XCTAssertNil(entry.anchor)
            XCTAssertNil(entry.viewport)
            XCTAssertNil(entry.selection)

            scroll.contentView.scroll(to: NSPoint(x: 0, y: 650))
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
            coordinator.flushReadingPosition()
            store.flushReadingPositions()
            let newPosition = try await store.readingPositions.database.anchor(for: a)
            XCTAssertFalse(store.readingPositionUnresolved)
            XCTAssertGreaterThan(store.currentLiveAnchor.characterOffset, 0)
            XCTAssertEqual(newPosition, store.currentLiveAnchor)
            XCTAssertNotEqual(newPosition, saved)
        }
    }
}
