import AppKit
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

    func testCopyNameAlertAndHistoryConflictWording() async throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Harbor")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Trips"), withIntermediateDirectories: true)
        try Data("Blue".utf8).write(to: root.appendingPathComponent("Trips/Blue Hour.md"))
        let state = base.appendingPathComponent("state.json")
        let library = LibraryRecord(displayName: "Harbor", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let persistence = PersistenceStore(fileURL: state)
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id), currentDocument: nil, appearance: .default, libraryBaselines: [:]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)

        let diskConflict = ItemNameConflict(
            rejectedName: "Blue Hour.md",
            conflictingPath: "Trips/Blue Hour.md",
            destinationPath: "Trips/Blue Hour.md",
            isHistoryOnly: false
        )
        let (alert, field) = store.copyNameAlert(suggested: "Blue Hour copy.md", conflict: diskConflict)
        XCTAssertEqual(alert.messageText, "Name the copy")
        XCTAssertEqual(alert.informativeText, "“Blue Hour.md” is taken here. Nothing will be replaced.")
        XCTAssertEqual(field.stringValue, "Blue Hour copy.md")
        XCTAssertEqual(alert.buttons.map(\.title), ["Copy", "Cancel"])

        let historyDoc = DocumentID(libraryID: library.id, relativePath: "Trips copy/Blue Hour.md")
        let anchor = TextQuoteAnchor(quote: "Blue", prefix: "", suffix: "", anchoredRevision: "rev-old", surface: .markdownSource, utf16Range: NSRange(location: 0, length: 4))
        _ = try await store.privateNoteStore.createNote(documentID: historyDoc, anchor: anchor)
        let folderCopy = try LibraryItemPlan(library: library, source: "Trips", action: .copy, destination: "Trips copy")
        do {
            try await store.checkHistory(folderCopy)
            XCTFail("Expected history conflict inside copied folder")
        } catch let conflict as ItemHistoryConflict {
            XCTAssertFalse(conflict.isExistingDocument)
            XCTAssertEqual(conflict.path, "Trips copy/Blue Hour.md")
            let nameConflict = ItemNameConflict(
                rejectedName: "Trips copy",
                conflictingPath: conflict.path,
                destinationPath: conflict.destination,
                isHistoryOnly: !conflict.isExistingDocument
            )
            let (historyAlert, _) = store.copyNameAlert(suggested: "Trips copy copy", conflict: nameConflict)
            XCTAssertEqual(historyAlert.messageText, "Name the copy")
            XCTAssertEqual(
                historyAlert.informativeText,
                "Earlier review or reading history in Neon Ink still uses “Trips copy/Blue Hour.md”. Nothing will be replaced."
            )
        }
    }

    func testCopyReceiptPluralFormsAndMovePickerPrompt() throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Harbor")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Bundle"), withIntermediateDirectories: true)
        for file in ["One.md", "Two.md", "Report.html", "Index.html", "Data.csv", "Map.png"] {
            try Data(file.utf8).write(to: root.appendingPathComponent("Bundle/" + file))
        }
        let library = LibraryRecord(displayName: "Harbor", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }

        XCTAssertEqual(AppStore.moveFolderPickerPrompt, "Review Move…")

        let folderCopy = try LibraryItemPlan(library: library, source: "Bundle", action: .copy, destination: "Bundle copy")
        store.presentCopy(folderCopy)
        let receipt = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertEqual(receipt.title, "Copied Bundle copy")
        XCTAssertTrue(receipt.detail.contains("2 notes"))
        XCTAssertTrue(receipt.detail.contains("2 HTML pages"))
        XCTAssertTrue(receipt.detail.contains("2 other files"))

        let singleCopy = try LibraryItemPlan(library: library, source: "Bundle/One.md", action: .copy, destination: "Bundle/One copy.md")
        store.presentCopy(singleCopy)
        let singleReceipt = try XCTUnwrap(store.itemFeedback.receipt)
        XCTAssertEqual(singleReceipt.title, "Copied One copy.md")
        XCTAssertEqual(singleReceipt.detail, "1 note")
    }

    func testOfflineAndOperationSpecificErrorPresentations() throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Harbor")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Trips/.neonink-copy-existing"), withIntermediateDirectories: true)
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }

        XCTAssertEqual(
            store.offlineBannerMessage(fileName: "Blue Hour.md", command: .copy, isCloudOnly: true),
            "Download “Blue Hour.md” in Finder, then copy it again."
        )
        XCTAssertEqual(
            store.offlineBannerMessage(fileName: "Blue Hour.md", command: .rename, isCloudOnly: true),
            "Download “Blue Hour.md” in Finder, then rename it again."
        )
        XCTAssertEqual(
            store.offlineBannerMessage(fileName: "Blue Hour.md", command: .move, isCloudOnly: true),
            "Download “Blue Hour.md” in Finder, then move it again."
        )
        XCTAssertEqual(
            store.offlineBannerMessage(fileName: "Blue Hour.md", command: .trash, isCloudOnly: true),
            "Download “Blue Hour.md” in Finder, then move it to Trash again."
        )
        XCTAssertEqual(
            store.offlineBannerMessage(fileName: "Blue Hour.md", command: .copy, isCloudOnly: false),
            "We can’t open “Blue Hour.md”. Check it in Finder and try again."
        )

        let copyDenied = store.itemErrorPresentation(for: ItemOperationError.unavailable, command: .copy, itemName: "Blue Hour.md", destinationFolder: "Trips")
        XCTAssertEqual(copyDenied.title, "Couldn’t copy “Blue Hour.md”")
        XCTAssertEqual(copyDenied.informativeText, "Check that you can open the original and add files to “Trips”.")
        XCTAssertFalse(copyDenied.informativeText.contains("Trash"))

        let renameDenied = store.itemErrorPresentation(for: ItemOperationError.unavailable, command: .rename, itemName: "Blue Hour.md", destinationFolder: "Trips")
        XCTAssertEqual(renameDenied.title, "Couldn’t rename “Blue Hour.md”")
        XCTAssertFalse(renameDenied.informativeText.contains("Trash"))

        let moveDenied = store.itemErrorPresentation(for: ItemOperationError.unavailable, command: .move, itemName: "Blue Hour.md", destinationFolder: "Archive")
        XCTAssertEqual(moveDenied.title, "Couldn’t move “Blue Hour.md”")
        XCTAssertFalse(moveDenied.informativeText.contains("Trash"))

        let trashDenied = store.itemErrorPresentation(for: ItemOperationError.unavailable, command: .trash, itemName: "Blue Hour.md", destinationFolder: "Trips")
        XCTAssertEqual(trashDenied.title, "Couldn’t move “Blue Hour.md” to Trash")
        XCTAssertTrue(trashDenied.informativeText.contains("Trash"))

        let restoreDenied = store.itemErrorPresentation(for: ItemOperationError.unavailable, command: .restore, itemName: "Blue Hour.md", destinationFolder: "Trips")
        XCTAssertEqual(restoreDenied.title, "Couldn’t restore “Blue Hour.md”")
        XCTAssertTrue(restoreDenied.informativeText.contains("Trash"))

        let staging = root.appendingPathComponent("Trips/.neonink-copy-existing")
        let remainingPartial = store.itemErrorPresentation(
            for: ItemOperationError.partial(.init(
                destinationFolder: "Trips",
                stagingRelativePath: "Trips/.neonink-copy-existing",
                stagingMayRemain: true,
                underlyingDescription: "Permission denied",
                stagingURL: staging,
                stagingIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: staging))
            )),
            command: .copy,
            itemName: "Field",
            destinationFolder: "Trips"
        )
        XCTAssertEqual(remainingPartial.title, "Couldn’t copy “Field”")
        XCTAssertEqual(
            remainingPartial.informativeText,
            "Copy stopped. A hidden folder in “Trips” may contain part of the copy. Check it in Finder before trying again."
        )
        XCTAssertTrue(remainingPartial.technicalDetails?.contains("Trips/.neonink-copy-existing") == true)
        XCTAssertTrue(remainingPartial.technicalDetails?.contains("Permission denied") == true)
        XCTAssertEqual(remainingPartial.revealURL, staging)
        let alert = store.makeItemErrorAlert(remainingPartial)
        XCTAssertEqual(alert.buttons.map(\.title), ["OK", "Details…", "Show in Finder"])
        XCTAssertNil(alert.accessoryView)
        let detailsAlert = store.makeItemErrorAlert(remainingPartial, showingDetails: true)
        let details = try XCTUnwrap((detailsAlert.accessoryView as? NSScrollView)?.documentView as? NSTextView)
        XCTAssertTrue(details.string.contains("Permission denied"))
        XCTAssertTrue(details.isSelectable)
        XCTAssertFalse(details.isEditable)

        // A different folder at the same path must not get a Finder button.
        try FileManager.default.moveItem(at: staging, to: root.appendingPathComponent("Moved"))
        XCTAssertNil(remainingPartial.revealURL)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        XCTAssertNil(remainingPartial.revealURL)
        XCTAssertEqual(store.makeItemErrorAlert(remainingPartial).buttons.map(\.title), ["OK", "Details…"])
        XCTAssertTrue(remainingPartial.informativeText.contains("may contain part of the copy"))

        let cleanedPartial = store.itemErrorPresentation(
            for: ItemOperationError.partial(.init(
                destinationFolder: "Trips",
                stagingRelativePath: "Trips/.neonink-copy-gone",
                stagingMayRemain: false,
                underlyingDescription: "Permission denied"
            )),
            command: .copy,
            itemName: "Field",
            destinationFolder: "Trips"
        )
        XCTAssertFalse(cleanedPartial.informativeText.contains("hidden folder"))
        XCTAssertNil(cleanedPartial.revealURL)

        let unsafeFolder = store.itemErrorPresentation(
            for: ItemOperationError.unsafeItem(.init(
                sourcePath: "Trips",
                offendingPath: "Trips/Shortcut.md",
                isSourceFolder: true,
                reason: .symbolicLink
            )),
            command: .copy,
            itemName: "Trips",
            destinationFolder: "Archive"
        )
        XCTAssertTrue(unsafeFolder.informativeText.contains("Neon Ink can’t copy everything in “Trips”. Check its contents in Finder."))
        XCTAssertTrue(unsafeFolder.informativeText.contains("“Shortcut.md” points to another location on this Mac"))
        XCTAssertTrue(unsafeFolder.technicalDetails?.contains("Symbolic link") == true)
        XCTAssertTrue(unsafeFolder.technicalDetails?.contains("Trips/Shortcut.md") == true)
    }

    func testTrashConfirmationAlertAndTrashedWithoutUndo() async throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Harbor")
        let trash = base.appendingPathComponent("Trash")
        for dir in [root.appendingPathComponent("Empty"), root.appendingPathComponent("Single"), root.appendingPathComponent("Multi/Nested"), trash] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("One".utf8).write(to: root.appendingPathComponent("Single/Only.md"))
        try Data("A".utf8).write(to: root.appendingPathComponent("Multi/A.md"))
        try Data("B".utf8).write(to: root.appendingPathComponent("Multi/Nested/B.md"))
        try Data("Old".utf8).write(to: root.appendingPathComponent("Old.md"))
        let state = base.appendingPathComponent("state.json")
        let library = LibraryRecord(displayName: "Harbor", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let persistence = PersistenceStore(fileURL: state)
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .library(library.id), currentDocument: nil, appearance: .default, libraryBaselines: [:]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)

        let expectedUndoWarning = "Until you quit Neon Ink, you can undo the last move to Trash. Undo brings back files only. You may lose approvals, versions saved for comparison and Inbox requests. Shared comments stay hidden."

        let noteAlert = store.confirmationAlert(try LibraryItemPlan(library: library, source: "Single/Only.md", action: .trash))
        XCTAssertEqual(noteAlert.messageText, "Move “Single/Only.md” to Trash?")
        XCTAssertEqual(noteAlert.informativeText, expectedUndoWarning)

        let emptyAlert = store.confirmationAlert(try LibraryItemPlan(library: library, source: "Empty", action: .trash))
        XCTAssertTrue(emptyAlert.informativeText.contains("This folder is empty."))
        XCTAssertNil(emptyAlert.accessoryView)

        let singleAlert = store.confirmationAlert(try LibraryItemPlan(library: library, source: "Single", action: .trash))
        XCTAssertTrue(singleAlert.informativeText.contains("1 item will move to Trash. That includes any files Neon Ink normally skips."))
        let singleList = try XCTUnwrap((singleAlert.accessoryView as? NSScrollView)?.documentView as? NSTextView).string
        XCTAssertEqual(singleList, "Only.md")

        let multiAlert = store.confirmationAlert(try LibraryItemPlan(library: library, source: "Multi", action: .trash))
        XCTAssertTrue(multiAlert.informativeText.contains("All 3 items will move to Trash. That includes any files Neon Ink normally skips."))
        let multiLines = try XCTUnwrap((multiAlert.accessoryView as? NSScrollView)?.documentView as? NSTextView).string.split(separator: "\n")
        XCTAssertEqual(multiLines.count, 3)

        let noReceiptPresentation = store.itemErrorPresentation(for: ItemOperationError.noReceipt, command: .trash, itemName: "Only.md", destinationFolder: "Single")
        XCTAssertEqual(noReceiptPresentation.title, "“Only.md” is in the Trash")
        XCTAssertEqual(noReceiptPresentation.informativeText, "Undo isn’t available here. Open the Trash in Finder to put it back.")
        XCTAssertTrue(noReceiptPresentation.isInformational)

        let oldPlan = try LibraryItemPlan(library: library, source: "Old.md", action: .trash)
        store.lastTrashedItem = try XCTUnwrap(oldPlan.commit(stateURL: state, trashDirectory: trash))
        let onlyID = DocumentID(libraryID: library.id, relativePath: "Single/Only.md")
        store.currentDocumentID = onlyID
        let onlyPlan = try LibraryItemPlan(library: library, source: "Single/Only.md", action: .trash)
        let recovery = TrashRecovery(plan: onlyPlan, store: store)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Single/Only.md"))
        await store.handleTrashedWithoutUndo(plan: onlyPlan, recovery: recovery)
        XCTAssertNil(store.lastTrashedItem)
        XCTAssertNil(store.itemFeedback.receipt)
        XCTAssertNil(store.itemFeedback.recovery)
        XCTAssertNil(store.currentDocumentID)
    }
}
