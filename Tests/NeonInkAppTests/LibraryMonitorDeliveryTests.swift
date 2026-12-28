import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryMonitorDeliveryTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    func testMissedRenameReconcilesFromThePublishedSnapshotAndLateReplayCannotStealAFreshDraft() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appending(path: "Notes")
        let originalText = "# Original note"
        let first = try writeUTF8(originalText, to: "A.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let c = DocumentID(libraryID: library.id, relativePath: "C.md")
        let persistence = PersistenceStore(fileURL: workspace.appending(path: "Profile/state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library]))
        let monitor = LibraryChangeMonitor(eventSource: nil)
        let store = AppStore(persistence: persistence, changeMonitor: monitor, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }

        func annotate(_ text: String, label: String) async throws {
            let anchor = try captureAnchor(in: text, quote: "note", surface: .markdownSource, revision: sha256(text))
            _ = try await store.privateNoteStore.createNote(documentID: a, anchor: anchor, body: label)
            let version = await store.editorDraftStore.nextVersion(for: a)
            let saved = try await store.editorDraftStore.save(
                EditorDraft(documentID: a, baseRawData: Data(text.utf8), editedText: label, version: version)
            )
            guard case .saved = saved else { return XCTFail("Could not prepare a fresh draft") }
        }
        let baseline = try await monitor.startMonitoring(library).get()
        await store.applySuccessfulSnapshot(baseline.snapshot, reconciliation: nil, isInitialBaseline: true)
        try await annotate(originalText, label: "Old draft")

        // Hold a delivery from A -> B. Before the consumer subscribes again,
        // the monitor has already observed B -> C and a fresh note at A.
        let held = await monitor.updates(for: library.id, replayLatest: false)
        let second = root.appending(path: b.relativePath)
        try FileManager.default.moveItem(at: first, to: second)
        let missed = try await monitor.rescan(libraryID: library.id).get()
        XCTAssertEqual(missed.reconciliation?.renamed, [a: b])
        var iterator = held.makeAsyncIterator()
        let next = await iterator.next()
        let stale = try XCTUnwrap(next)
        try FileManager.default.moveItem(at: second, to: root.appending(path: c.relativePath))
        let freshText = "# Fresh note"
        try writeUTF8(freshText, to: a.relativePath, in: root)
        let current = try await monitor.rescan(libraryID: library.id).get()
        XCTAssertEqual(current.reconciliation?.renamed, [b: c])
        let files = try directorySnapshot(at: root)

        await store.ensureMonitoringEventLoopStarted().value
        let applied = await waitUntil {
            store.latestSnapshotsByLibrary[library.id]?.monitorVersion == current.snapshot.monitorVersion
                && !store.isPublishingSnapshot(for: library.id)
        }
        XCTAssertTrue(applied)
        try await annotate(freshText, label: "Fresh draft")
        // A delayed, previously valid rename must no longer move either draft.
        await store.applySuccessfulSnapshot(missed.snapshot, reconciliation: missed.reconciliation, isInitialBaseline: false,
                                            monitorUpdate: stale)
        XCTAssertEqual(store.latestSnapshotsByLibrary[library.id], current.snapshot)
        for (id, expected) in [(a, "Fresh draft"), (b, nil), (c, "Old draft")] {
            let notes = try await store.privateNoteStore.notes(for: id)
            let draft = await store.editorDraftStore.loadDraft(for: id)
            XCTAssertEqual(notes.map(\.body), expected.map { [$0] } ?? [], id.relativePath)
            XCTAssertEqual(draft?.editedText, expected, id.relativePath)
        }
        XCTAssertEqual(try directorySnapshot(at: root), files)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), freshText)
        XCTAssertEqual(try String(contentsOf: root.appending(path: c.relativePath), encoding: .utf8), originalText)
    }

    func testWatchedParentSwapCannotInheritAccessOrMovePrivateWork() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let parent = workspace.appending(path: "Projects")
        let root = parent.appending(path: "Notes")
        let moved = workspace.appending(path: "Moved")
        let original = "# Original note"
        try writeUTF8(original, to: "A.md", in: root)
        let (store, persistence, inbox) = try makeStore(appSupportDir: workspace.appending(path: "Profile"))
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let indexed = await waitUntil { await inbox.documentState(for: id)?.currentRevision == self.sha256(original) }
        XCTAssertTrue(indexed)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
        let access = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertNoThrow(try access.authorize(libraryID: library.id, write: true))
        let anchor = try captureAnchor(in: original, quote: "note", surface: .markdownSource, revision: sha256(original))
        _ = try await store.privateNoteStore.createNote(documentID: id, anchor: anchor, body: "Protected")
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: id, baseRawData: Data(original.utf8), editedText: "Unsaved", version: 1)
        )
        let baseline = try XCTUnwrap(store.libraryBaselines[library.id])

        try FileManager.default.moveItem(at: parent, to: moved)
        try writeUTF8(original, to: "Other.md", in: root)
        let blocked = await waitUntil(timeout: 8) {
            guard store.offlineLibraryIDs.contains(library.id), store.blockedMismatchedRootByLibrary[library.id] != nil else { return false }
            return await !store.changeMonitor.isMonitoring(libraryID: library.id)
        }
        XCTAssertTrue(blocked)
        XCTAssertThrowsError(try access.authorize(libraryID: library.id, write: true))
        XCTAssertEqual(store.library(for: library.id)?.rootIdentity, library.rootIdentity)
        XCTAssertEqual(store.libraryBaselines[library.id], baseline)
        XCTAssertNil(store.documentsByLibrary[library.id])
        let originalNote = try await store.privateNoteStore.notes(for: id)
        let originalDraft = await store.editorDraftStore.loadDraft(for: id)
        XCTAssertEqual(originalNote.map(\.body), ["Protected"])
        XCTAssertEqual(originalDraft?.editedText, "Unsaved")

        let destination = moved.appending(path: "Notes")
        store.reconnectLibrary(id: library.id, to: destination)
        await store.lastMonitoringTask?.value
        let back = await waitUntil { store.documentsByLibrary[library.id]?.map(\.id) == [id] }
        XCTAssertTrue(back)
        XCTAssertEqual(store.mcpGrantStatus(for: library.id), .off)
        try writeUTF8("# New file", to: "New.md", in: destination)
        let edited = await waitUntil { store.documentsByLibrary[library.id]?.count == 2 }
        XCTAssertTrue(edited)
        try assertNoMetadataLeaked(inside: [root, destination])
    }
}
