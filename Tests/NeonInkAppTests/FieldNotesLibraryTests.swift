import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class FieldNotesLibraryTests: XCTestCase {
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

    private func addSample(_ store: AppStore) async throws -> LibraryRecord {
        store.addFieldNotes()
        await store.welcomeFlow.preparation?.value
        let sample = try XCTUnwrap(store.sampleLibrary)
        try await waitFor { store.documentsByLibrary[sample.id] != nil }
        return sample
    }

    func testAddingAndHidingSampleKeepCurrentNoteAndHistory() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        await store.sourceEditor.waitForDraftProbe()
        store.sourceEditor.selectMode(.source)
        try await waitFor { store.sourceEditor.mode == .source }
        store.middlePane = .search
        let sample = try await addSample(store)
        store.addFieldNotes()
        XCTAssertNil(store.welcomeFlow.preparation)
        XCTAssertEqual(store.libraries.filter(\.isSample).map(\.id), [sample.id])
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertEqual(snapshot.selectedSidebar, .allLibraries)
        XCTAssertEqual(snapshot.currentDocument, b)
        XCTAssertEqual(snapshot.currentMarkdownMode, "source")
        XCTAssertEqual(store.middlePane, .search)
        XCTAssertEqual(store.loadedDocument?.id, b)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
        store.removeLibrary(id: sample.id)
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertEqual(store.middlePane, .search)
        XCTAssertEqual(store.loadedDocument?.id, b)
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
    }

    func testSampleBrowsingUsesNormalQuickOpenAndKeepsPersonalHistorySeparate() async throws {
        let (store, a, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        let sample = try await addSample(store)
        let aurora = DocumentID(libraryID: sample.id, relativePath: "Iceland/Aurora.md")
        let plan = DocumentID(libraryID: sample.id, relativePath: "Iceland/Shoot-Plan.md")
        try await waitFor { store.documentsByLibrary[b.libraryID] != nil }
        let cache = QuickOpenCache()
        func matches(_ scope: QuickOpenScope) -> [DocumentID] {
            cache.matches(query: "Day", scope: scope, catalog: store.quickOpenCatalog).rows.map(\.id)
        }
        XCTAssertFalse(store.quickOpenCatalog.libraries.contains(where: \.isSample))
        store.selectSidebar(.library(sample.id))
        XCTAssertTrue(matches(.automatic).contains(b))
        XCTAssertTrue(matches(.all).contains(b))
        store.openQuickOpenResult(aurora)
        try await waitFor { store.loadedDocument?.id == aurora }
        store.openQuickOpenResult(plan)
        try await waitFor { store.loadedDocument?.id == plan }
        store.goBack()
        try await waitFor { store.loadedDocument?.id == aurora }
        store.goForward()
        try await waitFor { store.loadedDocument?.id == plan }
        store.openQuickOpenResult(b)
        try await waitFor { store.loadedDocument?.id == b }
        XCTAssertEqual(store.selectedSidebar, .library(b.libraryID))
        XCTAssertEqual(store.backHistory.map(\.documentID), [a])
        XCTAssertFalse(store.canGoForward)
        XCTAssertFalse(store.quickOpenCatalog.libraries.contains(where: \.isSample))
    }

    func testAddingSamplePreservesAnOpenFolderAndCollectionChanges() async throws {
        let (store, _, b) = try await workspace(journalPath: "Winter/Day.md")
        defer { store.shutdownMonitoring() }
        let folder = SidebarSelection.folder(libraryID: b.libraryID, relativePath: "Winter")
        store.selectSidebar(folder)
        let search = SavedSearch(name: "Days", query: "Journal")
        try store.saveCollection(search)
        _ = try await addSample(store)
        XCTAssertEqual(store.selectedSidebar, folder)
        XCTAssertEqual(store.loadedDocument?.id, b)
        store.selectSidebar(.collection(search.id))
        try store.removeCollection(search.id)
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertEqual(snapshot.selectedSidebar, .allLibraries)
        XCTAssertEqual(snapshot.currentDocument, b)
    }

    func testAddingSampleLeavesUnsavedPersonalEditsInPlace() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        await store.sourceEditor.waitForDraftProbe()
        store.sourceEditor.selectMode(.source)
        try await waitFor { store.sourceEditor.mode == .source }
        store.sourceEditor.session.updateText("Still writing")
        _ = try await addSample(store)
        XCTAssertEqual(store.currentDocumentID, b)
        XCTAssertEqual(store.sourceEditor.session.text, "Still writing")
        _ = await store.sourceEditor.flushPendingDraft()
    }

    func testAddingSampleKeepsAnUnfiledDraftActive() async throws {
        let (store, _, _) = try await workspace()
        defer { store.shutdownMonitoring() }
        try QuickOpenCreation.keepDraft("Keep writing here", in: store)
        let draft = try XCTUnwrap(store.noteDrafts.active)
        _ = try await addSample(store)
        XCTAssertTrue(store.noteDrafts.active === draft)
        XCTAssertEqual(draft.buffer.text, "Keep writing here")
        XCTAssertNil(draft.buffer.location)
    }

    func testRemovingHomeDuringPreparationCannotRegisterTheSample() async throws {
        let (store, _, b) = try await workspace()
        defer { store.shutdownMonitoring() }
        store.addFieldNotes()
        store.removeLibrary(id: b.libraryID)
        await store.welcomeFlow.preparation?.value
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertNil(store.sampleLibrary)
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
