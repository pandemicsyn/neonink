import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class ItemFeedbackTests: XCTestCase {
    func testMoveChooserRespectsVolumeCaseRulesForSourceAndParent() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("Journal/Prints"), withIntermediateDirectories: true)
        let sensitive = try root.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        let library = LibraryRecord(displayName: "Fieldwork", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let source = DocumentID(libraryID: library.id, relativePath: "Journal/Prints")
        let chooser = MoveDestination(library: library, source: source)
        let variant = root.appendingPathComponent("journal/prints")
        if try XCTUnwrap(sensitive) {
            try fm.createDirectory(at: variant, withIntermediateDirectories: true)
            XCTAssertEqual(try chooser.directory(variant), "journal/prints")
            XCTAssertEqual(try chooser.directory(variant.deletingLastPathComponent()), "journal")
        } else {
            XCTAssertThrowsError(try chooser.directory(variant)) { error in
                XCTAssertTrue(error.localizedDescription.contains("inside itself"))
            }
            XCTAssertThrowsError(try chooser.directory(variant.deletingLastPathComponent())) { error in
                XCTAssertTrue(error.localizedDescription.contains("already here"))
            }
            XCTAssertTrue(chooser.panel(self, shouldEnable: variant.deletingLastPathComponent()))
        }
    }

    func testChooserAndCopyUseRealInventoryAndFinalName() throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Fieldwork")
        for path in ["Outtakes/Day", "Journal", "build", "node_modules", "Journal/Private"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        for path in ["Blue.md", "Day/Sand.markdown", "Location.txt", ".DS_Store"] {
            try Data(path.utf8).write(to: root.appendingPathComponent("Outtakes/" + path))
        }
        let library = LibraryRecord(displayName: "Fieldwork", rootPath: root.path, exclusions: LibraryRecord.defaultExclusions + ["Journal/Private"], rootIdentity: LibraryRootIdentity.capture(at: root))
        let source = DocumentID(libraryID: library.id, relativePath: "Outtakes")
        let chooser = MoveDestination(library: library, source: source)
        for path in ["build", "node_modules", "Outtakes", "Outtakes/Day", "Journal/Private"] {
            XCTAssertFalse(chooser.panel(self, shouldEnable: root.appendingPathComponent(path)))
        }
        XCTAssertThrowsError(try chooser.directory(base))
        XCTAssertThrowsError(try chooser.directory(root))
        XCTAssertEqual(try chooser.directory(root.appendingPathComponent("Journal")), "Journal")
        let state = base.appendingPathComponent("state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let copy = try LibraryItemPlan(library: library, source: source.relativePath, action: .copy, destination: "Journal/Outtakes copy")
        _ = try copy.execute(stateURL: state)
        store.currentDocumentID = DocumentID(libraryID: library.id, relativePath: "Outtakes/Blue.md")
        store.presentCopy(copy)
        XCTAssertEqual(copy.copiedFiles.notes, 2)
        XCTAssertEqual(copy.copiedFiles.other, 1)
        let receipt = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertEqual(receipt.target.id.relativePath, "Journal/Outtakes copy")
        store.revealItem(receipt.target)
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: "Journal/Outtakes copy"))
        XCTAssertEqual(store.currentDocumentID?.relativePath, "Outtakes/Blue.md")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Journal/Outtakes copy/Location.txt")), Data("Location.txt".utf8))
    }

    func testNavigationCancelsCommandsAndUndoRespectsNewSelection() async throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Fieldwork")
        let trash = base.appendingPathComponent("Trash")
        for url in [root.appendingPathComponent("Journal/Outtakes"), trash] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        for path in ["Journal/Outtakes/Route.md", "Brief.md"] {
            try Data(path.utf8).write(to: root.appendingPathComponent(path))
        }
        let state = base.appendingPathComponent("state.json")
        let library = LibraryRecord(displayName: "Fieldwork", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let folder = SidebarSelection.folder(libraryID: library.id, relativePath: "Journal/Outtakes")
        let route = DocumentID(libraryID: library.id, relativePath: "Journal/Outtakes/Route.md")
        let brief = DocumentID(libraryID: library.id, relativePath: "Brief.md")
        let persistence = PersistenceStore(fileURL: state)
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: folder, currentDocument: route, appearance: .default, libraryBaselines: [:]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let scanner = LibrarySnapshotScanner()
        let initial = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        store.setItemFocus(LibraryTarget(id: route, folder: false), active: true)
        store.openDocument(brief)
        XCTAssertNil(store.focusedLibraryItem)
        store.clearActiveDocument()
        store.currentDocumentID = route
        let plan = try LibraryItemPlan(library: library, source: "Journal/Outtakes", action: .trash)
        let receipt = try XCTUnwrap(plan.commit(stateURL: state, trashDirectory: trash))
        store.remapSelection(plan)
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: "Journal"))
        XCTAssertNil(store.currentDocumentID)
        let recovery = try XCTUnwrap(store.itemFeedback.recovery)
        XCTAssertEqual(recovery.open, route)
        store.lastTrashedItem = receipt
        store.setItemFocus(recovery.parentTarget, active: true)
        XCTAssertTrue(store.canUndoFromParent)
        XCTAssertFalse(store.ownsTrashUndo, "Undo requires the key reader window")
        store.setItemFocus(recovery.parentTarget, active: false)
        XCTAssertFalse(store.canUndoFromParent)
        let original = root.appendingPathComponent(plan.source)
        try Data("replacement".utf8).write(to: original)
        XCTAssertThrowsError(try receipt.restore(stateURL: state))
        XCTAssertEqual(try Data(contentsOf: original), Data("replacement".utf8))
        try FileManager.default.removeItem(at: original)
        try receipt.restore(stateURL: state)
        store.itemFeedback.pendingRestore = recovery
        store.finishItemFeedback(library.id)
        XCTAssertEqual(store.selectedSidebar, folder)
        XCTAssertTrue(store.hasPendingReaderOpen)
        store.setItemFocus(recovery.target, active: true)
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID, route)
        XCTAssertEqual(store.focusedLibraryItem, recovery.target)
        store.clearActiveDocument()
        store.selectedSidebar = recovery.remainingScope
        store.currentDocumentID = brief
        store.itemFeedback.pendingRestore = recovery
        store.finishItemFeedback(library.id)
        XCTAssertEqual(store.currentDocumentID, brief)
        XCTAssertEqual(store.selectedSidebar, recovery.remainingScope)
        store.selectedSidebar = .allLibraries
        store.listFilterQuery = "Brief"
        let file = try LibraryItemPlan(library: library, source: "Brief.md", action: .trash)
        let fileReceipt = try XCTUnwrap(file.commit(stateURL: state, trashDirectory: trash))
        store.remapSelection(file)
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.itemFeedback.recovery?.remainingScope, .allLibraries)
        XCTAssertEqual(store.listFilterQuery, "Brief")
        try fileReceipt.restore(stateURL: state)
        store.itemFeedback.pendingRestore = store.itemFeedback.recovery
        store.finishItemFeedback(library.id)
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID, brief)
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.listFilterQuery, "Brief")
    }
}
