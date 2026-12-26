import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewInboxReconciliationTests: XCTestCase {
    func testFirstDownloadUsesBaselineDefaultsAlongsideANewFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        let download = DocumentID(libraryID: library, relativePath: "Cloud.md")
        let added = DocumentID(libraryID: library, relativePath: "New.md")
        try await store.reconcile(.init(libraryID: library, documents: [], pendingDocumentIDs: [download]))
        let summary = try await store.reconcile(.init(libraryID: library, documents: [
            .init(id: download, title: "Cloud", contentRevision: "original"),
            .init(id: added, title: "New", contentRevision: "new")
        ], downloadedDocumentIDs: [download]))

        XCTAssertEqual(summary.addedDocuments, [added])
        let original = await store.documentState(for: download)
        XCTAssertEqual(original?.origin, .baseline)
        XCTAssertEqual(original?.baselineRevision, "original")
        XCTAssertNil(original?.lastChangedAt)
        let new = await store.documentState(for: added)
        XCTAssertEqual(new?.origin, .addedAfterBaseline)
        XCTAssertNil(new?.baselineRevision)
        XCTAssertEqual(new?.lastChangedAt, summary.reconciledAt)
    }

    func testSubmittedRenameAndRestorationAdvanceOnceWithDistinctHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ReviewInboxStore(storageDirectoryURL: root)
        let library = UUID()
        let old = DocumentID(libraryID: library, relativePath: "Draft.md")
        let new = DocumentID(libraryID: library, relativePath: "Plan.md")
        try await store.reconcile(.init(libraryID: library, documents: [
            .init(id: old, title: "Draft", contentRevision: "one")
        ]))
        _ = try await store.applyReviewRequest(documentID: old, expectedRevision: "one")
        let renamed = try await store.reconcile(.init(libraryID: library, documents: [
            .init(id: new, title: "Plan", contentRevision: "two"),
            .init(id: old, title: "Other", contentRevision: "other")
        ], renames: [old: new]))
        XCTAssertEqual(renamed.changedDocuments, [new])
        XCTAssertEqual(renamed.addedDocuments, [old])
        let replacement = await store.documentState(for: old)
        XCTAssertEqual(replacement?.currentRevision, "other")
        XCTAssertNil(replacement?.lastReviewRequestedRevision)

        try await store.reconcile(.init(libraryID: library, documents: [], excludedDocumentIDs: [new]))
        let restored = try await store.reconcile(.init(libraryID: library, documents: [
            .init(id: new, title: "Plan", contentRevision: "three")
        ]))
        XCTAssertEqual(restored.restoredDocuments, [new])
        XCTAssertEqual(restored.changedDocuments, [new])
        let record = await store.documentState(for: new)
        XCTAssertEqual(record?.revisionGeneration, 2)
        XCTAssertEqual(record?.previousRevision, "two")
        XCTAssertEqual(record?.lastReviewRequestedRevision, "one")
        let history = await store.history(documentID: new)
        XCTAssertEqual(history.map(\.kind), [
            .documentRestoredFromExcluded(revision: "three", contentChanged: true),
            .documentExcluded(lastRevision: "two"),
            .documentChanged(fromRevision: "one", toRevision: "two"),
            .documentRenamed(from: old, to: new, matchedByFilesystemIdentity: false, contentChanged: true)
        ])
    }
}
