import Foundation
@testable import NeonInkCore
import XCTest

final class SharedCommentRecoveryTests: XCTestCase {
    func testRecoveryRequiresExactDeletionRevisionAndNoActiveThreads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SharedCommentStore(stateURL: root.appendingPathComponent("state.json"))
        let doc = DocumentID(libraryID: UUID(), relativePath: "plan.md")
        let other = DocumentID(libraryID: UUID(), relativePath: doc.relativePath)
        let anotherPath = DocumentID(libraryID: doc.libraryID, relativePath: "other.md")
        let anchor = try XCTUnwrap(TextQuoteAnchor.capture(
            in: "Plan", range: NSRange(location: 0, length: 4), surface: .renderedMarkdown, revision: "original"
        ))
        let thread = try await store.startThread(documentID: doc, anchor: anchor, body: "Feedback")
        try await store.applyReconciliation(tombstones: [doc: "deleted"])
        for (id, revision) in [(other, "deleted"), (anotherPath, "deleted"), (doc, "original")] {
            let found = try await store.hasRecoverableThreads(for: id, revision: revision)
            XCTAssertFalse(found)
        }
        let found = try await store.hasRecoverableThreads(for: doc, revision: "deleted")
        XCTAssertTrue(found)
        do {
            try await store.applyReconciliation(restores: [doc: "deleted"]) { throw CancellationError() }
            XCTFail("Failed verification must abort recovery")
        } catch is CancellationError {}
        let hidden = try await store.threads(for: doc)
        XCTAssertTrue(hidden.isEmpty)

        let active = try await store.startThread(documentID: doc, anchor: anchor, body: "New discussion")
        let blocked = try await store.hasRecoverableThreads(for: doc, revision: "deleted")
        XCTAssertFalse(blocked)
        try await store.deleteThread(documentID: doc, threadID: active.id)
        try await store.applyReconciliation(restores: [doc: "deleted"])
        let restored = try await store.threads(for: doc)
        XCTAssertEqual(restored.map(\.id), [thread.id])

        let empty = DocumentRevisionHasher.emptyContentRevision
        try await store.applyReconciliation(tombstones: [doc: empty])
        let emptyMatch = try await store.hasRecoverableThreads(for: doc, revision: empty)
        XCTAssertFalse(emptyMatch)
    }
}
