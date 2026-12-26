import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkLinks
import XCTest

@MainActor
final class FeatureStoreTests: XCTestCase {
    func testFindOwnsItsJumpAcrossReflowButLeavesNewerRangeAlone() {
        let find = ReaderFindStore()
        find.searchableText = { "one two one" }
        find.updateQuery("one")
        find.advanceScrollRevision(preservingFind: true)
        XCTAssertEqual(find.scroll.target, .range(NSRange(location: 0, length: 3)))
        find.close()
        XCTAssertNil(find.scroll.target)

        find.updateQuery("one")
        let external = NSRange(location: 4, length: 3)
        find.scroll.target = .range(external)
        find.scroll.revision += 1
        find.advanceScrollRevision(preservingFind: true)
        find.close()
        XCTAssertEqual(find.scroll.target, .range(external))
    }

    func testAppearanceSeparatesPreviewFromPersistentChanges() {
        let themes = AppearanceStore()
        var saves = 0
        var renders = 0
        themes.saveImmediately = { saves += 1 }
        themes.reRenderPreservingAnchor = { renders += 1 }
        let original = themes.appearance
        themes.beginLivePreview(theme: original.resolvedTheme(for: .dark), useExtendedPalette: true)
        themes.updateSystemColorScheme(.dark)
        XCTAssertEqual(themes.appearance, original)
        XCTAssertEqual(saves, 0)
        XCTAssertEqual(renders, 1)
        themes.endLivePreview()
        themes.setAppearanceMode(.light)
        themes.setAppearanceMode(.light)
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(renders, 3)
    }

    func testHistoryRenameKeepsHeadingAndRejectsStaleDestination() throws {
        let history = ReaderHistory()
        let id = DocumentID(libraryID: UUID(), relativePath: "Before.md")
        let renamed = DocumentID(libraryID: id.libraryID, relativePath: "After.md")
        let entry = NavigationEntry(documentID: id, anchor: nil, linkHeading: .init(title: "Places", occurrence: 2))
        history.record(entry)
        history.remap([id: renamed])
        XCTAssertFalse(history.commit(.back, entry: entry, steps: 1, current: nil))
        let target = try XCTUnwrap(history.destination(.back, steps: 1))
        XCTAssertEqual(target.documentID, renamed)
        XCTAssertEqual(target.linkHeading, entry.linkHeading)
        XCTAssertTrue(history.commit(.back, entry: target, steps: 1, current: nil))
    }

    func testRenameWaitsForCloudContentAndSuppressesNewNoteBanner() {
        let id = DocumentID(libraryID: UUID(), relativePath: "After.md")
        let update = SnapshotReaderUpdate(id: id, reconciliation: .init(libraryID: id.libraryID),
                                          isInitialBaseline: false, renamed: true, namingOpenNote: true,
                                          awaitingContent: true, expectedRevision: nil, currentRevision: nil, loaded: nil)
        XCTAssertFalse(update.reload)
        XCTAssertNil(update.banner)
    }

    func testReadReceiptRequiresExactRevisionAndAllowsOneRescan() {
        let id = DocumentID(libraryID: UUID(), relativePath: "Note.md")
        var receipt = DeferredReadReceipt(token: 1, documentID: id, revision: "new", sourceText: nil, rejectedStoreRevision: "old")
        func decision(_ scanned: String?, token: UInt64 = 1) -> DeferredReadReceipt.Decision {
            receipt.decision(activeToken: token, activeID: id, currentRevision: "new", scannedRevision: scanned)
        }
        XCTAssertEqual(decision("old"), .rescan)
        receipt.hasObservedStaleSnapshot = true
        XCTAssertEqual(decision("old"), .discard)
        XCTAssertEqual(decision(nil), .discard)
        XCTAssertEqual(decision("new", token: 2), .discard)
        XCTAssertEqual(decision("new"), .markRead)
    }

    func testSnapshotQueueSkipsCancelledWaiterAndAllowsOtherLibraries() async {
        let queue = LibrarySnapshotQueue()
        let id = UUID()
        var events: [Int] = []
        let gate = AsyncStream<Void>.makeStream()
        let first = Task.immediate {
            await queue.withTurn(for: id) {
                events.append(1)
                for await _ in gate.stream { break }
                events.append(3)
            }
        }
        // Each immediate task runs up to its first suspension, inside the queue.
        let cancelled = Task.immediate { await queue.withTurn(for: id) { events.append(-1) } }
        let next = Task.immediate { await queue.withTurn(for: id) { events.append(4) } }
        let last = Task.immediate { await queue.withTurn(for: id) { events.append(5) } }
        await queue.withTurn(for: UUID()) { events.append(2) }
        XCTAssertEqual(events, [1, 2])
        cancelled.cancel()
        gate.continuation.finish()
        for task in [first, cancelled, next, last] { await task.value }
        XCTAssertEqual(events, [1, 2, 3, 4, 5])
    }
}
