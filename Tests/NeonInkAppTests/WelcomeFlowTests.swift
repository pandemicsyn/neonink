import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class WelcomeFlowTests: XCTestCase {
    private func makePersistence() throws -> PersistenceStore {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return PersistenceStore(fileURL: directory.appendingPathComponent("state.json"))
    }

    private func launch(_ persistence: PersistenceStore) -> AppStore {
        AppStore(persistence: persistence, autoLaunchRestore: false, currentAppVersion: nil)
    }

    func testNavigationAndInterruptedSetup() throws {
        let persistence = try makePersistence()
        let store = launch(persistence)
        let flow = store.welcomeFlow
        XCTAssertEqual(flow.step, .welcome)
        XCTAssertFalse(flow.canGoBack)
        flow.advance()
        XCTAssertEqual(flow.step, .appearance)
        flow.advance()
        XCTAssertEqual(flow.step, .folder)
        XCTAssertNil(store.addLibrary(url: persistence.fileURL))
        XCTAssertEqual(flow.step, .folder)
        flow.back()
        XCTAssertEqual(flow.step, .appearance)
        flow.back()
        XCTAssertEqual(flow.step, .welcome)
        store.saveImmediately()
        XCTAssertEqual(launch(persistence).welcomeFlow.step, .welcome)
    }

    func testSkipAndSampleCompletionSurviveRelaunchWithoutAddingLibraries() throws {
        for skip in [true, false] {
            let persistence = try makePersistence()
            let store = launch(persistence)
            if skip {
                store.welcomeFlow.skip()
            } else {
                store.welcomeFlow.complete()
            }
            let restored = launch(persistence)
            XCTAssertTrue(restored.libraries.isEmpty)
            XCTAssertNil(restored.currentDocumentID)
            restored.welcomeFlow.back()
            XCTAssertEqual(restored.welcomeFlow.step, .folder)
            XCTAssertFalse(restored.welcomeFlow.canGoBack)
            XCTAssertEqual(launch(try makePersistence()).welcomeFlow.step, .welcome)
        }
    }

    func testPreTourEmptyWorkspaceBypassesSetup() throws {
        let persistence = try makePersistence()
        try persistence.save(AppStateSnapshot())
        XCTAssertEqual(launch(persistence).welcomeFlow.step, .folder)
    }

    func testRemovingLastFolderDoesNotReplayTour() async throws {
        let persistence = try makePersistence()
        let root = try makePersistence().fileURL.deletingLastPathComponent()
        let store = launch(persistence)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        await store.lastMonitoringTask?.value
        XCTAssertEqual(persistence.load().welcomeCompleted, true)
        store.removeLibrary(id: library.id)
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertTrue(store.libraries.isEmpty)
        XCTAssertEqual(store.welcomeFlow.step, .folder)
        let restored = launch(persistence)
        XCTAssertTrue(restored.libraries.isEmpty)
        XCTAssertEqual(restored.welcomeFlow.step, .folder)
    }

    func testOverlapAndUnavailableFolderMessages() async throws {
        let persistence = try makePersistence()
        let workspace = persistence.fileURL.deletingLastPathComponent().appendingPathComponent("Workspace", isDirectory: true)
        let libraryRoot = workspace.appendingPathComponent("Field Notes", isDirectory: true)
        let visibleChild = libraryRoot.appendingPathComponent("Trips/Iceland", isDirectory: true)
        let excludedChild = libraryRoot.appendingPathComponent("build", isDirectory: true)
        let hiddenChild = libraryRoot.appendingPathComponent(".obsidian", isDirectory: true)
        let separateRoot = workspace.appendingPathComponent("Journal", isDirectory: true)
        for dir in [visibleChild, excludedChild, hiddenChild, separateRoot] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        try Data("# Note".utf8).write(to: visibleChild.appendingPathComponent("Day1.md"))

        let store = launch(persistence)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: libraryRoot))
        await store.lastMonitoringTask?.value
        await store.lastSearchSyncTask?.value

        // W06: Adding a second library while another is shared leaves the new library with access off.
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
        let separate = try XCTUnwrap(store.addLibrary(url: separateRoot))
        await store.lastMonitoringTask?.value
        await store.lastSearchSyncTask?.value
        XCTAssertEqual(store.mcpAccessLevel(for: library.id), .readWrite)
        XCTAssertEqual(store.mcpAccessLevel(for: separate.id), .off)

        // W08: Visible subfolder inside an existing library selects the folder and explains where it opened.
        store.listFilterQuery = "Other notes"
        XCTAssertNil(store.addLibrary(url: visibleChild))
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: "Trips/Iceland"))
        XCTAssertTrue(store.listFilterQuery.isEmpty)
        XCTAssertTrue(store.expandedLibraryIDs.contains(library.id))
        XCTAssertEqual(store.vaultFolderReveal, DocumentID(libraryID: library.id, relativePath: "Trips/Iceland"))
        XCTAssertEqual(
            store.statusBanner?.message,
            "“Trips/Iceland” is already in “Field Notes”. We’ve opened it there."
        )

        // W08: Excluded or hidden subfolder that can't be shown opens and names the parent library only.
        XCTAssertNil(store.addLibrary(url: excludedChild))
        XCTAssertEqual(store.selectedSidebar, .library(library.id))
        XCTAssertEqual(
            store.statusBanner?.message,
            "This folder is already in “Field Notes”. We’ve opened “Field Notes”."
        )

        XCTAssertNil(store.addLibrary(url: hiddenChild))
        XCTAssertEqual(store.selectedSidebar, .library(library.id))
        XCTAssertEqual(
            store.statusBanner?.message,
            "This folder is already in “Field Notes”. We’ve opened “Field Notes”."
        )

        // W09: Enclosing parent opens the existing library without adding the parent.
        let countBefore = store.libraries.count
        XCTAssertNil(store.addLibrary(url: workspace))
        XCTAssertEqual(store.libraries.count, countBefore)
        XCTAssertEqual(store.selectedSidebar, .library(library.id))
        XCTAssertEqual(
            store.statusBanner?.message,
            "This folder already contains “Field Notes”. We opened that library. To add another, choose a separate folder."
        )

        // W10: Unavailable folder names its last path component and points to Finder.
        let missing = workspace.appendingPathComponent("Missing Notes", isDirectory: true)
        XCTAssertNil(store.addLibrary(url: missing))
        XCTAssertEqual(
            store.statusBanner?.message,
            "We couldn’t open “Missing Notes”. Check that you can open it in Finder, then try again."
        )
        store.saveImmediately()
    }
}
