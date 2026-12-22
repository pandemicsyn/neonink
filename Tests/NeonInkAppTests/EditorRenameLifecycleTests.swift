import Foundation
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import XCTest

@MainActor
final class EditorRenameLifecycleTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkEditorRenameLifecycle") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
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

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord],
        currentDocument: DocumentID? = nil
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        try persistence.save(
            AppStateSnapshot(
                libraries: libraries,
                selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                currentDocument: currentDocument,
                appearance: .default,
                libraryBaselines: [:]
            )
        )
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        return (store, persistence, reviewStore)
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

    // MARK: - 1. Active Dirty Editor Rename With Pre-Existing Stale Draft

    func testActiveDirtyEditorRenameWithStaleDraftOnDiskRelocatesLatestOnceWithoutTouchingFile() async throws {
        let workspace = try makeTempDirectory(prefix: "ActiveDirtyRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalText = "# Rollout Plan\n\nOriginal disk text.\n"
        let urlA = try writeUTF8(originalText, to: "a.md", in: libRoot)
        let urlB = libRoot.appendingPathComponent("b.md", isDirectory: false)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(opened)

        // Flush an older v1 draft to disk, then make newer unsaved v2 edits kept in memory.
        let staleV1 = "# Rollout Plan\n\nStale draft v1.\n"
        let latestV2 = "# Rollout Plan\n\nLatest unsaved edits v2.\n"
        editor.text = staleV1
        let flushedV1 = await editor.session.flushDraft()
        XCTAssertTrue(flushedV1)
        editor.text = latestV2

        // Externally rename a.md -> b.md and reconcile through real scanner + AppStore.
        try FileManager.default.moveItem(at: urlA, to: urlB)
        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec.renamed, [docA: docB])

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, docB)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.relativePath, "b.md")
        XCTAssertEqual(editor.text, latestV2)
        XCTAssertNil(editor.paneState?.conflict)

        // Exactly one batch relocation occurred: latest v2 is at docB and no stale draft remains at docA.
        let draftAtA = await store.editorDraftStore.loadDraft(for: docA)
        let draftAtB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertNil(draftAtA)
        XCTAssertEqual(draftAtB?.editedText, latestV2)

        // Disk file bytes must stay untouched.
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalText)
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlA.path))

        // Close and reopen docB -> recovers latest v2 with no stale/mixed draft.
        editor.documentWillChange()
        let flushedClose = await editor.flushPendingDraft()
        XCTAssertTrue(flushedClose)

        await openAndLoad(docB, in: store)
        let indicated = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicated)

        editor.beginEditing()
        let reopened = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopened)
        editor.paneActions.onRecoverDraft?()
        let recovered = await waitUntil {
            editor.text == latestV2 && editor.paneState?.draftRecovery == nil
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalText)
    }

    // MARK: - 2. Active Dirty Editor Swap With Another Persisted Draft (A <-> B)

    func testActiveDirtyEditorSwapWithAnotherPersistedDraftPreservesBothWithoutMixingOrFileWrites() async throws {
        let workspace = try makeTempDirectory(prefix: "ActiveDirtySwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalA = "# Alpha\n\nOriginal alpha file.\n"
        let originalB = "# Beta\n\nOriginal beta file.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: libRoot)
        let urlB = try writeUTF8(originalB, to: "b.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        // Seed a persisted recoverable draft on docB.
        let draftBText = "# Beta\n\nUnsaved beta draft.\n"
        let bIdentity = LibraryFileSystem.fileIdentity(of: urlB)
        _ = try await store.editorDraftStore.save(
            EditorDraft(
                documentID: docB,
                baseRawData: Data(originalB.utf8),
                editedText: draftBText,
                version: 1,
                baseFilesystemIdentity: bIdentity
            )
        )

        // Open docA in editor, flush stale v1, then hold newer unsaved v2 in memory.
        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(openedA)

        editor.text = "# Alpha\n\nStale alpha v1.\n"
        let flushedV1 = await editor.session.flushDraft()
        XCTAssertTrue(flushedV1)

        let latestAlphaV2 = "# Alpha\n\nLatest unsaved alpha v2.\n"
        editor.text = latestAlphaV2

        // Swap a.md <-> b.md on disk preserving inodes.
        let tmpSwap = libRoot.appendingPathComponent(".tmp-swap-\(UUID().uuidString)", isDirectory: false)
        try FileManager.default.moveItem(at: urlA, to: tmpSwap)
        try FileManager.default.moveItem(at: urlB, to: urlA)
        try FileManager.default.moveItem(at: tmpSwap, to: urlB)

        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec.renamed, [docA: docB, docB: docA])

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, docB)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.relativePath, "b.md")
        XCTAssertEqual(editor.text, latestAlphaV2)
        XCTAssertNil(editor.paneState?.conflict)

        // Both drafts swapped cleanly with latest unsaved edits intact.
        let draftAtA = await store.editorDraftStore.loadDraft(for: docA)
        let draftAtB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(draftAtA?.editedText, draftBText)
        XCTAssertEqual(draftAtB?.editedText, latestAlphaV2)

        // Disk files remain strictly untouched (a.md now has originalB, b.md now has originalA).
        XCTAssertEqual(try String(contentsOf: urlA, encoding: .utf8), originalB)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalA)

        // Navigate away and reopen both documents to confirm zero stale or mixed drafts.
        editor.documentWillChange()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)

        await openAndLoad(docA, in: store)
        let indicatedA = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicatedA)
        editor.beginEditing()
        let reopenedA = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopenedA)
        editor.paneActions.onRecoverDraft?()
        let recoveredA = await waitUntil {
            editor.text == draftBText && editor.paneState?.draftRecovery == nil
        }
        XCTAssertTrue(recoveredA)

        editor.documentWillChange()
        let flushedA = await editor.flushPendingDraft()
        XCTAssertTrue(flushedA)

        await openAndLoad(docB, in: store)
        let indicatedB = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicatedB)
        editor.beginEditing()
        let reopenedB = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopenedB)
        editor.paneActions.onRecoverDraft?()
        let recoveredB = await waitUntil {
            editor.text == latestAlphaV2 && editor.paneState?.draftRecovery == nil
        }
        XCTAssertTrue(recoveredB)

        XCTAssertEqual(try String(contentsOf: urlA, encoding: .utf8), originalB)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalA)
    }

    func testActiveDirtyEditorSwapBeforeFirstDebounceFlushPreservesBothDrafts() async throws {
        let workspace = try makeTempDirectory(prefix: "ActiveDirtySwapNoDiskDraftYet")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalA = "# Alpha\n\nOriginal A.\n"
        let originalB = "# Beta\n\nOriginal B.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: libRoot)
        let urlB = try writeUTF8(originalB, to: "b.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, persistence, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // Long debounce guarantees docA has no draft file on disk yet when the swap reconciles.
        let slowDebounceSession = MarkdownEditorSession(
            stateURL: persistence.fileURL,
            draftStore: store.editorDraftStore,
            draftDebounceNanoseconds: 10_000_000_000
        )
        store.sourceEditor = AppEditorController(store: store, session: slowDebounceSession)
        let editor = store.sourceEditor

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        let draftBText = "# Beta\n\nPersisted draft on B.\n"
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: docB, baseRawData: Data(originalB.utf8), editedText: draftBText, version: 1)
        )

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(openedA)

        let unsavedA = "# Alpha\n\nUnsaved edits only in memory so far.\n"
        editor.text = unsavedA
        let preSwapDraftA = await store.editorDraftStore.loadDraft(for: docA)
        XCTAssertNil(preSwapDraftA)

        // Swap a.md <-> b.md on disk preserving inodes.
        let tmpSwap = libRoot.appendingPathComponent(".tmp-swap-\(UUID().uuidString)", isDirectory: false)
        try FileManager.default.moveItem(at: urlA, to: tmpSwap)
        try FileManager.default.moveItem(at: urlB, to: urlA)
        try FileManager.default.moveItem(at: tmpSwap, to: urlB)

        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec.renamed, [docA: docB, docB: docA])

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(editor.paneState?.relativePath, "b.md")
        XCTAssertEqual(editor.text, unsavedA)

        let postSwapDraftA = await store.editorDraftStore.loadDraft(for: docA)
        let postSwapDraftB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(postSwapDraftA?.editedText, draftBText)
        XCTAssertEqual(postSwapDraftB?.editedText, unsavedA)
        XCTAssertEqual(try String(contentsOf: urlA, encoding: .utf8), originalB)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalA)
    }

    // MARK: - 3. Rename + New File Reusing Old Path (A -> B plus Fresh A)

    func testActiveDirtyEditorRenameWithFreshFileReusingOldPathLeavesNoStaleDraftOnFreshFile() async throws {
        let workspace = try makeTempDirectory(prefix: "ActiveDirtyRenameFreshA")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalA = "# Alpha\n\nOriginal alpha content.\n"
        let freshAText = "# Fresh Alpha\n\nBrand new document reusing path a.md.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: libRoot)
        let urlB = libRoot.appendingPathComponent("b.md", isDirectory: false)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(openedA)

        // Flush stale v1, then hold newer v2 in memory.
        editor.text = "# Alpha\n\nStale v1.\n"
        let flushedV1 = await editor.session.flushDraft()
        XCTAssertTrue(flushedV1)

        let latestV2 = "# Alpha\n\nLatest unsaved edits v2.\n"
        editor.text = latestV2

        // Move a.md -> b.md AND create a brand new unrelated file at a.md.
        try FileManager.default.moveItem(at: urlA, to: urlB)
        _ = try writeUTF8(freshAText, to: "a.md", in: libRoot)

        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec.renamed, [docA: docB])
        XCTAssertTrue(rec.added.contains(docA))

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, docB)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.relativePath, "b.md")
        XCTAssertEqual(editor.text, latestV2)

        let draftAtA = await store.editorDraftStore.loadDraft(for: docA)
        let draftAtB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertNil(draftAtA)
        XCTAssertEqual(draftAtB?.editedText, latestV2)

        // Verify disk files untouched.
        XCTAssertEqual(try String(contentsOf: urlA, encoding: .utf8), freshAText)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalA)

        // Switch to fresh a.md -> must have NO stale/mixed recoverable draft.
        await openAndLoad(docA, in: store)
        let flushedSwitch = await editor.flushPendingDraft()
        XCTAssertTrue(flushedSwitch)
        XCTAssertFalse(editor.hasRecoverableDraft)

        editor.beginEditing()
        let openedFreshA = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(openedFreshA)
        XCTAssertEqual(editor.text, freshAText)
        XCTAssertNil(editor.paneState?.draftRecovery)

        // Switch back to b.md -> recovers latestV2 cleanly.
        await openAndLoad(docB, in: store)
        let indicatedB = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicatedB)

        editor.beginEditing()
        let reopenedB = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopenedB)
        editor.paneActions.onRecoverDraft?()
        let recoveredB = await waitUntil {
            editor.text == latestV2 && editor.paneState?.draftRecovery == nil
        }
        XCTAssertTrue(recoveredB)

        XCTAssertEqual(try String(contentsOf: urlA, encoding: .utf8), freshAText)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalA)
    }

    // MARK: - 4. Passive Non-Editor Moves Without Decoding Unrelated Drafts + Failure Handling

    func testPassiveNonEditorRenameRelocatesDraftsOnceWithoutDecodingUnrelatedDrafts() async throws {
        let workspace = try makeTempDirectory(prefix: "PassiveRenameNoScanAll")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let keep1Text = "# Keep 1\n"
        let keep2Text = "# Keep 2\n"
        let keep3Text = "# Keep 3\n"
        let moveText = "# Move Me\n"
        let plainText = "# Plain\n"

        _ = try writeUTF8(keep1Text, to: "keep1.md", in: libRoot)
        _ = try writeUTF8(keep2Text, to: "keep2.md", in: libRoot)
        _ = try writeUTF8(keep3Text, to: "keep3.md", in: libRoot)
        let moveURL = try writeUTF8(moveText, to: "move.md", in: libRoot)
        let plainURL = try writeUTF8(plainText, to: "plain.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let keep1ID = DocumentID(libraryID: library.id, relativePath: "keep1.md")
        let keep2ID = DocumentID(libraryID: library.id, relativePath: "keep2.md")
        let keep3ID = DocumentID(libraryID: library.id, relativePath: "keep3.md")
        let moveID = DocumentID(libraryID: library.id, relativePath: "move.md")
        let movedID = DocumentID(libraryID: library.id, relativePath: "moved.md")
        let plainRenamedURL = libRoot.appendingPathComponent("plain-renamed.md", isDirectory: false)
        let movedURL = libRoot.appendingPathComponent("moved.md", isDirectory: false)

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        for (docID, baseText, draftText) in [
            (keep1ID, keep1Text, "# Keep 1\nDraft 1.\n"),
            (keep2ID, keep2Text, "# Keep 2\nDraft 2.\n"),
            (keep3ID, keep3Text, "# Keep 3\nDraft 3.\n"),
            (moveID, moveText, "# Move Me\nDraft Move.\n")
        ] {
            _ = try await store.editorDraftStore.save(
                EditorDraft(documentID: docID, baseRawData: Data(baseText.utf8), editedText: draftText, version: 1)
            )
        }

        // Rename an undrafted file -> must NOT read or decode any of the 4 unrelated drafts.
        await store.editorDraftStore.resetStorageMetricsForTesting()
        try FileManager.default.moveItem(at: plainURL, to: plainRenamedURL)
        let snap2 = try await scanSnapshot(for: library)
        let rec2 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec2, isInitialBaseline: false)

        let metricsAfterUndraftedRename = await store.editorDraftStore.storageMetrics
        XCTAssertEqual(metricsAfterUndraftedRename.draftFileReads, 0)
        XCTAssertEqual(metricsAfterUndraftedRename.draftJSONDecodes, 0)

        // Rename one drafted file -> must read/decode ONLY the renamed source draft, not keep1..keep3.
        await store.editorDraftStore.resetStorageMetricsForTesting()
        try FileManager.default.moveItem(at: moveURL, to: movedURL)
        let snap3 = try await scanSnapshot(for: library)
        let rec3 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        await store.applySuccessfulSnapshot(snap3, reconciliation: rec3, isInitialBaseline: false)

        let metricsAfterDraftedRename = await store.editorDraftStore.storageMetrics
        XCTAssertEqual(metricsAfterDraftedRename.draftFileReads, 1)
        XCTAssertEqual(metricsAfterDraftedRename.draftJSONDecodes, 1)

        let oldMoveDraft = await store.editorDraftStore.loadDraft(for: moveID)
        let relocatedMoveDraft = await store.editorDraftStore.loadDraft(for: movedID)
        XCTAssertNil(oldMoveDraft)
        XCTAssertEqual(relocatedMoveDraft?.editedText, "# Move Me\nDraft Move.\n")
        XCTAssertEqual(try String(contentsOf: movedURL, encoding: .utf8), moveText)

        // Guarded failure handling: place a corrupt draft at destination slot, then rename moved.md -> broken.md.
        let brokenID = DocumentID(libraryID: library.id, relativePath: "broken.md")
        let brokenURL = libRoot.appendingPathComponent("broken.md", isDirectory: false)
        let corruptDraftURL = store.editorDraftStore.draftFileURL(for: brokenID)
        try Data("{corrupt json".utf8).write(to: corruptDraftURL, options: .atomic)

        try FileManager.default.moveItem(at: movedURL, to: brokenURL)
        let snap4 = try await scanSnapshot(for: library)
        let rec4 = LibraryReconciler.reconcile(previous: snap3, current: snap4)
        await store.applySuccessfulSnapshot(snap4, reconciliation: rec4, isInitialBaseline: false)

        XCTAssertEqual(store.statusBanner?.kind, .warning)
        let preservedSourceDraft = await store.editorDraftStore.loadDraft(for: movedID)
        XCTAssertEqual(preservedSourceDraft?.editedText, "# Move Me\nDraft Move.\n")
    }

    // MARK: - 5. Normal Navigation Never Interpreted as Filesystem Rename

    func testNormalNavigationIsNeverInterpretedAsFilesystemRename() async throws {
        let workspace = try makeTempDirectory(prefix: "NormalNavNotRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalA = "# Alpha\n\nOriginal A.\n"
        let originalB = "# Beta\n\nOriginal B.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: libRoot)
        let urlB = try writeUTF8(originalB, to: "b.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(openedA)

        let unsavedA = "# Alpha\n\nUnsaved edits for A.\n"
        editor.text = unsavedA

        // Case A: Standard navigation followed immediately by libraryDidChange must not rename docA -> docB.
        store.openDocument(docB, recordHistory: true, userInitiated: true)
        editor.libraryDidChange(library.id)
        await flushDocumentWork(store)
        let flushedNav = await editor.flushPendingDraft()
        XCTAssertTrue(flushedNav)

        let draftAAfterNav = await store.editorDraftStore.loadDraft(for: docA)
        let draftBAfterNav = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(draftAAfterNav?.editedText, unsavedA)
        XCTAssertNil(draftBAfterNav)

        // Case B: Even if currentDocumentID changes without documentWillChange while both files exist on disk,
        // libraryDidChange must verify the filesystem and refuse to treat selection change as a rename.
        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let reopenedA = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopenedA)
        editor.paneActions.onRecoverDraft?()
        let recoveredA = await waitUntil { editor.text == unsavedA && editor.paneState?.draftRecovery == nil }
        XCTAssertTrue(recoveredA)

        let unsavedA2 = "# Alpha\n\nSecond unsaved edit for A.\n"
        editor.text = unsavedA2

        store.currentDocumentID = docB
        editor.libraryDidChange(library.id)

        let closedWithoutRename = await waitUntil { !editor.isEditing }
        XCTAssertTrue(closedWithoutRename)
        let flushedDirect = await editor.flushPendingDraft()
        XCTAssertTrue(flushedDirect)

        let finalDraftA = await store.editorDraftStore.loadDraft(for: docA)
        let finalDraftB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(finalDraftA?.editedText, unsavedA2)
        XCTAssertNil(finalDraftB)
        XCTAssertEqual(try String(contentsOf: urlA, encoding: .utf8), originalA)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalB)
    }

    // MARK: - 6. Failed-Flush Unpersisted Buffer & Removal Guard Across Rename

    func testFailedFlushUnpersistedBufferSurvivesExternalRenameAndRemovalGuard() async throws {
        let workspace = try makeTempDirectory(prefix: "FailedFlushRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalA = "# Alpha\n\nOriginal A.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: libRoot)
        let urlB = libRoot.appendingPathComponent("b.md", isDirectory: false)
        _ = try writeUTF8("# Gamma\n\nOriginal C.\n", to: "c.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let docC = DocumentID(libraryID: library.id, relativePath: "c.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing }
        XCTAssertTrue(openedA)

        let criticalText = "# Alpha\n\nCritical edits held only in memory.\n"
        editor.text = criticalText

        // Block Drafts directory so navigating away retains the unpersisted buffer in memory.
        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsDirURL)

        await openAndLoad(docC, in: store)
        let retained = await waitUntil { editor.hasUnpersistedBuffer }
        XCTAssertTrue(retained)
        XCTAssertEqual(editor.unpersistedBufferDocumentID, docA)
        XCTAssertEqual(store.libraryRemovalBlocker(for: library.id), .unpersistedClosedBuffer(docA))

        // Rename a.md -> b.md externally while Drafts is still blocked.
        try FileManager.default.moveItem(at: urlA, to: urlB)
        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec, isInitialBaseline: false)

        // Unpersisted buffer tracking & removal blocker must follow docA -> docB without dropping edits.
        XCTAssertTrue(editor.hasUnpersistedBuffer)
        XCTAssertEqual(editor.unpersistedBufferDocumentID, docB)
        XCTAssertEqual(store.libraryRemovalBlocker(for: library.id), .unpersistedClosedBuffer(docB))

        // Recovering the unpersisted buffer opens docB with exact edits intact.
        XCTAssertTrue(editor.recoverUnpersistedBuffer())
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, docB)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, criticalText)

        // Removing the Drafts blocker allows clean draft persistence at docB only.
        try FileManager.default.removeItem(at: draftsDirURL)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        let persistedA = await store.editorDraftStore.loadDraft(for: docA)
        let persistedB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertNil(persistedA)
        XCTAssertEqual(persistedB?.editedText, criticalText)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalA)
    }

    // MARK: - 7. Serialization With In-Flight Save Without Deadlock

    func testActiveRenameSerializesWithInFlightSaveWithoutDeadlockOrLostEdits() async throws {
        let workspace = try makeTempDirectory(prefix: "RenameDuringSave")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalA = "# Alpha\n\nBefore save.\n"
        let urlA = try writeUTF8(originalA, to: "a.md", in: libRoot)
        let urlB = libRoot.appendingPathComponent("b.md", isDirectory: false)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, persistence, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let (enteredStream, enteredContinuation) = AsyncStream.makeStream(of: Void.self)
        let releaseSave = DispatchSemaphore(value: 0)
        defer { releaseSave.signal() }

        let gatedSession = MarkdownEditorSession(
            stateURL: persistence.fileURL,
            draftStore: store.editorDraftStore,
            draftDebounceNanoseconds: 10_000_000,
            saveAction: { library, path, expectedRevision, data, stateURL, reauthorize in
                enteredContinuation.yield()
                _ = releaseSave.wait(timeout: .now() + 5)
                return try HumanMarkdownSaveService.save(
                    library: library,
                    path: path,
                    expectedRevision: expectedRevision,
                    data: data,
                    stateURL: stateURL,
                    reauthorize: reauthorize
                )
            }
        )
        store.sourceEditor = AppEditorController(store: store, session: gatedSession)
        let editor = store.sourceEditor

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        let editedText = "# Alpha\n\nEdited while save races external rename.\n"
        editor.text = editedText
        editor.save()

        var iterator = enteredStream.makeAsyncIterator()
        _ = await iterator.next()

        // Rename a.md -> b.md on disk and start snapshot reconciliation while save is in flight.
        try FileManager.default.moveItem(at: urlA, to: urlB)
        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)

        let reconcileTask = Task { @MainActor in
            await store.applySuccessfulSnapshot(snap2, reconciliation: rec, isInitialBaseline: false)
        }

        // Allow reconciliation to reach the in-flight save serialization point before releasing.
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.libraryRemovalBlocker(for: library.id), .saveInFlight(docA))

        // Release the blocked save; reconciliation must finish without deadlock or stranded .saving state.
        releaseSave.signal()
        await reconcileTask.value
        await flushDocumentWork(store)

        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.relativePath, "b.md")
        XCTAssertEqual(editor.text, editedText)
        XCTAssertFalse(editor.paneState?.saveState.isSaving ?? true)

        let draftAtA = await store.editorDraftStore.loadDraft(for: docA)
        let draftAtB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertNil(draftAtA)
        XCTAssertEqual(draftAtB?.editedText, editedText)
        XCTAssertEqual(try String(contentsOf: urlB, encoding: .utf8), originalA)
    }
}
