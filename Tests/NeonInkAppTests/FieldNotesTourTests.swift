import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class FieldNotesTourTests: XCTestCase {
    private func workspace(journalPath: String = "Day.md") async throws -> (AppStore, DocumentID, DocumentID) {
        let base = try makeTempDirectory().resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appending(path: "state.json")),
                             autoLaunchRestore: false, currentAppVersion: nil)
        try writeUTF8("# Work", to: "Work/Work.md", in: base)
        try writeUTF8("# Journal", to: "Journal/\(journalPath)", in: base)
        let work = try XCTUnwrap(store.addChosenLibrary(url: base.appending(path: "Work")))
        store.finishWritingSetup(includeSample: false)
        let journal = try XCTUnwrap(store.addChosenLibrary(url: base.appending(path: "Journal")))
        let a = DocumentID(libraryID: work.id, relativePath: "Work.md")
        let b = DocumentID(libraryID: journal.id, relativePath: journalPath)
        store.selectSidebar(.allLibraries)
        for id in [a, b] {
            store.openDocument(id, navigation: NavigationEntry(documentID: id, anchor: nil, mode: .read))
            try await waitFor { store.loadedDocument?.id == id }
        }
        return (store, a, b)
    }

    private func play(_ store: AppStore) async throws -> FieldNotesTour {
        store.startFieldNotesTour()
        await store.welcomeFlow.preparation?.value
        let tour = try XCTUnwrap(store.welcomeFlow.tour)
        try await waitFor { store.loadedDocument?.id == tour.aurora }
        return tour
    }

    func testReplayQuitFinishAndHideRestoreJournalFromAllLibraries() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        await store.sourceEditor.waitForDraftProbe()
        store.sourceEditor.selectMode(.source)
        try await waitFor { store.sourceEditor.mode == .source }
        store.middlePane = .search
        _ = try await play(store)
        let tour = try await play(store)
        XCTAssertEqual(tour.homeID, b.libraryID)
        store.saveImmediately()
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertEqual(snapshot.currentDocument, b)
        XCTAssertEqual(snapshot.currentMarkdownMode, "source")
        XCTAssertEqual(snapshot.selectedSidebar, .allLibraries)
        store.finishFieldNotesTour()
        try await waitFor { store.loadedDocument?.id == b }
        await store.presentDefaultMarkdownMode()
        try await waitFor { store.sourceEditor.mode == .source }
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.middlePane, .search)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
        _ = try await play(store)
        store.removeLibrary(id: tour.sampleID)
        await store.flushPendingLibraryRemovalCleanup()
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.middlePane, .search)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
    }

    func testBackCrossesTourBoundaryWithoutSampleInPersonalHistory() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let tour = try await play(store)
        store.openQuickOpenResult(tour.plan)
        try await waitFor { store.loadedDocument?.id == tour.plan }
        store.goBack()
        try await waitFor { store.loadedDocument?.id == tour.aurora }
        store.goForward()
        try await waitFor { store.loadedDocument?.id == tour.plan }
        store.goBack()
        try await waitFor { store.loadedDocument?.id == tour.aurora }
        store.goBack()
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertNil(store.welcomeFlow.tour)
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
        XCTAssertFalse(store.canGoForward)
        store.goBack()
        try await waitFor { store.loadedDocument?.id == a }
        XCTAssertEqual(store.forwardHistory.map(\.documentID), [b])
    }

    func testReplayFromSampleReturnsToMostRecentPersonalNote() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let first = try await play(store)
        store.finishFieldNotesTour()
        try await waitFor { store.loadedDocument?.id == b }
        store.selectSidebar(.library(first.sampleID))
        try await waitFor { store.loadedDocument?.id == first.aurora }
        XCTAssertNil(store.welcomeFlow.tour)
        XCTAssertEqual(store.launchScopeLabel, "All Libraries")
        let replay = try await play(store)
        XCTAssertEqual(replay.homeID, b.libraryID)
        XCTAssertEqual(replay.origin.entry?.documentID, b)
        store.finishFieldNotesTour()
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertEqual(store.selectedSidebar, .library(b.libraryID))
        XCTAssertEqual(store.launchScopeLabel, store.libraryLabel(for: b.libraryID))
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
    }

    func testRapidBackAcrossOriginKeepsAllLibrariesAndPersonalForwardEntry() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        _ = try await play(store)
        store.goBack()
        store.goBack()
        try await waitFor { store.loadedDocument?.id == a }
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertTrue(store.backHistory.isEmpty)
        XCTAssertEqual(store.forwardHistory.map(\.documentID), [b])
        store.goForward()
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
        XCTAssertFalse(store.canGoForward)
    }

    func testLeavingSampleForEmptyLibraryPurgesSampleHistory() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let tour = try await play(store)
        store.leaveFieldNotesTour()
        store.openDocument(tour.plan)
        try await waitFor { store.loadedDocument?.id == tour.plan }
        XCTAssertEqual(store.backHistory.last?.documentID, tour.aurora)
        let empty = store.persistence.fileURL.deletingLastPathComponent().appending(path: "Empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        let library = try XCTUnwrap(store.addChosenLibrary(url: empty))
        store.selectSidebar(.library(tour.sampleID))
        store.selectSidebar(.library(library.id))
        XCTAssertNil(store.currentDocumentID)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a, b])
        store.goBack()
        try await waitFor { store.loadedDocument?.id == b }
    }

    func testRemovedCollectionFallsBackForQuitAndFinish() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let collection = SavedSearch(name: "Days", query: "Journal")
        try store.saveCollection(collection)
        store.selectSidebar(.collection(collection.id))
        _ = try await play(store)
        try store.removeCollection(collection.id)
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertEqual(snapshot.selectedSidebar, .allLibraries)
        XCTAssertEqual(snapshot.currentDocument, b)
        store.finishFieldNotesTour()
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
    }

    func testRenamedFolderFollowsNoteForQuitAndFinish() async throws {
        let (store, a, b) = try await workspace(journalPath: "Winter/Day.md")
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.library(for: b.libraryID))
        store.selectSidebar(.folder(libraryID: library.id, relativePath: "Winter"))
        _ = try await play(store)
        let move = try LibraryItemPlan(library: library, source: "Winter", action: .move, destination: "Spring")
        _ = try move.execute(stateURL: store.persistence.fileURL)
        store.remapSelection(move)
        let folder = SidebarSelection.folder(libraryID: library.id, relativePath: "Spring")
        let moved = DocumentID(libraryID: library.id, relativePath: "Spring/Day.md")
        store.saveImmediately()
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertEqual(snapshot.selectedSidebar, folder)
        XCTAssertEqual(snapshot.currentDocument, moved)
        store.finishFieldNotesTour()
        try await waitFor { store.loadedDocument?.id == moved }
        XCTAssertEqual(store.selectedSidebar, folder)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
    }

    func testMissingOriginClearsSampleAndCannotResumeDeletedNote() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        store.selectSidebar(.library(b.libraryID))
        let library = try XCTUnwrap(store.library(for: b.libraryID))
        _ = try await play(store)
        try FileManager.default.removeItem(at: library.rootURL.appending(path: b.relativePath))
        store.saveImmediately()
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertNil(snapshot.currentDocument)
        XCTAssertNil(snapshot.libraries.first { $0.id == b.libraryID }?.lastDocumentID)
        store.finishFieldNotesTour()
        XCTAssertEqual(store.selectedSidebar, .library(b.libraryID))
        XCTAssertNil(store.currentDocumentID)
        XCTAssertNil(store.loadedDocument)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
    }

    func testReplacedHomeCannotResumeSamePathOnQuitOrFinish() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let home = try XCTUnwrap(store.library(for: b.libraryID))
        _ = try await play(store)
        try FileManager.default.moveItem(at: home.rootURL, to: home.rootURL.appendingPathExtension("old"))
        try writeUTF8("Replacement", to: b.relativePath, in: home.rootURL)
        store.saveImmediately()
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertNil(snapshot.currentDocument)
        XCTAssertEqual(snapshot.selectedSidebar, .allLibraries)
        store.finishFieldNotesTour()
        XCTAssertNil(store.currentDocumentID)
        XCTAssertFalse(store.hasPendingReaderOpen)
    }

    func testQuickOpenCanLeaveSampleExceptDuringFind() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let tour = try await play(store)
        try await waitFor { store.documentsByLibrary[b.libraryID] != nil && store.documentsByLibrary[tour.sampleID] != nil }
        let cache = QuickOpenCache()
        func matches(_ scope: QuickOpenScope) -> [DocumentID] {
            cache.matches(query: "Day", scope: scope, catalog: store.quickOpenCatalog).rows.map(\.id)
        }
        // A fuzzy match can also find “Day” in the Field Notes titles.
        XCTAssertFalse(matches(.all).contains(b))
        XCTAssertTrue(store.quickOpenCatalog.libraries.allSatisfy(\.isSample))
        store.openQuickOpenResult(tour.plan)
        try await waitFor { store.welcomeFlow.tour?.step == .ask }
        store.openTourSource(tour.watch)
        try await waitFor { store.welcomeFlow.tour?.step == .finished }
        XCTAssertTrue(matches(.automatic).contains(b))
        XCTAssertTrue(matches(.all).contains(b))
        store.finishFieldNotesTour()
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertFalse(store.quickOpenCatalog.libraries.contains(where: \.isSample))
        store.selectSidebar(.library(tour.sampleID))
        try await waitFor { store.loadedDocument?.id == tour.watch }
        XCTAssertTrue(matches(.automatic).contains(b))
        XCTAssertTrue(matches(.all).contains(b))
        store.openQuickOpenResult(b)
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertFalse(store.backHistory.contains { $0.documentID == b || $0.documentID.libraryID == tour.sampleID })
    }

    func testMissingSourceOffersRecoveryBeforeRegisteringHiddenCopy() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let tour = try await play(store)
        store.openQuickOpenResult(tour.plan)
        try await waitFor { store.welcomeFlow.tour?.step == .ask }
        let root = try XCTUnwrap(store.sampleLibrary?.rootURL)
        let edited = try writeUTF8("My changes", to: "Renamed.html", in: root)
        try FileManager.default.removeItem(at: root.appending(path: tour.watch.relativePath))
        store.openTourSource(tour.watch)
        XCTAssertEqual(store.welcomeFlow.tour?.step, .ask)
        XCTAssertNotNil(store.welcomeFlow.sampleRecovery)
        store.finishFieldNotesTour()
        try await waitFor { store.loadedDocument?.id == b }
        for hidden in [false, true] {
            if hidden {
                store.removeLibrary(id: tour.sampleID)
                await store.flushPendingLibraryRemovalCleanup()
            }
            store.welcomeFlow.sampleRecovery = nil
            store.startFieldNotesTour()
            await store.welcomeFlow.preparation?.value
            XCTAssertNotNil(store.welcomeFlow.sampleRecovery)
            XCTAssertNil(store.welcomeFlow.tour)
            XCTAssertEqual(store.sampleLibrary == nil, hidden)
            XCTAssertEqual(store.selectedSidebar, .allLibraries)
            XCTAssertEqual(store.loadedDocument?.id, b)
        }
        store.startFieldNotesTour(freshCopy: true)
        await store.welcomeFlow.preparation?.value
        XCTAssertNotNil(store.welcomeFlow.tour)
        XCTAssertNotEqual(store.sampleLibrary?.rootURL, root)
        XCTAssertEqual(try String(contentsOf: edited, encoding: .utf8), "My changes")
    }

    func testTourLeavesUnsavedPersonalEditsInPlace() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        await store.sourceEditor.waitForDraftProbe()
        store.sourceEditor.selectMode(.source)
        try await waitFor { store.sourceEditor.mode == .source }
        store.sourceEditor.session.updateText("Still writing")
        store.startFieldNotesTour()
        XCTAssertNil(store.welcomeFlow.preparation)
        XCTAssertNil(store.sampleLibrary)
        XCTAssertEqual(store.currentDocumentID, b)
        XCTAssertEqual(store.sourceEditor.session.text, "Still writing")
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testRemovingHomeDuringTourCannotRestoreIt() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let tour = try await play(store)
        store.removeLibrary(id: b.libraryID)
        await store.flushPendingLibraryRemovalCleanup()
        store.finishFieldNotesTour()
        XCTAssertNil(store.welcomeFlow.tour)
        XCTAssertEqual(store.currentDocumentID, tour.aurora)
        XCTAssertFalse(store.backHistory.contains { $0.documentID.libraryID == b.libraryID })
        XCTAssertNil(store.library(for: b.libraryID))
    }

    func testUnavailableWorkspaceExplainsWhyFolderWasNotCreated() throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let state = try writeUTF8("broken", to: "state.json", in: base)
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false, currentAppVersion: nil)
        defer { store.shutdownMonitoring() }
        let error = try XCTUnwrap(store.workspaceError)
        let folder = base.appending(path: "Notes")
        store.createFirstLibrary(at: folder)
        XCTAssertEqual(store.statusBanner?.message, error.localizedDescription)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
}
