import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibrarySnapshotCoordinatorTests: XCTestCase {
    func testReplacementRequiresPinnedBaselineAndInvalidationStopsWork() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let identity = try XCTUnwrap(LibraryRootIdentity.capture(at: root))
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: identity)
        let id = library.id
        let coordinator = LibrarySnapshotCoordinator()
        var events: [String] = []
        var reset: M4CleanReplacementResetStage? = .needsReviewResetAndBaseline

        func apply(_ pinned: Bool) async {
            let snapshot = LibrarySnapshot(libraryID: id, rootPath: root.path, documents: [:],
                                           scannedRootIdentity: pinned ? identity.filesystemIdentity : nil)
            await coordinator.apply(
                snapshot, reconciliation: .empty(libraryID: id), isInitialBaseline: false, includeReview: false,
                registration: { .init(library: library, offline: false, blocked: false, reset: reset) },
                awaitPrerequisites: {},
                authorize: { .allowed(didReplaceRoot: false) },
                awaitReset: { reset = .needsBaselineOnly },
                catalog: { .init(items: nil, tree: nil) },
                publish: { scan in
                    XCTAssertTrue(scan.cleanReplacement)
                    XCTAssertTrue(scan.isInitialBaseline)
                    XCTAssertNil(scan.reconciliation)
                    XCTAssertEqual(coordinator.applying[id], 1)
                    XCTAssertEqual(coordinator.latest[id], snapshot)
                    events.append("publish")
                },
                reconcile: { scan, _, currentRoot in
                    XCTAssertEqual(currentRoot()?.id, id)
                    await scan.synchronize(
                        currentRoot: currentRoot,
                        review: { events.append("review"); return nil },
                        annotations: { _ in events.append("annotations"); return false },
                        notifyChange: { events.append("notify") },
                        consumeRequests: { events.append("requests") },
                        acknowledgeSaves: { XCTFail("No review summary") },
                        replayRead: {
                            events.append("read")
                            coordinator.latest[id] = nil
                        },
                        index: { _ in XCTFail("Invalidated root") },
                        refreshInbox: { XCTFail("Invalidated root") },
                        activeDocument: { XCTFail("Invalidated root"); return nil },
                        refreshReview: { _ in XCTFail("Invalidated root") },
                        updateReader: { _, _ in XCTFail("Invalidated root") }
                    )
                },
                finish: { events.append("finish") }
            )
        }

        await apply(false)
        XCTAssertTrue(events.isEmpty)
        XCTAssertNil(coordinator.latest[id])
        XCTAssertEqual(reset, .needsBaselineOnly)
        var pending = LibrarySnapshot(libraryID: id, rootPath: root.path, capturedAt: .distantFuture, documents: [:])
        pending.folders = ["New"]
        coordinator.pending[id] = pending
        await apply(true)
        XCTAssertEqual(events, ["publish", "review", "annotations", "notify", "requests", "read", "finish"])
        XCTAssertEqual(coordinator.applying[id], 0)
        XCTAssertEqual(coordinator.pending[id], pending)
    }

    func testSynchronizationStopsIfRootOrReaderSelectionChanges() async {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/Notes")
        let id = library.id
        let document = DocumentID(libraryID: id, relativePath: "Note.md")
        let snapshot = LibrarySnapshot(libraryID: id, rootPath: library.rootPath, documents: [:])
        let projection = await LibrarySnapshotProjection.prepare(
            snapshot, reconciliation: nil, includeReview: false, previousItems: nil, previousFolders: nil
        )
        let publication = LibrarySnapshotPublication(
            snapshot: snapshot, library: library, projection: projection, previousTree: nil, previousFolders: nil,
            wasOffline: false, cleanReplacement: false, reconciliation: .empty(libraryID: id), isInitialBaseline: false
        )
        let summary = ReviewReconcileSummary(
            libraryID: id, wasInitialBaseline: false, reconnectedFromDisconnected: false, baselinedDocuments: [],
            addedDocuments: [], changedDocuments: [], renamedDocuments: [], deletedDocuments: [], excludedDocuments: [],
            restoredDocuments: [], unchangedCount: 0, reconciledAt: Date()
        )
        let order = ["review", "annotations", "notify", "requests", "saves", "read", "index", "inbox", "document", "reader"]
        for stop in ["review", "annotations", "requests", "saves", "read", "inbox", "document", "navigation", "reader"] {
            var events: [String] = []
            await publication.synchronize(
                currentRoot: { events.contains(stop) ? nil : library },
                review: { events.append("review"); return summary },
                annotations: { result in
                    XCTAssertEqual(result, summary)
                    events.append("annotations")
                    return true
                },
                notifyChange: { events.append("notify") },
                consumeRequests: { events.append("requests") },
                acknowledgeSaves: { events.append("saves") },
                replayRead: { events.append("read") },
                index: { _ in events.append("index") },
                refreshInbox: { events.append("inbox") },
                activeDocument: { stop == "navigation" && events.contains("document") ? nil : document },
                refreshReview: { _ in events.append("document") },
                updateReader: { active, mutated in
                    XCTAssertEqual(active, document)
                    XCTAssertTrue(mutated)
                    events.append("reader")
                }
            )
            let last = stop == "navigation" ? "document" : stop
            XCTAssertEqual(events, Array(order.prefix { $0 != last }) + [last])
        }
    }

    func testSwapMovesOnlyTheMatchingReadRevision() throws {
        let id = UUID()
        let source = DocumentID(libraryID: id, relativePath: "A.md")
        let target = DocumentID(libraryID: id, relativePath: "B.md")
        let item = DocumentItem(id: target, title: "Title", fileName: target.fileName, relativePath: target.relativePath,
                                directoryPath: target.directoryPath, format: target.format, fileSize: 4, modifiedAt: Date())
        let document = DocumentSnapshot(item: item, revision: "current", filesystemIdentity: nil)
        let snapshot = LibrarySnapshot(libraryID: id, rootPath: "/Notes", documents: [target: document])
        let move = try XCTUnwrap(SnapshotDocumentRename(source, renamed: [source: target, target: source], in: snapshot))
        func receipt(_ revision: String) -> DeferredReadReceipt {
            DeferredReadReceipt(token: 42, documentID: source, revision: revision, sourceText: "Text",
                                rejectedStoreRevision: "prior", hasObservedStaleSnapshot: true)
        }
        let moved = try XCTUnwrap(move.remap(receipt("current")))
        XCTAssertEqual(moved.documentID, target)
        XCTAssertEqual(moved.sourceText, "Text")
        XCTAssertEqual(moved.token, 42)
        XCTAssertTrue(moved.hasObservedStaleSnapshot)
        XCTAssertNil(move.remap(receipt("prior")))
    }
}
