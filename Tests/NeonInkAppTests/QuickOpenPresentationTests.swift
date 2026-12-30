import AppKit
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor final class QuickOpenPresentationTests: XCTestCase {
    private var folder: URL!
    private var store: AppStore!

    override func setUp() async throws {
        folder = try makeTempDirectory()
        store = AppStore(persistence: PersistenceStore(fileURL: folder.appendingPathComponent("state.json")), autoLaunchRestore: false)
    }

    override func tearDown() async throws {
        store?.shutdownMonitoring()
        store = nil
        if let folder { try FileManager.default.removeItem(at: folder) }
    }

    func testWorkspaceSheetsAndQuickOpenCannotQueueEachOther() {
        let sheets: [ReferenceWritableKeyPath<AppStore, Bool>] = [
            \.showsTagBrowser, \.showsKeyboardHelp, \.showsVaultImport, \.showsBearImport,
            \.showsGettingStarted, \.isDocumentChangesPresented, \.showsSampleQuestion
        ]
        for flag in sheets {
            store[keyPath: flag] = true
            store.quickOpen()
            XCTAssertFalse(store.isQuickOpenPresented)
            XCTAssertFalse(store.canOpenSavedCommands)
            if flag != \.isDocumentChangesPresented {
                store.presentWorkspaceSheet(\.isDocumentChangesPresented)
                XCTAssertFalse(store.isDocumentChangesPresented)
            }
            store[keyPath: flag] = false
        }
        store.manageSavedCommands()
        XCTAssertTrue(store.isQuickOpenPresented)
        for flag in sheets {
            store.presentWorkspaceSheet(flag)
            XCTAssertFalse(store[keyPath: flag])
        }
        store.quickOpen()
        XCTAssertEqual(store.takeSavedCommandRequest(), .manage)
        store.isQuickOpenPresented = false
        store.presentWorkspaceSheet(\.showsTagBrowser)
        XCTAssertTrue(store.showsTagBrowser)
    }

    func testAutosaveInvalidatingAnOpenComparisonReleasesShortcuts() {
        let id = DocumentID(libraryID: UUID(), relativePath: "Walk.md")
        store.currentDocumentComparison = DocumentChangeComparisonContext(
            documentID: id, title: "Walk", relativePath: id.relativePath, format: .markdown,
            priorRevision: "before", currentRevision: "after", priorText: "First", currentText: "Second",
            priorCapturedAt: nil, unavailableReason: nil, detectedWhileOpen: false
        )
        store.presentWorkspaceSheet(\.isDocumentChangesPresented)
        XCTAssertTrue(store.isDocumentChangesPresented)
        XCTAssertFalse(store.canOpenSavedCommands)
        store.currentDocumentComparison = nil
        XCTAssertFalse(store.isDocumentChangesPresented)
        XCTAssertTrue(store.canOpenSavedCommands)
        store.quickOpen()
        XCTAssertTrue(store.isQuickOpenPresented)
    }

    func testAttachedSheetBlocksQuickOpenEvenWithoutAStoreFlag() {
        final class Panel: NSPanel {
            var presentedSheet: NSWindow?
            override var attachedSheet: NSWindow? { presentedSheet }
        }
        let frame = NSRect(x: 0, y: 0, width: 700, height: 600)
        let panel = Panel(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.presentedSheet = NSPanel(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        defer { panel.presentedSheet = nil }
        store.itemReaderWindow = panel
        store.quickOpen()
        XCTAssertFalse(store.isQuickOpenPresented)
        store.presentWorkspaceSheet(\.showsKeyboardHelp)
        XCTAssertFalse(store.showsKeyboardHelp)
    }

    func testWorkspaceCreationWaitsForDismissalWhilePaletteStillOffersNewNoteAndSearch() throws {
        let root = folder.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        store.libraries = [library]
        store.welcomeFlow.setupLibraryID = library.id
        XCTAssertFalse(store.canUseWorkspaceCommands)
        store.beginCreation(.folder)
        XCTAssertNil(store.creation)
        store.welcomeFlow.setupLibraryID = nil
        store.quickOpen()
        XCTAssertFalse(store.canUseWorkspaceCommands)
        store.beginCreation(.note)
        store.beginCreation(.folder)
        XCTAssertNil(store.newNotePermit)
        XCTAssertNil(store.creation)
        let search = QuickOpenStore()
        search.query = ">"
        let list = search.list(in: store)
        XCTAssertTrue(list.contains(.newNote))
        XCTAssertTrue(list.contains(.searchText("")))
        store.isQuickOpenPresented = false
        XCTAssertTrue(store.canUseWorkspaceCommands)
        store.beginCreation(.folder)
        XCTAssertNotNil(store.creation)
    }

    func testQuitProtectionTracksBothDraftOwnersOnlyWhilePresented() {
        store.quickOpen()
        XCTAssertFalse(store.needsQuickOpenQuitConfirmation)
        store.hasQuickOpenAddition = true
        XCTAssertTrue(store.needsQuickOpenQuitConfirmation)
        store.quickOpenQuitRequest += 1
        XCTAssertTrue(store.needsQuickOpenQuitConfirmation)
        XCTAssertFalse(store.quitAfterQuickOpen)
        store.hasQuickOpenAddition = false
        XCTAssertFalse(store.needsQuickOpenQuitConfirmation)
        store.hasQuickOpenTranscript = true
        XCTAssertTrue(store.needsQuickOpenQuitConfirmation)
        store.isQuickOpenPresented = false
        XCTAssertFalse(store.needsQuickOpenQuitConfirmation)
    }

    func testArrowMovementLeavesCompositionAndEditingShortcutsAlone() {
        XCTAssertTrue(QuickOpenSheet.canMoveSelection(modifiers: [], hasMarkedText: false))
        XCTAssertFalse(QuickOpenSheet.canMoveSelection(modifiers: [], hasMarkedText: true))
        let modifiers: [EventModifiers] = [.command, .option, .shift, .control, [.command, .option]]
        for flags in modifiers {
            XCTAssertFalse(QuickOpenSheet.canMoveSelection(modifiers: flags, hasMarkedText: false))
        }
    }
}
