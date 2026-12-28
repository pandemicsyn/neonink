import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class ReviewInboxControllerTests: XCTestCase {
    private let library = LibraryRecord(displayName: "Plans", rootPath: "/Plans")
    private var id: DocumentID { DocumentID(libraryID: library.id, relativePath: "Plan.md") }

    func testPendingReasonFallsBackToTheChangeSummary() {
        func reason(_ state: ReviewInboxReviewState, message: String? = nil) -> String? {
            ReviewInboxRowItem(documentID: id, title: "Plan", libraryName: library.displayName,
                               target: .init(revision: "first", revisionGeneration: 1, submittedGeneration: 1),
                               readState: .read, reviewState: state, changeSummary: "Recreated after previous removal",
                               submissionMessage: message).reviewReason
        }
        XCTAssertEqual(reason(.needsReview), "Recreated after previous removal")
        XCTAssertEqual(reason(.needsReview, message: "Check dates"), "Check dates")
        XCTAssertNil(reason(.reviewed))
    }

    func testStorageErrorHasOneHomeAlongsideOfflineGuidance() {
        let offline = SearchLibraryOption(id: library.id, displayName: "Plans", isOffline: true)
        let online = SearchLibraryOption(id: UUID(), displayName: "Notes", isOffline: false)
        func placement(_ libraries: [SearchLibraryOption], rows: Bool = false) -> ReviewInboxView.StorageError? {
            let state = ReviewInboxView.offlineState(libraries: libraries, scope: .allLibraries)
            return ReviewInboxView.StorageError("Failed", hasRows: rows, offlineState: state)
        }
        XCTAssertEqual(placement([online]), .unavailable("Failed"))
        XCTAssertEqual(placement([online, offline]), .unavailable("Failed"))
        XCTAssertEqual(placement([online], rows: true), .banner("Failed"))
        XCTAssertEqual(placement([offline]), .banner("Failed"))
    }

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
        let refreshed = try XCTUnwrap(inbox.entries.first)
        XCTAssertTrue(refreshed.needsReview)
        XCTAssertEqual(refreshed.target.revision, "second", "A rejected review shows the version that replaced it")
        XCTAssertNotEqual(refreshed.target, target)
    }

    func testUndoReceiptRefreshesDuplicateNameWithoutChangingTarget() async throws {
        let store = try await makeStore()
        let inbox = ReviewInboxController(store: store) { .init(inboxVisible: true) }
        let actions = ReviewInboxActions(store: store, refresh: { [library] in
            _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        }, record: inbox.recordInboxDecision, rescan: { _ in }, banner: { _, _ in })
        await actions.refresh()
        let target = try XCTUnwrap(inbox.entries.first).target
        await actions.apply(.review, id: id, target: target, title: "Plan")
        let other = DocumentID(libraryID: library.id, relativePath: "Other/Plan.md")
        try await store.reconcile(.init(libraryID: library.id, documents: [
            .init(id: id, title: "Plan", contentRevision: "first"),
            .init(id: other, title: "Plan", contentRevision: "second")
        ]))
        _ = try await store.applyReviewRequest(documentID: other, expectedRevision: "second")
        await actions.refresh()
        XCTAssertEqual(inbox.inboxReviewReceipt?.isDuplicateFileName, true)
        XCTAssertEqual(inbox.inboxReviewReceipt?.target, target)
        try await scan("first", in: store)
        await actions.refresh()
        XCTAssertEqual(inbox.inboxReviewReceipt?.isDuplicateFileName, false)
        XCTAssertEqual(inbox.inboxReviewReceipt?.target, target)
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

    func testBulkReviewWarnsWhenOneSelectedFileDisappearsAndReviewsTheOther() async throws {
        let store = try await makeStore()
        let inbox = ReviewInboxController(store: store) { .init() }
        let other = DocumentID(libraryID: library.id, relativePath: "Report.md")
        try await store.reconcile(.init(libraryID: library.id, documents: [
            .init(id: id, title: "Plan", contentRevision: "first"),
            .init(id: other, title: "Report", contentRevision: "report")
        ]))
        _ = try await store.applyReviewRequest(documentID: other, expectedRevision: "report")
        _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        let selection = inbox.visibleInbox
        XCTAssertEqual(selection.count, 2)
        try await scan("first", in: store)
        var warnings: [String] = []
        let actions = ReviewInboxActions(store: store, refresh: { [library] in
            _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        }, record: { _ in XCTFail() }, rescan: { _ in XCTFail() }, banner: { message, kind in
            XCTAssertEqual(kind, .warning)
            warnings.append(message)
        })
        await actions.reviewPending(selection)
        let plan = await store.documentState(for: id)
        XCTAssertEqual(plan?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(warnings, ["Marked 1 reviewed. 1 skipped because the file was unavailable."])
    }

    func testBulkReviewReportsStorageFailureWithoutExposingThePath() async throws {
        let store = try await makeStore()
        let inbox = ReviewInboxController(store: store) { .init() }
        _ = await inbox.refresh(libraries: { [library] }, offlineIDs: { [] })
        let selection = inbox.visibleInbox
        XCTAssertEqual(selection.count, 1)
        // The database refuses writes when another link points to the same file.
        let link = store.storageDirectoryURL.appendingPathComponent("linked.sqlite")
        try FileManager.default.linkItem(at: store.stateFileURL, to: link)
        defer { try? FileManager.default.removeItem(at: link) }
        var warnings: [String] = []
        let actions = ReviewInboxActions(store: store, refresh: {}, record: { _ in XCTFail() },
                                         rescan: { _ in XCTFail() }, banner: { message, kind in
                                             XCTAssertEqual(kind, .warning)
                                             warnings.append(message)
                                         })
        await actions.reviewPending(selection)
        XCTAssertEqual(warnings, ["Marked 0 reviewed. Couldn’t save 1 review. Try again."])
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

    func testRefreshSupersededWhileDrainingCannotPublish() async throws {
        let inbox = ReviewInboxController(store: nil) { .init() }
        let monitor = LibraryChangeMonitor()
        var events: [String] = []
        let draining = expectation(description: "The first drain started")
        let (gate, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        func start(_ pass: Int, hold: @escaping () async -> Void) throws -> Task<Void, Never> {
            inbox.startRefresh(ready: Task {}, monitor: monitor, libraryIDs: [library.id],
                               isCurrent: { true }, registration: { _ in nil }, isRegistered: { _ in false },
                               drain: { events.append("drain \(pass)"); await hold() }, refresh: { events.append("refresh \(pass)") })
            return try XCTUnwrap(inbox.refreshTask)
        }
        let first = try start(1) {
            draining.fulfill()
            // A detached task keeps waiting after the refresh is cancelled.
            await Task.detached { for await _ in gate { break } }.value
        }
        await fulfillment(of: [draining], timeout: 5)
        let second = try start(2) {}
        guard second != first else { return XCTFail("A superseding refresh must start a new task") }
        guard await finishes(second) else { return XCTFail("The new refresh must finish while the first drain is held") }
        XCTAssertEqual(events, ["drain 1", "drain 2", "refresh 2"])
        release.yield()
        await first.value
        XCTAssertEqual(events, ["drain 1", "drain 2", "refresh 2"])
        XCTAssertFalse(inbox.isRefreshing)
    }

    func testRefreshSupersededBeforeItStartsCannotDrain() async throws {
        let inbox = ReviewInboxController(store: nil) { .init() }
        let monitor = LibraryChangeMonitor()
        var events: [String] = []
        let passes = try (1...2).map { pass in
            inbox.startRefresh(ready: Task {}, monitor: monitor, libraryIDs: [library.id],
                               isCurrent: { true }, registration: { _ in nil }, isRegistered: { _ in false },
                               drain: { events.append("drain \(pass)") }, refresh: { events.append("refresh \(pass)") })
            return try XCTUnwrap(inbox.refreshTask)
        }
        for pass in passes { await pass.value }
        XCTAssertEqual(events, ["drain 2", "refresh 2"])
        XCTAssertFalse(inbox.isRefreshing)
    }
}
