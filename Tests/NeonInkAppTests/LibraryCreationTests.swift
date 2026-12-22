import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryCreationTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Journal") }
    private var state: URL { base.appendingPathComponent("state.json") }

    private func fixture() throws -> LibraryRecord {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { [base] in try? FileManager.default.removeItem(at: base) }
        return LibraryRecord(displayName: "Journal", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
    }

    func testNewNotePreservesMarkdownExtensionsAndAppendsMDToOtherTitles() throws {
        let library = try fixture()
        let cases = [
            ("Field.markdown", "Field.markdown"),
            ("Route.MDown", "Route.MDown"),
            ("Journal.MKD", "Journal.MKD"),
            ("Notes.MD", "Notes.MD"),
            ("Overview", "Overview.md"),
            ("Plan.v2", "Plan.v2.md"),
            ("Report.html", "Report.html.md"),
            ("Preview.HTM", "Preview.HTM.md")
        ]
        for (name, expected) in cases {
            let path = try LibraryCreation.note.create(name: name, in: "", library: library, stateURL: state) { library }
            XCTAssertEqual(path, expected)
        }
        let items = try LibraryFileSystem.scanLibrary(library).get()
        XCTAssertEqual(Set(items.map(\.relativePath)), Set(cases.map(\.1)))
        XCTAssertTrue(items.allSatisfy { $0.format == .markdown })
    }

    func testBoundariesAndNoClobber() throws {
        let library = try fixture()
        let fm = FileManager.default
        try fm.createSymbolicLink(at: root.appendingPathComponent("Alias"), withDestinationURL: base)
        try fm.createDirectory(at: root.appendingPathComponent("Vault.bundle"), withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Entry.md")
        try Data("Keep".utf8).write(to: file)
        for kind in [LibraryCreation.folder, .note] {
            for dir in ["Missing", "Alias", "Vault.bundle", "vendor", ".."] {
                XCTAssertThrowsError(try kind.create(name: "Item", in: dir, library: library, stateURL: state) { library })
            }
            for name in ["Entry.md", ".hidden", "a/b", " ", ".."] {
                XCTAssertThrowsError(try kind.create(name: name, in: "", library: library, stateURL: state) { library })
            }
        }
        for name in ["vendor", "Notes.app"] {
            XCTAssertThrowsError(try LibraryCreation.folder.create(name: name, in: "", library: library, stateURL: state) { library })
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("Keep".utf8))
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("Missing").path))
        try fm.moveItem(at: root, to: base.appendingPathComponent("Original"))
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        for kind in [LibraryCreation.folder, .note] {
            XCTAssertThrowsError(try kind.create(name: "Item", in: "", library: library, stateURL: state) { library })
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [])
    }

    func testRootConflictAndStaleDestination() async throws {
        let library = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let second = base.appendingPathComponent("Studio")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        store.libraries = [library, LibraryRecord(displayName: "Studio", rootPath: second.path, rootIdentity: LibraryRootIdentity.capture(at: second))]
        store.beginCreation(.note)
        XCTAssertEqual(store.creation?.chooseLibrary, true)
        let file = root.appendingPathComponent("Untitled.md")
        try Data("Keep".utf8).write(to: file)
        await store.submitCreation()
        XCTAssertNotNil(store.creation?.error)
        XCTAssertEqual(try Data(contentsOf: file), Data("Keep".utf8))
        store.creation?.name = "Other"
        store.libraries[0].exclusions.append("Other.md")
        await store.submitCreation()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Other.md").path))
        store.creation = nil
        store.beginCreation(.note, at: .library(library.id))
        XCTAssertEqual(store.creation?.chooseLibrary, false)
        store.creation?.name = "Start"
        await store.submitCreation()
        XCTAssertNil(store.creation)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Start.md")), Data())
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for library updates", file: file, line: line)
    }

    func testPrivateCreationAndExternalFolderChanges() async throws {
        _ = try fixture()
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let id = library.id
        try await waitUntil { store.latestSnapshotsByLibrary[id] != nil }
        XCTAssertEqual(store.focusFirstResultIn, id)
        store.beginCreation(.note)
        XCTAssertNil(store.focusFirstResultIn)
        store.creation = nil
        await store.submitCreation()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        store.focusFirstResultIn = id
        store.beginCreation(.folder)
        XCTAssertNil(store.focusFirstResultIn)
        store.creation?.name = "Trips"
        await store.submitCreation()
        try await waitUntil { store.folderTreesByLibrary[id]?.first?.name == "Trips" }
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: id, relativePath: "Trips"))
        let nested = root.appendingPathComponent("Trips/Winter")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try await waitUntil { store.folderTreesByLibrary[id]?.first?.children.first?.name == "Winter" }
        let fresh = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        XCTAssertEqual(fresh.folders, ["Trips", "Trips/Winter"])
        XCTAssertTrue(fresh.documents.isEmpty)
        try FileManager.default.removeItem(at: nested)
        try await waitUntil { store.folderTreesByLibrary[id]?.first?.children.isEmpty == true }
        store.openFind()
        store.setItemFocus(LibraryTarget(id: DocumentID(libraryID: id, relativePath: "Trips"), folder: true), active: true)
        store.beginCreation(.note)
        XCTAssertNil(store.focusedLibraryItem)
        store.creation?.name = "Route.md"
        await store.submitCreation()
        XCTAssertNil(store.focusFirstResultIn)
        try await waitUntil { store.loadedDocument?.id.relativePath == "Trips/Route.md" }
        await store.presentDefaultMarkdownMode()
        try await waitUntil { store.sourceEditor.isEditing && store.currentDocumentID?.relativePath == "Trips/Route.md" }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Trips/Route.md")), Data())
        try await waitUntil { store.latestSnapshotsByLibrary[id]?.documents.count == 1 }
        await store.refreshReviewInboxFromStore()
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.mcpGrantStatus(for: id), .off)
    }
}
