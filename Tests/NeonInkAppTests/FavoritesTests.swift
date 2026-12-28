import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class FavoritesTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var persistence: PersistenceStore { PersistenceStore(fileURL: base.appendingPathComponent("Profile/state.json")) }

    private func library(_ folder: String) throws -> LibraryRecord {
        let root = base.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Notes"), withIntermediateDirectories: true)
        try Data("# Trail".utf8).write(to: root.appendingPathComponent("Notes/A.md"))
        return LibraryRecord(displayName: "Journal", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
    }

    func testFavoritesSelectionUsesOnlySelectedSidebar() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let journal = try library("North")
        let id = DocumentID(libraryID: journal.id, relativePath: "Notes/A.md")
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: journal).get()
        var state = AppStateSnapshot(libraries: [journal], selectedSidebar: .favorites, currentDocument: id)
        state.favorites[id] = try XCTUnwrap(DocumentFavorite(id, library: journal, snapshot: snapshot))

        XCTAssertEqual(persistence.loadResult(), .missing)
        try persistence.save(state)
        let data = try Data(contentsOf: persistence.fileURL)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["selectedSidebar"] as? [String: [String: String]], ["favorites": [:]])
        XCTAssertNil(json["favoritesSelected"])
        XCTAssertEqual(persistence.loadResult(), .loaded(state))

        // A beta workspace stored All Libraries alongside a separate flag. Keep its stars.
        json["selectedSidebar"] = ["allLibraries": [:] as [String: String]]
        json["favoritesSelected"] = true
        try JSONSerialization.data(withJSONObject: json).write(to: persistence.fileURL)
        state.selectedSidebar = .allLibraries
        XCTAssertEqual(persistence.loadResult(), .loaded(state))

        json["selectedSidebar"] = "favorites"
        try JSONSerialization.data(withJSONObject: json).write(to: persistence.fileURL)
        XCTAssertEqual(persistence.loadResult(), .invalid)
    }

    func testCrossLibraryFilterNavigationPrivacyAndRestoration() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let first = try library("North")
        let second = try library("South")
        let a = DocumentID(libraryID: first.id, relativePath: "Notes/A.md")
        let b = DocumentID(libraryID: second.id, relativePath: a.relativePath)
        try persistence.save(AppStateSnapshot(libraries: [first, second]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        XCTAssertTrue(store.favorites.isEmpty)
        try await scan(store, first)
        try await scan(store, second)
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        let before = await inbox.documentState(for: a)
        store.toggleFavorite(a)
        store.selectSidebar(.favorites)
        XCTAssertEqual(store.visibleDocuments.map(\.id), [a])
        XCTAssertNil(store.loadedDocument)
        store.toggleFavorite(b)
        store.saveImmediately()
        let after = await inbox.documentState(for: a)
        XCTAssertEqual(before, after)
        XCTAssertEqual(store.libraries, [first, second])
        XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: first.rootPath).sorted(), ["Notes", "Notes/A.md"])
        XCTAssertEqual(try Data(contentsOf: first.rootURL.appendingPathComponent(a.relativePath)), Data("# Trail".utf8))
        XCTAssertNotEqual(store.libraryLabel(for: first.id), store.libraryLabel(for: second.id))
        XCTAssertEqual(store.visibleDocuments.map(\.id), [a, b])
        store.listFilterQuery = "North"
        XCTAssertEqual(store.visibleDocuments.map(\.id), [a])
        store.listFilterQuery = " Notes/a "
        XCTAssertEqual(store.visibleDocuments.count, 2)
        store.listFilterQuery = "missing"
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        store.listFilterQuery = ""
        let restored = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { restored.shutdownMonitoring() }
        XCTAssertEqual(restored.selectedSidebar, .favorites)
        XCTAssertTrue(restored.visibleDocuments.isEmpty)
        try await scan(restored, first)
        XCTAssertEqual(restored.visibleDocuments.map(\.id), [a])
        try await scan(restored, second)
        XCTAssertEqual(restored.visibleDocuments.map(\.id), [a, b])
        store.openDocument(a)
        await store.loadTask?.value
        XCTAssertEqual(store.activeFavoriteTarget, a)
        store.resumeTestDraft()
        XCTAssertNil(store.activeFavoriteTarget)
        XCTAssertNotEqual(store.documentScope, .favorites)
        store.returnFromDraft()
        XCTAssertEqual(store.documentScope, .favorites)
        store.toggleFavorite(a)
        XCTAssertEqual(store.visibleDocuments.map(\.id), [b])
        XCTAssertEqual(store.loadedDocument?.id, a)
        XCTAssertEqual(store.currentDocumentID, a)
        XCTAssertTrue(store.backHistory.isEmpty)
        store.selectSidebar(.folder(libraryID: first.id, relativePath: "Notes"))
        XCTAssertEqual(store.visibleDocuments.map(\.id), [a])
    }

    func testOfflineExclusionReplacementAndRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library("North")
        let id = DocumentID(libraryID: lib.id, relativePath: "Notes/A.md")
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [lib]
        try await scan(store, lib)
        store.toggleFavorite(id)
        store.selectSidebar(.favorites)
        store.offlineLibraryIDs.insert(lib.id)
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        XCTAssertFalse(store.canToggleFavorite(id))
        store.offlineLibraryIDs.remove(lib.id)
        store.libraries[0].exclusions = ["Notes"]
        XCTAssertTrue(store.visibleDocuments.isEmpty)
        try await scan(store, store.libraries[0])
        store.libraries = [lib]
        try await scan(store, lib)
        XCTAssertTrue(store.isFavorite(id))
        try Data("Another file".utf8).write(to: lib.rootURL.appendingPathComponent(id.relativePath), options: .atomic)
        try await scan(store, lib)
        XCTAssertFalse(store.isFavorite(id))
        store.toggleFavorite(id)
        XCTAssertTrue(store.isFavorite(id))
        store.saveImmediately()
        guard case .loaded(let starred) = persistence.loadResult() else { return XCTFail("The star wasn’t saved") }
        XCTAssertNotNil(starred.favorites[id])
        store.removeLibrary(id: lib.id)
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertTrue(store.favorites.isEmpty)
        let removed = try savedRegistry(persistence)
        XCTAssertFalse(removed.libraries.contains { $0.id == lib.id })
        XCTAssertTrue(removed.favorites.isEmpty)
    }

    func testAtomicWritesSurviveDelayedScansAndRelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library("North")
        let id = DocumentID(libraryID: lib.id, relativePath: "Notes/A.md")
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [lib]
        try await scan(store, lib)
        store.toggleFavorite(id)
        store.saveImmediately()
        let revision = try XCTUnwrap(store.latestSnapshotsByLibrary[lib.id]?.documents[id]?.revision)
        let saved = try HumanMarkdownSaveService.save(library: lib, path: id.relativePath, expectedRevision: revision,
                                                      data: Data("# Camp".utf8), stateURL: persistence.fileURL) { lib }
        let delayed = try await LibrarySnapshotScanner().scanSnapshot(for: lib).get()
        _ = try MCPWriteService.apply(
            library: lib, path: id.relativePath, expectedRevision: saved.revision, content: "# Summit",
            sectionID: "camp", preview: false, stateURL: persistence.fileURL,
            resolveSection: { data, _ in 0..<data.count }, reauthorize: { lib }
        )
        let latest = try await LibrarySnapshotScanner().scanSnapshot(for: lib).get()
        let identity = try XCTUnwrap(DocumentFavorite(id, library: lib, snapshot: latest))
        // A relaunch forgets which files replaced each other, so the saved star must already name the newest one.
        func checkSavedStar(line: UInt = #line) throws {
            store.saveImmediately()
            guard case .loaded(let state) = persistence.loadResult() else { return XCTFail("The star wasn’t saved", line: line) }
            XCTAssertTrue(try XCTUnwrap(state.favorites[id], line: line).matches(identity), line: line)
        }
        try checkSavedStar()
        await store.applySuccessfulSnapshot(delayed, reconciliation: nil, isInitialBaseline: false)
        XCTAssertTrue(store.isFavorite(id))
        try checkSavedStar()
        try await scan(store, lib)
        XCTAssertTrue(store.isFavorite(id))
        try checkSavedStar()
        let relaunched = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { relaunched.shutdownMonitoring() }
        try await scan(relaunched, lib)
        XCTAssertTrue(relaunched.isFavorite(id))
    }

    func testRepairKeepsUnopenedFavorite() async throws {
        let fixture = try LinkImpactTests.Fixture()
        defer { fixture.cleanup() }
        let lib = fixture.library
        let store = AppStore(persistence: PersistenceStore(fileURL: fixture.state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let route = DocumentID(libraryID: lib.id, relativePath: "Journal/Route.md")
        try await scan(store, lib)
        store.toggleFavorite(route)
        let plan = try fixture.plan()
        let impact = try LinkImpact(plan: plan)
        let row = try XCTUnwrap(impact.rows.first { $0.kind == .broken })
        let result = try impact.execute([row.id], stateURL: fixture.state)
        XCTAssertTrue(result.remaining.isEmpty)
        store.remapSelection(plan)
        try await scan(store, lib)
        XCTAssertTrue(store.isFavorite(route))
        XCTAssertNil(store.currentDocumentID)
    }

    func testRenameTrashAndUndo() async throws {
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = try library("North")
        let id = DocumentID(libraryID: lib.id, relativePath: "Notes/A.md")
        let moved = DocumentID(libraryID: lib.id, relativePath: "Notes/Trail.md")
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [lib]
        try await scan(store, lib)
        store.toggleFavorite(id)
        store.saveImmediately()
        let rename = try LibraryItemPlan(library: lib, source: id.relativePath, action: .move, destination: moved.relativePath)
        _ = try rename.execute(stateURL: persistence.fileURL)
        store.remapSelection(rename)
        let stale = try XCTUnwrap(store.latestSnapshotsByLibrary[lib.id])
        store.reconcileFavorites(stale, library: lib, renamed: [:])
        // A scan that discovered A before the move can finish even after
        // another scan has already confirmed Trail.
        let late = LibrarySnapshot(
            libraryID: lib.id, rootPath: stale.rootPath, capturedAt: Date(),
            scanStartedAt: stale.scanStartedAt, documents: stale.documents,
            scannedRootIdentity: stale.scannedRootIdentity
        )
        store.reconcileFavorites(late, library: lib, renamed: [:])
        try await scan(store, lib)
        store.reconcileFavorites(late, library: lib, renamed: [:])
        XCTAssertTrue(store.isFavorite(moved))
        let trash = base.appendingPathComponent("Trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let remove = try LibraryItemPlan(library: lib, source: "Notes", action: .trash)
        let recovery = TrashRecovery(plan: remove, store: store)
        let receipt = try XCTUnwrap(remove.commit(stateURL: persistence.fileURL, trashDirectory: trash))
        try await scan(store, lib)
        store.remapSelection(remove, beforeTrash: recovery)
        XCTAssertTrue(store.favorites.isEmpty)
        store.selectSidebar(.allLibraries)
        try receipt.restore(stateURL: persistence.fileURL)
        store.restoreTrashedFavorites()
        let deleted = try XCTUnwrap(store.latestSnapshotsByLibrary[lib.id])
        store.reconcileFavorites(deleted, library: lib, renamed: [:])
        try await scan(store, lib)
        XCTAssertTrue(store.isFavorite(moved))
    }
}
