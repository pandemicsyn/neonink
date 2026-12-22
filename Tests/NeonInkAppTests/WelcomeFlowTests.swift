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
}
