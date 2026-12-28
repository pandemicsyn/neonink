import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryReconciliationGuardTests: XCTestCase {
    private enum Invalidation: CaseIterable {
        case removal, replacement, shutdown, blocked, reset
    }

    func testFullReviewChecksScopeAfterAuthorityLookupBeforeWriting() async throws {
        let (store, library, _) = try makeLibraries()
        defer { store.shutdownMonitoring() }
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        let scanner = LibrarySnapshotScanner()
        let initial = try await scanner.scanSnapshot(for: library).get()
        try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: initial))
        let id = DocumentID(libraryID: library.id, relativePath: "New.md")
        try Data("New".utf8).write(to: library.rootURL.appendingPathComponent(id.relativePath))
        let snapshot = try await scanner.scanSnapshot(for: library).get()
        let projection = await LibrarySnapshotProjection.prepare(snapshot, reconciliation: nil, includeReview: true, previousItems: nil, previousFolders: nil)
        let publication = LibrarySnapshotPublication(snapshot: snapshot, library: library, projection: projection,
                                                     previousTree: nil, previousFolders: nil, wasOffline: false, cleanReplacement: false, reconciliation: nil, isInitialBaseline: false)
        for invalidate in [true, false] {
            var checks = 0
            let result = await store.reconcileSnapshotReview(publication, observed: nil, previous: initial.baseline, operation: nil) {
                checks += 1
                return invalidate && checks >= 3 ? nil : library
            }
            let state = await inbox.documentState(for: id)
            XCTAssertEqual(result == nil, invalidate)
            XCTAssertEqual(state == nil, invalidate)
        }
    }

    func testStaleAdditionCannotClearAnApproval() async throws {
        try await checkInvalidation(added: true)
    }

    func testStaleChangeCannotInvalidateAnApproval() async throws {
        try await checkInvalidation(added: false)
    }

    private func makeLibraries() throws -> (AppStore, LibraryRecord, LibraryRecord) {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let replacement = workspace.appendingPathComponent("Replacement", isDirectory: true)
        for folder in [root, replacement] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        var next = library
        next.rootPath = replacement.path
        next.rootIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: replacement))
        let store = AppStore(persistence: PersistenceStore(fileURL: workspace.appendingPathComponent("state.json")), autoLaunchRestore: false)
        store.libraries = [library]
        return (store, library, next)
    }

    func testSupersededReplacementCannotClearTheNewRootsQueueOrInbox() async throws {
        let (store, library, next) = try makeLibraries()
        defer { store.shutdownMonitoring() }
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        try Data("New draft".utf8).write(to: next.rootURL.appendingPathComponent("Plan.md"))
        let scan = try await LibrarySnapshotScanner().scanSnapshot(for: next).get()
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: scan))

        // The previous reset is queued on the main actor. Rebind before it can run.
        store.clearStaleStateAfterCleanRootReplacement(for: library.id, restartMonitor: false)
        let reset = try XCTUnwrap(store.cleanReplacementResetTasks[library.id])
        store.libraries = [next]
        XCTAssertTrue(try store.mcpReviewQueue.submit(library: next, path: "Plan.md", revision: String(repeating: "a", count: 64)))
        await reset.value
        XCTAssertEqual(try store.mcpReviewQueue.pendingRequests(forLibraryID: next.id).map(\.path), ["Plan.md"])
        let state = await inbox.documentState(for: DocumentID(libraryID: library.id, relativePath: "Plan.md"))
        XCTAssertNotNil(state)
    }

    private func checkInvalidation(added: Bool) async throws {
        let (store, library, next) = try makeLibraries()
        defer { store.shutdownMonitoring() }
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let file = library.rootURL.appendingPathComponent(id.relativePath)
        let revisions = try XCTUnwrap(store.revisionReviewStore)
        let scanner = LibrarySnapshotScanner()
        try Data("First draft".utf8).write(to: file)
        let initial = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        let state = await store.reviewInboxStore?.documentState(for: id)
        let approved = try DocumentRevisionAuthority(reviewState: XCTUnwrap(state))
        try await revisions.approveByHuman(documentID: id, expected: approved, current: approved)
        let persisted = try Data(contentsOf: revisions.storeFileURL)

        try Data("Updated draft".utf8).write(to: file)
        let snapshot = try await scanner.scanSnapshot(for: library).get()
        let delta = LibraryReconciliation(libraryID: library.id, added: added ? [id] : [], modified: added ? [] : [id])
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        _ = try await inbox.reconcile(ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snapshot, reconciliation: delta))
        let coordinator = LibrarySnapshotCoordinator()
        for reason in Invalidation.allCases {
            store.libraries = [library]
            let generation = store.monitoringGeneration
            var blocked = false
            var reset: M4CleanReplacementResetStage?
            var applied: Bool?
            await coordinator.apply(
                snapshot, reconciliation: delta, isInitialBaseline: false, includeReview: false,
                registration: {
                    guard store.monitoringGeneration == generation, let live = store.libraries.first else { return nil }
                    return .init(library: live, offline: false, blocked: blocked, reset: reset)
                },
                awaitPrerequisites: {}, authorize: { .allowed(didReplaceRoot: false) }, awaitReset: {},
                catalog: { .init(items: nil, tree: nil) }, publish: { _ in },
                reconcile: { _, _, currentRoot in
                    // Allow entry, annotation planning, the document check and the tracked-record read.
                    // Invalidate at the return from the authority lookup without racing a timer.
                    var remaining = 4
                    applied = await store.reconcileM4Stores(
                        for: snapshot, reconciliation: delta, reviewSummary: nil,
                        isInitialBaseline: false, activeExclusions: [],
                        isCurrent: {
                            if remaining == 0 {
                                switch reason {
                                case .removal: store.libraries = []
                                case .replacement: store.libraries[0].rootIdentity = next.rootIdentity
                                case .shutdown: store.monitoringGeneration &+= 1
                                case .blocked: blocked = true
                                case .reset: reset = .needsReviewResetAndBaseline
                                }
                            }
                            remaining -= 1
                            return currentRoot() != nil
                        }
                    )
                    XCTAssertLessThan(remaining, 0)
                },
                finish: {}
            )
            XCTAssertEqual(applied, false, "\(reason)")
            XCTAssertEqual(try Data(contentsOf: revisions.storeFileURL), persisted, "\(reason)")
            let stillApproved = await revisions.isRevisionApproved(documentID: id, current: approved)
            XCTAssertTrue(stillApproved, "\(reason)")
        }

        // The same delta must still clear the approval when its publication stays valid.
        store.libraries = [library]
        let applied = await store.reconcileM4Stores(
            for: snapshot, reconciliation: delta, reviewSummary: nil,
            isInitialBaseline: false, activeExclusions: [], isCurrent: { true }
        )
        XCTAssertTrue(applied)
        let stillApproved = await revisions.isRevisionApproved(documentID: id, current: approved)
        XCTAssertFalse(stillApproved)
    }
}
