import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class WorkspaceCheckpointRecoveryTests: XCTestCase, BoolWaitUntilTestSupport {
    struct Fixture {
        let library: LibraryRecord
        let persistence: PersistenceStore
        let initial: LibrarySnapshot
        let first: DocumentID
        let second: DocumentID
        let generation: UUID

        @MainActor
        func open() -> AppStore {
            AppStore(persistence: persistence, changeMonitor: LibraryChangeMonitor(scanner: LibrarySnapshotScanner(), deliverLiveEvents: false), autoLaunchRestore: false)
        }

        func swap() throws {
            let folder = library.rootURL
            let a = folder.appending(path: first.relativePath)
            let b = folder.appending(path: second.relativePath)
            let temp = folder.appending(path: "temporary")
            try FileManager.default.moveItem(at: a, to: temp)
            try FileManager.default.moveItem(at: b, to: a)
            try FileManager.default.moveItem(at: temp, to: b)
        }
    }

    private func fixture() async throws -> Fixture {
        let root = try makeTempDirectory(prefix: "WorkspaceRecovery")
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Notes")
        try writeUTF8("# First\nAAA", to: "A.md", in: folder)
        try writeUTF8("# Second\nBBB", to: "B.md", in: folder)
        let persistence = PersistenceStore(fileURL: root.appending(path: "Support/state.json"))
        var library = LibraryRecord(displayName: "Notes", rootPath: folder.path, rootIdentity: LibraryRootIdentity.capture(at: folder))
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let inventory = try await scanSnapshot(for: library)
        library.lastDocumentPath = "A.md"
        var folds = DocumentFolds()
        folds["A.md"] = [MarkdownFoldID(Data(repeating: 23, count: 32))]
        library.documentFolds = folds
        var state = AppStateSnapshot(libraries: [library])
        state.favorites[a] = try XCTUnwrap(DocumentFavorite(a, library: library, snapshot: inventory))
        try persistence.save(state)
        let generation = try await LibraryCheckpointStore(persistence: persistence).save(inventory.baseline, for: library)
        return try Fixture(library: library, persistence: persistence, initial: inventory, first: a, second: b, generation: XCTUnwrap(generation))
    }

    private func check(_ store: AppStore, follows target: DocumentID, file: StaticString = #filePath, line: UInt = #line) throws {
        let library = try XCTUnwrap(store.library(for: target.libraryID), file: file, line: line)
        XCTAssertEqual(library.lastDocumentPath, target.relativePath, file: file, line: line)
        XCTAssertEqual(library.documentFolds?[target.relativePath], [MarkdownFoldID(Data(repeating: 23, count: 32))], file: file, line: line)
        XCTAssertEqual(Set(store.favorites.keys), [target], file: file, line: line)
        XCTAssertTrue(store.isFavorite(target), file: file, line: line)
    }

    func testRecoveryBeforeAndAfterCommitNeverReplaysASwapTwice() async throws {
        for interrupted in [true, false] {
            let fixture = try await fixture()
            let store = fixture.open()
            let library = fixture.library
            let persistence = fixture.persistence
            await store.ensureMonitoringEventLoopStarted().value
            if interrupted {
                store.checkpoints = LibraryCheckpointStore(persistence: persistence, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
            }
            try fixture.swap()
            let changed = try await scanSnapshot(for: library)
            let reconciliation = LibraryReconciler.reconcile(previous: fixture.initial, current: changed)
            XCTAssertEqual(reconciliation.renamed.count, 2)
            await store.applySuccessfulSnapshot(changed, reconciliation: reconciliation, isInitialBaseline: false)
            try check(store, follows: fixture.second)
            let committed = try await LibraryCheckpointStore(persistence: persistence).load(for: library)
            XCTAssertEqual(committed?.generation == fixture.generation, interrupted)
            // Simulate an exit before the next debounced registry write.
            var registry = persistence.load()
            if !interrupted {
                var receipt = WorkspaceMoveReceipt(generation: fixture.generation)
                receipt.record(reconciliation.renamed)
                registry.workspaceMoves[library.id] = receipt
            }
            XCTAssertEqual(registry.workspaceMoves[library.id]?.generation, fixture.generation)
            store.saveImmediately()
            store.shutdownMonitoring()
            try persistence.save(registry)
            let reopened = fixture.open()
            defer { reopened.shutdownMonitoring() }
            reopened.restoreOnLaunch()
            await reopened.restoreOnLaunchTask?.value
            let settled = await waitUntil { reopened.latestSnapshotsByLibrary[library.id] != nil && !reopened.isPublishingSnapshot(for: library.id) }
            XCTAssertTrue(settled)
            try check(reopened, follows: fixture.second)
            reopened.saveImmediately()
            XCTAssertNil(persistence.load().workspaceMoves[library.id])
            let repaired = try await LibraryCheckpointStore(persistence: persistence).load(for: library)
            XCTAssertEqual(repaired?.baseline, changed.baseline)
        }
    }

    func testInterruptedSwapStillRecognizesANewerOfflineRename() async throws {
        let fixture = try await fixture()
        let store = fixture.open()
        let library = fixture.library
        await store.ensureMonitoringEventLoopStarted().value
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        try fixture.swap()
        let changed = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(changed, reconciliation: LibraryReconciler.reconcile(previous: fixture.initial, current: changed),
                                            isInitialBaseline: false)
        store.saveImmediately()
        store.shutdownMonitoring()
        try FileManager.default.moveItem(at: library.rootURL.appending(path: "B.md"), to: library.rootURL.appending(path: "C.md"))
        let reopened = fixture.open()
        defer { reopened.shutdownMonitoring() }
        reopened.scanLibrary(id: library.id)
        await reopened.lastMonitoringTask?.value
        let settled = await waitUntil { reopened.latestSnapshotsByLibrary[library.id] != nil && !reopened.isPublishingSnapshot(for: library.id) }
        XCTAssertTrue(settled)
        try check(reopened, follows: DocumentID(libraryID: library.id, relativePath: "C.md"))
    }

    func testInaccessibleInboxDefersPrivateSwapsUntilRecovery() async throws {
        let fixture = try await fixture()
        let library = fixture.library
        let directory = fixture.persistence.reviewStorageDirectoryURL
        let backup = directory.deletingLastPathComponent().appending(path: "Paused")
        let fm = FileManager.default
        do {
            let seed = fixture.open()
            defer { seed.shutdownMonitoring() }
            await seed.ensureMonitoringEventLoopStarted().value
            await seed.applySuccessfulSnapshot(fixture.initial, reconciliation: nil, isInitialBaseline: true)
            let record = try XCTUnwrap(fixture.initial.documents[fixture.first])
            let anchor = try captureAnchor(in: "# First\nAAA", quote: "AAA", surface: .markdownSource, revision: record.revision)
            _ = try await seed.privateNoteStore.createNote(documentID: fixture.first, anchor: anchor, body: "Private")
            seed.saveImmediately()
        }
        try fixture.swap()
        try fm.moveItem(at: directory, to: backup)
        try Data("No access".utf8).write(to: directory)
        for pass in 0...2 {
            if pass == 2 {
                try fm.removeItem(at: directory)
                try fm.moveItem(at: backup, to: directory)
            }
            let store = fixture.open()
            defer { store.shutdownMonitoring() }
            store.restoreOnLaunch()
            await store.restoreOnLaunchTask?.value
            let settled = await waitUntil { store.latestSnapshotsByLibrary[library.id] != nil && !store.isPublishingSnapshot(for: library.id) }
            XCTAssertTrue(settled)
            let notes = try await store.privateNoteStore.allNotes(in: library.id)
            XCTAssertEqual(notes.map(\.documentID), [pass == 2 ? fixture.second : fixture.first])
            try check(store, follows: fixture.second)
            store.saveImmediately()
        }
    }

    func testMissingInboxStillInvalidatesApprovalAcrossEditAndRevert() async throws {
        let fixture = try await fixture()
        let directory = fixture.persistence.reviewStorageDirectoryURL
        try writeUTF8("damaged", to: "review.sqlite", in: directory)
        try writeUTF8("damaged", to: "state.json", in: directory)
        let id = fixture.first
        let original = DocumentRevisionAuthority(revision: try XCTUnwrap(fixture.initial.documents[id]?.revision), revisionGeneration: 41)
        do {
            let store = fixture.open()
            defer { store.shutdownMonitoring() }
            XCTAssertNil(store.reviewInboxStore)
            await store.ensureMonitoringEventLoopStarted().value
            let revisions = try XCTUnwrap(store.revisionReviewStore)
            _ = try await revisions.approveByHuman(documentID: id, expected: original, current: original)
            let before = await revisions.isRevisionApproved(documentID: id, current: original)
            XCTAssertTrue(before)
            var previous = fixture.initial
            for text in ["Edited", "# First\nAAA"] {
                try writeUTF8(text, to: id.relativePath, in: fixture.library.rootURL)
                let snapshot = try await scanSnapshot(for: fixture.library)
                let delta = LibraryReconciler.reconcile(previous: previous, current: snapshot)
                await store.applySuccessfulSnapshot(snapshot, reconciliation: delta, isInitialBaseline: false)
                previous = snapshot
            }
            store.saveImmediately()
        }
        try FileManager.default.removeItem(at: directory)
        let reopened = fixture.open()
        defer { reopened.shutdownMonitoring() }
        let revisions = try XCTUnwrap(reopened.revisionReviewStore)
        let approved = await revisions.isRevisionApproved(documentID: id, current: original)
        XCTAssertFalse(approved)
        let observed = await revisions.reconciliationMetadata(for: id)
        XCTAssertEqual(observed?.latestAuthority?.revisionGeneration, 43)
    }

    func testReconnectDuringCommitRetainsCorrectGenerationForNextSwap() async throws {
        let fixture = try await fixture()
        let store = fixture.open()
        defer { store.shutdownMonitoring() }
        let library = fixture.library
        await store.ensureMonitoringEventLoopStarted().value
        let barrier = ScanBarrier()
        barrier.arm()
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeCommit: { barrier.onBeforeOpenRoot() })
        let write = Task {
            await store.commitCheckpoint(for: library, previous: nil, replacements: nil) {
                store.library(for: library.id)?.rootPath == library.rootPath ? library : nil
            }
        }
        await barrier.waitUntilEntered()
        let moved = library.rootURL.deletingLastPathComponent().appending(path: "Moved")
        try FileManager.default.moveItem(at: library.rootURL, to: moved)
        store.libraries[0].rootPath = moved.path
        barrier.releasePausedScan()
        await write.value
        let current = store.libraries[0]
        let checkpoint = try await store.checkpoints.load(for: current)
        let committed = try XCTUnwrap(checkpoint?.generation)
        XCTAssertNotEqual(committed, fixture.generation)
        XCTAssertEqual(store.checkpointGenerations[library.id], committed)
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeCommit: { throw CocoaError(.fileWriteOutOfSpace) })
        let movedFixture = Fixture(library: current, persistence: fixture.persistence, initial: fixture.initial, first: fixture.first,
                                   second: fixture.second, generation: committed)
        try movedFixture.swap()
        let changed = try await scanSnapshot(for: current)
        await store.applySuccessfulSnapshot(changed, reconciliation: LibraryReconciler.reconcile(previous: fixture.initial, current: changed),
                                            isInitialBaseline: false)
        store.saveImmediately()
        XCTAssertEqual(fixture.persistence.load().workspaceMoves[library.id]?.generation, committed)
        store.shutdownMonitoring()
        let reopened = movedFixture.open()
        defer { reopened.shutdownMonitoring() }
        reopened.scanLibrary(id: library.id)
        await reopened.lastMonitoringTask?.value
        let settled = await waitUntil { reopened.latestSnapshotsByLibrary[library.id] != nil && !reopened.isPublishingSnapshot(for: library.id) }
        XCTAssertTrue(settled)
        try check(reopened, follows: fixture.second)
    }

    func testWorkspaceWriteFailureCannotAdvanceTheCheckpoint() async throws {
        let fixture = try await fixture()
        let store = fixture.open()
        defer { store.shutdownMonitoring() }
        await store.ensureMonitoringEventLoopStarted().value
        let old = try Data(contentsOf: fixture.persistence.fileURL)
        try FileManager.default.removeItem(at: fixture.persistence.fileURL)
        try FileManager.default.createDirectory(at: fixture.persistence.fileURL, withIntermediateDirectories: false)
        try fixture.swap()
        let changed = try await scanSnapshot(for: fixture.library)
        await store.applySuccessfulSnapshot(changed, reconciliation: LibraryReconciler.reconcile(previous: fixture.initial, current: changed),
                                            isInitialBaseline: false)
        let saved = try await LibraryCheckpointStore(persistence: fixture.persistence).load(for: fixture.library)
        XCTAssertEqual(saved?.generation, fixture.generation)
        try FileManager.default.removeItem(at: fixture.persistence.fileURL)
        try old.write(to: fixture.persistence.fileURL)
    }

    func testEarlyRefreshAndSaveWaitForTheSameInventory() async throws {
        let fixture = try await fixture()
        let library = fixture.library
        let store = fixture.open()
        defer { store.shutdownMonitoring() }
        try fixture.swap()
        let barrier = ScanBarrier()
        barrier.arm()
        store.checkpoints = LibraryCheckpointStore(persistence: fixture.persistence, beforeLoad: { barrier.onBeforeOpenRoot() })
        store.restoreOnLaunch()
        await barrier.waitUntilEntered()
        store.scanLibrary(id: library.id)
        store.reloadAfterHumanSave(fixture.first)
        let active = await store.changeMonitor.isMonitoring(libraryID: library.id)
        barrier.releasePausedScan()
        XCTAssertFalse(active)
        await store.restoreOnLaunchTask?.value
        await store.lastMonitoringTask?.value
        await store.humanSaveRescanTasks[library.id]?.value
        let settled = await waitUntil { store.latestSnapshotsByLibrary[library.id] != nil && !store.isPublishingSnapshot(for: library.id) }
        XCTAssertTrue(settled)
        XCTAssertEqual(barrier.scansSinceArm, 1)
        try check(store, follows: fixture.second)
    }
}
