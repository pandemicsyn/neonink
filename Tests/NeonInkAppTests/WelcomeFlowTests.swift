import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class WelcomeFlowTests: XCTestCase {
    private func makePersistence() throws -> PersistenceStore {
        let directory = try makeTempDirectory()
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return PersistenceStore(fileURL: directory.appendingPathComponent("state.json"))
    }

    private func launch(_ persistence: PersistenceStore) -> AppStore {
        AppStore(persistence: persistence, autoLaunchRestore: false, currentAppVersion: nil)
    }

    func testActivityAloneProtectsMissingWorkspaceThroughQuit() throws {
        let persistence = try makePersistence()
        let edits = AgentEditStore(stateURL: persistence.fileURL)
        let directory = edits.fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: directory.appendingPathComponent("activity.lock"))
        try Data().write(to: persistence.searchDatabaseURL)
        XCTAssertEqual(persistence.launchState(), .missing)

        let edit = AgentEdit(id: UUID(), libraryID: UUID(), path: "plan.md", operation: .create,
                             previousRevision: nil, resultingRevision: DocumentRevisionHasher.sha256Hex(data: Data("Plan".utf8)),
                             timestamp: Date(), metadata: nil)
        try JSONEncoder().encode([edit]).write(to: edits.fileURL)
        XCTAssertEqual(persistence.launchState(), .invalid)
        let store = AppStore(persistence: persistence)
        XCTAssertNotNil(store.workspaceError)
        store.saveImmediately()
        store.shutdownMonitoring()
        XCTAssertEqual(persistence.loadResult(), .missing)
        XCTAssertEqual(try edits.records(), [edit])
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
        // Quit partway through, so neither a missing file nor a restored step can pass.
        flow.advance()
        XCTAssertEqual(flow.step, .appearance)
        store.saveImmediately()
        guard case .loaded(let saved) = persistence.loadResult() else { return XCTFail("The workspace wasn’t saved") }
        XCTAssertEqual(saved.welcomeCompleted, false)
        XCTAssertEqual(launch(persistence).welcomeFlow.step, .welcome)
    }

    func testCompletionSurvivesRelaunchWithoutAddingLibraries() throws {
        let persistence = try makePersistence()
        let store = launch(persistence)
        store.welcomeFlow.complete()
        let restored = launch(persistence)
        XCTAssertTrue(restored.libraries.isEmpty)
        XCTAssertNil(restored.currentDocumentID)
        restored.welcomeFlow.back()
        XCTAssertEqual(restored.welcomeFlow.step, .folder)
        XCTAssertFalse(restored.welcomeFlow.canGoBack)
        XCTAssertEqual(launch(try makePersistence()).welcomeFlow.step, .welcome)
    }

    func testNewWorkspaceStartsWithNoGrantsAndLeavesOlderDraftsAndNotesAlone() async throws {
        let root = try makeTempDirectory(prefix: "BetaSetup").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Notes")
        let source = "# Original\n\nA synthetic note. #example"
        try writeUTF8(source, to: "Original.md", in: folder)
        try writeUTF8("<p>Read me</p>", to: "Reference.html", in: folder)
        let files = try directorySnapshot(at: folder)
        let legacy = root.appending(path: "NeonInk")
        let old = PersistenceStore(fileURL: legacy.appending(path: "state.json"))
        let lib = LibraryRecord(displayName: "Earlier notes", rootPath: folder.path,
                                rootIdentity: LibraryRootIdentity.capture(at: folder))
        let id = DocumentID(libraryID: lib.id, relativePath: "Original.md")
        try old.save(AppStateSnapshot(libraries: [lib], currentDocument: id, welcomeCompleted: true))
        let grant = MCPAccessStore(stateURL: old.fileURL)
        try grant.setAccessLevel(.readWrite, for: lib.id, matching: lib, automaticReview: true)
        XCTAssertEqual(try grant.accessLevel(for: lib.id), .readWrite)
        let drafts = EditorDraftStore(stateURL: old.fileURL)
        _ = try await drafts.save(EditorDraft(documentID: id, baseRawData: Data(source.utf8), editedText: source + "unsaved", version: 1))
        var state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: old.fileURL)) as? [String: Any])
        state["schemaVersion"] = 2
        try JSONSerialization.data(withJSONObject: state).write(to: old.fileURL)
        let recoveryFile = old.fileURL.appendingPathExtension("notes")
        let recoveryBackup = recoveryFile.appendingPathExtension("6F0E6C5B-6C0C-4B57-9F0A-3C1E7B0B8D11")
        try Self.betaUnfiledNotes(library: lib).write(to: recoveryFile)
        try Data(#"[{"id":"unreadable"#.utf8).write(to: recoveryBackup)
        let before = try directorySnapshot(at: legacy)
        let pathsBefore = try Set(FileManager.default.subpathsOfDirectory(atPath: legacy.path))
        XCTAssertTrue(pathsBefore.isSuperset(of: ["state.json", "state.json.notes"]), "Paths must be relative")

        let persistence = PersistenceStore(fileURL: WorkspaceLocation.stateURL(in: root))
        let store = launch(persistence)
        defer { store.shutdownMonitoring() }
        XCTAssertNil(store.workspaceError)
        XCTAssertEqual(store.welcomeFlow.step, .welcome)
        XCTAssertTrue(store.libraries.isEmpty)
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        XCTAssertNil(store.noteDrafts.launchNotice)
        let added = try XCTUnwrap(store.addLibrary(url: folder))
        await store.lastMonitoringTask?.value
        try await waitFor { store.documentsByLibrary[added.id]?.count == 2 && !store.isPublishingSnapshot(for: added.id) }
        await store.lastSearchSyncTask?.value
        store.saveImmediately()
        let access = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertEqual(try access.accessLevel(for: lib.id), .off)
        XCTAssertEqual(try access.accessLevel(for: added.id), .off)
        // Access hides grants for unknown libraries, so look for a copied one directly.
        XCTAssertNil(try access.sharingID(for: lib.id))
        let copiedDraft = await store.editorDraftStore.loadResult(for: id)
        XCTAssertEqual(copiedDraft, .missing)
        let fresh = DocumentID(libraryID: added.id, relativePath: id.relativePath)
        let recovery = await store.editorDraftStore.loadDraft(for: fresh)
        XCTAssertNil(recovery)
        let matches = try await store.searchCoordinator.collectionMatches("tag:example", in: [added])
        XCTAssertEqual(matches, [fresh])
        store.shutdownMonitoring()

        let next = launch(PersistenceStore(fileURL: persistence.fileURL))
        defer { next.shutdownMonitoring() }
        next.restoreOnLaunch()
        await next.restoreOnLaunchTask?.value
        try await waitFor { next.documentsByLibrary[added.id]?.count == 2 && !next.isPublishingSnapshot(for: added.id) }
        await next.lastSearchSyncTask?.value
        XCTAssertEqual(next.libraries.map(\.id), [added.id])
        XCTAssertTrue(next.noteDrafts.items.isEmpty)
        XCTAssertNil(next.noteDrafts.launchNotice)
        XCTAssertFalse(FileManager.default.fileExists(atPath: persistence.fileURL.appendingPathExtension("notes").path))
        XCTAssertTrue(next.welcomeFlow.isComplete)
        XCTAssertEqual(try next.mcpAccessStore.accessLevel(for: added.id), .off)
        XCTAssertEqual(try directorySnapshot(at: folder), files)
        let after = try directorySnapshot(at: legacy)
        XCTAssertGreaterThanOrEqual(before.count, 5)
        for (path, data) in before {
            XCTAssertEqual(after[path], data, path)
        }
        // Snapshot keys can keep a /private prefix, so compare paths that are relative to the older workspace.
        let pathsAfter = try Set(FileManager.default.subpathsOfDirectory(atPath: legacy.path))
        XCTAssertTrue(pathsAfter.contains("Workspace-v3/state.json"))
        let unexpected = pathsAfter.subtracting(pathsBefore)
            .filter { $0 != "Workspace-v3" && !$0.hasPrefix("Workspace-v3/") }
        XCTAssertEqual(unexpected, [], "Setup must not write beside the older workspace")
    }

    /// Proves the beta fixture is readable, so the upgrade test can't pass on a file no version would open.
    func testOpeningAnOlderProfileDirectlyRecoversItsUnfiledNotes() throws {
        let root = try makeTempDirectory(prefix: "BetaProfile").resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appending(path: "Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Earlier notes", rootPath: folder.path,
                                    rootIdentity: LibraryRootIdentity.capture(at: folder))
        let state = root.appending(path: "state.json")
        let bytes = try Self.betaUnfiledNotes(library: library)
        let file = try writeData(bytes, to: "state.json.notes", in: root)

        let drafts = NoteDrafts(state: state)
        XCTAssertNil(drafts.launchNotice)
        XCTAssertEqual(drafts.items.map(\.buffer.text), ["# Packing\n\nWool socks and a head torch."])
        let note = try XCTUnwrap(drafts.items.first?.buffer)
        XCTAssertEqual(note.name, "Packing list")
        XCTAssertEqual(note.selection, EditorSelection(location: 2, length: 7))
        XCTAssertEqual(note.location?.directory, "Trips")
        XCTAssertEqual(note.location?.library.id, library.id)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }

    /// The literal shape written by v1.0.0-beta.8 through beta.12. Current types can't encode it,
    /// because a library no longer stores `readingPositions`.
    private static func betaUnfiledNotes(library: LibraryRecord) throws -> Data {
        let identity = try XCTUnwrap(library.rootIdentity)
        let volume = identity.volumeUUID.map { #","volumeUUID":"\#($0)""# } ?? ""
        let root = #"{"systemNumber":\#(identity.systemNumber),"fileNumber":\#(identity.fileNumber)\#(volume)}"#
        return Data(#"""
        [{"id":"0B9D7C52-0F0B-4E55-8E0D-5B1B1C0F6A21","location":{"library":{"id":"\#(library.id.uuidString)",\#
        "displayName":"Earlier notes","rootPath":"\#(library.rootPath)","rootIdentity":\#(root),\#
        "exclusions":[".git","node_modules"],"readingPositions":{}},"directory":"Trips"},"parent":\#(root),\#
        "requiresChoice":false,"text":"# Packing\n\nWool socks and a head torch.","name":"Packing list",\#
        "selection":{"location":2,"length":7}}]
        """#.utf8)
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

        // Start each attempt elsewhere, so it can’t inherit the last selection or message.
        let countBefore = store.libraries.count
        store.selectSidebar(.library(separate.id))
        store.banners.dismissBanner()
        XCTAssertNil(store.statusBanner)
        XCTAssertNil(store.addLibrary(url: hiddenChild))
        XCTAssertEqual(store.libraries.count, countBefore)
        XCTAssertEqual(store.selectedSidebar, .library(library.id))
        XCTAssertEqual(
            store.statusBanner?.message,
            "This folder is already in “Field Notes”. We’ve opened “Field Notes”."
        )

        // W09: Enclosing parent opens the existing library without adding the parent.
        store.selectSidebar(.library(separate.id))
        store.banners.dismissBanner()
        XCTAssertNil(store.statusBanner)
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
