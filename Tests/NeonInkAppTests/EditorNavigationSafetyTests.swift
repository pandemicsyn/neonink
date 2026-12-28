import Foundation
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import XCTest

@MainActor
final class EditorNavigationSafetyTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    // MARK: - 1. Sidebar Removal Warning Copy

    func testSidebarRemovalConfirmationWarnsAboutLocalM4DataAndSourceSafety() {
        let standard = SidebarView.removalConfirmationMessage(for: "Project Docs", hasActiveEdits: false)
        XCTAssertTrue(standard.contains("“Project Docs”"))
        XCTAssertTrue(standard.contains("permanently deletes"))
        XCTAssertTrue(standard.localizedCaseInsensitiveContains("unsaved changes"))
        XCTAssertTrue(standard.localizedCaseInsensitiveContains("private notes"))
        XCTAssertTrue(standard.localizedCaseInsensitiveContains("shared comments"))
        XCTAssertTrue(standard.localizedCaseInsensitiveContains("approvals"))
        XCTAssertTrue(standard.localizedCaseInsensitiveContains("files and folders stay unchanged"))

        let withActive = SidebarView.removalConfirmationMessage(for: "Project Docs", hasActiveEdits: true)
        XCTAssertTrue(withActive.hasPrefix(standard))
        XCTAssertTrue(withActive.contains("Save or discard your edits"))
    }

    // MARK: - 2. Library Removal Guards Against Active, Saving & Pending-Close Edits

    func testRemoveLibraryBlocksActiveUnsavedEditsAndPreservesMCPAndStores() async throws {
        let workspace = try makeTempDirectory(prefix: "RemoveActiveUnsaved")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [rootA, rootB, appSupport] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let originalA = "# Alpha\n\nOriginal.\n"
        let fileA = try writeUTF8(originalA, to: "a.md", in: rootA)
        _ = try writeUTF8("# Beta\n\nOriginal.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libA.id))

        await openAndLoad(docA, in: store)
        let editor = store.sourceEditor
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        let unsavedText = "# Alpha\n\nUnsaved edits that must not be lost.\n"
        editor.text = unsavedText

        // Attempting to remove libA must be blocked without revoking MCP access or dropping edits.
        XCTAssertEqual(store.libraryRemovalBlocker(for: libA.id), .activeUnsavedEdits(docA))
        store.removeLibrary(id: libA.id)

        XCTAssertNotNil(store.library(for: libA.id))
        XCTAssertEqual(store.mcpAccessLevel(for: libA.id), .readWrite)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, unsavedText)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), originalA)

        // Removing unrelated libB must still succeed cleanly while libA stays actively edited.
        XCTAssertNil(store.libraryRemovalBlocker(for: libB.id))
        store.removeLibrary(id: libB.id)
        await store.flushPendingLibraryRemovalCleanup()

        XCTAssertNil(store.library(for: libB.id))
        XCTAssertNotNil(store.library(for: libA.id))
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, unsavedText)
    }

    func testRemoveLibraryBlocksInFlightSaveEvenAfterNavigatingAway() async throws {
        let workspace = try makeTempDirectory(prefix: "RemoveInFlightSave")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [rootA, rootB, appSupport] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let fileA = try writeUTF8("# Alpha\n\nBefore save.\n", to: "a.md", in: rootA)
        _ = try writeUTF8("# Beta\n\nBody.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: libB.id, relativePath: "b.md")

        let (store, persistence, inbox) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let (gatedSession, entered, releaseSave) = makeGatedSaveSession(
            stateURL: persistence.fileURL,
            draftStore: store.editorDraftStore
        )
        defer { releaseSave.signal() }
        store.sourceEditor = AppEditorController(store: store, session: gatedSession)
        let editor = store.sourceEditor

        let baseline = try await LibrarySnapshotScanner().scanSnapshot(for: libA).get()
        await store.applySuccessfulSnapshot(baseline, reconciliation: nil, isInitialBaseline: true)
        await openAndLoad(docA, in: store)
        editor.beginEditing()
        guard await waitUntil(condition: { editor.isEditing }) else { return XCTFail("Expected the editor to open before saving") }

        let savedText = "# Alpha\n\nCommitted while save was gated.\n"
        editor.text = savedText
        editor.save()

        guard await waitForSaveEntry(entered) else { return }

        // Navigate away to libB while libA's save is still in flight.
        await openAndLoad(docB, in: store)
        XCTAssertEqual(store.libraryRemovalBlocker(for: libA.id), .saveInFlight(docA))

        store.removeLibrary(id: libA.id)
        XCTAssertNotNil(store.library(for: libA.id))
        XCTAssertEqual(store.statusBanner?.kind, .warning)

        // Release save, wait for completion, then verify removal succeeds and leaves saved file untouched.
        releaseSave.signal()
        let settled = await waitUntil { store.libraryRemovalBlocker(for: libA.id) == nil }
        XCTAssertTrue(settled)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), savedText)

        await store.humanSaveRescanTasks[libA.id]?.value
        let acknowledged = await waitUntil { store.pendingEditorSaves[docA] == nil }
        XCTAssertTrue(acknowledged)
        let savedState = await inbox.documentState(for: docA)
        XCTAssertEqual(savedState?.currentRevision, DocumentRevisionHasher.sha256Hex(data: Data(savedText.utf8)))
        XCTAssertEqual(savedState?.isCurrentRevisionRead, true)
        let source = await inbox.retainedLastReadSource(for: docA)
        XCTAssertEqual(source?.text, savedText)
        XCTAssertEqual(store.currentDocumentID, docB)
        XCTAssertNil(store.readerChangeNotice)

        store.removeLibrary(id: libA.id)
        await store.flushPendingLibraryRemovalCleanup()

        XCTAssertNil(store.library(for: libA.id))
        let remainingDrafts = await store.editorDraftStore.listDrafts(forLibraryID: libA.id)
        XCTAssertTrue(remainingDrafts.isEmpty)
        let removedRecord = await store.editorDraftStore.loadResult(for: docA)
        XCTAssertEqual(removedRecord, .missing)
        XCTAssertFalse(try store.editorDraftStore.hasRecords(forLibraryID: libA.id))
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), savedText)
    }

    func testRemoveLibraryBlocksPendingCloseAndPurgeAvoidsLateDraftWrites() async throws {
        let workspace = try makeTempDirectory(prefix: "RemovePendingClose")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalText = "# Note\n\nOriginal.\n"
        let fileA = try writeUTF8(originalText, to: "note.md", in: rootA)
        let libA = LibraryRecord(displayName: "Notes", rootPath: rootA.path)
        let docA = DocumentID(libraryID: libA.id, relativePath: "note.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [libA])
        defer { store.shutdownMonitoring() }

        await openAndLoad(docA, in: store)
        let editor = store.sourceEditor
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        editor.text = "# Note\n\nPending close draft.\n"

        // Trigger async close and immediately attempt library removal before close settles.
        editor.documentWillChange()
        XCTAssertEqual(store.libraryRemovalBlocker(for: libA.id), .pendingClose(docA))
        store.removeLibrary(id: libA.id)
        XCTAssertNotNil(store.library(for: libA.id))
        XCTAssertEqual(store.statusBanner?.kind, .warning)

        let warning = try XCTUnwrap(store.statusBanner?.message)
        XCTAssertTrue(warning.contains("saving a recovery copy of “\(docA.fileName)”"))
        XCTAssertTrue(warning.contains(libA.displayName))

        // Once close finishes flushing, removal proceeds and purges stored drafts cleanly.
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        let savedDraft = await store.editorDraftStore.loadDraft(for: docA)
        XCTAssertEqual(savedDraft?.editedText, "# Note\n\nPending close draft.\n")

        XCTAssertNil(store.libraryRemovalBlocker(for: libA.id))
        store.removeLibrary(id: libA.id)
        await store.flushPendingLibraryRemovalCleanup()

        XCTAssertNil(store.library(for: libA.id))
        let draftsAfterRemoval = await store.editorDraftStore.listDrafts(forLibraryID: libA.id)
        XCTAssertTrue(draftsAfterRemoval.isEmpty)
        let removedRecord = await store.editorDraftStore.loadResult(for: docA)
        XCTAssertEqual(removedRecord, .missing)
        XCTAssertFalse(try store.editorDraftStore.hasRecords(forLibraryID: libA.id))
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), originalText)
    }

    // MARK: - 3. Failed Close Navigation Safety & Recovery

    func testFailedCloseOnNavigationSurfacesWarningBlocksOtherEditorAndAllowsRecovery() async throws {
        let workspace = try makeTempDirectory(prefix: "FailedCloseNav")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let fileA = try writeUTF8("# Doc A\n\nOriginal A.\n", to: "a.md", in: root)
        _ = try writeUTF8("# Doc B\n\nOriginal B.\n", to: "b.md", in: root)

        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing }
        XCTAssertTrue(openedA)

        let unsavedText = "# Doc A\n\nCritical unsaved edits.\n"
        editor.text = unsavedText

        // Block the Drafts directory so asynchronous close/flush fails closed.
        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsDirURL)

        await openAndLoad(docB, in: store)

        let closeFailed = await waitUntil { editor.hasUnpersistedBuffer }
        XCTAssertTrue(closeFailed)
        await editor.waitForDraftProbe()
        XCTAssertEqual(editor.unpersistedBufferDocumentID, docA)
        XCTAssertFalse(editor.isEditing)
        XCTAssertFalse(editor.hasRecoverableDraft)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(store.statusBanner?.message.contains("a.md") == true)

        // Removing the library while Doc A's unpersisted buffer is only in memory must be blocked.
        XCTAssertEqual(store.libraryRemovalBlocker(for: library.id), .unpersistedClosedBuffer(docA))
        store.removeLibrary(id: library.id)
        XCTAssertNotNil(store.library(for: library.id))

        // Attempting to open Doc B's editor while Doc A still cannot persist must be blocked.
        store.banners.dismissBanner()
        editor.beginEditing()
        let blockedB = await waitUntil { store.statusBanner?.kind == .warning }
        XCTAssertTrue(blockedB)
        XCTAssertFalse(editor.isEditing)
        XCTAssertNil(editor.paneState)
        XCTAssertEqual(editor.session.documentID, docA)
        XCTAssertEqual(editor.text, unsavedText)

        // Navigating back to Doc A re-surfaces the original unsaved edits immediately.
        await openFromStore(docA, in: store)
        XCTAssertEqual(store.loadedDocument?.id, docA)
        XCTAssertTrue(editor.isEditing)
        XCTAssertNotNil(editor.paneState)
        XCTAssertEqual(editor.text, unsavedText)

        // Navigate away to Doc B again, then recover directly via `recoverUnpersistedBuffer()`.
        await openAndLoad(docB, in: store)
        let failedAgain = await waitUntil { !editor.isEditing && editor.hasUnpersistedBuffer }
        XCTAssertTrue(failedAgain)
        await editor.waitForDraftProbe()
        XCTAssertFalse(editor.hasRecoverableDraft)

        store.clearActiveDocument()
        store.banners.dismissBanner()
        XCTAssertEqual(store.restingReader, .unsaved(docA))
        XCTAssertNil(store.restingReader?.scene)
        XCTAssertTrue(editor.recoverUnpersistedBuffer())
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, docA)
        XCTAssertTrue(editor.isEditing)
        XCTAssertEqual(editor.text, unsavedText)

        // Saving directly to disk clears the unpersisted state and unlocks editing Doc B.
        editor.save()
        let savedA = await waitUntil {
            if case .saved = editor.paneState?.saveState {
                return true
            }
            return false
        }
        XCTAssertTrue(savedA)
        XCTAssertFalse(editor.hasUnpersistedBuffer)
        XCTAssertEqual(try String(contentsOf: fileA, encoding: .utf8), unsavedText)

        await openAndLoad(docB, in: store)
        await editor.waitForDraftProbe()
        XCTAssertFalse(editor.hasRecoverableDraft)
        editor.beginEditing()
        let openedB = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "b.md" }
        XCTAssertTrue(openedB)
        XCTAssertFalse(editor.hasRecoverableDraft)
    }

    func testFailedCloseOnExclusionRestoresEditorWithWarningInsteadOfHidingEdits() async throws {
        let workspace = try makeTempDirectory(prefix: "FailedCloseExclusion")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc\n\nOriginal.\n", to: "docs/a.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "docs/a.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        await openAndLoad(docID, in: store)
        editor.beginEditing()
        let opened = await waitUntil { editor.isEditing }
        XCTAssertTrue(opened)

        let unsavedText = "# Doc\n\nEdits before exclusion.\n"
        editor.text = unsavedText

        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsDirURL)

        XCTAssertTrue(store.updateLibraryExclusions(id: library.id, exclusions: ["docs"]))

        // Because draft flush failed while staying on the same document, the editor must re-open with warning.
        let restored = await waitUntil { editor.hasUnpersistedBuffer && editor.isEditing }
        XCTAssertTrue(restored)
        XCTAssertEqual(editor.text, unsavedText)
        XCTAssertEqual(store.statusBanner?.kind, .warning)

        try FileManager.default.removeItem(at: draftsDirURL)
        let flushed = await editor.flushPendingDraft()
        XCTAssertTrue(flushed)
        let savedDraft = await store.editorDraftStore.loadDraft(for: docID)
        XCTAssertEqual(savedDraft?.editedText, unsavedText)
    }

    func testBeginEditingDifferentDocumentSucceedsOnceDraftStoreRecovers() async throws {
        let workspace = try makeTempDirectory(prefix: "RecoveredDraftStoreSwitch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha.\n", to: "a.md", in: root)
        _ = try writeUTF8("# Doc B\n\nBeta.\n", to: "b.md", in: root)

        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing }
        XCTAssertTrue(openedA)

        let unsavedA = "# Doc A\n\nRecovered once draft store becomes writable.\n"
        editor.text = unsavedA

        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try Data("blocker".utf8).write(to: draftsDirURL)

        await openAndLoad(docB, in: store)
        let closeFailed = await waitUntil { editor.hasUnpersistedBuffer }
        XCTAssertTrue(closeFailed)
        await editor.waitForDraftProbe()
        XCTAssertFalse(editor.hasRecoverableDraft)

        // Fix the drafts directory, then begin editing Doc B -> Doc A's draft flushes and Doc B opens.
        try FileManager.default.removeItem(at: draftsDirURL)
        editor.beginEditing()

        let openedB = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "b.md" }
        XCTAssertTrue(openedB)
        XCTAssertFalse(editor.hasUnpersistedBuffer)

        let persistedDraftA = await store.editorDraftStore.loadDraft(for: docA)
        XCTAssertEqual(persistedDraftA?.editedText, unsavedA)
    }

    func testBlockedDraftsDirectoryFailsClosedForReaderIndicatorAndRecoversOnRetry() async throws {
        let workspace = try makeTempDirectory(prefix: "BlockedDraftsRetry")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalB = "# Doc B\n\nOriginal B.\n"
        _ = try writeUTF8("# Doc A\n\nOriginal A.\n", to: "a.md", in: root)
        let fileB = try writeUTF8(originalB, to: "b.md", in: root)

        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        // Persist a real recoverable draft for Doc B first.
        await openAndLoad(docB, in: store)
        editor.beginEditing()
        let openedBInitial = await waitUntil { editor.isEditing }
        XCTAssertTrue(openedBInitial)
        let savedDraftB = "# Doc B\n\nEarlier saved draft.\n"
        editor.text = savedDraftB
        editor.documentWillChange()
        let flushedB = await editor.flushPendingDraft()
        XCTAssertTrue(flushedB)
        let storedDraftB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(storedDraftB?.editedText, savedDraftB)

        // Open Doc A with unsaved edits, then block Drafts directory permissions.
        await openAndLoad(docA, in: store)
        editor.beginEditing()
        let openedA = await waitUntil { editor.isEditing && editor.paneState?.relativePath == "a.md" }
        XCTAssertTrue(openedA)
        let unsavedA = "# Doc A\n\nUnsaved memory-only edits.\n"
        editor.text = unsavedA

        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: draftsDirURL.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsDirURL.path)
        }

        // Navigate to Doc B while Drafts is blocked: fail closed on reader indicator and keep Doc A safe.
        await openAndLoad(docB, in: store)
        let closeFailed = await waitUntil { editor.hasUnpersistedBuffer }
        XCTAssertTrue(closeFailed)
        await editor.waitForDraftProbe()
        XCTAssertEqual(editor.unpersistedBufferDocumentID, docA)
        XCTAssertFalse(editor.isEditing)
        XCTAssertFalse(editor.hasRecoverableDraft)

        // Attempting to edit Doc B while blocked must fail without dropping Doc A's buffer.
        store.banners.dismissBanner()
        editor.beginEditing()
        let blockedB = await waitUntil { store.statusBanner?.kind == .warning }
        XCTAssertTrue(blockedB)
        XCTAssertFalse(editor.isEditing)
        XCTAssertEqual(editor.session.documentID, docA)
        XCTAssertEqual(editor.text, unsavedA)

        // Restore Drafts permissions: re-probing Doc B surfaces its real matching draft while Doc A stays safe.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: draftsDirURL.path)
        editor.documentDidLoad()
        await editor.waitForDraftProbe()
        XCTAssertTrue(editor.hasRecoverableDraft)
        XCTAssertTrue(editor.hasUnpersistedBuffer)
        XCTAssertEqual(editor.unpersistedBufferDocumentID, docA)
        XCTAssertEqual(editor.text, unsavedA)

        // Retrying edit on Doc B flushes Doc A's draft cleanly and opens Doc B's recoverable draft.
        editor.beginEditing()
        let openedB = await waitUntil {
            editor.isEditing
                && editor.paneState?.relativePath == "b.md"
                && editor.paneState?.draftRecovery != nil
        }
        XCTAssertTrue(openedB)
        XCTAssertFalse(editor.hasUnpersistedBuffer)
        XCTAssertEqual(editor.paneState?.draftRecovery?.canRecover, true)
        XCTAssertTrue(editor.hasRecoverableDraft)

        let persistedDraftA = await store.editorDraftStore.loadDraft(for: docA)
        XCTAssertEqual(persistedDraftA?.editedText, unsavedA)

        editor.paneActions.onRecoverDraft?()
        let recoveredB = await waitUntil {
            editor.text == savedDraftB && editor.paneState?.draftRecovery == nil
        }
        XCTAssertTrue(recoveredB)
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), originalB)
    }

    func testCorruptIndividualDraftFailsClosedInReaderButStaysManageableInEditor() async throws {
        let workspace = try makeTempDirectory(prefix: "CorruptIndividualDraft")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)

        let originalB = "# Doc B\n\nOriginal B.\n"
        let fileB = try writeUTF8(originalB, to: "b.md", in: root)

        let identity = try XCTUnwrap(LibraryRootIdentity.capture(at: root))
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: identity)
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let editor = store.sourceEditor

        // Write a genuinely corrupt individual draft record inside a healthy Drafts directory.
        let draftsDirURL = store.editorDraftStore.draftsDirectoryURL
        try FileManager.default.createDirectory(at: draftsDirURL, withIntermediateDirectories: true)
        let corruptDraftURL = store.editorDraftStore.draftFileURL(for: docB)
        try Data("{corrupt-json".utf8).write(to: corruptDraftURL, options: .atomic)

        let rawOutcome = await store.editorDraftStore.restoreOutcome(for: docB, currentDiskRevision: nil)
        XCTAssertEqual(rawOutcome, .invalidRecord(.corruptedJSON))

        // Reader mode must fail closed and not advertise a corrupt record as a recoverable draft.
        await store.editorDraftStore.resetStorageMetricsForTesting()
        await openFromStore(docB, in: store)
        await editor.waitForDraftProbe()
        let probeReads = await store.editorDraftStore.storageMetrics.draftFileReads
        XCTAssertGreaterThan(probeReads, 0, "Opening the note must check its draft")
        XCTAssertEqual(store.loadedDocument?.id, docB)
        XCTAssertFalse(editor.isEditing)
        XCTAssertFalse(editor.hasRecoverableDraft)

        // Opening the editor still surfaces the corrupt record for explicit discard and blocks silent overwrite.
        editor.beginEditing()
        let openedCorrupt = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(openedCorrupt)
        XCTAssertEqual(editor.paneState?.draftRecovery?.canRecover, false)
        XCTAssertEqual(editor.paneState?.draftRecovery?.canDiscard, true)
        XCTAssertEqual(editor.paneState?.isEditable, false)
        XCTAssertTrue(editor.hasRecoverableDraft)

        // Returning to reader without discarding preserves the corrupt record without advertising it in reader mode.
        editor.returnToReader()
        let returnedToReader = await waitUntil { !editor.isEditing }
        XCTAssertTrue(returnedToReader)
        let flushedReturn = await editor.flushPendingDraft()
        XCTAssertTrue(flushedReturn)
        await editor.waitForDraftProbe()
        XCTAssertFalse(editor.hasRecoverableDraft)
        XCTAssertTrue(FileManager.default.fileExists(atPath: corruptDraftURL.path))

        // Reopening and explicitly discarding removes the corrupt record and unlocks normal editing & recovery.
        editor.beginEditing()
        let reopenedCorrupt = await waitUntil { editor.isEditing && editor.paneState?.draftRecovery != nil }
        XCTAssertTrue(reopenedCorrupt)
        XCTAssertEqual(editor.paneState?.draftRecovery?.canRecover, false)
        XCTAssertEqual(editor.paneState?.draftRecovery?.canDiscard, true)

        editor.paneActions.onDiscardDraft?()
        let discarded = await waitUntil {
            !editor.hasRecoverableDraft
                && editor.paneState?.draftRecovery == nil
                && editor.paneState?.isEditable == true
        }
        XCTAssertTrue(discarded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptDraftURL.path))

        let freshDraftText = "# Doc B\n\nFresh edits after discarding corrupt draft.\n"
        editor.text = freshDraftText
        editor.documentWillChange()
        let flushedFresh = await editor.flushPendingDraft()
        XCTAssertTrue(flushedFresh)

        let persistedFresh = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(persistedFresh?.editedText, freshDraftText)
        XCTAssertEqual(try String(contentsOf: fileB, encoding: .utf8), originalB)

        // Now that a real matching draft exists, reader mode advertises it.
        await openFromStore(docB, in: store)
        await editor.waitForDraftProbe()
        XCTAssertTrue(editor.hasRecoverableDraft)
    }
}
