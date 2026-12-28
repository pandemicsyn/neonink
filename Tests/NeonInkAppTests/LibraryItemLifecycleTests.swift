import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibraryItemLifecycleTests: XCTestCase {
    func testEmptyCopyNameHasSameErrorInEveryFolder() throws {
        for directory in ["", "Trips"] {
            XCTAssertThrowsError(try AppStore.copyDestination(name: "", directory: directory)) {
                guard case ItemOperationError.invalid(.emptyName) = $0 else { return XCTFail(String(describing: $0)) }
            }
            XCTAssertThrowsError(try AppStore.copyDestination(name: "A/B", directory: directory)) {
                guard case ItemOperationError.invalid(.containsSlash) = $0 else { return XCTFail(String(describing: $0)) }
            }
        }
    }

    func testReaderFindClearsActiveAndPendingFolderCommands() async {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = AppStore(persistence: PersistenceStore(fileURL: base.appendingPathComponent("state.json")), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let folder = DocumentID(libraryID: UUID(), relativePath: "Trips")
        store.selectFolderRow(folder)
        store.focusedLibraryItem = LibraryTarget(id: folder, folder: true)
        store.openFind()
        await store.pendingFolderFocus?.value
        XCTAssertTrue(store.find.isPresented)
        XCTAssertNil(store.focusedLibraryItem)
    }

    func testFolderDragTargetsOnlyVisibleDestinationsInTheSameTree() {
        let library = UUID()
        func item(_ name: String) -> DocumentID { DocumentID(libraryID: library, relativePath: name) }
        let root = item("")
        let archive = item("Archive")
        let routes = item("Routes")
        let child = item("Archive/First")
        let other = DocumentID(libraryID: UUID(), relativePath: "Other")
        let rows = [root, archive, routes, child, other, item("Hidden")]
        let frames = Dictionary(uniqueKeysWithValues: rows.enumerated().map { index, id in
            (id, CGRect(x: 0, y: index * 30, width: 100, height: 26))
        })
        func drop(_ source: DocumentID, _ y: CGFloat) -> DocumentID? {
            SidebarFolderDrag.destination(for: source, at: CGPoint(x: 12, y: y), frames: frames, size: CGSize(width: 100, height: 150))
        }
        XCTAssertEqual(drop(archive, 64), routes)
        XCTAssertEqual(drop(child, 5), root)
        XCTAssertNil(drop(archive, 95))
        XCTAssertNil(drop(child, 36))
        XCTAssertNil(drop(root, 64))
        XCTAssertNil(drop(archive, 36))
        XCTAssertNil(drop(archive, 59))
        XCTAssertNil(drop(archive, 128))
        XCTAssertNil(drop(archive, 154))
        XCTAssertNil(drop(item("Removed"), 64))
    }

    func testFolderMoveCarriesStateWhileCopyStartsCleanAndTrashProtectsDraft() async throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Field/Day"), withIntermediateDirectories: true)
        let source = "Trail\n\n# A\nbody"
        let data = Data(source.utf8)
        try data.write(to: root.appendingPathComponent("Field/Day/A.md"))
        let position = ReadingAnchor(snippet: "Trail", characterOffset: 3)
        let library = LibraryRecord(displayName: "Journal", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        func document(_ folder: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: folder + "/Day/A.md") }
        let old = document("Field")
        let moved = document("Hikes")
        let copied = document("Copy")
        let persistence = PersistenceStore(fileURL: base.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library], selectedSidebar: .folder(libraryID: library.id, relativePath: "Field/Day"), currentDocument: old, appearance: .default))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        try await store.readingPositions.database.save([old: position])
        let scanner = LibrarySnapshotScanner()
        let initial = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        let closed = await Set(try MarkdownFolds.parse(source).regions.map(\.id))
        XCTAssertEqual(closed.count, 1)
        store.saveClosedFolds(closed, for: old)
        store.toggleFavorite(old)
        store.documentsCursor = old
        let draft = EditorDraft(documentID: old, baseRawData: data, editedText: source + " map")
        _ = try await store.editorDraftStore.save(draft)
        let anchor = TextQuoteAnchor(quote: "Trail", prefix: "", suffix: "", anchoredRevision: draft.baseRevision, surface: .markdownSource, utf16Range: NSRange(location: 0, length: 5))
        let note = try await store.privateNoteStore.createNote(documentID: old, anchor: anchor)
        let thread = try await store.sharedCommentStore.startThread(documentID: old, anchor: anchor, body: "Check the trail")
        let oldKey = DocumentReviewFormatting.documentKey(for: old)
        let session = store.reviewDraftSession
        let selection = ReviewSelectionContext(selectionID: "original", documentID: oldKey,
                                               revision: .init(revision: draft.baseRevision, revisionGeneration: 1), quote: "Trail")
        session.draftStore.openComposer(for: oldKey, selection: selection)
        session.draftStore.rememberAnchor(anchor, for: selection)
        session.draftStore.updateComposerBody("Earlier draft", for: oldKey)
        session.draftStore.discardComposer(for: oldKey)
        session.draftStore.openComposer(for: oldKey, selection: selection)
        session.draftStore.rememberAnchor(anchor, for: selection)
        session.draftStore.updateComposerBody("Private question", for: oldKey)
        session.draftStore.cancelComposer(for: oldKey)
        session.draftStore.openReply(for: thread.id, documentID: oldKey)
        session.draftStore.updateReplyBody("Unsent reply", threadID: thread.id, documentID: oldKey)
        let revisionStore = try XCTUnwrap(store.revisionReviewStore)
        let inbox = try XCTUnwrap(store.reviewInboxStore)
        let initialState = await inbox.documentState(for: old)
        let review = try XCTUnwrap(initialState)
        let authority = DocumentRevisionAuthority(reviewState: review)
        let approvedAt = Date(timeIntervalSince1970: 1_700_000_000)
        _ = try await revisionStore.approveByHuman(for: review, expected: authority, at: approvedAt)
        let trash = try LibraryItemPlan(library: library, source: "Field", action: .trash)
        do {
            try await store.checkHistory(trash)
            XCTFail("A saved draft must block Trash")
        } catch { XCTAssertTrue(error.localizedDescription.contains("unsaved changes")) }
        let copy = try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Copy")
        try await store.checkHistory(copy)
        _ = try copy.execute(stateURL: persistence.fileURL)
        let move = try LibraryItemPlan(library: library, source: "Field", action: .move, destination: "Hikes")
        XCTAssertEqual(MoveReview(store: store, library: library, source: DocumentID(libraryID: library.id, relativePath: move.source), directory: "", rename: true).verb, "Rename")
        XCTAssertEqual(MoveReview(store: store, library: library, source: DocumentID(libraryID: library.id, relativePath: move.source), directory: "", rename: false).verb, "Move")
        try await store.checkHistory(move)
        _ = try move.execute(stateURL: persistence.fileURL)
        let oldTarget = LibraryTarget(id: old, folder: false)
        let newTarget = LibraryTarget(id: moved, folder: false)
        store.setItemFocus(oldTarget, active: true)
        store.setItemFocus(newTarget, active: true)
        store.setItemFocus(oldTarget, active: false)
        XCTAssertEqual(store.focusedLibraryItem, newTarget)
        store.setItemFocus(newTarget, active: false)
        XCTAssertNil(store.focusedLibraryItem)
        LibraryTransfer.clipboard.copied = (Data(), old)
        defer { LibraryTransfer.clipboard.copied = nil }
        store.remapSelection(move)
        XCTAssertEqual(LibraryTransfer.copied?.1, moved)
        let outcome = try await scanner.scanAndReconcile(library, against: initial).get()
        await store.applySuccessfulSnapshot(outcome.snapshot, reconciliation: outcome.reconciliation, isInitialBaseline: false)
        XCTAssertEqual(store.selectedSidebar, .folder(libraryID: library.id, relativePath: "Hikes/Day"))
        XCTAssertEqual(store.documentsCursor, moved)
        XCTAssertTrue(store.isFavorite(moved))
        XCTAssertFalse(store.isFavorite(copied))
        // A disk parse prunes saved IDs that no longer refer to a section.
        await store.loadTask?.value
        await store.folds.pending?.value
        XCTAssertEqual(store.folds.documentID, moved)
        XCTAssertEqual(store.folds.closed, closed)
        XCTAssertEqual(store.closedFolds(for: moved), closed)
        XCTAssertTrue(store.closedFolds(for: old).isEmpty)
        XCTAssertTrue(store.closedFolds(for: copied).isEmpty)
        let movedAnchor = try await store.readingPositions.database.anchor(for: moved)
        let copiedAnchor = try await store.readingPositions.database.anchor(for: copied)
        XCTAssertEqual(movedAnchor, position)
        XCTAssertNil(copiedAnchor)
        let drafts = await store.editorDraftStore.listDrafts(forLibraryID: library.id)
        XCTAssertEqual(drafts.map(\.documentID), [moved])
        let notes = try await store.privateNoteStore.allNotes(in: library.id)
        XCTAssertEqual(notes.map(\.documentID), [moved])
        XCTAssertEqual(notes.first?.id, note.id)
        let threads = try await store.sharedCommentStore.allThreads(in: library.id)
        XCTAssertEqual(threads.map(\.documentID), [moved])
        XCTAssertEqual(threads.first?.id, thread.id)
        let movedState = await inbox.documentState(for: moved)
        let copiedState = await inbox.documentState(for: copied)
        let movedApproval = await revisionStore.currentApprovalStatus(for: try XCTUnwrap(movedState))
        let copiedApproval = await revisionStore.currentApprovalStatus(for: try XCTUnwrap(copiedState))
        XCTAssertEqual(movedApproval, .approved(RevisionApprovalRecord(documentID: moved, authority: authority, approvedAt: approvedAt)))
        XCTAssertEqual(copiedApproval, .notApproved)

        try FileManager.default.createDirectory(at: root.appendingPathComponent("Field/Day"), withIntermediateDirectories: true)
        try Data("Replacement".utf8).write(to: root.appendingPathComponent(old.relativePath))
        let replacement = try await scanner.scanAndReconcile(library, against: outcome.snapshot).get()
        await store.applySuccessfulSnapshot(replacement.snapshot, reconciliation: replacement.reconciliation, isInitialBaseline: false)
        XCTAssertTrue(session.draftStore.bucket(for: oldKey).isEmpty)
        XCTAssertTrue(session.draftStore.bucket(for: DocumentReviewFormatting.documentKey(for: copied)).isEmpty)
        let bucket = session.draftStore.bucket(for: DocumentReviewFormatting.documentKey(for: moved))
        XCTAssertEqual(bucket.composer.body, "Private question")
        XCTAssertFalse(bucket.composer.isExpanded)
        XCTAssertNil(bucket.composer.capturedSelection)
        XCTAssertNil(bucket.composer.anchor)
        XCTAssertEqual(bucket.discardedComposer?.body, "Earlier draft")
        XCTAssertNil(bucket.discardedComposer?.anchor)
        XCTAssertEqual(bucket.replies[thread.id]?.body, "Unsent reply")
    }

    func testCopyThenTrashDoesNotTransferHistoryOrCreateInbox() async throws {
        let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Journal")
        let trash = base.appendingPathComponent("Trash")
        for url in [root, trash] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let data = Data("Trail".utf8)
        try data.write(to: root.appendingPathComponent("A.md"))
        let state = base.appendingPathComponent("state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let id = library.id
        let original = DocumentID(libraryID: id, relativePath: "A.md")
        let duplicate = DocumentID(libraryID: id, relativePath: "B.md")
        for _ in 0..<200 where store.latestSnapshotsByLibrary[id] == nil { try await Task.sleep(for: .milliseconds(25)) }
        let revision = try XCTUnwrap(store.latestSnapshotsByLibrary[id]?.documents[original]?.revision)
        let anchor = TextQuoteAnchor(quote: "Trail", prefix: "", suffix: "", anchoredRevision: revision, surface: .markdownSource, utf16Range: NSRange(location: 0, length: 5))
        _ = try await store.privateNoteStore.createNote(documentID: original, anchor: anchor)
        let copy = try LibraryItemPlan(library: library, source: "A.md", action: .copy, destination: "B.md")
        _ = try copy.execute(stateURL: state)
        await store.reconcileItemChange(id)
        for _ in 0..<200 where store.pendingItemScans[id] != nil || store.applyingItemScans[id, default: 0] != 0 { try await Task.sleep(for: .milliseconds(25)) }
        let remove = try LibraryItemPlan(library: library, source: "A.md", action: .trash)
        try await store.checkHistory(remove)
        store.currentDocumentID = original
        _ = try remove.commit(stateURL: state, trashDirectory: trash)
        store.remapSelection(remove)
        XCTAssertNil(store.currentDocumentID)
        await store.reconcileItemChange(id)
        try await waitFor({ store.pendingItemScans[id] == nil && store.applyingItemScans[id, default: 0] == 0 },
                          message: "The scan after moving the note to the Trash never finished")
        XCTAssertEqual(store.itemFeedback.receipt?.target.id, original)
        XCTAssertEqual(store.itemFeedback.recovery?.open, original)
        XCTAssertTrue(store.itemFeedback.receipt?.trash == true)
        store.currentDocumentID = duplicate
        store.remapSelection(remove)
        XCTAssertEqual(store.currentDocumentID, duplicate)
        XCTAssertNotNil(store.latestSnapshotsByLibrary[id]?.documents[duplicate])
        XCTAssertNil(store.latestSnapshotsByLibrary[id]?.documents[original])
        let copiedNotes = try await store.privateNoteStore.notes(for: duplicate)
        XCTAssertTrue(copiedNotes.isEmpty)
        await store.refreshReviewInboxFromStore()
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)
        XCTAssertEqual(store.mcpGrantStatus(for: id), .off)
    }

    func testAtomicReplacementRefreshesIdentityAndDragOffersNoText() async throws {
        let base = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Field.md")
        let data = Data("Journal".utf8)
        try data.write(to: url)
        let state = base.appendingPathComponent("state.json")
        let store = AppStore(persistence: PersistenceStore(fileURL: state), autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        let library = try XCTUnwrap(store.addLibrary(url: root))
        let id = library.id
        let item = DocumentID(libraryID: id, relativePath: "Field.md")
        let provider = LibraryTransfer.drag(item)
        defer { LibraryTransfer.dragged = nil }
        XCTAssertEqual(provider.registeredTypeIdentifiers, ["app.neonink.library-item"])
        XCTAssertFalse(provider.hasItemConformingToTypeIdentifier("public.text"))
        for _ in 0..<200 where store.latestSnapshotsByLibrary[id] == nil { try await Task.sleep(for: .milliseconds(25)) }
        let prior = try XCTUnwrap(store.latestSnapshotsByLibrary[id])
        try data.write(to: url, options: .atomic)
        let move = try LibraryItemPlan(library: library, source: "Field.md", action: .move, destination: "Map.md")
        XCTAssertFalse(move.matchesSnapshot(prior))
        store.scanLibrary(id: id)
        try await waitFor({
            store.latestSnapshotsByLibrary[id].map { move.matchesSnapshot($0) } == true && store.applyingItemScans[id, default: 0] == 0
        }, message: "The first scan never published the replaced file")
        let refreshed = try XCTUnwrap(store.latestSnapshotsByLibrary[id])
        XCTAssertTrue(move.matchesSnapshot(refreshed))
        store.pendingItemScans[id] = refreshed
        store.scanLibrary(id: id)
        await store.lastMonitoringTask?.value
        XCTAssertNil(store.pendingItemScans[id])
        try await store.checkHistory(move)
        _ = try move.execute(stateURL: state)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Map.md")), data)
    }
}
