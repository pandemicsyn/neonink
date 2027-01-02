import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class SampleIsolationTests: XCTestCase {
    private func workspace() throws -> (AppStore, LibraryRecord, LibraryRecord) {
        let base = try makeTempDirectory().resolvingSymlinksInPath()
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        func library(_ folder: String) throws -> LibraryRecord {
            let root = base.appending(path: folder)
            try writeUTF8("#travel", to: "Trips/Plan.md", in: root)
            return LibraryRecord(displayName: "Field Notes", rootPath: root.path, rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: root)))
        }
        let home = try library("Personal")
        var sample = try library("Example")
        sample.sampleVersion = 1
        let persistence = PersistenceStore(fileURL: base.appending(path: "state.json"))
        var state = persistence.load()
        state.libraries = [sample, home]
        state.savedSearches = [SavedSearch(name: "Travel", query: "tag:travel")]
        state.selectedSidebar = .allLibraries
        try persistence.save(state)
        return (AppStore(persistence: persistence, autoLaunchRestore: false, currentAppVersion: nil), home, sample)
    }

    func testSampleCannotStartVoiceEditingAndSearchUsesAPersonalScope() throws {
        let (store, home, sample) = try workspace()
        defer { store.shutdownMonitoring() }
        try store.suggestionService.configureVoice(WritingChoice(kind: .codex), instructions: "")
        let example = DocumentID(libraryID: sample.id, relativePath: "Trips/Plan.md")
        store.currentDocumentID = example
        XCTAssertFalse(store.writeByVoiceFirst)
        let voice = store.sourceEditor.dictation
        XCTAssertEqual(voice.commandShortcut(write: false, writeFirst: store.writeByVoiceFirst), voice.shortcut)
        XCTAssertNil(store.voiceWriter(for: example))
        XCTAssertTrue(store.statusBanner?.message.contains("Field Notes") == true)
        store.currentDocumentID = DocumentID(libraryID: home.id, relativePath: example.relativePath)
        XCTAssertTrue(store.writeByVoiceFirst)
        let personal = DocumentID(libraryID: home.id, relativePath: example.relativePath)
        XCTAssertTrue(store.suggestionService.voiceUsesTools)
        XCTAssertNil(store.voiceWriter(for: personal))
        XCTAssertTrue(store.statusBanner?.message.contains("Share this note’s library") == true)
        try store.suggestionService.configureVoice(WritingChoice(kind: .codex), instructions: "", tools: false)
        XCTAssertNotNil(store.voiceWriter(for: personal))
        store.selectedSidebar = .library(home.id)
        XCTAssertEqual(store.launchScope, .library(home.id))
        store.selectedSidebar = .folder(libraryID: sample.id, relativePath: "Trips")
        store.selectSearch()
        XCTAssertEqual(store.searchScope, .allLibraries)
    }

    func testCollectUsesOnlyEligiblePersonalDestinations() throws {
        let (store, home, sample) = try workspace()
        defer { store.shutdownMonitoring() }
        store.currentDocumentID = DocumentID(libraryID: sample.id, relativePath: "Trips/Plan.md")
        for scope in [SidebarSelection.library(sample.id), .allLibraries, .folder(libraryID: home.id, relativePath: "Trips")] {
            store.selectedSidebar = scope
            store.presentCollect()
            let draft = try XCTUnwrap(store.collectDraft)
            XCTAssertEqual(draft.location, NoteLocation(home, scope.folderPath ?? ""))
            store.collectDraft = nil
        }
        store.selectedSidebar = .library(sample.id)
        store.offlineLibraryIDs = [home.id]
        XCTAssertFalse(store.canCollect)
        store.presentCollect()
        XCTAssertNil(store.collectDraft)
    }

    func testCreationAndCollectWaitForSetup() throws {
        let (store, home, sample) = try workspace()
        defer { store.shutdownMonitoring() }
        store.welcomeFlow.setupLibraryID = home.id
        XCTAssertFalse(store.canCollect)
        XCTAssertFalse(store.canBeginCreation)
        store.presentCollect()
        store.beginCreation(.note, at: .library(home.id))
        store.beginCreation(.folder)
        XCTAssertNil(store.collectDraft)
        XCTAssertNil(store.newNotePermit)
        XCTAssertNil(store.creation)
        XCTAssertNil(store.choosingLibraryFor)
        store.welcomeFlow.setupLibraryID = nil
        XCTAssertTrue(store.canBeginCreation)
        XCTAssertEqual(store.creationLibraries.map(\.id), [home.id])
        XCTAssertEqual(store.noteDestination(for: nil)?.library.id, home.id)
        store.beginCreation(.folder)
        XCTAssertEqual(store.creation?.library.id, home.id)
        store.cancelFolderCreation()
        store.selectedSidebar = .library(sample.id)
        XCTAssertFalse(store.canBeginCreation)
        store.beginCreation(.folder)
        XCTAssertNil(store.creation)
    }

    func testSampleDoesNotAffectPersonalFolderOrTagInventory() throws {
        let (store, home, sample) = try workspace()
        defer { store.shutdownMonitoring() }
        let browser = TagBrowserModel()
        XCTAssertEqual(browser.key(store)?.libraries.map(\.id), [home.id])
        browser.scope = sample.id
        XCTAssertEqual(browser.key(store)?.libraries.count, 0)
        store.scanningLibraryIDs = [sample.id]
        XCTAssertEqual(store.folderContext?.library.id, home.id)
        XCTAssertEqual(store.restingReader, .emptyFolder(home.rootURL))
        store.selectedSidebar = .library(sample.id)
        XCTAssertEqual(store.folderContext?.library.id, sample.id)
        XCTAssertEqual(store.restingReader, .scanning)
    }

    func testAllLibrariesRenameCoversPersonalNotesWithOfflineSample() async throws {
        let (store, home, sample) = try workspace()
        defer { store.shutdownMonitoring() }
        for library in [home, sample] {
            let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
            await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        }
        XCTAssertEqual(SavedDestinationPicker.matches(in: store, query: "Plan").map(\.libraryID), [home.id])
        let rename = try XCTUnwrap(TagRename(from: "travel", to: "trips"))
        do {
            _ = try await store.previewTagRename(rename, in: sample)
            XCTFail("The sample must not participate in tag renames.")
        } catch ItemOperationError.changed {}
        store.offlineLibraryIDs = [sample.id]
        let search = try XCTUnwrap(store.savedSearches.first)
        XCTAssertNotEqual(store.countObstacle(for: search), .offline)
        let plan = try await store.previewTagRename(rename, in: home)
        XCTAssertEqual(plan.collections.first?.change?.newQuery, "tag:trips")
        let result = try await store.applyTagRename(plan)
        XCTAssertEqual(result.collections, .updated)
        XCTAssertEqual(try String(contentsOf: sample.rootURL.appending(path: "Trips/Plan.md"), encoding: .utf8), "#travel")
    }

    private actor TestKeys: ExaKeyStore {
        var value: String?
        func load() async throws -> String? { value }
        func replace(with key: String?) async throws { value = key }
    }

    func testSavedExaKeyDoesNotGrantSampleAccess() async throws {
        let (store, home, sample) = try workspace()
        defer { store.shutdownMonitoring() }
        let service = ExaResearchService(stateURL: store.persistence.fileURL, keys: TestKeys(), registeredRoot: { _ in nil }, root: { _ in nil })
        try await service.replaceKey(with: "synthetic")
        store.researchService = store.makeResearchService()
        XCTAssertTrue(store.canUseExa(for: home.id))
        XCTAssertTrue(store.canSearchExa(for: home.id))
        XCTAssertFalse(store.researchService.enabled(for: sample.id))
        XCTAssertFalse(store.canUseExa(for: sample.id))
        XCTAssertFalse(store.canSearchExa(for: sample.id))
        XCTAssertThrowsError(try store.researchService.setEnabled(true, for: sample.id))
    }
}
