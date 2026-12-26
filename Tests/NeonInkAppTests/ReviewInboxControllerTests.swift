import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class ReviewInboxControllerTests: XCTestCase {
    private let library = LibraryRecord(displayName: "Plans", rootPath: "/Plans")
    private var id: DocumentID { DocumentID(libraryID: library.id, relativePath: "Plan.md") }

    private func makeStore() async throws -> ReviewInboxStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let store = try ReviewInboxStore(storageDirectoryURL: url)
        try await scan("first", in: store)
        _ = try await store.applyReviewRequest(documentID: id, expectedRevision: "first")
        return store
    }

    private func scan(_ revision: String, in store: ReviewInboxStore) async throws {
        try await store.reconcile(.init(libraryID: library.id, documents: [
            .init(id: id, title: "Plan", contentRevision: revision)
        ]))
    }

    func testRefreshExcludesOfflineLibrariesAndDiscardsInvalidatedResults() async throws {
        let store = try await makeStore()
        let inbox = ReviewInboxController(store: store) { .init() }
        _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        XCTAssertTrue(inbox.reviewBaselineEstablished)
        XCTAssertEqual(inbox.visibleInbox.map(\.documentID), [id])

        // Simulate a library removal between the two durable reads.
        let applied = await inbox.refresh(libraries: {
            inbox.invalidate(libraryID: library.id)
            return [library]
        }, offlineIDs: { [] })
        XCTAssertFalse(applied)
        XCTAssertTrue(inbox.entries.isEmpty)

        _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [library.id] })
        XCTAssertFalse(inbox.reviewBaselineEstablished)
        XCTAssertTrue(inbox.entries.isEmpty)
    }

    func testReviewAndUndoUseRefreshedRowsAndStaleActionRequestsRescan() async throws {
        let store = try await makeStore()
        let inbox = ReviewInboxController(store: store) { .init(inboxVisible: true) }
        var scans: [UUID] = []
        var banners: [String] = []
        let actions = ReviewInboxActions(store: store, refresh: { [library] in
            _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        }, record: inbox.recordInboxDecision, rescan: { scans.append($0) }, banner: { message, _ in banners.append(message) })

        await actions.refresh()
        let target = try XCTUnwrap(inbox.entries.first).target
        await actions.apply(.review, id: id, target: target, title: "Plan")
        let receipt = try XCTUnwrap(inbox.inboxReviewReceipt)
        XCTAssertTrue(receipt.isReviewed)
        await actions.apply(.reopen, id: id, target: target, title: "Plan")
        XCTAssertNil(inbox.inboxReviewReceipt)
        XCTAssertNil(inbox.inboxDecisionAnnouncement(for: receipt))
        XCTAssertTrue(try XCTUnwrap(inbox.entries.first).needsReview)
        XCTAssertTrue(banners.isEmpty)

        try await scan("second", in: store)
        await actions.apply(.review, id: id, target: target, title: "Plan")
        XCTAssertEqual(scans, [library.id])
        XCTAssertEqual(banners.count, 1)
        XCTAssertNil(inbox.inboxReviewReceipt)
        XCTAssertTrue(try XCTUnwrap(inbox.entries.first).needsReview)
    }

    func testUndoCannotReopenReplacementSubmittedOnUnchangedEditedBytes() async throws {
        let store = try await makeStore()
        let inbox = ReviewInboxController(store: store) { .init(inboxVisible: true) }
        var warnings: [String] = []
        let actions = ReviewInboxActions(store: store, refresh: { [library] in
            _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        }, record: inbox.recordInboxDecision, rescan: { _ in }, banner: { message, _ in warnings.append(message) })

        try await scan("second", in: store)
        await actions.refresh()
        let edited = try XCTUnwrap(inbox.entries.first)
        await actions.apply(.review, id: id, target: edited.target, title: edited.title)
        let receipt = try XCTUnwrap(inbox.inboxReviewReceipt)
        _ = try await store.applyReviewRequest(documentID: id, expectedRevision: "second")
        await actions.reviewPending([edited])
        let replacement = try XCTUnwrap(inbox.visibleInbox.first)
        XCTAssertNil(inbox.inboxReviewReceipt)
        XCTAssertNotEqual(receipt.target, replacement.target)
        XCTAssertNotEqual(receipt.id, replacement.id)
        _ = try await store.markReviewed(documentID: id, expected: replacement.target)
        await actions.apply(.reopen, id: id, target: receipt.target, title: receipt.title)
        XCTAssertTrue(try XCTUnwrap(inbox.entries.first).isReviewed)
        XCTAssertNil(inbox.inboxReviewReceipt)
        XCTAssertEqual(warnings.count, 2)
    }

    func testBulkReviewKeepsStaleSubmissionPending() async throws {
        let store = try await makeStore()
        let inbox = ReviewInboxController(store: store) { .init() }
        let other = DocumentID(libraryID: library.id, relativePath: "Report.md")
        func scanBoth(_ planRevision: String) async throws {
            try await store.reconcile(.init(libraryID: library.id, documents: [
                .init(id: id, title: "Plan", contentRevision: planRevision),
                .init(id: other, title: "Report", contentRevision: "unchanged")
            ]))
        }
        try await scanBoth("first")
        _ = try await store.applyReviewRequest(documentID: other, expectedRevision: "unchanged")
        _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        let selection = inbox.visibleInbox
        XCTAssertEqual(selection.count, 2)
        try await scanBoth("second")

        var banners: [String] = []
        let actions = ReviewInboxActions(store: store, refresh: { [library] in
            _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        }, record: { _ in XCTFail() }, rescan: { _ in XCTFail() }, banner: { message, _ in banners.append(message) })
        await actions.reviewPending(selection)
        XCTAssertEqual(inbox.visibleInbox.map(\.documentID), [id])
        XCTAssertEqual(banners, ["Marked 1 reviewed. 1 skipped because the file or submission changed."])
    }

    func testReadRejectionRequiresCurrentLoadAndReplaysOnlyAfterMatchingScan() async throws {
        let store = try await makeStore()
        let reads = InboxReadState()
        var rescans: [UUID] = []
        var refreshes = 0
        for current in [false, true] {
            try await reads.record(in: store, token: 3, id: id, revision: "second", sourceText: "Text",
                                   isCurrent: { current }, rescan: { rescans.append($0) }, refresh: { refreshes += 1 })
            XCTAssertEqual(reads.deferred != nil, current)
        }
        XCTAssertEqual(rescans, [library.id])
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(reads.deferred?.rejectedStoreRevision, "first")

        try await scan("second", in: store)
        await reads.replay(in: store, token: 3, id: id, revision: "second", scannedRevision: "second",
                           rescan: { _ in XCTFail() }, onError: { XCTFail($0.localizedDescription) })
        XCTAssertNil(reads.deferred)
        let state = await store.documentState(for: id)
        XCTAssertEqual(state?.isCurrentRevisionRead, true)
        XCTAssertEqual(state?.isPendingInInbox, true)
    }

    func testSupersededRefreshCannotDrainOrPublish() async {
        let inbox = ReviewInboxController(store: nil) { .init() }
        let monitor = LibraryChangeMonitor()
        var events: [String] = []
        for pass in 1...2 {
            inbox.startRefresh(ready: Task {}, monitor: monitor, libraryIDs: [library.id],
                               isCurrent: { true }, registration: { _ in nil }, isRegistered: { _ in false },
                               drain: { events.append("drain \(pass)") }, refresh: { events.append("refresh \(pass)") })
        }
        await inbox.refreshTask?.value
        XCTAssertEqual(events, ["drain 2", "refresh 2"])
        XCTAssertFalse(inbox.isRefreshing)
    }
}
