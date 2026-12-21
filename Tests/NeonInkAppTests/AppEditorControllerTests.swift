import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class AppEditorControllerTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkAppEditorTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeData(_ data: Data, to relativePath: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    @discardableResult
    private func writeUTF8(_ text: String, to relativePath: String, in root: URL) throws -> URL {
        try writeData(Data(text.utf8), to: relativePath, in: root)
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
        if condition() {
            return true
        }
        await Task.yield()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    private func openAndLoad(_ docID: DocumentID, in store: AppStore) async {
        store.openDocument(docID, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        store.sourceEditor.documentDidLoad()
    }

    // MARK: - Eligibility & Safety Gating

    func testCanBeginEditingGatesHTMLTruncatedInvalidOfflineAndExcludedDocuments() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorGating")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Editable Note\n\nBody text.\n", to: "note.md", in: libraryRoot)
        _ = try writeUTF8("<!doctype html><html><body><p>Report</p></body></html>", to: "report.html", in: libraryRoot)
        _ = try writeData(Data([0xFF, 0xFE, 0x00, 0x80]), to: "invalid.md", in: libraryRoot)
        _ = try writeData(
            Data(repeating: 0x61, count: DocumentLoader.defaultMaxRenderBytes + 128),
            to: "huge.md",
            in: libraryRoot
        )
        _ = try writeUTF8("# Excluded\n", to: "private/secret.md", in: libraryRoot)

        let library = LibraryRecord(
            displayName: "Notes",
            rootPath: libraryRoot.path,
            exclusions: ["private"]
        )
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let editor = store.sourceEditor

        // No document selected.
        XCTAssertFalse(editor.canBeginEditing)
        XCTAssertFalse(editor.isEditing)
        XCTAssertNil(editor.paneState)

        // Valid Markdown document -> eligible.
        let noteID = DocumentID(libraryID: library.id, relativePath: "note.md")
        await openAndLoad(noteID, in: store)
        XCTAssertTrue(editor.canBeginEditing)

        // Standalone HTML report -> never editable.
        let htmlID = DocumentID(libraryID: library.id, relativePath: "report.html")
        editor.documentWillChange()
        await openAndLoad(htmlID, in: store)
        XCTAssertFalse(editor.canBeginEditing)
        editor.beginEditing()
        XCTAssertFalse(editor.isEditing)
        XCTAssertNil(editor.paneState)

        // Invalid UTF-8 Markdown -> never editable.
        let invalidID = DocumentID(libraryID: library.id, relativePath: "invalid.md")
        editor.documentWillChange()
        await openAndLoad(invalidID, in: store)
        XCTAssertFalse(editor.canBeginEditing)
        editor.beginEditing()
        XCTAssertFalse(editor.isEditing)

        // Oversized / truncated Markdown -> never editable.
        let hugeID = DocumentID(libraryID: library.id, relativePath: "huge.md")
        editor.documentWillChange()
        await openAndLoad(hugeID, in: store)
        XCTAssertFalse(editor.canBeginEditing)
        editor.beginEditing()
        XCTAssertFalse(editor.isEditing)

        // Excluded Markdown path -> never editable.
        let excludedID = DocumentID(libraryID: library.id, relativePath: "private/secret.md")
        editor.documentWillChange()
        await openAndLoad(excludedID, in: store)
        XCTAssertFalse(editor.canBeginEditing)

        // Offline library -> never editable.
        editor.documentWillChange()
        await openAndLoad(noteID, in: store)
        XCTAssertTrue(editor.canBeginEditing)
        store.offlineLibraryIDs.insert(library.id)
        editor.libraryDidChange(library.id)
        XCTAssertFalse(editor.canBeginEditing)
    }

    // MARK: - Exact Bytes, Human Save, Reload Preservation & No Implicit Agent Submission

    func testOpenCloseWithoutEditsPreservesExactBytesAndCreatesNoDraft() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorZeroTouch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        // UTF-8 BOM + CRLF + no trailing newline.
        var exactBytes = Data([0xEF, 0xBB, 0xBF])
        exactBytes.append(Data("# Plan\r\n\r\nUntouched paragraph".utf8))
        let fileURL = try writeData(exactBytes, to: "plan.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing && editor.paneState != nil }
        XCTAssertTrue(opened)
        XCTAssertEqual(editor.text, "# Plan\n\nUntouched paragraph")
        XCTAssertEqual(editor.paneState?.lineEndingDisplayLabel, "BOM · CRLF")

        editor.returnToReader()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        XCTAssertFalse(editor.isEditing)

        XCTAssertEqual(try Data(contentsOf: fileURL), exactBytes)
        let savedDraft = await store.editorDraftStore.loadDraft(for: docID)
        XCTAssertNil(savedDraft)
        XCTAssertFalse(editor.hasRecoverableDraft)
    }

    func testHumanSavePreservesBOMAndCRLFPreservesEditorOnReloadAndNeverSubmitsToInbox() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorHumanSave")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        var initialBytes = Data([0xEF, 0xBB, 0xBF])
        initialBytes.append(Data("# Rollout\r\n\r\nStep one.\r\nStep two.".utf8))
        let fileURL = try writeData(initialBytes, to: "rollout.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "rollout.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        let originalRevision = store.currentDocumentRevision

        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing && editor.paneState != nil }
        XCTAssertTrue(opened)

        editor.text = "# Rollout\n\nStep one updated.\nStep two."
        XCTAssertEqual(editor.paneState?.saveState, .dirty)
        XCTAssertEqual(editor.paneState?.isStandardSaveEnabled, true)

        editor.save()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        guard case .saved = editor.paneState?.saveState else {
            return XCTFail("Expected saved state after human save")
        }

        // Exact BOM + CRLF + no trailing newline preserved on disk.
        var expectedBytes = Data([0xEF, 0xBB, 0xBF])
        expectedBytes.append(Data("# Rollout\r\n\r\nStep one updated.\r\nStep two.".utf8))
        XCTAssertEqual(try Data(contentsOf: fileURL), expectedBytes)

        // Reader reloaded after human save, editor remained open without reentrancy.
        await flushDocumentWork(store)
        XCTAssertNotNil(store.currentDocumentRevision)
        XCTAssertNotEqual(store.currentDocumentRevision, originalRevision)
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertNil(store.currentDocumentComparison)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, "# Rollout\n\nStep one updated.\nStep two.")

        // Human save must never implicitly enqueue an MCP review submission.
        let pendingMCP = try store.mcpReviewQueue.pendingRequests()
        XCTAssertTrue(pendingMCP.isEmpty)
        let draftAfterSave = await store.editorDraftStore.loadDraft(for: docID)
        XCTAssertNil(draftAfterSave)
    }

    func testHumanSaveReauthorizesAgainstPersistedLibraryState() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorFreshAuth")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalText = "# Spec\n\nInitial content.\n"
        let fileURL = try writeUTF8(originalText, to: "spec.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "SpecLib", rootPath: libraryRoot.path)
        let (store, persistence, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "spec.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        editor.text = "# Spec\n\nEdited after library removed from persisted state.\n"

        // Remove the library from persisted state.json before saving to verify fresh reauthorization.
        try persistence.save(
            AppStateSnapshot(
                libraries: [],
                selectedSidebar: .allLibraries,
                currentDocument: nil,
                appearance: .default,
                libraryBaselines: [:]
            )
        )

        editor.save()
        let flushed = await editor.flushPendingDraft()
        XCTAssertNotNil(editor.paneState?.saveState.failureMessage)

        // Disk remains untouched and draft stays safely recoverable.
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), originalText)
        XCTAssertTrue(flushed)
        let persistedDraft = await store.editorDraftStore.loadDraft(for: docID)
        XCTAssertEqual(persistedDraft?.editedText, "# Spec\n\nEdited after library removed from persisted state.\n")
    }

    // MARK: - Durable Drafts, Switch/Quit Flushing & Pending Draft Recovery

    func testSwitchAndQuitFlushDraftsDurablyAndSurfaceRecoveryIndicatorOnReopen() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorDraftRecovery")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let docAOriginal = "# Doc A\n\nOriginal A.\n"
        let docAURL = try writeUTF8(docAOriginal, to: "a.md", in: libraryRoot)
        _ = try writeUTF8("# Doc B\n\nOriginal B.\n", to: "b.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let editor = store.sourceEditor

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing }
        XCTAssertTrue(openedA)

        editor.text = "# Doc A\n\nUnsaved edits before switch.\n"
        editor.selection = NeonInkCore.EditorSelection(location: 10, length: 7)
        XCTAssertTrue(editor.needsDraftFlush)

        // Switch away to Doc B: editor exits and flushes Doc A's draft without touching Doc A on disk.
        editor.documentWillChange()
        XCTAssertFalse(editor.isEditing)
        await openAndLoad(docB, in: store)
        let flushedSwitch = await editor.flushPendingDraft()
        XCTAssertTrue(flushedSwitch)
        XCTAssertEqual(try String(contentsOf: docAURL, encoding: .utf8), docAOriginal)
        XCTAssertFalse(editor.hasRecoverableDraft)

        // Return to Doc A in reader mode -> pending recoverable draft indicator surfaces automatically.
        editor.documentWillChange()
        await openAndLoad(docA, in: store)
        let indicated = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicated)
        XCTAssertFalse(editor.isEditing)

        // Enter editor -> draftRecovery banner is presented and explicit recovery restores text & selection.
        editor.beginEditing()
        let reopenedA = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopenedA)
        XCTAssertTrue(editor.hasRecoverableDraft)

        editor.paneActions.onRecoverDraft?()
        let recovered = await waitUntil {
            editor.text == "# Doc A\n\nUnsaved edits before switch.\n"
                && editor.paneState?.draftRecovery == nil
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(editor.selection, NeonInkCore.EditorSelection(location: 10, length: 7))

        // Further edit + simulated quit flush persists cleanly.
        editor.text = "# Doc A\n\nUnsaved edits before quit.\n"
        XCTAssertTrue(editor.needsDraftFlush)
        let flushedQuit = await editor.flushPendingDraft()
        XCTAssertTrue(flushedQuit)
        XCTAssertFalse(editor.needsDraftFlush)
        let draftOnDisk = await store.editorDraftStore.loadDraft(for: docA)
        XCTAssertEqual(draftOnDisk?.editedText, "# Doc A\n\nUnsaved edits before quit.\n")
    }

    func testDiscardRecoverableDraftRemovesDraftWithoutTouchingDisk() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorDiscardDraft")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let diskText = "# Note\n\nOn disk.\n"
        let fileURL = try writeUTF8(diskText, to: "note.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "note.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)
        editor.text = "# Note\n\nTemporary draft.\n"
        editor.documentWillChange()
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)

        await openAndLoad(docID, in: store)
        let indicated = await waitUntil { editor.hasRecoverableDraft }
        XCTAssertTrue(indicated)
        editor.beginEditing()
        let reopened = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopened)

        editor.paneActions.onDiscardDraft?()
        let discarded = await waitUntil { !editor.hasRecoverableDraft && editor.paneState?.draftRecovery == nil }
        XCTAssertTrue(discarded)

        let persisted = await store.editorDraftStore.loadDraft(for: docID)
        XCTAssertNil(persisted)
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), diskText)
    }

    func testFailedDraftFlushKeepsEditorOpenWithoutLosingUnsavedEdits() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorFailedFlush")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Important\n\nOriginal.\n", to: "important.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "important.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        // Place a regular file where the Drafts directory must be so draft persistence fails closed.
        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsDirURL)

        let unsavedText = "# Important\n\nDo not lose these edits.\n"
        editor.text = unsavedText
        editor.returnToReader()

        let flushResult = await editor.flushPendingDraft()
        XCTAssertNotNil(editor.paneState?.statusMessage)
        // Editor must remain open with edits preserved in memory when draft flush fails.
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, unsavedText)
        XCTAssertFalse(flushResult)
        XCTAssertTrue(editor.needsDraftFlush)
    }

    // MARK: - Conflict Detection & Explicit Reviewed Choices

    func testShowInReaderUsesTheComparedRevisionWithoutEditingOrDroppingTheDraft() async throws {
        let workspace = try makeTempDirectory(prefix: "ShowSavedChange")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let support = workspace.appendingPathComponent("Support")
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let original = "# Plan\n\nA paragraph on disk.\n\nReview this saved change.\n"
        let url = try writeUTF8(original, to: "plan.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: support, libraries: [library])
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let editor = store.sourceEditor
        await openAndLoad(id, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)
        editor.text = "Draft"
        store.jumpFromChangesView(lineNumber: 5, utf16Offset: nil, comparedText: "A previous revision")
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, "Draft")
        store.jumpFromChangesView(lineNumber: 5, utf16Offset: nil, comparedText: original)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        XCTAssertFalse(editor.isEditing)
        XCTAssertTrue(editor.hasRecoverableDraft)
        let saved = await store.editorDraftStore.loadDraft(for: id)
        XCTAssertEqual(saved?.editedText, "Draft")
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
    }

    func testRecoveryOpensDiffInOneStepAndLeavesBothVersionsIntact() async throws {
        let workspace = try makeTempDirectory(prefix: "CompareDraft")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let support = workspace.appendingPathComponent("Support", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let url = try writeUTF8("# Plan\n\nInitial.\n", to: "plan.md", in: root)
        _ = try writeUTF8("# Another\n", to: "another.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let (store, _, _) = try makeStore(appSupportDir: support, libraries: [library])
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let editor = store.sourceEditor
        await openAndLoad(id, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)
        let draft = "# Plan\n\nDraft only 🎒.\n"
        editor.text = draft
        editor.documentWillChange()
        await openAndLoad(.init(libraryID: library.id, relativePath: "another.md"), in: store)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        let disk = "# Plan\n\nDisk version.\n"
        _ = try writeUTF8(disk, to: "plan.md", in: root)
        await openAndLoad(id, in: store)
        await editor.waitForDraftProbe()
        XCTAssertTrue(editor.draftAndDiskDiverged)
        editor.beginEditing(recoverForComparison: true)
        let compared = await waitUntil { editor.paneState?.conflict != nil }
        XCTAssertTrue(compared)
        XCTAssertEqual(editor.text, draft)
        XCTAssertEqual(editor.paneState?.conflict?.diskText, disk)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), disk)
        editor.returnToReader()
        let closed = await waitUntil { !editor.isEditing && editor.hasRecoverableDraft }
        XCTAssertTrue(closed)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), disk)
    }

    func testExternalEditConflictRequiresExplicitReviewAndSupportsBothChoices() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorConflict")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let fileURL = try writeUTF8("# Plan\n\nBase line.\n", to: "plan.md", in: libraryRoot)
        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        editor.text = "# Plan\n\nHuman draft edit.\n"

        // Simulate external agent edit on disk while human has unsaved edits.
        _ = try writeUTF8("# Plan\n\nAgent revision on disk.\n", to: "plan.md", in: libraryRoot)
        editor.libraryDidChange(library.id)

        let conflicted = await waitUntil {
            editor.paneState?.saveState == .conflict && editor.paneState?.conflict != nil
        }
        XCTAssertTrue(conflicted)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.paneState?.conflict?.diskText, "# Plan\n\nAgent revision on disk.\n")
        XCTAssertEqual(editor.paneState?.isStandardSaveEnabled, false)

        // Standard save must refuse to overwrite an active conflict.
        editor.save()
        XCTAssertEqual(try String(contentsOf: fileURL, encoding: .utf8), "# Plan\n\nAgent revision on disk.\n")
        XCTAssertNotNil(editor.paneState?.conflict)

        // Choice 1: Explicit Save Reviewed Draft commits merged content against the compared disk revision.
        editor.text = "# Plan\n\nMerged human + agent revision.\n"
        editor.paneActions.onSaveAfterConflictReview?()
        let savedMergedFlushed = await editor.flushPendingDraft()
        XCTAssertTrue(savedMergedFlushed)
        guard case .saved = editor.paneState?.saveState else {
            return XCTFail("Expected saved state after conflict review save")
        }
        XCTAssertNil(editor.paneState?.conflict)
        XCTAssertEqual(
            try String(contentsOf: fileURL, encoding: .utf8),
            "# Plan\n\nMerged human + agent revision.\n"
        )

        // Choice 2: Trigger another conflict and explicitly choose Use Disk Version.
        editor.text = "# Plan\n\nSecond local draft.\n"
        _ = try writeUTF8("# Plan\n\nNewer disk revision.\n", to: "plan.md", in: libraryRoot)
        editor.libraryDidChange(library.id)
        let secondConflict = await waitUntil { editor.paneState?.conflict != nil }
        XCTAssertTrue(secondConflict)

        editor.paneActions.onUseDiskVersion?()
        let usedDisk = await waitUntil {
            editor.paneState?.conflict == nil && editor.text == "# Plan\n\nNewer disk revision.\n"
        }
        XCTAssertTrue(usedDisk)
        XCTAssertEqual(editor.paneState?.saveState, .clean)
        let remainingDraft = await store.editorDraftStore.loadDraft(for: docID)
        XCTAssertNil(remainingDraft)
    }

    // MARK: - External Rename & Exclusion Handling

    func testExternalRenameAndExclusionWhileEditingPreserveDraftSafely() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorRenameExclude")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let oldURL = try writeUTF8("# Draft\n\nBefore rename.\n", to: "docs/old.md", in: libraryRoot)
        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let oldID = DocumentID(libraryID: library.id, relativePath: "docs/old.md")
        let newID = DocumentID(libraryID: library.id, relativePath: "docs/renamed.md")
        let editor = store.sourceEditor

        await openAndLoad(oldID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)
        editor.text = "# Draft\n\nUnsaved edits across rename.\n"

        // Simulate reconciled rename on disk and in AppStore.
        let newURL = libraryRoot.appendingPathComponent("docs/renamed.md")
        try FileManager.default.moveItem(at: oldURL, to: newURL)
        store.currentDocumentID = newID
        editor.libraryDidChange(library.id)

        let renamed = await waitUntil { editor.paneState?.relativePath == "docs/renamed.md" }
        XCTAssertTrue(renamed)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, "# Draft\n\nUnsaved edits across rename.\n")

        // Now exclude "docs" in library settings: editor must close while preserving the unsaved draft.
        XCTAssertTrue(store.updateLibraryExclusions(id: library.id, exclusions: ["docs"]))
        editor.libraryDidChange(library.id)

        XCTAssertFalse(editor.isEditing)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        let preservedDraft = await store.editorDraftStore.loadDraft(for: newID)
        XCTAssertEqual(preservedDraft?.editedText, "# Draft\n\nUnsaved edits across rename.\n")
    }

    // MARK: - Return to Reader Jump Matching Doc & Revision

    func testReturnToReaderSchedulesJumpToRenderedParagraphMatchingDocAndRevision() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorReturnJump")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let initialMarkdown = """
        # Migration Plan

        Introductory context paragraph before the deployment steps.

        ## Rollback

        Original rollback instructions stay here for comparison.
        """
        _ = try writeUTF8(initialMarkdown, to: "migration.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docID = DocumentID(libraryID: library.id, relativePath: "migration.md")
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        let initialLoaded = try XCTUnwrap(store.loadedDocument)
        let initialParsed = try XCTUnwrap(initialLoaded.parsedDocument)
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let initialRendered = await MarkdownDocumentRenderer.render(
            document: initialParsed,
            outline: initialLoaded.outline,
            snapshot: theme,
            contentWidth: 680
        )

        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        let editedMarkdown = """
        # Migration Plan

        Introductory context paragraph before the deployment steps.

        ## Rollback

        Execute the verified blue-green rollback checklist immediately if canary telemetry degrades.
        """
        editor.text = editedMarkdown
        editor.save()
        let savedFlushed = await editor.flushPendingDraft()
        XCTAssertTrue(savedFlushed)
        guard case .saved = editor.paneState?.saveState else {
            return XCTFail("Expected saved state after editor save")
        }

        // Attach a rendered reader with the STALE pre-save revision before returning to reader:
        // the scheduled jump must NOT fire on the stale revision.
        let staleView = SelectableReaderView(
            documentID: initialLoaded.id,
            documentURL: initialLoaded.fileURL,
            renderedDocument: initialRendered,
            sourceText: initialLoaded.sourceText,
            sourceRevision: initialLoaded.contentRevision,
            documentFormat: .markdown,
            isSourceMode: false,
            themeSnapshot: theme,
            findMatches: [],
            activeFindMatchIndex: 0,
            findRevision: 0,
            scrollTarget: nil,
            scrollRequestRevision: 0,
            passageSelectionController: store.passageSelection,
            onContentWidthChange: { _ in },
            onReadingPositionChange: { _, _ in },
            onLinkTap: { _ in }
        )
        let coordinator = staleView.makeCoordinator()
        let scrollView = coordinator.makeScrollView()
        scrollView.frame = NSRect(x: 0, y: 0, width: 720, height: 320)
        coordinator.applyViewUpdate(staleView)

        let targetNeedle = "verified blue-green rollback checklist"
        let utf16Offset = (editedMarkdown as NSString).range(of: targetNeedle).location
        XCTAssertNotEqual(utf16Offset, NSNotFound)

        editor.paneActions.onReturnToReader(utf16Offset)
        let returnedFlushed = await editor.flushPendingDraft()
        XCTAssertTrue(returnedFlushed)
        XCTAssertFalse(editor.isEditing)
        await Task.yield()
        await Task.yield()
        XCTAssertNil(store.passageSelection.lastNavigationResult)

        // Now apply the matching post-save rendered document & revision: scheduled jump fires accurately.
        let reloadedDoc = try DocumentLoader.load(documentID: docID, in: library)
        let reloadedParsed = try XCTUnwrap(reloadedDoc.parsedDocument)
        let reloadedRendered = await MarkdownDocumentRenderer.render(
            document: reloadedParsed,
            outline: reloadedDoc.outline,
            snapshot: theme,
            contentWidth: 680
        )

        let updatedView = SelectableReaderView(
            documentID: reloadedDoc.id,
            documentURL: reloadedDoc.fileURL,
            renderedDocument: reloadedRendered,
            sourceText: reloadedDoc.sourceText,
            sourceRevision: reloadedDoc.contentRevision,
            documentFormat: .markdown,
            isSourceMode: false,
            themeSnapshot: theme,
            findMatches: [],
            activeFindMatchIndex: 0,
            findRevision: 0,
            scrollTarget: nil,
            scrollRequestRevision: 0,
            passageSelectionController: store.passageSelection,
            onContentWidthChange: { _ in },
            onReadingPositionChange: { _, _ in },
            onLinkTap: { _ in }
        )
        coordinator.applyViewUpdate(updatedView)

        let jumped = await waitUntil { store.passageSelection.lastNavigationResult != nil }
        XCTAssertTrue(jumped)
        let navResult = try XCTUnwrap(store.passageSelection.lastNavigationResult)
        let landed = (reloadedRendered.attributedString.string as NSString).substring(with: navResult.resolvedRange)
        XCTAssertTrue(landed.contains("verified blue-green rollback checklist"))
    }

    // MARK: - Reentrancy & Stale Callback Bleed

    func testRapidSwitchDuringBeginEditingPreventsStaleCallbackBleed() async throws {
        let workspace = try makeTempDirectory(prefix: "EditorStaleSwitch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha.\n", to: "a.md", in: libraryRoot)
        _ = try writeUTF8("# Doc B\n\nBeta.\n", to: "b.md", in: libraryRoot)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let editor = store.sourceEditor

        await openAndLoad(docA, in: store)

        // Start opening Doc A, double-trigger beginEditing, then immediately switch to Doc B.
        editor.beginEditing()
        editor.beginEditing()
        editor.documentWillChange()
        await openAndLoad(docB, in: store)

        await editor.settlePendingWork(forLibraryID: library.id)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)

        XCTAssertFalse(editor.isEditing)
        XCTAssertNil(editor.paneState)
        XCTAssertEqual(store.currentDocumentID, docB)
    }
}
