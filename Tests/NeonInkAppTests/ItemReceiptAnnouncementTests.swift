import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class ItemReceiptAnnouncementTests: XCTestCase {
    /// Counts as the open library window without appearing on screen.
    private final class OffscreenReaderWindow: NSWindow {
        override var isVisible: Bool { true }
        override var isKeyWindow: Bool { true }
    }

    func testCopyAndTrashSpeakOnceWhenActionable() async throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Northlight")
        let trash = base.appendingPathComponent("Trash")
        let source = root.appendingPathComponent("Journal/Archive")
        for url in [source, root.appendingPathComponent("River"), trash] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        for file in ["Blue.md", "Sand.md", "Location.csv"] {
            try Data(file.utf8).write(to: source.appendingPathComponent(file))
        }
        let state = base.appendingPathComponent("state.json")
        let library = LibraryRecord(displayName: "Northlight", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let persistence = PersistenceStore(fileURL: state)
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .allLibraries, currentDocument: nil, appearance: .default))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let copy = try LibraryItemPlan(library: library, source: "Journal/Archive", action: .copy, destination: "River/Archive")
        _ = try copy.execute(stateURL: state)
        store.presentCopy(copy)
        store.itemFeedback.queueAnnouncement()
        let copied = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertNil(store.takeReceiptAnnouncement(copied.id))
        let snapshot = try await reconcileLibrary(library, into: store)
        store.organizingItem = true
        XCTAssertNil(store.takeReceiptAnnouncement(copied.id))
        store.organizingItem = false
        store.pendingItemScans[library.id] = snapshot
        XCTAssertNil(store.takeReceiptAnnouncement(copied.id))
        store.pendingItemScans[library.id] = nil
        XCTAssertEqual(store.takeReceiptAnnouncement(copied.id), "Copied Archive to River. \(copied.detail). Show in Library is available.")
        XCTAssertNil(store.takeReceiptAnnouncement(copied.id))

        store.presentCopy(copy)
        store.itemFeedback.queueAnnouncement()
        let revealed = try XCTUnwrap(store.itemFeedback.receipt)
        store.revealItem(revealed.target)
        XCTAssertNil(store.takeReceiptAnnouncement(revealed.id))

        let remove = try LibraryItemPlan(library: library, source: "River/Archive", action: .trash)
        let undo = try XCTUnwrap(remove.commit(stateURL: state, trashDirectory: trash))
        store.remapSelection(remove)
        store.itemFeedback.queueAnnouncement()
        let trashed = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertNil(store.takeReceiptAnnouncement(trashed.id))
        store.lastTrashedItem = undo
        XCTAssertEqual(
            store.takeReceiptAnnouncement(trashed.id),
            "Moved Archive from River to Trash. Undo brings back only the last item you moved to Trash. You may lose review history. Undo is available until you quit. Undo Move to Trash is available."
        )
        XCTAssertNil(store.takeReceiptAnnouncement(trashed.id))
        store.presentTrash(try XCTUnwrap(store.itemFeedback.recovery))
        store.itemFeedback.queueAnnouncement()
        let pending = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertEqual(store.itemFeedback.pendingAnnouncement, pending.id)

        _ = NSApplication.shared
        let window = OffscreenReaderWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        store.itemReaderWindow = window
        // A failed Undo shows a modal alert. If the test gives up first, watch until Undo ends or the timer expires.
        let alerts = failOnModalAlert()
        defer {
            if store.organizingItem {
                Task {
                    while store.organizingItem, alerts.isValid { try? await Task.sleep(for: .milliseconds(20)) }
                    alerts.invalidate()
                }
            } else {
                alerts.invalidate()
            }
        }
        try store.checkReady(library)
        guard undo.matches(library), window.attachedSheet == nil else { return XCTFail("Undo can’t run here") }
        store.undoTrash()
        XCTAssertNil(store.itemFeedback.pendingAnnouncement, "Undo silences the old message right away")
        XCTAssertTrue(store.organizingItem)
        let deadline = ContinuousClock.now + .seconds(10)
        while store.organizingItem, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.organizingItem)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("River/Archive/Blue.md")), Data("Blue.md".utf8))
        XCTAssertNil(store.lastTrashedItem)
        XCTAssertNil(store.itemFeedback.receipt)
        XCTAssertNil(store.itemFeedback.recovery)
        XCTAssertNil(store.takeReceiptAnnouncement(pending.id))
    }

    func testDismissAndReplacementInvalidateOldReceiptEvenForSamePath() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let target = LibraryTarget(id: DocumentID(libraryID: UUID(), relativePath: "River/Log copy.md"), folder: false)
        let first = ItemReceipt(target: target, trash: false, detail: "1 note")
        let second = ItemReceipt(target: target, trash: false, detail: "1 note")
        store.itemFeedback.receipt = first
        store.itemFeedback.queueAnnouncement()
        store.itemFeedback.receipt = second
        store.itemFeedback.queueAnnouncement()
        XCTAssertNil(store.takeReceiptAnnouncement(first.id))
        XCTAssertEqual(store.itemFeedback.pendingAnnouncement, second.id)
        XCTAssertNil(store.itemFeedback.consumeAnnouncement(first.id))
        XCTAssertEqual(store.itemFeedback.pendingAnnouncement, second.id)
        XCTAssertEqual(store.itemFeedback.consumeAnnouncement(second.id), second.announcement)
        XCTAssertNil(store.itemFeedback.consumeAnnouncement(second.id))
        store.itemFeedback.queueAnnouncement()
        XCTAssertEqual(store.itemFeedback.pendingAnnouncement, second.id)
        store.itemFeedback.receipt = nil
        XCTAssertNil(store.itemFeedback.pendingAnnouncement)
        store.itemFeedback.receipt = first
        store.itemFeedback.queueAnnouncement(now: .now - .seconds(60))
        XCTAssertNil(store.itemFeedback.consumeAnnouncement(first.id))
        XCTAssertNil(store.takeReceiptAnnouncement(second.id))
    }

    func testSecondTrashReplacesUndoAndHidesOldReceiptAction() throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Northlight")
        let trash = base.appendingPathComponent("Trash")
        for url in [root, trash] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try Data("One".utf8).write(to: root.appendingPathComponent("One.md"))
        try Data("Two".utf8).write(to: root.appendingPathComponent("Two.md"))
        let state = base.appendingPathComponent("state.json")
        let library = LibraryRecord(displayName: "Northlight", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let persistence = PersistenceStore(fileURL: state)
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id), currentDocument: nil, appearance: .default))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }

        let firstPlan = try LibraryItemPlan(library: library, source: "One.md", action: .trash)
        let firstUndo = try XCTUnwrap(firstPlan.commit(stateURL: state, trashDirectory: trash))
        store.lastTrashedItem = firstUndo
        store.remapSelection(firstPlan)
        let firstReceipt = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertTrue(store.hasTrashUndo(for: firstReceipt))
        XCTAssertEqual(
            firstReceipt.detail,
            "Undo brings back only the last item you moved to Trash. You may lose review history. Undo is available until you quit."
        )

        let secondPlan = try LibraryItemPlan(library: library, source: "Two.md", action: .trash)
        let secondUndo = try XCTUnwrap(secondPlan.commit(stateURL: state, trashDirectory: trash))
        store.lastTrashedItem = secondUndo
        store.remapSelection(secondPlan)
        let secondReceipt = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertFalse(store.hasTrashUndo(for: firstReceipt))
        XCTAssertTrue(store.hasTrashUndo(for: secondReceipt))

        store.lastTrashedItem = nil
        XCTAssertFalse(store.hasTrashUndo(for: secondReceipt))
    }
}
