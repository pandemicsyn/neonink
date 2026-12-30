import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkKit
import XCTest

@MainActor
final class GettingStartedTests: XCTestCase {
    private func workspace() throws -> (AppStore, URL) {
        let base = try makeTempDirectory().resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appending(path: "state.json")),
                             autoLaunchRestore: false, currentAppVersion: nil)
        return (store, base)
    }

    func testNewLibraryNeverReplacesExistingItemsAndSetupCanBeSkipped() throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        let personal = base.appending(path: "Existing")
        try writeUTF8("Hello", to: "Original.md", in: personal)
        let before = try directorySnapshot(at: personal)
        store.createFirstLibrary(at: personal)
        XCTAssertTrue(store.libraries.isEmpty)
        XCTAssertFalse(store.welcomeFlow.isComplete)
        let library = try XCTUnwrap(store.addChosenLibrary(url: personal))
        XCTAssertEqual(store.welcomeFlow.setupLibraryID, library.id)
        XCTAssertTrue(store.welcomeFlow.isComplete)
        let restored = AppStore(persistence: store.persistence, autoLaunchRestore: false, currentAppVersion: nil)
        XCTAssertNil(restored.welcomeFlow.setupLibraryID)
        XCTAssertEqual(restored.libraries.map(\.id), [library.id])
        restored.shutdownMonitoring()
        store.finishWritingSetup(includeSample: false)
        XCTAssertNil(store.welcomeFlow.setupLibraryID)
        XCTAssertNil(store.welcomeFlow.preparation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: FieldNotesSeed.root(for: store.persistence.fileURL).path))
        XCTAssertEqual(try store.mcpAccessStore.accessLevel(for: library.id), .off)
        XCTAssertFalse(store.suggestionService.isEnabled(for: library.id))
        XCTAssertFalse(store.suggestionService.allowsUtility(in: library.id))
        try writeUTF8("Another", to: "Another/Other.md", in: base)
        XCTAssertNotNil(store.addChosenLibrary(url: base.appending(path: "Another")))
        XCTAssertNil(store.welcomeFlow.setupLibraryID)
        XCTAssertEqual(try directorySnapshot(at: personal), before)
    }

    func testOnlyAnInteractiveFirstImportOffersModelSetup() throws {
        for importer in ["Bear", "Obsidian", "Background"] {
            let (store, base) = try workspace()
            defer { store.shutdownMonitoring() }
            store.showsBearImport = importer == "Bear"
            store.showsVaultImport = importer == "Obsidian"
            let folder = base.appending(path: "Notes")
            try writeUTF8("# Trip", to: "Trip.md", in: folder)
            let library = try XCTUnwrap(store.addLibrary(url: folder))
            XCTAssertEqual(store.welcomeFlow.setupLibraryID, importer == "Background" ? nil : library.id)
            if importer == "Bear" {
                // A published import must still register if setup is already on screen.
                let published = base.appending(path: "Refreshed")
                try writeUTF8("# Updated", to: "Trip.md", in: published)
                XCTAssertNotNil(store.addLibrary(url: published))
                XCTAssertEqual(store.welcomeFlow.setupLibraryID, library.id)
            }
            store.finishWritingSetup(includeSample: false)
            let later = base.appending(path: "More Notes")
            try writeUTF8("# Plan", to: "Plan.md", in: later)
            XCTAssertNotNil(store.addLibrary(url: later))
            XCTAssertNil(store.welcomeFlow.setupLibraryID)
        }
    }

    func testChangeFolderPreservesTheFirstFolderAndCanStartEmpty() async throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        let folder = base.appending(path: "My Notes")
        store.createFirstLibrary(at: folder)
        let id = try XCTUnwrap(store.welcomeFlow.setupLibraryID)
        try writeUTF8("A note", to: "Note.md", in: folder)
        let before = try directorySnapshot(at: folder)
        store.changeFirstLibrary(id)
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertEqual(try directorySnapshot(at: folder), before)
        XCTAssertFalse(store.welcomeFlow.isComplete)
        XCTAssertNil(store.welcomeFlow.setupLibraryID)
        XCTAssertTrue(store.libraries.isEmpty)
        store.createFirstLibrary(at: base.appending(path: "Journal"))
        XCTAssertNotNil(store.welcomeFlow.setupLibraryID)
        store.finishWritingSetup(includeSample: false)
        XCTAssertEqual(store.noteDestination(for: nil)?.library.displayName, "Journal")
    }

    func testTourUsesRealSampleIDsAndNeverGrantsAccessToTheExample() async throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        let personal = base.appending(path: "Field Notes")
        try writeUTF8("# A different plan", to: "Iceland/Shoot-Plan.md", in: personal)
        let before = try directorySnapshot(at: personal)
        let home = try XCTUnwrap(store.addChosenLibrary(url: personal))
        store.finishWritingSetup(includeSample: true)
        await store.welcomeFlow.preparation?.value
        let tour = try XCTUnwrap(store.welcomeFlow.tour, store.statusBanner?.message ?? "")
        let sample = try XCTUnwrap(store.sampleLibrary)
        XCTAssertEqual(tour.sampleID, sample.id)
        XCTAssertEqual(tour.homeID, home.id)
        XCTAssertEqual(store.libraries.map(\.id), [home.id, sample.id])
        XCTAssertEqual(store.libraryLabel(for: home.id), "Field Notes")
        XCTAssertEqual(store.libraryLabel(for: sample.id), "Field Notes (Sample)")
        XCTAssertEqual(store.selectedSidebar, .library(sample.id))
        try await waitFor { store.loadedDocument?.id == tour.aurora && store.documentsByLibrary[sample.id] != nil }
        XCTAssertEqual(store.welcomeFlow.tour?.step, .find)
        XCTAssertFalse(store.showSourceView)
        XCTAssertNil(store.noteDestination(for: nil))
        XCTAssertEqual(store.searchLibraryOptions.map(\.id), [home.id])
        XCTAssertEqual(try store.mcpAccessStore.accessLevel(for: sample.id), .off)
        XCTAssertFalse(store.setMCPAccessLevel(.readWrite, for: sample.id))
        XCTAssertThrowsError(try store.mcpAccessStore.setAccessLevel(.readOnly, for: sample.id, matching: sample))
        XCTAssertThrowsError(try store.suggestionService.configureUtility(WritingChoice(kind: .codex), libraries: [sample.id]))
        XCTAssertNil(store.savedCommandDestination(for: tour.plan))
        XCTAssertFalse(store.canToggleFavorite(tour.aurora))
        store.toggleFavorite(tour.aurora)
        XCTAssertNil(store.favorites[tour.aurora])
        let search = QuickOpenStore()
        for query in ["? where is my packing list", ">Settings", "/Commands"] {
            search.query = query
            XCTAssertTrue(search.list(in: store).sections.allSatisfy { $0.commands.isEmpty })
        }
        search.query = "Shoot-Plan"
        let results = search.list(in: store)
        XCTAssertEqual(results.first, .open(tour.plan))
        XCTAssertEqual(results.sections.flatMap(\.files).map(\.id), [tour.plan])
        store.quickOpen()
        XCTAssertTrue(store.isQuickOpenPresented)
        store.openQuickOpenResult(tour.plan)
        try await waitFor { store.loadedDocument?.id == tour.plan }
        XCTAssertEqual(store.welcomeFlow.tour?.step, .ask)
        store.quickOpen()
        XCTAssertFalse(store.isQuickOpenPresented)
        XCTAssertTrue(store.showsSampleQuestion)
        store.openTourSource(tour.watch)
        try await waitFor { store.loadedDocument?.id == tour.watch }
        XCTAssertEqual(store.welcomeFlow.tour?.step, .finished)
        XCTAssertFalse(store.showsSampleQuestion)
        store.saveImmediately()
        guard case .loaded(let snapshot) = store.persistence.loadResult() else { return XCTFail("Missing workspace") }
        XCTAssertEqual(snapshot.selectedSidebar, .library(home.id))
        XCTAssertNil(snapshot.currentDocument)
        XCTAssertEqual(snapshot.libraries.first(where: \.isSample)?.id, sample.id)
        store.finishFieldNotesTour()
        XCTAssertNil(store.welcomeFlow.tour)
        XCTAssertEqual(store.selectedSidebar, .library(home.id))
        XCTAssertTrue(store.backHistory.allSatisfy { $0.documentID.libraryID != sample.id })
        try await waitFor { store.documentsByLibrary[home.id]?.count == 1 }
        store.selectSidebar(.allLibraries)
        XCTAssertEqual(store.visibleDocuments.map(\.libraryID), [home.id])
        XCTAssertEqual(store.connectedDocumentCount, 1)
        XCTAssertEqual(store.noteDestination(for: nil)?.library.id, home.id)
        XCTAssertEqual(search.list(in: store).sections.flatMap(\.files).map(\.id.libraryID), [home.id])
        XCTAssertEqual(try directorySnapshot(at: personal), before)
    }

    func testHideAndReplayReuseEditedFilesAndNeverResurrectDeletedNotes() async throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        store.createFirstLibrary(at: base.appending(path: "Personal"))
        store.finishWritingSetup(includeSample: true)
        await store.welcomeFlow.preparation?.value
        let first = try XCTUnwrap(store.sampleLibrary)
        let plan = first.rootURL.appending(path: "Iceland/Shoot-Plan.md")
        let draft = try writeUTF8("My edits", to: "Iceland/Lagoon.md", in: first.rootURL)
        store.finishFieldNotesTour()
        store.removeLibrary(id: first.id)
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertNil(store.sampleLibrary)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plan.path))
        store.startFieldNotesTour()
        await store.welcomeFlow.preparation?.value
        let next = try XCTUnwrap(store.sampleLibrary)
        XCTAssertNotEqual(first.id, next.id)
        XCTAssertEqual(first.rootPath, next.rootPath)
        XCTAssertEqual(try String(contentsOf: draft, encoding: .utf8), "My edits")
        XCTAssertNotNil(store.welcomeFlow.tour)
        store.finishFieldNotesTour()
        try FileManager.default.removeItem(at: plan)
        store.startFieldNotesTour()
        await store.welcomeFlow.preparation?.value
        XCTAssertNil(store.welcomeFlow.tour)
        XCTAssertEqual(store.libraries.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.path))
        XCTAssertEqual(store.selectedSidebar.libraryID, store.personalLibraries.first?.id)
    }

    func testBadSeedAndAnInterveningSelectionLeaveTheUserInControl() async throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        let root = FieldNotesSeed.root(for: store.persistence.fileURL)
        try writeUTF8("Do not change", to: "My File.md", in: root)
        let before = try directorySnapshot(at: root)
        store.createFirstLibrary(at: base.appending(path: "Journal"))
        store.finishWritingSetup(includeSample: true)
        await store.welcomeFlow.preparation?.value
        XCTAssertNil(store.sampleLibrary)
        XCTAssertEqual(store.libraries.count, 1)
        XCTAssertEqual(store.welcomeFlow.sampleRecovery?.path, root.deletingLastPathComponent().path)
        XCTAssertEqual(try directorySnapshot(at: root), before)
        try FileManager.default.removeItem(at: root.deletingLastPathComponent())
        store.startFieldNotesTour()
        store.selectSidebar(.allLibraries)
        await store.welcomeFlow.preparation?.value
        XCTAssertEqual(store.selectedSidebar, .allLibraries)
        XCTAssertNil(store.welcomeFlow.tour)
        XCTAssertNil(store.sampleLibrary)
    }

    func testExternalOpenRevealsTheNoteAndClearsSetupOrSampleSheets() async throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        let personal = base.appending(path: "Personal")
        try writeUTF8("# Notes", to: "Note.md", in: personal)
        let home = try XCTUnwrap(store.addChosenLibrary(url: personal))
        XCTAssertNil(store.addChosenLibrary(url: base))
        let target = DocumentID(libraryID: home.id, relativePath: "Note.md")
        store.openDocument(target)
        try await waitFor { store.loadedDocument?.id == target }
        XCTAssertNil(store.welcomeFlow.setupLibraryID)
        store.startFieldNotesTour()
        await store.welcomeFlow.preparation?.value
        let tour = try XCTUnwrap(store.welcomeFlow.tour)
        try await waitFor { store.loadedDocument?.id == tour.aurora }
        store.openQuickOpenResult(tour.plan)
        try await waitFor { store.loadedDocument?.id == tour.plan }
        store.quickOpen()
        XCTAssertTrue(store.showsSampleQuestion)
        store.openDocument(target)
        try await waitFor { store.loadedDocument?.id == target }
        XCTAssertNil(store.welcomeFlow.tour)
        XCTAssertFalse(store.showsSampleQuestion)
    }

    func testFreshSampleAfterRestorePreservesOldFolderAndSurvivesHiding() async throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        store.createFirstLibrary(at: base.appending(path: "Personal"))
        store.finishWritingSetup(includeSample: true)
        await store.welcomeFlow.preparation?.value
        let old = try XCTUnwrap(store.sampleLibrary)
        store.presentReconnectPanel(for: old.id)
        XCTAssertEqual(store.welcomeFlow.sampleRecovery?.path, old.rootURL.deletingLastPathComponent().path)
        store.welcomeFlow.sampleRecovery = nil
        store.finishFieldNotesTour()
        store.removeLibrary(id: old.id)
        await store.flushPendingLibraryRemovalCleanup()
        let edited = try writeUTF8("My edits", to: "Iceland/Lagoon.md", in: old.rootURL)
        let moved = old.rootURL.deletingLastPathComponent().appending(path: "Moved")
        try FileManager.default.moveItem(at: old.rootURL, to: moved)
        try FileManager.default.copyItem(at: moved, to: old.rootURL)
        store.startFieldNotesTour()
        await store.welcomeFlow.preparation?.value
        XCTAssertNotNil(store.welcomeFlow.sampleRecovery)
        XCTAssertNil(store.sampleLibrary)
        store.startFieldNotesTour(freshCopy: true)
        await store.welcomeFlow.preparation?.value
        let fresh = try XCTUnwrap(store.sampleLibrary)
        XCTAssertNotEqual(fresh.rootPath, old.rootPath)
        XCTAssertNil(store.welcomeFlow.sampleRecovery)
        XCTAssertEqual(try String(contentsOf: edited, encoding: .utf8), "My edits")
        store.finishFieldNotesTour()
        store.removeLibrary(id: fresh.id)
        await store.flushPendingLibraryRemovalCleanup()
        store.shutdownMonitoring()
        let reopened = AppStore(persistence: store.persistence, autoLaunchRestore: false, currentAppVersion: nil)
        defer { reopened.shutdownMonitoring() }
        reopened.startFieldNotesTour()
        await reopened.welcomeFlow.preparation?.value
        XCTAssertEqual(reopened.sampleLibrary?.rootPath, fresh.rootPath)
    }

    func testWorkspaceWithinChosenLibraryNeverSeedsThere() async throws {
        let (store, base) = try workspace()
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addChosenLibrary(url: base))
        store.finishWritingSetup(includeSample: true)
        await store.welcomeFlow.preparation?.value
        XCTAssertEqual(store.libraries.map(\.id), [library.id])
        XCTAssertNil(store.welcomeFlow.sampleRecovery)
        XCTAssertFalse(FileManager.default.fileExists(atPath: FieldNotesSeed.root(for: store.persistence.fileURL).path))
        XCTAssertTrue(store.statusBanner?.message.contains("outside your library") == true)
    }
}
