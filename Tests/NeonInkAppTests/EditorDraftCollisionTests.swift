import Foundation
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import XCTest

@MainActor
final class EditorDraftCollisionTests: XCTestCase {
    // MARK: - Helpers

    private struct ScratchWorkspace {
        let rootURL: URL
        let appSupportURL: URL
        let stateURL: URL
        let libraryURL: URL
        let library: LibraryRecord
        let persistence: PersistenceStore
        let draftStore: EditorDraftStore
    }

    private func makeScratchWorkspace(
        prefix: String = "EditorDraftCollisionTests"
    ) throws -> ScratchWorkspace {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        let appSupportURL = rootURL.appendingPathComponent("AppSupport", isDirectory: true)
        let libraryURL = rootURL.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libraryURL, withIntermediateDirectories: true)

        addTeardownBlock {
            let draftsURL = appSupportURL.appendingPathComponent("Drafts", isDirectory: true)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsURL.path)
            try? FileManager.default.removeItem(at: rootURL)
        }

        let stateURL = appSupportURL.appendingPathComponent("state.json", isDirectory: false)
        let library = LibraryRecord(displayName: "Docs", rootPath: libraryURL.path)
        let persistence = PersistenceStore(fileURL: stateURL)
        try persistence.save(
            AppStateSnapshot(
                libraries: [library],
                selectedSidebar: .library(library.id)
            )
        )
        let draftStore = EditorDraftStore(stateURL: stateURL)

        return ScratchWorkspace(
            rootURL: rootURL,
            appSupportURL: appSupportURL,
            stateURL: stateURL,
            libraryURL: libraryURL,
            library: library,
            persistence: persistence,
            draftStore: draftStore
        )
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    private func loadDocument(
        relativePath: String,
        in workspace: ScratchWorkspace
    ) throws -> LoadedDocument {
        let docID = DocumentID(libraryID: workspace.library.id, relativePath: relativePath)
        return try DocumentLoader.load(
            documentID: docID,
            in: workspace.library,
            maxRenderBytes: DocumentLoader.defaultMaxRenderBytes
        )
    }

    private func makeStore(
        workspace: ScratchWorkspace
    ) throws -> AppStore {
        let reviewStore = try ReviewInboxStore(
            storageDirectoryURL: workspace.persistence.reviewStorageDirectoryURL
        )
        return AppStore(
            persistence: workspace.persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
    }

    private func scanSnapshot(for library: LibraryRecord) async throws -> LibrarySnapshot {
        let scanner = LibrarySnapshotScanner()
        return try await scanner.scanSnapshot(for: library).get()
    }

    private func flushDocumentWork(_ store: AppStore) async {
        for _ in 0..<6 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            let markRead = store.markReadTask
            await markRead?.value
            if store.loadTask == nil
                || (store.loadTask == load && store.renderTask == render && store.markReadTask == markRead) {
                break
            }
        }
    }

    private func waitUntil(
        timeout: TimeInterval = 5.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func openAndLoad(_ docID: DocumentID, in store: AppStore) async {
        store.openDocument(docID, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        store.sourceEditor.documentDidLoad()
    }

    // MARK: - 1. Objection 1: Dirty Rename Onto Deleted Document With Persisted Draft

    func testDirtyRenameOntoDeletedDocWithPersistedDraftProtectsBothDraftsAndLiveBuffer() async throws {
        let workspace = try makeScratchWorkspace(prefix: "DirtyRenameCollision")
        let originalA = "# Alpha\n\nOriginal A content.\n"
        let originalB = "# Beta\n\nOriginal B content.\n"
        let originalC = "# Gamma\n\nOriginal C content.\n"

        let urlA = try writeUTF8(originalA, to: "a.md", in: workspace.libraryURL)
        let urlB = try writeUTF8(originalB, to: "b.md", in: workspace.libraryURL)
        _ = try writeUTF8(originalC, to: "c.md", in: workspace.libraryURL)

        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "b.md")
        let docC = DocumentID(libraryID: workspace.library.id, relativePath: "c.md")

        let store = try makeStore(workspace: workspace)
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        // Persist a recoverable draft on b.md, then externally delete b.md.
        let draftBText = "# Beta\n\nImportant unsaved B draft.\n"
        _ = try await store.editorDraftStore.save(
            EditorDraft(
                documentID: docB,
                baseRawData: Data(originalB.utf8),
                editedText: draftBText,
                version: 1
            )
        )
        try FileManager.default.removeItem(at: urlB)

        let snap1 = try await scanSnapshot(for: workspace.library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        // Open a.md and edit it in the editor.
        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(openedA)

        let editedA = "# Alpha\n\nUnsaved edits on A.\n"
        editor.text = editedA

        // Externally move a.md -> b.md while b.md still has its persisted draft.
        try FileManager.default.moveItem(at: urlA, to: urlB)
        let snap2 = try await scanSnapshot(for: workspace.library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec.renamed, [docA: docB])

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec, isInitialBaseline: false)
        await flushDocumentWork(store)

        // Live buffer stays visible on b.md with collision warning; both drafts stay intact.
        XCTAssertEqual(store.currentDocumentID, docB)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.relativePath, "b.md")
        XCTAssertEqual(editor.text, editedA)
        XCTAssertNotNil(editor.session.lastDraftPersistenceError)
        XCTAssertNotNil(editor.paneState?.statusMessage)

        let preservedDraftA = await store.editorDraftStore.loadDraft(for: docA)
        let preservedDraftB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(preservedDraftA?.editedText, editedA)
        XCTAssertEqual(preservedDraftB?.editedText, draftBText)
        XCTAssertEqual(preservedDraftB?.version, 1)

        // Further edits and autosave/flush must NEVER overwrite b.md's persisted draft.
        let furtherEditedA = "# Alpha\n\nFurther live edits after move.\n"
        editor.text = furtherEditedA
        let flushedCollision = await editor.session.flushDraft()
        XCTAssertFalse(flushedCollision)
        let draftBAfterAutosave = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(draftBAfterAutosave?.editedText, draftBText)
        XCTAssertEqual(draftBAfterAutosave?.version, 1)

        // Navigating away refuses to drop live edits, retains unpersisted buffer, and stays recoverable.
        await openAndLoad(docC, in: store)
        let retained = await waitUntil { editor.hasUnpersistedBuffer }
        XCTAssertTrue(retained)
        XCTAssertEqual(editor.unpersistedBufferDocumentID, docB)
        XCTAssertEqual(store.libraryRemovalBlocker(for: workspace.library.id), .unpersistedClosedBuffer(docB))

        XCTAssertTrue(editor.recoverUnpersistedBuffer())
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, docB)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, furtherEditedA)

        // Saving commits live edits to b.md WITHOUT destroying b.md's prior draft,
        // and immediately surfaces b.md's prior draft for explicit recovery or discard.
        let saveOutcome = await editor.session.save()
        guard case .saved = saveOutcome else {
            return XCTFail("Expected save to commit live buffer to b.md, got \(saveOutcome)")
        }
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), furtherEditedA)

        let draftBAfterSave = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(draftBAfterSave?.editedText, draftBText)
        XCTAssertEqual(draftBAfterSave?.version, 1)
        XCTAssertTrue(editor.session.hasRecoverableDraft)
        XCTAssertEqual(editor.session.draftRecovery?.canRecover, true)
        XCTAssertFalse(editor.session.isEditable)

        // Explicit recovery opens conflict review comparing b.md's earlier draft against saved b.md.
        let recoveryOutcome = await editor.session.recoverDraft()
        XCTAssertEqual(recoveryOutcome, .recovered(hasConflict: true))
        XCTAssertEqual(editor.session.text, draftBText)
        XCTAssertEqual(editor.session.conflict?.diskText, furtherEditedA)
    }

    // MARK: - 2. Objection 1: Clean Rename Onto Deleted Document With Persisted Draft

    func testCleanRenameOntoDeletedDocWithPersistedDraftSurfacesRecoveryAndBlocksOverwrite() async throws {
        let workspace = try makeScratchWorkspace(prefix: "CleanRenameCollision")
        let originalA = "# Alpha\n\nClean A content.\n"
        let originalB = "# Beta\n\nOld B content.\n"

        let urlA = try writeUTF8(originalA, to: "a.md", in: workspace.libraryURL)
        let urlB = try writeUTF8(originalB, to: "b.md", in: workspace.libraryURL)

        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "b.md")

        let draftBText = "# Beta\n\nPersisted draft for deleted B.\n"
        _ = try await workspace.draftStore.save(
            EditorDraft(
                documentID: docB,
                baseRawData: Data(originalB.utf8),
                editedText: draftBText,
                version: 1
            )
        )
        try FileManager.default.removeItem(at: urlB)

        let loadedA = try loadDocument(relativePath: "a.md", in: workspace)
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let openResult = await session.open(document: loadedA, in: workspace.library)
        guard case .opened(_, _, let hasRecoverableAtOpen) = openResult else {
            return XCTFail("Expected clean open of a.md, got \(openResult)")
        }
        XCTAssertFalse(hasRecoverableAtOpen)
        XCTAssertFalse(session.hasUnsavedChanges)

        // Externally move clean a.md -> b.md (applyRenames returns .sourceNotFound for docA).
        try FileManager.default.moveItem(at: urlA, to: urlB)
        let renamedOK = await session.handleExternalRenames([docA: docB])
        XCTAssertTrue(renamedOK)

        // Must rebind to docB AND immediately surface docB's persisted draft while blocking edits/saves.
        XCTAssertEqual(session.documentID, docB)
        XCTAssertTrue(session.hasRecoverableDraft)
        XCTAssertEqual(session.draftRecovery?.canRecover, true)
        XCTAssertEqual(session.draftRecovery?.canDiscard, true)
        XCTAssertFalse(session.isEditable)

        // Editing and saving must be blocked until explicit Recover or Discard.
        session.updateText("# Alpha\n\nAttempted silent overwrite.\n")
        XCTAssertEqual(session.text, originalA)
        let blockedSave = await session.save()
        XCTAssertEqual(blockedSave, .unavailable)

        let preservedDraftB = await workspace.draftStore.loadDraft(for: docB)
        XCTAssertEqual(preservedDraftB?.editedText, draftBText)
        XCTAssertEqual(preservedDraftB?.version, 1)

        // Explicit recovery compares b.md's draft against the moved a.md file on disk.
        let recovered = await session.recoverDraft()
        XCTAssertEqual(recovered, .recovered(hasConflict: true))
        XCTAssertEqual(session.text, draftBText)
        XCTAssertEqual(session.conflict?.diskText, originalA)

        // Explicit discard path (verify on a fresh clean rename onto another occupied slot).
        let urlC = try writeUTF8("# Gamma\n\nClean C.\n", to: "c.md", in: workspace.libraryURL)
        let docC = DocumentID(libraryID: workspace.library.id, relativePath: "c.md")
        let docD = DocumentID(libraryID: workspace.library.id, relativePath: "d.md")
        let urlD = workspace.libraryURL.appendingPathComponent("d.md", isDirectory: false)
        _ = try await workspace.draftStore.save(
            EditorDraft(
                documentID: docD,
                baseRawData: Data("# Delta\n".utf8),
                editedText: "# Delta\nDraft D.\n",
                version: 1
            )
        )

        let session2 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let loadedC = try loadDocument(relativePath: "c.md", in: workspace)
        _ = await session2.open(document: loadedC, in: workspace.library)

        try FileManager.default.moveItem(at: urlC, to: urlD)
        _ = await session2.handleExternalRenames([docC: docD])
        XCTAssertTrue(session2.hasRecoverableDraft)
        XCTAssertFalse(session2.isEditable)

        let discardOutcome = await session2.discardDraft()
        XCTAssertEqual(discardOutcome, .discarded)
        XCTAssertFalse(session2.hasRecoverableDraft)
        XCTAssertTrue(session2.isEditable)
        let removedDraftD = await workspace.draftStore.loadDraft(for: docD)
        XCTAssertNil(removedDraftD)

        // Normal editing and saving resume after explicit discard.
        session2.updateText("# Gamma\n\nEdited after discard.\n")
        let saveAfterDiscard = await session2.save()
        guard case .saved = saveAfterDiscard else {
            return XCTFail("Expected save after explicit discard to succeed, got \(saveAfterDiscard)")
        }
        XCTAssertEqual(try String(contentsOf: urlD, encoding: .utf8), "# Gamma\n\nEdited after discard.\n")
    }

    // MARK: - 3. Objection 1: Invalid / Corrupt & Unreadable Destination Slots

    func testRenameOntoInvalidOrUnreadableDestinationSlotProtectsLiveBufferAndSurfacesRecovery() async throws {
        let workspace = try makeScratchWorkspace(prefix: "InvalidDestRename")
        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try FileManager.default.createDirectory(at: draftsURL, withIntermediateDirectories: true)

        // Sub-case A: Clean a.md renamed onto corrupt b.md draft slot.
        let originalA = "# Alpha\n\nClean A.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: workspace.libraryURL)
        let urlB = workspace.libraryURL.appendingPathComponent("b.md", isDirectory: false)
        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "b.md")

        let corruptDestURL = workspace.draftStore.draftFileURL(for: docB)
        try Data("{corrupt json".utf8).write(to: corruptDestURL, options: .atomic)

        let sessionClean = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let loadedA = try loadDocument(relativePath: "a.md", in: workspace)
        _ = await sessionClean.open(document: loadedA, in: workspace.library)

        try FileManager.default.moveItem(at: urlA, to: urlB)
        let cleanRenameResult = await sessionClean.handleExternalRenames([docA: docB])
        XCTAssertFalse(cleanRenameResult)
        XCTAssertEqual(sessionClean.documentID, docB)
        XCTAssertTrue(sessionClean.hasRecoverableDraft)
        XCTAssertEqual(sessionClean.draftRecovery?.canRecover, false)
        XCTAssertEqual(sessionClean.draftRecovery?.canDiscard, true)
        XCTAssertFalse(sessionClean.isEditable)
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptDestURL.path))

        let discardedCorrupt = await sessionClean.discardDraft()
        XCTAssertEqual(discardedCorrupt, .discarded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptDestURL.path))
        XCTAssertTrue(sessionClean.isEditable)

        // Sub-case B: Dirty c.md renamed onto corrupt d.md draft slot.
        let originalC = "# Gamma\n\nOriginal C.\n"
        let urlC = try writeUTF8(originalC, to: "c.md", in: workspace.libraryURL)
        let urlD = workspace.libraryURL.appendingPathComponent("d.md", isDirectory: false)
        let docC = DocumentID(libraryID: workspace.library.id, relativePath: "c.md")
        let docD = DocumentID(libraryID: workspace.library.id, relativePath: "d.md")

        let corruptDURL = workspace.draftStore.draftFileURL(for: docD)
        try Data("{corrupt d".utf8).write(to: corruptDURL, options: .atomic)

        let sessionDirty = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let loadedC = try loadDocument(relativePath: "c.md", in: workspace)
        _ = await sessionDirty.open(document: loadedC, in: workspace.library)
        let editedC = "# Gamma\n\nDirty C live edits.\n"
        sessionDirty.updateText(editedC)

        try FileManager.default.moveItem(at: urlC, to: urlD)
        let dirtyRenameResult = await sessionDirty.handleExternalRenames([docC: docD])
        XCTAssertFalse(dirtyRenameResult)
        XCTAssertEqual(sessionDirty.documentID, docD)
        XCTAssertEqual(sessionDirty.text, editedC)
        XCTAssertTrue(sessionDirty.isEditable)
        XCTAssertNotNil(sessionDirty.lastDraftPersistenceError)
        XCTAssertEqual(try Data(contentsOf: corruptDURL), Data("{corrupt d".utf8))
        let persistedDraftC = await workspace.draftStore.loadDraft(for: docC)
        XCTAssertEqual(persistedDraftC?.editedText, editedC)

        // Autosave/flush must refuse to overwrite corrupt slot at docD.
        let flushOntoCorrupt = await sessionDirty.flushDraft()
        XCTAssertFalse(flushOntoCorrupt)
        XCTAssertEqual(try Data(contentsOf: corruptDURL), Data("{corrupt d".utf8))

        // Saving commits live edits to d.md and immediately surfaces the corrupt slot for explicit discard.
        let saveOutcome = await sessionDirty.save()
        guard case .saved = saveOutcome else {
            return XCTFail("Expected save to commit edited C to d.md, got \(saveOutcome)")
        }
        XCTAssertEqual(try String(contentsOf: urlD, encoding: .utf8), editedC)
        XCTAssertEqual(try Data(contentsOf: corruptDURL), Data("{corrupt d".utf8))
        XCTAssertTrue(sessionDirty.hasRecoverableDraft)
        XCTAssertEqual(sessionDirty.draftRecovery?.canRecover, false)
        XCTAssertEqual(sessionDirty.draftRecovery?.canDiscard, true)
        XCTAssertFalse(sessionDirty.isEditable)

        // Sub-case C: Rename while Drafts/ is chmod 000 hiding a prior draft at destination, then chmod 700.
        let originalE = "# Epsilon\n\nOriginal E.\n"
        let urlE = try writeUTF8(originalE, to: "e.md", in: workspace.libraryURL)
        let urlF = workspace.libraryURL.appendingPathComponent("f.md", isDirectory: false)
        let docE = DocumentID(libraryID: workspace.library.id, relativePath: "e.md")
        let docF = DocumentID(libraryID: workspace.library.id, relativePath: "f.md")

        let hiddenDraftFText = "# Zeta\n\nHidden prior draft at F.\n"
        _ = try await workspace.draftStore.save(
            EditorDraft(
                documentID: docF,
                baseRawData: Data("# Zeta\n".utf8),
                editedText: hiddenDraftFText,
                version: 1
            )
        )

        let sessionBlocked = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: EditorDraftStore(stateURL: workspace.stateURL),
            draftDebounceNanoseconds: 10_000_000_000
        )
        let loadedE = try loadDocument(relativePath: "e.md", in: workspace)
        _ = await sessionBlocked.open(document: loadedE, in: workspace.library)
        let editedE = "# Epsilon\n\nLive edits before chmod 000 rename.\n"
        sessionBlocked.updateText(editedE)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftsURL.path)
        try FileManager.default.moveItem(at: urlE, to: urlF)
        let blockedRename = await sessionBlocked.handleExternalRenames([docE: docF])
        XCTAssertFalse(blockedRename)
        XCTAssertEqual(sessionBlocked.documentID, docF)
        XCTAssertEqual(sessionBlocked.text, editedE)

        // Restore Drafts/ permissions: flush must NOT overwrite hiddenDraftFText, and save must surface it.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsURL.path)
        let flushAfterUnblock = await sessionBlocked.flushDraft()
        XCTAssertFalse(flushAfterUnblock)
        let preservedF = await workspace.draftStore.loadDraft(for: docF)
        XCTAssertEqual(preservedF?.editedText, hiddenDraftFText)

        let saveE = await sessionBlocked.save()
        guard case .saved = saveE else {
            return XCTFail("Expected save after blocked rename to succeed, got \(saveE)")
        }
        let stillPreservedF = await workspace.draftStore.loadDraft(for: docF)
        XCTAssertEqual(stillPreservedF?.editedText, hiddenDraftFText)
        XCTAssertTrue(sessionBlocked.hasRecoverableDraft)
        XCTAssertEqual(sessionBlocked.draftRecovery?.canRecover, true)
    }

    // MARK: - 4. Objection 1: Pending Recovery On Source Renamed Onto Occupied Destination

    func testRenameWithPendingRecoveryOntoOccupiedDestinationPreservesBothDrafts() async throws {
        let workspace = try makeScratchWorkspace(prefix: "PendingRecoveryCollision")
        let originalA = "# Alpha\n\nBase A.\n"
        let originalB = "# Beta\n\nBase B.\n"
        let draftAText = "# Alpha\n\nPending draft A.\n"
        let draftBText = "# Beta\n\nExisting draft B.\n"

        // Path 1: Discard draft A -> immediately surfaces draft B.
        let urlA1 = try writeUTF8(originalA, to: "a1.md", in: workspace.libraryURL)
        let urlB1 = workspace.libraryURL.appendingPathComponent("b1.md", isDirectory: false)
        let docA1 = DocumentID(libraryID: workspace.library.id, relativePath: "a1.md")
        let docB1 = DocumentID(libraryID: workspace.library.id, relativePath: "b1.md")

        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: docA1, baseRawData: Data(originalA.utf8), editedText: draftAText, version: 1)
        )
        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: docB1, baseRawData: Data(originalB.utf8), editedText: draftBText, version: 1)
        )

        let session1 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let loadedA1 = try loadDocument(relativePath: "a1.md", in: workspace)
        let open1 = await session1.open(document: loadedA1, in: workspace.library)
        guard case .opened(_, _, let hasRec1) = open1 else {
            return XCTFail("Expected open of a1.md, got \(open1)")
        }
        XCTAssertTrue(hasRec1)
        XCTAssertFalse(session1.isEditable)

        try FileManager.default.moveItem(at: urlA1, to: urlB1)
        let renamed1 = await session1.handleExternalRenames([docA1: docB1])
        XCTAssertFalse(renamed1)
        XCTAssertEqual(session1.documentID, docB1)
        XCTAssertFalse(session1.isEditable)
        XCTAssertTrue(session1.hasRecoverableDraft)

        // Discarding pending draft A1 must NOT hide draft B1; draft B1 must surface immediately.
        let discardedA1 = await session1.discardDraft()
        XCTAssertEqual(discardedA1, .discarded)
        let checkA1 = await workspace.draftStore.loadDraft(for: docA1)
        let checkB1 = await workspace.draftStore.loadDraft(for: docB1)
        XCTAssertNil(checkA1)
        XCTAssertEqual(checkB1?.editedText, draftBText)
        XCTAssertTrue(session1.hasRecoverableDraft)
        XCTAssertEqual(session1.draftRecovery?.canRecover, true)
        XCTAssertFalse(session1.isEditable)

        let recoveredB1 = await session1.recoverDraft()
        XCTAssertEqual(recoveredB1, .recovered(hasConflict: true))
        XCTAssertEqual(session1.text, draftBText)

        // Path 2: Recover draft A -> loads draft A (never silently substitutes draft B!) and preserves draft B.
        let urlA2 = try writeUTF8(originalA, to: "a2.md", in: workspace.libraryURL)
        let urlB2 = workspace.libraryURL.appendingPathComponent("b2.md", isDirectory: false)
        let docA2 = DocumentID(libraryID: workspace.library.id, relativePath: "a2.md")
        let docB2 = DocumentID(libraryID: workspace.library.id, relativePath: "b2.md")

        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: docA2, baseRawData: Data(originalA.utf8), editedText: draftAText, version: 1)
        )
        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: docB2, baseRawData: Data(originalB.utf8), editedText: draftBText, version: 1)
        )

        let session2 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let loadedA2 = try loadDocument(relativePath: "a2.md", in: workspace)
        _ = await session2.open(document: loadedA2, in: workspace.library)

        try FileManager.default.moveItem(at: urlA2, to: urlB2)
        _ = await session2.handleExternalRenames([docA2: docB2])

        let recoveredA2 = await session2.recoverDraft()
        XCTAssertEqual(recoveredA2, .recovered(hasConflict: false))
        XCTAssertEqual(session2.text, draftAText)
        XCTAssertNotNil(session2.lastDraftPersistenceError)

        // Both drafts remain on disk and autosave refuses to overwrite draft B2.
        let checkDraftA2 = await workspace.draftStore.loadDraft(for: docA2)
        let checkDraftB2 = await workspace.draftStore.loadDraft(for: docB2)
        XCTAssertEqual(checkDraftA2?.editedText, draftAText)
        XCTAssertEqual(checkDraftB2?.editedText, draftBText)

        let blockedFlush = await session2.flushDraft()
        XCTAssertFalse(blockedFlush)
        let stillDraftB2 = await workspace.draftStore.loadDraft(for: docB2)
        XCTAssertEqual(stillDraftB2?.editedText, draftBText)

        // Saving draft A2 to b2.md commits it and immediately surfaces draft B2 for recovery.
        let savedA2 = await session2.save()
        guard case .saved = savedA2 else {
            return XCTFail("Expected save of recovered draft A2 to succeed, got \(savedA2)")
        }
        XCTAssertEqual(try String(contentsOf: urlB2, encoding: .utf8), draftAText)
        XCTAssertTrue(session2.hasRecoverableDraft)
        XCTAssertFalse(session2.isEditable)
        let b2StillOnDisk = await workspace.draftStore.loadDraft(for: docB2)
        XCTAssertEqual(b2StillOnDisk?.editedText, draftBText)
    }

    // MARK: - 5. Objection 1: Stale & Newly Queued Work Guard During Rename Collision

    func testRenameCollisionGuardsAgainstConcurrentEditsAndQueuedClose() async throws {
        let workspace = try makeScratchWorkspace(prefix: "ConcurrentRenameCollision")
        let originalA = "# Alpha\n\nOriginal A.\n"
        let originalB = "# Beta\n\nOriginal B.\n"
        let draftBText = "# Beta\n\nPersisted draft B.\n"

        let urlA = try writeUTF8(originalA, to: "a.md", in: workspace.libraryURL)
        let urlB = workspace.libraryURL.appendingPathComponent("b.md", isDirectory: false)
        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "b.md")

        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: docB, baseRawData: Data(originalB.utf8), editedText: draftBText, version: 1)
        )

        // Zero-nanosecond debounce tests immediate queueing against concurrent rename.
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 0
        )
        let loadedA = try loadDocument(relativePath: "a.md", in: workspace)
        _ = await session.open(document: loadedA, in: workspace.library)

        try FileManager.default.moveItem(at: urlA, to: urlB)

        // Pause after the outgoing flush, while edits must not schedule writes to A.
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        var enteredRename = false
        session.beforeDraftRenameForTesting = {
            enteredRename = true
            var iterator = gate.makeAsyncIterator()
            _ = await iterator.next()
        }
        let renameTask = Task { @MainActor in
            await session.handleExternalRenames([docA: docB])
        }
        let paused = await waitUntil { enteredRename }
        XCTAssertTrue(paused)
        session.updateText("# Alpha\n\nTyped concurrently during rename.\n")
        let closeTask = Task.immediate { await session.close() }
        release.finish()

        let renameResult = await renameTask.value
        let closeResult = await closeTask.value

        XCTAssertFalse(renameResult)
        // Close must fail closed (keeping live edits open) rather than overwriting draftB.
        XCTAssertFalse(closeResult)
        XCTAssertTrue(session.isOpen)
        XCTAssertEqual(session.documentID, docB)
        XCTAssertEqual(session.text, "# Alpha\n\nTyped concurrently during rename.\n")

        // Draft B must remain completely untouched.
        let preservedB = await workspace.draftStore.loadDraft(for: docB)
        XCTAssertEqual(preservedB?.editedText, draftBText)
        XCTAssertEqual(preservedB?.version, 1)
        let staleDraft = await workspace.draftStore.loadDraft(for: docA)
        XCTAssertNil(staleDraft)
    }

    // MARK: - 6. Objection 2: Blocked Drafts Conflict + Use Disk Version Preserves Hidden Prior Draft

    func testBlockedDraftsConflictUseDiskVersionPreservesHiddenPriorDraftAndSurfacesRecovery() async throws {
        let workspace = try makeScratchWorkspace(prefix: "BlockedUseDiskVersion")
        let baseText = "# Plan\n\nBase v1.\n"
        let hiddenV1Draft = "# Plan\n\nHidden persisted v1 draft.\n"
        let externalDiskText = "# Plan\n\nExternal agent revision v2.\n"

        _ = try writeUTF8(baseText, to: "plan.md", in: workspace.libraryURL)
        let loadedV1 = try loadDocument(relativePath: "plan.md", in: workspace)

        // 1. Persist v1 draft in session 1.
        let session1 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session1.open(document: loadedV1, in: workspace.library)
        session1.updateText(hiddenV1Draft)
        let closed1 = await session1.close()
        XCTAssertTrue(closed1)
        let seededDraft = await workspace.draftStore.loadDraft(for: loadedV1.id)
        XCTAssertEqual(seededDraft?.version, 1)
        XCTAssertEqual(seededDraft?.editedText, hiddenV1Draft)

        // 2. chmod 000 Drafts/, open doc in fresh store/session (requiresPriorDraftCheckBeforePersist).
        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftsURL.path)

        let relaunchedStore = EditorDraftStore(stateURL: workspace.stateURL)
        let session2 = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: relaunchedStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let open2 = await session2.open(document: loadedV1, in: workspace.library)
        guard case .opened(_, _, let hasRec2) = open2 else {
            return XCTFail("Expected open while Drafts/ blocked to succeed, got \(open2)")
        }
        XCTAssertFalse(hasRec2)
        XCTAssertTrue(session2.isEditable)

        // 3. Type in session 2, trigger external change conflict so failed draft save bumps lastAssignedDraftVersion.
        session2.updateText("# Plan\n\nNew local edit while Drafts/ blocked.\n")
        _ = try writeUTF8(externalDiskText, to: "plan.md", in: workspace.libraryURL)
        let externalRev = DocumentRevisionHasher.sha256Hex(data: Data(externalDiskText.utf8))
        let refreshOutcome = await session2.handleExternalChange(
            for: loadedV1.id,
            currentRevision: externalRev
        )
        XCTAssertEqual(refreshOutcome, .conflictDetected(diskRevision: externalRev))
        XCTAssertTrue(session2.hasActiveConflict)

        // Wait for the failed draft save triggered by conflict detection to finish.
        let failedFlush = await session2.flushDraft()
        XCTAssertFalse(failedFlush)

        // 4. chmod 700 Drafts/, then click Use Disk Version.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsURL.path)
        let usedDisk = await session2.useDiskVersion()
        XCTAssertTrue(usedDisk)
        XCTAssertFalse(session2.hasActiveConflict)
        XCTAssertEqual(session2.text, externalDiskText)
        XCTAssertEqual(session2.saveState, .clean)

        // 5. Hidden prior v1 draft MUST NOT be deleted, and MUST be surfaced for explicit recovery/discard!
        let preservedHiddenDraft = await relaunchedStore.loadDraft(for: loadedV1.id)
        XCTAssertEqual(preservedHiddenDraft?.editedText, hiddenV1Draft)
        XCTAssertEqual(preservedHiddenDraft?.version, 1)
        XCTAssertTrue(session2.hasRecoverableDraft)
        XCTAssertEqual(session2.draftRecovery?.canRecover, true)
        XCTAssertFalse(session2.isEditable)

        // 6. Explicit recovery still works and enters conflict view comparing hidden v1 vs external disk v2.
        let recovered = await session2.recoverDraft()
        XCTAssertEqual(recovered, .recovered(hasConflict: true))
        XCTAssertEqual(session2.text, hiddenV1Draft)
        XCTAssertEqual(session2.conflict?.diskText, externalDiskText)

        // 7. After explicit recovery, choosing Use Disk Version DOES discard the now-owned v1 draft.
        let usedDiskAfterExplicitRecovery = await session2.useDiskVersion()
        XCTAssertTrue(usedDiskAfterExplicitRecovery)
        XCTAssertFalse(session2.hasRecoverableDraft)
        XCTAssertTrue(session2.isEditable)
        let discardedAfterOwnership = await relaunchedStore.loadDraft(for: loadedV1.id)
        XCTAssertNil(discardedAfterOwnership)
    }

    func testUseDiskVersionWhileStillBlockedKeepsPriorDraftGuardAfterLaterUnblock() async throws {
        let workspace = try makeScratchWorkspace(prefix: "UseDiskStillBlocked")
        let baseText = "# Notes\n\nBase.\n"
        let hiddenV1Draft = "# Notes\n\nHidden v1 draft.\n"
        let externalDiskText = "# Notes\n\nExternal v2.\n"

        _ = try writeUTF8(baseText, to: "notes.md", in: workspace.libraryURL)
        let loaded = try loadDocument(relativePath: "notes.md", in: workspace)

        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: loaded.id, baseRawData: Data(baseText.utf8), editedText: hiddenV1Draft, version: 1)
        )

        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftsURL.path)

        let relaunchedStore = EditorDraftStore(stateURL: workspace.stateURL)
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: relaunchedStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session.open(document: loaded, in: workspace.library)
        session.updateText("# Notes\n\nEdit while blocked.\n")

        _ = try writeUTF8(externalDiskText, to: "notes.md", in: workspace.libraryURL)
        _ = await session.handleExternalChange(for: loaded.id)
        XCTAssertTrue(session.hasActiveConflict)

        // Use Disk Version while Drafts/ is STILL chmod 000.
        let usedDisk = await session.useDiskVersion()
        XCTAssertTrue(usedDisk)
        XCTAssertFalse(session.hasActiveConflict)
        XCTAssertEqual(session.text, externalDiskText)

        // Now chmod 700 Drafts/: subsequent edits & flush must STILL refuse to overwrite hidden v1!
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsURL.path)
        session.updateText("# Notes\n\nPost-useDiskVersion edit.\n")
        let flushed = await session.flushDraft()
        XCTAssertFalse(flushed)

        let preserved = await relaunchedStore.loadDraft(for: loaded.id)
        XCTAssertEqual(preserved?.editedText, hiddenV1Draft)
        XCTAssertEqual(preserved?.version, 1)
    }

    // MARK: - 7. Objection 2: Undo-to-Clean & Save Routes Never Bypass Prior-Ownership Checks

    func testBlockedDraftsUndoToCleanAndSaveNeverDeleteHiddenPriorDraft() async throws {
        let workspace = try makeScratchWorkspace(prefix: "BlockedUndoAndSave")
        let baseText = "# Spec\n\nBase spec.\n"
        let hiddenV1Draft = "# Spec\n\nHidden v1 draft.\n"

        let fileURL = try writeUTF8(baseText, to: "spec.md", in: workspace.libraryURL)
        let loaded = try loadDocument(relativePath: "spec.md", in: workspace)

        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: loaded.id, baseRawData: Data(baseText.utf8), editedText: hiddenV1Draft, version: 1)
        )

        let draftsURL = workspace.draftStore.draftsDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftsURL.path)

        let relaunchedStore = EditorDraftStore(stateURL: workspace.stateURL)
        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: relaunchedStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        _ = await session.open(document: loaded, in: workspace.library)

        // First failed flush deterministically bumps lastAssignedDraftVersion while blocked.
        session.updateText("# Spec\n\nFirst edit while blocked.\n")
        let initialBlockedFlush = await session.flushDraft()
        XCTAssertFalse(initialBlockedFlush)

        // Trigger a second in-flight draft flush and immediately undo to clean before it settles.
        session.updateText("# Spec\n\nTemporary edit while blocked.\n")
        let flushTask = Task { @MainActor in
            await session.flushDraft()
        }
        await Task.yield()
        session.updateText(baseText)
        XCTAssertFalse(session.hasUnsavedChanges)

        // Unblock Drafts/ and let any queued draft work drain.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsURL.path)
        _ = await flushTask.value
        let drainedAfterUndo = await session.flushDraft()
        XCTAssertTrue(drainedAfterUndo)

        // Hidden prior v1 draft must STILL be untouched!
        let afterUndo = await relaunchedStore.loadDraft(for: loaded.id)
        XCTAssertEqual(afterUndo?.editedText, hiddenV1Draft)
        XCTAssertEqual(afterUndo?.version, 1)

        // Now edit and Save to disk: disk gets new content, hidden v1 draft stays intact and surfaces!
        let savedText = "# Spec\n\nNew saved content.\n"
        session.updateText(savedText)
        let saveOutcome = await session.save()
        guard case .saved = saveOutcome else {
            return XCTFail("Expected save to disk to succeed, got \(saveOutcome)")
        }
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), savedText)

        let afterSave = await relaunchedStore.loadDraft(for: loaded.id)
        XCTAssertEqual(afterSave?.editedText, hiddenV1Draft)
        XCTAssertEqual(afterSave?.version, 1)
        XCTAssertTrue(session.hasRecoverableDraft)
        XCTAssertEqual(session.draftRecovery?.canRecover, true)
        XCTAssertFalse(session.isEditable)

        // Explicit discard clears the surfaced prior draft and restores normal editing.
        let discarded = await session.discardDraft()
        XCTAssertEqual(discarded, .discarded)
        let afterDiscard = await relaunchedStore.loadDraft(for: loaded.id)
        XCTAssertNil(afterDiscard)
        XCTAssertTrue(session.isEditable)
    }

    // MARK: - 8. Ordinary Saves & Swaps Continue Working Normally

    func testCleanSwapWithOtherPersistedDraftAndOrdinarySaveKeepWorking() async throws {
        let workspace = try makeScratchWorkspace(prefix: "CleanSwapAndOrdinarySave")
        let originalA = "# Alpha\n\nOriginal A.\n"
        let originalB = "# Beta\n\nOriginal B.\n"
        let draftBText = "# Beta\n\nPersisted draft on B.\n"

        let urlA = try writeUTF8(originalA, to: "a.md", in: workspace.libraryURL)
        let urlB = try writeUTF8(originalB, to: "b.md", in: workspace.libraryURL)
        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "b.md")

        _ = try await workspace.draftStore.save(
            EditorDraft(documentID: docB, baseRawData: Data(originalB.utf8), editedText: draftBText, version: 1)
        )

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000
        )
        let loadedA = try loadDocument(relativePath: "a.md", in: workspace)
        _ = await session.open(document: loadedA, in: workspace.library)

        // Swap a.md <-> b.md while a.md is clean: B's draft moves to docA, docB becomes empty!
        let tmpSwap = workspace.libraryURL.appendingPathComponent(".swap-\(UUID().uuidString)", isDirectory: false)
        try FileManager.default.moveItem(at: urlA, to: tmpSwap)
        try FileManager.default.moveItem(at: urlB, to: urlA)
        try FileManager.default.moveItem(at: tmpSwap, to: urlB)

        let swappedOK = await session.handleExternalRenames([docA: docB, docB: docA])
        XCTAssertTrue(swappedOK)
        XCTAssertEqual(session.documentID, docB)
        XCTAssertFalse(session.hasRecoverableDraft)
        XCTAssertTrue(session.isEditable)

        // B's draft moved cleanly to docA, and ordinary editing/saving on docB works cleanly.
        let relocatedB = await workspace.draftStore.loadDraft(for: docA)
        XCTAssertEqual(relocatedB?.editedText, draftBText)
        let emptyDestB = await workspace.draftStore.loadDraft(for: docB)
        XCTAssertNil(emptyDestB)

        let updatedB = "# Alpha\n\nSaved cleanly after swap.\n"
        session.updateText(updatedB)
        let saved = await session.save()
        guard case .saved = saved else {
            return XCTFail("Expected ordinary save after clean swap to succeed, got \(saved)")
        }
        _ = await session.flushDraft()
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), updatedB)
        let cleanedDraftB = await workspace.draftStore.loadDraft(for: docB)
        XCTAssertNil(cleanedDraftB)
        let remainingDraftA = await workspace.draftStore.loadDraft(for: docA)
        XCTAssertEqual(remainingDraftA?.editedText, draftBText)
    }

    // MARK: - 9. Rename Collision Copy, Owned Source Cleanup & Error Clearing

    func testRenameCollisionWarnsMemoryOnlyAndCleansUpOwnedSourceDraftAfterSave() async throws {
        let workspace = try makeScratchWorkspace(prefix: "RenameCollisionCopyAndCleanup")
        let originalA = "# Alpha\n\nOriginal A.\n"
        let originalB = "# Beta\n\nOriginal B.\n"
        let draftBText = "# Beta\n\nEarlier destination draft B.\n"

        let urlA = try writeUTF8(originalA, to: "a.md", in: workspace.libraryURL)
        let urlB = workspace.libraryURL.appendingPathComponent("b.md", isDirectory: false)
        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "b.md")

        _ = try await workspace.draftStore.save(
            EditorDraft(
                documentID: docB,
                baseRawData: Data(originalB.utf8),
                editedText: draftBText,
                version: 1
            )
        )

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let loadedA = try loadDocument(relativePath: "a.md", in: workspace)
        _ = await session.open(document: loadedA, in: workspace.library)

        let editedA = "# Alpha\n\nPre-rename edit on A.\n"
        session.updateText(editedA)

        try FileManager.default.moveItem(at: urlA, to: urlB)
        let renamedOK = await session.handleExternalRenames([docA: docB])
        XCTAssertFalse(renamedOK)
        XCTAssertEqual(session.documentID, docB)

        // Banner/error copy must explicitly warn that autosave is paused and further edits stay in memory only.
        let renameWarning = try XCTUnwrap(session.lastDraftPersistenceError)
        XCTAssertEqual(session.statusMessage, renameWarning)
        XCTAssertTrue(renameWarning.localizedCaseInsensitiveContains("only in this window"))
        XCTAssertTrue(renameWarning.localizedCaseInsensitiveContains("Draft saving paused"))
        XCTAssertTrue(renameWarning.contains("Save or copy them before closing."))
        XCTAssertFalse(renameWarning.localizedCaseInsensitiveContains("kept safely"))

        // Before saving, both pre-rename draft A and destination draft B stay intact on disk.
        let preservedA = await workspace.draftStore.loadDraft(for: docA)
        let preservedB = await workspace.draftStore.loadDraft(for: docB)
        XCTAssertEqual(preservedA?.editedText, editedA)
        XCTAssertEqual(preservedB?.editedText, draftBText)

        // Further edits fail closed on flush with truthful memory-only warning (never suggesting reopen).
        let furtherEditedA = "# Alpha\n\nMemory-only edit after collision.\n"
        session.updateText(furtherEditedA)
        let blockedFlush = await session.flushDraft()
        XCTAssertFalse(blockedFlush)
        let flushWarning = try XCTUnwrap(session.lastDraftPersistenceError)
        XCTAssertTrue(flushWarning.localizedCaseInsensitiveContains("only in this window"))
        XCTAssertFalse(flushWarning.localizedCaseInsensitiveContains("reopen"))

        // Saving commits furtherEditedA to b.md, protects docB's earlier draft, surfaces docB for recovery,
        // clears lastDraftPersistenceError, and cleans up the superseded owned source draft at docA.
        guard case .saved = await session.save() else {
            return XCTFail("Expected save to commit furtherEditedA to b.md")
        }
        _ = await session.flushDraft()

        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), furtherEditedA)
        XCTAssertNil(session.lastDraftPersistenceError)
        XCTAssertTrue(session.hasRecoverableDraft)
        XCTAssertFalse(session.isEditable)

        let destinationStillIntact = await workspace.draftStore.loadDraft(for: docB)
        XCTAssertEqual(destinationStillIntact?.editedText, draftBText)
        let supersededSourceDraft = await workspace.draftStore.loadDraft(for: docA)
        XCTAssertNil(supersededSourceDraft)

        // Discarding docB's draft and reopening b.md must not resurrect docA's already-saved draft.
        let discardedB = await session.discardDraft()
        XCTAssertEqual(discardedB, .discarded)
        let closed = await session.close()
        XCTAssertTrue(closed)

        let reopenedSession = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let loadedB = try loadDocument(relativePath: "b.md", in: workspace)
        let reopenResult = await reopenedSession.open(document: loadedB, in: workspace.library)
        guard case .opened(_, _, let hasRecoverableOnReopen) = reopenResult else {
            return XCTFail("Expected clean reopen of b.md, got \(reopenResult)")
        }
        XCTAssertFalse(hasRecoverableOnReopen)
        XCTAssertFalse(reopenedSession.hasRecoverableDraft)
        XCTAssertTrue(reopenedSession.isEditable)
    }

    func testPriorDraftGuardClearsStaleErrorWhenSlotBecomesEmptyOnSave() async throws {
        let workspace = try makeScratchWorkspace(prefix: "ClearStaleGuardError")
        let originalA = "# Alpha\n\nBase A.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: workspace.libraryURL)
        let urlB = workspace.libraryURL.appendingPathComponent("b.md", isDirectory: false)
        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "b.md")

        _ = try await workspace.draftStore.save(
            EditorDraft(
                documentID: docB,
                baseRawData: Data("# Beta\n".utf8),
                editedText: "# Beta\nTemp draft.\n",
                version: 1
            )
        )

        let session = MarkdownEditorSession(
            stateURL: workspace.stateURL,
            draftStore: workspace.draftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        let loadedA = try loadDocument(relativePath: "a.md", in: workspace)
        _ = await session.open(document: loadedA, in: workspace.library)
        session.updateText("# Alpha\n\nLive edit.\n")

        try FileManager.default.moveItem(at: urlA, to: urlB)
        let renamedOK = await session.handleExternalRenames([docA: docB])
        XCTAssertFalse(renamedOK)
        XCTAssertNotNil(session.lastDraftPersistenceError)

        // Suppose the colliding destination draft is removed before the user commits to disk.
        _ = try await workspace.draftStore.discard(for: docB, upToVersion: nil)
        guard case .saved = await session.save() else {
            return XCTFail("Expected save to succeed")
        }
        _ = await session.flushDraft()

        XCTAssertFalse(session.hasRecoverableDraft)
        XCTAssertTrue(session.isEditable)
        XCTAssertNil(session.lastDraftPersistenceError)
        XCTAssertNil(session.statusMessage)
    }

    // MARK: - 10. AppEditorController TrackedTask & flushPendingDraft Settling

    func testFlushPendingDraftSettlesInFlightOpenAndDraftActionsAndPreservesSaveRenameOrder() async throws {
        let workspace = try makeScratchWorkspace(prefix: "ControllerTrackedTasks")
        let baseText = "# Tracked\n\nInitial.\n"
        let externalV2 = "# Tracked\n\nExternal v2.\n"
        let urlA = try writeUTF8(baseText, to: "tracked.md", in: workspace.libraryURL)
        let docA = DocumentID(libraryID: workspace.library.id, relativePath: "tracked.md")
        let docB = DocumentID(libraryID: workspace.library.id, relativePath: "tracked-renamed.md")
        let urlB = workspace.libraryURL.appendingPathComponent("tracked-renamed.md", isDirectory: false)

        let store = try makeStore(workspace: workspace)
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        let snap1 = try await scanSnapshot(for: workspace.library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)
        await openAndLoad(docA, in: store)

        // 1. Trigger beginEditing() (spawns openTask) and immediately settle via flushPendingDraft().
        editor.beginEditing()
        let flushedAfterOpen = await editor.flushPendingDraft()
        XCTAssertTrue(flushedAfterOpen)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.relativePath, "tracked.md")

        // 2. Enter conflict, trigger paneActions.onUseDiskVersion() (spawns draftActionTask),
        //    and immediately await flushPendingDraft() so draftActionTask settles before returning.
        editor.text = "# Tracked\n\nLocal conflict edit.\n"
        _ = try writeUTF8(externalV2, to: "tracked.md", in: workspace.libraryURL)
        let v2Rev = DocumentRevisionHasher.sha256Hex(data: Data(externalV2.utf8))
        let conflictOutcome = await editor.session.handleExternalChange(for: docA, currentRevision: v2Rev)
        XCTAssertEqual(conflictOutcome, .conflictDetected(diskRevision: v2Rev))
        XCTAssertTrue(editor.session.hasActiveConflict)

        try XCTUnwrap(editor.paneActions.onUseDiskVersion)()
        let flushedAfterDraftAction = await editor.flushPendingDraft()
        XCTAssertTrue(flushedAfterDraftAction)
        XCTAssertFalse(editor.session.hasActiveConflict)
        XCTAssertEqual(editor.text, externalV2)
        XCTAssertEqual(editor.session.saveState, .clean)
        XCTAssertFalse(editor.needsDraftFlush)

        // 3. Trigger save() and settle immediately via flushPendingDraft().
        let savedV3 = "# Tracked\n\nSaved before rename.\n"
        editor.text = savedV3
        editor.save()
        let flushedAfterSave = await editor.flushPendingDraft()
        XCTAssertTrue(flushedAfterSave)
        XCTAssertEqual(try String(contentsOf: urlA, encoding: .utf8), savedV3)
        XCTAssertFalse(editor.session.hasUnsavedChanges)
        XCTAssertFalse(editor.needsDraftFlush)

        // 4. Edit again, move file on disk, launch reconcileExternalRenames, and settle via flushPendingDraft().
        let unsavedV4 = "# Tracked\n\nUnsaved edit across rename.\n"
        editor.text = unsavedV4
        try FileManager.default.moveItem(at: urlA, to: urlB)
        // Run through registration synchronously. The queued reconciliation cannot
        // start on MainActor until flushPendingDraft reaches its first suspension.
        let renameTask = Task.immediate {
            await editor.reconcileExternalRenames([docA: docB], forLibraryID: workspace.library.id)
        }
        let flushedAfterRename = await editor.flushPendingDraft()
        XCTAssertTrue(flushedAfterRename)
        XCTAssertEqual(editor.session.documentID, docB)
        XCTAssertEqual(editor.text, unsavedV4)
        let relocatedDraft = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(relocatedDraft?.editedText, unsavedV4)
        XCTAssertFalse(editor.needsDraftFlush)
        let renamed = await renameTask.value
        XCTAssertTrue(renamed)
    }
}
