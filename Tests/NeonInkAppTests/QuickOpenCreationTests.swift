import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class QuickOpenCreationTests: XCTestCase {
    private let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Journal") }
    private var state: URL { base.appendingPathComponent("Profile/state.json") }

    private func fixture() throws -> (AppStore, LibraryRecord) {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { [base] in try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        store.libraries = [library]
        return (store, library)
    }

    private func reject(_ operation: () async throws -> some Any, line: UInt = #line) async {
        do {
            _ = try await operation()
            XCTFail("Expected destination rejection", line: line)
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty, line: line)
        }
    }

    func testApprovedTextAndDuplicateConfirmation() async throws {
        let (store, library) = try fixture()
        defer { store.shutdownMonitoring() }
        let folder = root.appendingPathComponent("Trips")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let target = try await QuickOpenCreation.preview(NoteLocation(library, "Trips"), name: "  Log.MDown ", in: store)
        XCTAssertEqual(target.libraryName, "Journal")
        XCTAssertEqual(target.relativePath, "Trips/Log.MDown")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        let text = "# Summer\r\n\nCafé 🏕️  "
        let id = try await target.create(text, in: store)
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID, id)
        await reject { try await target.create("Duplicate", in: store) }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(id.relativePath)), Data(text.utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Log.MDown"])
        XCTAssertNil(store.newNotePermit)
    }

    func testInvalidAndTakenNamesAndLateHistory() async throws {
        let (store, library) = try fixture()
        defer { store.shutdownMonitoring() }
        let location = NoteLocation(library)
        for name in [" ", ".dot", "a/b", "a:b", String(repeating: "x", count: 256)] {
            await reject { try await QuickOpenCreation.preview(location, name: name, in: store) }
        }
        let target = try await QuickOpenCreation.preview(location, name: "Plan.v2", in: store)
        XCTAssertEqual(target.relativePath, "Plan.v2.md")
        let id = DocumentID(libraryID: library.id, relativePath: target.relativePath)
        try await store.readingPositions.database.save([id: ReadingAnchor()])
        await reject { try await target.create("New text", in: store) }
        await reject { try await QuickOpenCreation.preview(location, name: "Plan.v2", in: store) }
        let other = try await QuickOpenCreation.preview(location, name: "Log", in: store)
        let file = root.appendingPathComponent("log.md")
        try Data("Original".utf8).write(to: file)
        await reject { try await other.create("New text", in: store) }
        await reject { try await QuickOpenCreation.preview(location, name: "Log", in: store) }
        XCTAssertEqual(try Data(contentsOf: file), Data("Original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["log.md"])
    }

    func testReplacedFolderAndChangedLibrary() async throws {
        let (store, library) = try fixture()
        defer { store.shutdownMonitoring() }
        let folder = root.appendingPathComponent("Trips")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let location = NoteLocation(library, "Trips")
        let target = try await QuickOpenCreation.preview(location, name: "Log", in: store)
        try FileManager.default.moveItem(at: folder, to: base.appendingPathComponent("Old"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        await reject { try await target.create("New text", in: store) }
        let fresh = try await QuickOpenCreation.preview(location, name: "Log", in: store)
        store.offlineLibraryIDs.insert(library.id)
        await reject { try await fresh.create("New text", in: store) }
        store.offlineLibraryIDs.remove(library.id)
        store.libraries[0].exclusions.append("Trips/**")
        await reject { try await fresh.create("New text", in: store) }
        await reject { try await QuickOpenCreation.preview(NoteLocation(store.libraries[0], "Trips"), name: "Log", in: store) }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testEditorRecoveryAndCancelledConfirmationLeaveLibraryEmpty() async throws {
        let (store, library) = try fixture()
        defer { store.shutdownMonitoring() }
        let location = NoteLocation(library)
        let target = try await QuickOpenCreation.preview(location, name: "Work", in: store)
        let cancelled = Task { try await target.create("Cancelled", in: store) }
        cancelled.cancel()
        await reject { try await cancelled.value }
        let id = DocumentID(libraryID: library.id, relativePath: "Work.md")
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: id, baseRawData: Data("Before".utf8), editedText: "Unsaved")
        )
        await reject { try await QuickOpenCreation.preview(location, name: "Work", in: store) }
        await reject { try await target.create("New text", in: store) }
        let recovered = await store.editorDraftStore.loadDraft(for: id)
        XCTAssertEqual(recovered?.editedText, "Unsaved")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testDraftFailureDoesNotReplaceQuickOpenWithARecoveryNotice() throws {
        let (store, _) = try fixture()
        store.isQuickOpenPresented = true
        store.hasQuickOpenTranscript = true
        try FileManager.default.createDirectory(at: state.appendingPathExtension("notes"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try QuickOpenCreation.keepDraft("Keep this transcript", in: store))
        XCTAssertTrue(store.noteDrafts.items.isEmpty)
        // The attempted save has rolled back. A failed cleanup can now post its own notice.
        _ = store.noteDrafts.flush()
        let notice = try XCTUnwrap(store.noteDrafts.launchNotice)
        XCTAssertNil(store.visibleDraftNotice)
        XCTAssertTrue(store.hasQuickOpenTranscript)
        store.quitAfterQuickOpen = true
        store.isQuickOpenPresented = false
        XCTAssertNil(store.visibleDraftNotice)
        store.quitAfterQuickOpen = false
        XCTAssertEqual(store.visibleDraftNotice, notice)

        store.isQuickOpenPresented = true
        try FileManager.default.removeItem(at: state.appendingPathExtension("notes"))
        try QuickOpenCreation.keepDraft("Keep this transcript", in: store)
        store.isQuickOpenPresented = false
        XCTAssertNil(store.visibleDraftNotice)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Keep this transcript"])
    }

    func testPrivateDraftRecoveryAndPreservingOtherEdits() async throws {
        let (store, library) = try fixture()
        defer { store.shutdownMonitoring() }
        let previous = store.resumeTestDraft()
        previous.buffer.text = "Keep me"
        try QuickOpenCreation.keepDraft("Private", in: store)
        let draft = try XCTUnwrap(store.noteDrafts.active)
        XCTAssertNil(draft.buffer.location)
        XCTAssertNil(draft.buffer.parent)
        XCTAssertEqual(NoteDrafts(state: state).items.map(\.buffer.text), ["Private", "Keep me"])
        await store.saveNote(draft)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        let target = try await QuickOpenCreation.preview(NoteLocation(library), name: "Public", in: store)
        try await target.create("Approved", in: store)
        XCTAssertTrue(store.noteDrafts.active === draft)
        XCTAssertEqual(draft.buffer.text, "Private")
        XCTAssertEqual(previous.buffer.text, "Keep me")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["Public.md"])
    }
}
