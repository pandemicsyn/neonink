import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryItemLifecycleTests: XCTestCase {
    func testFolderMoveCarriesStateWhileCopyStartsCleanAndTrashProtectsDraft() async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Field/Day"), withIntermediateDirectories: true)
        let data = Data("Trail".utf8)
        try data.write(to: root.appendingPathComponent("Field/Day/A.md"))
        let position = ReadingAnchor(snippet: "Trail", characterOffset: 3)
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path, readingPositions: ["Field/Day/A.md": position], rootIdentity: LibraryRootIdentity.capture(at: root))
        func document(_ folder: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: folder + "/Day/A.md") }
        let old = document("Field")
        let moved = document("Hikes")
        let copied = document("Copy")
        let persistence = PersistenceStore(fileURL: base.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .folder(libraryID: library.id, relativePath: "Field/Day"), currentDocument: old, appearance: .default, libraryBaselines: [:]))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let scanner = LibrarySnapshotScanner()
        let initial = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        store.documentsCursor = old
        let draft = EditorDraft(documentID: old, baseRawData: data, editedText: "Trail map")
        _ = try await store.editorDraftStore.save(draft)
        let anchor = TextQuoteAnchor(quote: "Trail", prefix: "", suffix: "", anchoredRevision: draft.baseRevision, surface: .markdownSource, utf16Range: NSRange(location: 0, length: 5))
        let note = try await store.privateNoteStore.createNote(documentID: old, anchor: anchor)
        let trash = try LibraryItemPlan(library: library, source: "Field", action: .trash)
        do {
            try await store.checkHistory(trash)
            XCTFail("A saved draft must block Trash")
        } catch { XCTAssertTrue(error.localizedDescription.contains("draft")) }
        let copy = try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Copy")
        try await store.checkHistory(copy)
        _ = try copy.execute(stateURL: persistence.fileURL)
        let move = try LibraryItemPlan(library: library, source: "Field", action: .move, destination: "Hikes")
        try await store.checkHistory(move)
        _ = try move.execute(stateURL: persistence.fileURL)
        store.remapSelection(move)
        let outcome = try await scanner.scanAndReconcile(library, against: initial).get()
        await store.applySuccessfulSnapshot(outcome.snapshot, reconciliation: outcome.reconciliation, isInitialBaseline: false)
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: "Hikes/Day"))
        XCTAssertEqual(store.documentsCursor, moved)
        XCTAssertEqual(store.library(for: library.id)?.readingPositions[moved.relativePath], position)
        XCTAssertNil(store.library(for: library.id)?.readingPositions[copied.relativePath])
        let drafts = await store.editorDraftStore.listDrafts(forLibraryID: library.id)
        XCTAssertEqual(drafts.map(\.documentID), [moved])
        let notes = try await store.privateNoteStore.allNotes(in: library.id)
        XCTAssertEqual(notes.map(\.documentID), [moved])
        XCTAssertEqual(notes.first?.id, note.id)
    }
}
