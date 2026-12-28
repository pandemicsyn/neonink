import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class M4ReplacedRootTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    // MARK: - 1. Automatic Snapshot Blocks Replaced Root With M4 State & Recovers on Original Restore

    func testInPlaceReplacedRootBlocksAutomaticSnapshotPreservesM4DataAndRecoversOnOriginalRestore() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReplacedSnapshot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("Workspace", isDirectory: true)
        let backupOriginal = workspace.appendingPathComponent("WorkspaceOriginalBackup", isDirectory: true)
        let movedImpostor = workspace.appendingPathComponent("WorkspaceImpostorMoved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# Original Plan\n\nConfidential migration steps.\n"
        let extraAText = "# Original Extra\n\nPrivate runbook notes.\n"
        let planBText = "# Impostor Plan\n\nUnrelated replacement directory.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirPath)
        _ = try writeUTF8(extraAText, to: "extra.md", in: dirPath)

        let originalIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: dirPath))
        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
        let planDocID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        let extraDocID = DocumentID(libraryID: lib.id, relativePath: "extra.md")
        await store.lastMonitoringTask?.value
        let indexed = await waitUntil {
            await reviewStore.documentState(for: planDocID) != nil
        }
        XCTAssertTrue(indexed)

        // Open A/plan.md so a loaded document exists before the in-place swap.
        store.openDocument(planDocID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id, planDocID)
        XCTAssertEqual(store.loadedDocument?.sourceText, planAText)

        // Seed all M4 durable stores on DirA.
        let planAnchor = try captureAnchor(in: planAText, quote: "Confidential migration", surface: .markdownSource, revision: sha256(planAText))
        let extraAnchor = try captureAnchor(in: extraAText, quote: "Private runbook", surface: .markdownSource, revision: sha256(extraAText))
        _ = try await store.privateNoteStore.createNote(documentID: planDocID, anchor: planAnchor, body: "Private A plan")
        _ = try await store.privateNoteStore.createNote(documentID: extraDocID, anchor: extraAnchor, body: "Private A extra")
        _ = try await store.sharedCommentStore.startThread(documentID: planDocID, anchor: planAnchor, body: "Shared A plan")
        _ = try await store.sharedCommentStore.startThread(documentID: extraDocID, anchor: extraAnchor, body: "Shared A extra")

        let revisionStore = try XCTUnwrap(store.revisionReviewStore)
        let rawState = await reviewStore.documentState(for: planDocID)
        let reviewState = try XCTUnwrap(rawState)
        let approvedAuthority = DocumentRevisionAuthority(reviewState: reviewState)
        _ = try await revisionStore.captureBaselineIfNeeded(
            for: reviewState,
            expected: approvedAuthority,
            sourceText: planAText,
            trigger: .reviewStarted
        )
        _ = try await revisionStore.approveByHuman(for: reviewState, expected: approvedAuthority)

        _ = try await store.editorDraftStore.save(
            EditorDraft(
                documentID: planDocID,
                baseRawData: Data(planAText.utf8),
                editedText: "Original unsaved draft",
                version: 1
            )
        )

        let baselineBeforeSwap = try XCTUnwrap(store.libraryBaselines[lib.id])
        let scanner = LibrarySnapshotScanner()
        let snapA = try await scanner.scanSnapshot(for: lib).get()

        // Swap the directory in-place: move DirA away and mount unrelated DirB at the exact same path.
        try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
        _ = try writeUTF8(planBText, to: "plan.md", in: dirPath)

        let snapB = try await scanner.scanSnapshot(for: lib).get()
        let recAB = LibraryReconciler.reconcile(previous: snapA, current: snapB)

        // Automatic snapshot reconciliation must fail closed instead of matching A/plan.md to B/plan.md or purging A/extra.md.
        await store.applySuccessfulSnapshot(snapB, reconciliation: recAB, isInitialBaseline: false)

        XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(store.statusBanner?.message.contains("original folder") == true)
        XCTAssertTrue(store.statusBanner?.message.contains("own library") == true)
        XCTAssertNil(store.loadedDocument, "Stale loaded document must be cleared when a replaced root is blocked.")
        XCTAssertNil(store.currentDocumentID)
        XCTAssertNil(store.documentsByLibrary[lib.id])
        XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, originalIdentity)
        XCTAssertEqual(store.libraryBaselines[lib.id], baselineBeforeSwap)

        // ReviewInboxStore must not have accepted DirB's revision.
        let postSwapReviewState = await reviewStore.documentState(for: planDocID)
        XCTAssertEqual(postSwapReviewState?.currentRevision, sha256(planAText))

        // All M4 data for both plan.md and extra.md must remain intact.
        let notesPlan = try await store.privateNoteStore.notes(for: planDocID)
        let notesExtra = try await store.privateNoteStore.notes(for: extraDocID)
        XCTAssertEqual(notesPlan.map(\.body), ["Private A plan"])
        XCTAssertEqual(notesExtra.map(\.body), ["Private A extra"])

        let threadsPlan = try await store.sharedCommentStore.threads(for: planDocID)
        let threadsExtra = try await store.sharedCommentStore.threads(for: extraDocID)
        XCTAssertEqual(threadsPlan.first?.messages.first?.body, "Shared A plan")
        XCTAssertEqual(threadsExtra.first?.messages.first?.body, "Shared A extra")

        let baselineAfterSwap = await revisionStore.baseline(for: planDocID)
        XCTAssertEqual(baselineAfterSwap?.authority.revision, sha256(planAText))
        let approvalAfterSwap = await revisionStore.currentApprovalStatus(for: planDocID, current: approvedAuthority)
        XCTAssertTrue(approvalAfterSwap.isApproved)

        let draftAfterSwap = await store.editorDraftStore.loadDraft(for: planDocID)
        XCTAssertEqual(draftAfterSwap?.editedText, "Original unsaved draft")

        // Restoring the original directory back to its saved path recovers cleanly on the next snapshot.
        try FileManager.default.moveItem(at: dirPath, to: movedImpostor)
        try FileManager.default.moveItem(at: backupOriginal, to: dirPath)

        let restoredSnapA = try await scanner.scanSnapshot(for: lib).get()
        await store.applySuccessfulSnapshot(
            restoredSnapA,
            reconciliation: .empty(libraryID: lib.id),
            isInitialBaseline: false
        )

        XCTAssertFalse(store.offlineLibraryIDs.contains(lib.id))
        XCTAssertEqual(Set(store.documentsByLibrary[lib.id]?.map(\.id) ?? []), [planDocID, extraDocID])
        let restoredApproval = await revisionStore.currentApprovalStatus(for: planDocID, current: approvedAuthority)
        XCTAssertTrue(restoredApproval.isApproved)
    }

    // MARK: - 2. Relaunch Against Replaced Root Fails Closed (Monitoring & Document Restore)

    func testRelaunchWithInPlaceReplacedRootFailsClosedWithoutLoadingOrPurgingM4State() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReplacedRelaunch")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("Project", isDirectory: true)
        let backupOriginal = workspace.appendingPathComponent("ProjectOriginal", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# Alpha Plan\n\nAlpha private details.\n"
        let extraAText = "# Alpha Extra\n\nOnly in Alpha.\n"
        let planBText = "# Beta Impostor\n\nUnrelated replacement plan.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirPath)
        _ = try writeUTF8(extraAText, to: "extra.md", in: dirPath)

        let libID: UUID
        let planDocID: DocumentID
        let extraDocID: DocumentID
        let approvedAuthority: DocumentRevisionAuthority

        do {
            let (store, firstPersistence, reviewStore) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }

            let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
            libID = lib.id
            planDocID = DocumentID(libraryID: libID, relativePath: "plan.md")
            extraDocID = DocumentID(libraryID: libID, relativePath: "extra.md")
            await store.lastMonitoringTask?.value
            let indexed = await waitUntil {
                await reviewStore.documentState(for: planDocID) != nil
            }
            XCTAssertTrue(indexed)

            let anchor = try captureAnchor(in: planAText, quote: "Alpha private details", surface: .markdownSource, revision: sha256(planAText))
            let extraAnchor = try captureAnchor(in: extraAText, quote: "Only in Alpha", surface: .markdownSource, revision: sha256(extraAText))
            _ = try await store.privateNoteStore.createNote(documentID: planDocID, anchor: anchor, body: "Alpha note")
            _ = try await store.privateNoteStore.createNote(documentID: extraDocID, anchor: extraAnchor, body: "Alpha extra note")
            _ = try await store.sharedCommentStore.startThread(documentID: planDocID, anchor: anchor, body: "Alpha shared comment")

            let revisionStore = try XCTUnwrap(store.revisionReviewStore)
            let rawState = await reviewStore.documentState(for: planDocID)
            let reviewState = try XCTUnwrap(rawState)
            approvedAuthority = DocumentRevisionAuthority(reviewState: reviewState)
            _ = try await revisionStore.captureBaselineIfNeeded(
                for: reviewState,
                expected: approvedAuthority,
                sourceText: planAText,
                trigger: .reviewStarted
            )
            _ = try await revisionStore.approveByHuman(for: reviewState, expected: approvedAuthority)
            let seededBaseline = await revisionStore.baselineSnapshot(for: planDocID)
            XCTAssertEqual(seededBaseline?.metadata.authority, approvedAuthority)
            XCTAssertEqual(seededBaseline?.text, planAText)

            _ = try await store.editorDraftStore.save(
                EditorDraft(
                    documentID: planDocID,
                    baseRawData: Data(planAText.utf8),
                    editedText: "Alpha unsaved draft",
                    version: 1
                )
            )

            store.openDocument(planDocID, recordHistory: false, userInitiated: false)
            await store.loadTask?.value
            XCTAssertEqual(store.loadedDocument?.id, planDocID)
            XCTAssertEqual(store.loadedDocument?.sourceText, planAText)
            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libID))
            store.saveImmediately()
            XCTAssertEqual(firstPersistence.load().currentDocument, planDocID, "The relaunch needs a note to restore")
        }

        // Replace directory in-place while app is closed.
        try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
        _ = try writeUTF8(planBText, to: "plan.md", in: dirPath)

        // Relaunch with autoLaunchRestore enabled (restores currentDocument + starts cold-start monitoring).
        let (relaunched, persistence, _) = try makeStore(appSupportDir: appSupport, autoLaunchRestore: true)
        defer { relaunched.shutdownMonitoring() }

        await relaunched.restoreOnLaunchTask?.value
        await relaunched.loadTask?.value
        XCTAssertNil(relaunched.loadedDocument, "The replacement must not load even before monitoring blocks the folder.")
        let blockedOnLaunch = await waitUntil {
            relaunched.offlineLibraryIDs.contains(libID) && !relaunched.scanningLibraryIDs.contains(libID)
        }
        XCTAssertTrue(blockedOnLaunch)
        XCTAssertNil(relaunched.loadedDocument, "Relaunch must never load replacement DirB/plan.md into the reader.")
        XCTAssertNil(relaunched.documentsByLibrary[libID])
        XCTAssertEqual(relaunched.statusBanner?.kind, .warning)

        // MCP authorization and feedback stay fail-closed.
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        let feedback = MCPFeedbackService(accessStore: serverView, commentStore: relaunched.sharedCommentStore)
        do {
            _ = try await feedback.getComments(MCPGetCommentsRequest(libraryID: libID, path: "plan.md"))
            XCTFail("Expected getComments to fail closed after in-place root replacement.")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }

        // All M4 data survived cold-start relaunch untouched.
        let notesPlan = try await relaunched.privateNoteStore.notes(for: planDocID)
        let notesExtra = try await relaunched.privateNoteStore.notes(for: extraDocID)
        XCTAssertEqual(notesPlan.map(\.body), ["Alpha note"])
        XCTAssertEqual(notesExtra.map(\.body), ["Alpha extra note"])
        let threads = try await relaunched.sharedCommentStore.threads(for: planDocID)
        XCTAssertEqual(threads.first?.messages.first?.body, "Alpha shared comment")
        let revisionStore = try XCTUnwrap(relaunched.revisionReviewStore)
        let approval = await revisionStore.currentApprovalStatus(for: planDocID, current: approvedAuthority)
        XCTAssertTrue(approval.isApproved)
        let baseline = await revisionStore.baselineSnapshot(for: planDocID)
        XCTAssertEqual(baseline?.metadata.authority, approvedAuthority)
        XCTAssertEqual(baseline?.text, planAText)
        let draft = await relaunched.editorDraftStore.loadDraft(for: planDocID)
        XCTAssertEqual(draft?.editedText, "Alpha unsaved draft")

        // Same-root reconnect to the real moved original folder succeeds and keeps all M4 data.
        relaunched.reconnectLibrary(id: libID, to: backupOriginal)
        await relaunched.lastMonitoringTask?.value
        let recovered = await waitUntil {
            !relaunched.offlineLibraryIDs.contains(libID)
                && relaunched.documentsByLibrary[libID]?.contains(where: { $0.id == planDocID }) == true
        }
        XCTAssertTrue(recovered)
        let recoveredNotes = try await relaunched.privateNoteStore.notes(for: planDocID)
        XCTAssertEqual(recoveredNotes.map(\.body), ["Alpha note"])
        let recoveredBaseline = await revisionStore.baselineSnapshot(for: planDocID)
        XCTAssertEqual(recoveredBaseline?.metadata.authority, approvedAuthority)
        XCTAssertEqual(recoveredBaseline?.text, planAText)
    }

    // MARK: - 3. Non-Off MCP Grant Blocks Replaced Root With M4 State While Revoke Still Works

    func testSetMCPAccessLevelBlocksReplacedRootWithM4StateBeforeReconnectWhileRevokeStillWorks() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReplacedMCPGrant")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("SharedProject", isDirectory: true)
        let backupOriginal = workspace.appendingPathComponent("SharedProjectBackup", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# Secret Spec\n\nInternal rollback sequence.\n"
        let planBText = "# Replacement Spec\n\nPublic roadmap.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirPath)

        let originalIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: dirPath))
        let (store, persistence, _) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
        let docID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        await store.lastMonitoringTask?.value

        let anchor = try captureAnchor(in: planAText, quote: "Internal rollback", surface: .markdownSource, revision: sha256(planAText))
        _ = try await store.privateNoteStore.createNote(documentID: docID, anchor: anchor, body: "Private secret")
        _ = try await store.sharedCommentStore.startThread(documentID: docID, anchor: anchor, body: "DirA shared feedback")
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))

        // Open A/plan.md before swap to also verify stale loaded document is cleared on blocked grant.
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id, docID)

        // Swap the folder in-place at the registered path.
        try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
        _ = try writeUTF8(planBText, to: "plan.md", in: dirPath)

        // Calling setMCPAccessLevel with non-off levels BEFORE any reconnect must fail closed.
        XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: lib.id))
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(store.statusBanner?.message.contains("original folder") == true)
        XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))
        XCTAssertNil(store.loadedDocument)
        XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, originalIdentity)

        XCTAssertFalse(store.setMCPAccessLevel(.readWrite, for: lib.id))

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertThrowsError(try serverView.authorize(libraryID: lib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        let feedback = MCPFeedbackService(accessStore: serverView, commentStore: store.sharedCommentStore)
        do {
            _ = try await feedback.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md"))
            XCTFail("Expected getComments to stay denied on replaced root.")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }

        // Revoking access (.off) must still succeed while the root is mismatched.
        XCTAssertTrue(store.setMCPAccessLevel(.off, for: lib.id))
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .off)
        XCTAssertNil(try serverView.sharingID(for: lib.id), "Revoking removes the saved permission")

        // Attempting to re-grant while impostor is still mounted continues to fail closed.
        XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: lib.id))
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .off)
        // A mismatched folder reports no access even with a saved permission, so check the file itself.
        XCTAssertNil(try serverView.sharingID(for: lib.id), "A refused grant saves nothing")

        // Reconnecting to the real original folder restores sharing capability and keeps M4 data.
        store.reconnectLibrary(id: lib.id, to: backupOriginal)
        await store.lastMonitoringTask?.value
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id))
        let comments = try await feedback.getComments(MCPGetCommentsRequest(libraryID: lib.id, path: "plan.md"))
        XCTAssertEqual(comments.threads.count, 1)
        XCTAssertEqual(comments.threads.first?.messages.first?.body, "DirA shared feedback")
    }

    // MARK: - 4. Clean Replacement Re-Grant & Snapshot Clear Stale Loaded Document

    func testCleanReplacementReGrantAndSnapshotClearStaleLoadedDocument() async throws {
        let workspace = try makeTempDirectory(prefix: "M4CleanReplacementStaleDoc")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("CleanRoot", isDirectory: true)
        let backupA = workspace.appendingPathComponent("CleanRootBackupA", isDirectory: true)
        let backupB = workspace.appendingPathComponent("CleanRootBackupB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# Old Root Plan\n\nShould never remain loaded under replacement root.\n"
        let docBText = "# New Root Doc\n\nReplacement content.\n"
        let docCText = "# Third Root Doc\n\nThird directory content.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirPath)

        let (store, persistence, _) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
        let planDocID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        await store.lastMonitoringTask?.value

        // Open A/plan.md (no M4 data created — library is clean) and grant .readWrite.
        store.openDocument(planDocID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id, planDocID)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))

        // Swap DirA in-place with unrelated DirB.
        try FileManager.default.moveItem(at: dirPath, to: backupA)
        _ = try writeUTF8(docBText, to: "other.md", in: dirPath)
        let identityB = try XCTUnwrap(LibraryRootIdentity.capture(at: dirPath))

        store.refreshMCPAccessState()
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .invalidatedRootMismatch(configuredLevel: .readWrite))

        // Clean replacement re-grant succeeds (matching AppStoreMCPAccessTests) AND clears the stale loaded document.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id))
        XCTAssertEqual(store.mcpGrantStatus(for: lib.id), .active(.readOnly))
        XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, identityB)
        XCTAssertNil(store.loadedDocument, "Stale loaded document from DirA must not survive clean re-grant on DirB.")
        XCTAssertNil(store.currentDocumentID)

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertNoThrow(try serverView.authorize(libraryID: lib.id, write: false))

        // Load DirB/other.md, then swap DirB in-place with clean DirC and apply snapshot directly.
        let otherDocID = DocumentID(libraryID: lib.id, relativePath: "other.md")
        store.openDocument(otherDocID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id, otherDocID)
        let scanner = LibrarySnapshotScanner()
        let liveLib = try XCTUnwrap(store.library(for: lib.id))
        let delayedB = try await scanner.scanSnapshot(for: liveLib).get()
        XCTAssertEqual(delayedB.scannedRootIdentity, identityB.filesystemIdentity)

        try FileManager.default.moveItem(at: dirPath, to: backupB)
        _ = try writeUTF8(docCText, to: "third.md", in: dirPath)
        let identityC = try XCTUnwrap(LibraryRootIdentity.capture(at: dirPath))

        let snapC = try await scanner.scanSnapshot(for: liveLib).get()
        XCTAssertEqual(snapC.scannedRootIdentity, identityC.filesystemIdentity)
        await store.applySuccessfulSnapshot(snapC, reconciliation: nil, isInitialBaseline: false)
        XCTAssertEqual(store.documentsByLibrary[lib.id]?.map(\.relativePath), ["third.md"])

        // A watcher callback queued before the swap arrives after C has been applied.
        await store.applySuccessfulSnapshot(delayedB, reconciliation: nil, isInitialBaseline: false)

        XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, identityC)
        XCTAssertNil(store.loadedDocument, "Stale loaded document from DirB must be cleared on clean replacement snapshot.")
        XCTAssertNil(store.currentDocumentID)
        XCTAssertEqual(
            store.documentsByLibrary[lib.id]?.map(\.relativePath),
            ["third.md"]
        )
    }

    // MARK: - 5. Corrupted M4 Store & Draft-Only Library Fail Closed on Replaced Root

    func testCorruptedM4StoreAndDraftOnlyStateFailClosedOnReplacedRootSnapshotAndGrant() async throws {
        try await checkCorruptStoreAndDraftBlockReplacement(snapshotFirst: false)
    }

    func testCorruptStoreAndDraftBlockReplacementWhenASnapshotSeesItFirst() async throws {
        try await checkCorruptStoreAndDraftBlockReplacement(snapshotFirst: true)
    }

    /// The first check to block a folder records it, so later checks never read the stores. Each order needs its own run.
    private func checkCorruptStoreAndDraftBlockReplacement(snapshotFirst: Bool) async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReplacedCorruptAndDraft")
        defer { try? FileManager.default.removeItem(at: workspace) }

        // Subcase A: Corrupted notes.json blocks replaced-root snapshot and grant, while same-root happy path still works.
        do {
            let appSupport = workspace.appendingPathComponent("CorruptSupport", isDirectory: true)
            let dirPath = workspace.appendingPathComponent("CorruptRoot", isDirectory: true)
            let backupOriginal = workspace.appendingPathComponent("CorruptOriginal", isDirectory: true)
            let movedImpostor = workspace.appendingPathComponent("CorruptImpostor", isDirectory: true)
            _ = try writeUTF8("# Plan\n\nBody.\n", to: "plan.md", in: dirPath)

            let (store, _, _) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }
            let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
            await store.lastMonitoringTask?.value

            try FileManager.default.createDirectory(
                at: store.privateNoteStore.storageFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("{corrupt".utf8).write(to: store.privateNoteStore.storageFileURL, options: .atomic)

            // Cheap happy path: unchanged root still allows non-off grant without failing on corrupted M4 store.
            XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id))

            // Swap root in-place -> both snapshot and non-off grant must fail closed.
            try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
            _ = try writeUTF8("# Impostor\n", to: "plan.md", in: dirPath)

            let scanner = LibrarySnapshotScanner()
            for usesSnapshot in [snapshotFirst, !snapshotFirst] {
                if usesSnapshot {
                    let snapImpostor = try await scanner.scanSnapshot(for: lib).get()
                    await store.applySuccessfulSnapshot(snapImpostor, reconciliation: nil, isInitialBaseline: false)
                } else {
                    XCTAssertFalse(store.setMCPAccessLevel(.readWrite, for: lib.id))
                }
                XCTAssertEqual(store.statusBanner?.kind, .warning)
                XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))
                XCTAssertNil(store.documentsByLibrary[lib.id])
                XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, lib.rootIdentity)
                XCTAssertEqual(try Data(contentsOf: store.privateNoteStore.storageFileURL), Data("{corrupt".utf8))
            }

            // Revoke still works.
            XCTAssertTrue(store.setMCPAccessLevel(.off, for: lib.id))

            // Restore original root -> happy path recovers without scanning corrupted M4 store.
            try FileManager.default.moveItem(at: dirPath, to: movedImpostor)
            try FileManager.default.moveItem(at: backupOriginal, to: dirPath)
            let snapRestored = try await scanner.scanSnapshot(for: lib).get()
            await store.applySuccessfulSnapshot(snapRestored, reconciliation: nil, isInitialBaseline: false)
            XCTAssertFalse(store.offlineLibraryIDs.contains(lib.id))
            XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id))
        }

        // Subcase B: Draft-only M4 state blocks in-place replaced-root grant and snapshot.
        do {
            let appSupport = workspace.appendingPathComponent("DraftSupport", isDirectory: true)
            let dirPath = workspace.appendingPathComponent("DraftRoot", isDirectory: true)
            let backupOriginal = workspace.appendingPathComponent("DraftOriginal", isDirectory: true)
            let originalText = "# Drafted Plan\n\nOriginal.\n"
            _ = try writeUTF8(originalText, to: "plan.md", in: dirPath)

            let (store, _, _) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }
            let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
            let docID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
            await store.lastMonitoringTask?.value

            _ = try await store.editorDraftStore.save(
                EditorDraft(
                    documentID: docID,
                    baseRawData: Data(originalText.utf8),
                    editedText: "# Drafted Plan\n\nUnpublished local edit.\n",
                    version: 1
                )
            )

            try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
            _ = try writeUTF8("# Impostor\n", to: "plan.md", in: dirPath)

            for usesSnapshot in [snapshotFirst, !snapshotFirst] {
                if usesSnapshot {
                    let snapImpostor = try await LibrarySnapshotScanner().scanSnapshot(for: lib).get()
                    await store.applySuccessfulSnapshot(snapImpostor, reconciliation: nil, isInitialBaseline: false)
                } else {
                    XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: lib.id))
                }
                XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))
                XCTAssertNil(store.documentsByLibrary[lib.id])
                XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, lib.rootIdentity)
                let draft = await store.editorDraftStore.loadDraft(for: docID)
                XCTAssertEqual(draft?.editedText, "# Drafted Plan\n\nUnpublished local edit.\n")
            }
        }
    }

    // MARK: - 6. Missing/Unmounted Root Routes Offline Without Losing Sidebar or M4 Data

    func testMissingRootRoutesOfflineWithoutLosingSidebarOrShowingMismatchWarningWhileUnverifiableStillBlocks() async throws {
        let workspace = try makeTempDirectory(prefix: "M4MissingRootOffline")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("ExternalDriveNotes", isDirectory: true)
        let unpluggedBackup = workspace.appendingPathComponent("ExternalDriveUnplugged", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planText = "# External Drive Plan\n\nImportant notes on external volume.\n"
        _ = try writeUTF8(planText, to: "plan.md", in: dirPath)

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
        let planDocID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        await store.lastMonitoringTask?.value
        let indexed = await waitUntil {
            await reviewStore.documentState(for: planDocID) != nil
                && store.documentsByLibrary[lib.id]?.contains(where: { $0.id == planDocID }) == true
        }
        XCTAssertTrue(indexed)

        // Seed M4 data and open plan.md so sidebar cache, baseline, and active selection exist.
        let anchor = try captureAnchor(in: planText, quote: "Important notes", surface: .markdownSource, revision: sha256(planText))
        _ = try await store.privateNoteStore.createNote(documentID: planDocID, anchor: anchor, body: "External drive private note")
        _ = try await store.sharedCommentStore.startThread(documentID: planDocID, anchor: anchor, body: "External drive shared note")
        _ = try await store.editorDraftStore.save(
            EditorDraft(
                documentID: planDocID,
                baseRawData: Data(planText.utf8),
                editedText: "# External Drive Plan\n\nLocal draft.\n",
                version: 1
            )
        )

        store.openDocument(planDocID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID, planDocID)

        let cachedDocsBeforeUnplug = try XCTUnwrap(store.documentsByLibrary[lib.id])
        let cachedTreeBeforeUnplug = try XCTUnwrap(store.folderTreesByLibrary[lib.id])
        let baselineBeforeUnplug = try XCTUnwrap(store.libraryBaselines[lib.id])

        // Simulate unplugging the external drive by moving the folder away so dirPath does not exist.
        try FileManager.default.moveItem(at: dirPath, to: unpluggedBackup)

        let liveLib = try XCTUnwrap(store.library(for: lib.id))
        XCTAssertEqual(
            LibraryRootIdentity.evaluateReconnect(for: liveLib, candidateURL: dirPath).match,
            .missing
        )

        // A failed restore must not switch selection or persist the requested path.
        store.banners.dismissBanner()
        let otherDocID = DocumentID(libraryID: lib.id, relativePath: "other.md")
        store.openDocument(otherDocID, recordHistory: false, userInitiated: false)
        XCTAssertEqual(store.currentDocumentID, planDocID)
        await store.loadTask?.value
        XCTAssertEqual(store.library(for: lib.id)?.lastDocumentID, planDocID)
        XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))
        XCTAssertNil(store.statusBanner)
        XCTAssertEqual(store.documentsByLibrary[lib.id], cachedDocsBeforeUnplug)
        XCTAssertEqual(store.folderTreesByLibrary[lib.id], cachedTreeBeforeUnplug)
        XCTAssertEqual(store.libraryBaselines[lib.id], baselineBeforeUnplug)
        XCTAssertEqual(store.currentDocumentID, planDocID)
        XCTAssertNil(store.loadedDocument)

        // User-initiated openDocument shows an unavailable banner (not a different-directory mismatch).
        store.openDocument(planDocID, recordHistory: false, userInitiated: true)
        await store.loadTask?.value
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(store.statusBanner?.message.contains("unavailable") == true)
        XCTAssertFalse(store.statusBanner?.message.contains("different directory") == true)
        XCTAssertFalse(store.statusBanner?.message.contains("original directory") == true)
        XCTAssertEqual(store.documentsByLibrary[lib.id], cachedDocsBeforeUnplug)

        // Attempting a non-off MCP grant while the drive is missing fails closed without wiping sidebar or claiming mismatch.
        store.banners.dismissBanner()
        XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: lib.id))
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertTrue(store.statusBanner?.message.contains("Could not share") == true)
        XCTAssertTrue(store.statusBanner?.message.contains("unavailable") == true)
        XCTAssertFalse(store.statusBanner?.message.contains("different directory") == true)
        XCTAssertFalse(store.statusBanner?.message.contains("original directory") == true)
        XCTAssertEqual(store.documentsByLibrary[lib.id], cachedDocsBeforeUnplug)
        XCTAssertEqual(store.folderTreesByLibrary[lib.id], cachedTreeBeforeUnplug)
        XCTAssertEqual(store.libraryBaselines[lib.id], baselineBeforeUnplug)
        XCTAssertEqual(store.currentDocumentID, planDocID)

        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertThrowsError(try serverView.authorize(libraryID: lib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }

        // Present-but-unverifiable cases (regular file or dangling leaf symlink at dirPath) stay `.unverifiable`
        // and block sharing. Ordinary offline handling would keep watching the path.
        func assertBlocked(line: UInt = #line) {
            XCTAssertEqual(
                LibraryRootIdentity.evaluateReconnect(for: liveLib, candidateURL: dirPath).match, .unverifiable, line: line
            )
            let decision = store.evaluateM4RootGuard(for: liveLib, candidateURL: dirPath, context: .mcpGrant)
            guard case .blocked(fingerprint: .unverifiable, message: _) = decision else {
                return XCTFail("Expected a blocked folder, got \(decision)", line: line)
            }
            XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: lib.id), line: line)
            XCTAssertEqual(store.blockedMismatchedRootByLibrary[lib.id]?.fingerprint, .unverifiable, line: line)
            XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, liveLib.rootIdentity, line: line)
        }
        try Data("not a directory".utf8).write(to: dirPath, options: .atomic)
        assertBlocked()
        try FileManager.default.removeItem(at: dirPath)

        try FileManager.default.createSymbolicLink(
            atPath: dirPath.path,
            withDestinationPath: workspace.appendingPathComponent("DoesNotExist").path
        )
        assertBlocked()
        try FileManager.default.removeItem(at: dirPath)

        // Remounting the original drive recovers cleanly with all M4 data preserved.
        try FileManager.default.moveItem(at: unpluggedBackup, to: dirPath)
        let scanner = LibrarySnapshotScanner()
        let remountedSnap = try await scanner.scanSnapshot(for: liveLib).get()
        await store.applySuccessfulSnapshot(remountedSnap, reconciliation: .empty(libraryID: lib.id), isInitialBaseline: false)
        XCTAssertFalse(store.offlineLibraryIDs.contains(lib.id))
        XCTAssertNil(store.blockedMismatchedRootByLibrary[lib.id])
        XCTAssertEqual(store.documentsByLibrary[lib.id]?.map(\.id), [planDocID])

        let retainedNotes = try await store.privateNoteStore.notes(for: planDocID)
        let retainedThreads = try await store.sharedCommentStore.threads(for: planDocID)
        let retainedDraft = await store.editorDraftStore.loadDraft(for: planDocID)
        XCTAssertEqual(retainedNotes.map(\.body), ["External drive private note"])
        XCTAssertEqual(retainedThreads.first?.messages.first?.body, "External drive shared note")
        XCTAssertEqual(retainedDraft?.editedText, "# External Drive Plan\n\nLocal draft.\n")
    }

    // MARK: - 7. Blocked Replaced Root Stops Monitoring & Suppresses Repeat Snapshots/Writes

    func testBlockedReplacedRootStopsMonitoringAndSuppressesRepeatSnapshotsAndWrites() async throws {
        let workspace = try makeTempDirectory(prefix: "M4BlockedRepeatSuppression")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("Repo", isDirectory: true)
        let backupOriginal = workspace.appendingPathComponent("RepoOriginal", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# Original Repo\n\nPinned paragraph.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirPath)

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
        let planDocID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        await store.lastMonitoringTask?.value
        let indexed = await waitUntil {
            await reviewStore.documentState(for: planDocID) != nil
        }
        XCTAssertTrue(indexed)
        let isMonitoringBeforeSwap = await store.changeMonitor.isMonitoring(libraryID: lib.id)
        XCTAssertTrue(isMonitoringBeforeSwap)

        let anchor = try captureAnchor(in: planAText, quote: "Pinned paragraph", surface: .markdownSource, revision: sha256(planAText))
        _ = try await store.privateNoteStore.createNote(documentID: planDocID, anchor: anchor, body: "Protected note")

        // Swap in-place with an unrelated directory.
        try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
        _ = try writeUTF8("# Replacement v1\n", to: "plan.md", in: dirPath)

        let scanner = LibrarySnapshotScanner()
        let snap1 = try await scanner.scanSnapshot(for: lib).get()
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: false)

        XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        let isMonitoringAfterBlock = await store.changeMonitor.isMonitoring(libraryID: lib.id)
        XCTAssertFalse(isMonitoringAfterBlock, "Monitoring must stop once a replaced root is blocked.")

        // The first block records the disconnection. Without it, the check for a repeat write proves nothing.
        let disconnected = await waitUntil { await reviewStore.documentState(for: planDocID)?.presence == .disconnected }
        XCTAssertTrue(disconnected)
        let libraryState = await reviewStore.libraryState(for: lib.id)
        XCTAssertEqual(libraryState?.connectionState.isConnected, false)

        // Observe commits from a separate SQLite connection.
        store.banners.dismissBanner()
        let observer = try XCTUnwrap(ReviewDatabase.open(at: reviewStore.stateFileURL, create: false))
        let versionAfterFirstBlock = try observer.dataVersion

        // Subsequent snapshots from the same blocked replacement must be suppressed (no store re-parse,
        // no redundant durable markLibraryDisconnected write, no repeat banner).
        _ = try writeUTF8("# Replacement v2\n", to: "plan.md", in: dirPath)
        let liveLib = try XCTUnwrap(store.library(for: lib.id))
        XCTAssertEqual(
            store.evaluateM4RootGuard(for: liveLib, candidateURL: dirPath, context: .automaticSnapshot),
            .alreadyBlocked
        )

        let snap2 = try await scanner.scanSnapshot(for: liveLib).get()
        await store.applySuccessfulSnapshot(snap2, reconciliation: nil, isInitialBaseline: false)

        XCTAssertNil(store.statusBanner, "Repeat snapshot for an already-blocked root must not re-show banner.")
        XCTAssertEqual(
            try observer.dataVersion,
            versionAfterFirstBlock,
            "Repeat snapshot for an already-blocked root must not rewrite ReviewInboxStore."
        )
        let stillStoppedAfterRepeat = await store.changeMonitor.isMonitoring(libraryID: lib.id)
        XCTAssertFalse(stillStoppedAfterRepeat)

        // Inbox refresh must not restart monitoring on a blocked library.
        store.refreshReviewInbox()
        await store.refreshReviewInboxTask?.value
        let stillStoppedAfterInboxRefresh = await store.changeMonitor.isMonitoring(libraryID: lib.id)
        XCTAssertFalse(stillStoppedAfterInboxRefresh)

        // Explicit reconnect to the original folder resumes monitoring and keeps M4 data intact.
        store.reconnectLibrary(id: lib.id, to: backupOriginal)
        await store.lastMonitoringTask?.value
        let resumedAfterReconnect = await store.changeMonitor.isMonitoring(libraryID: lib.id)
        XCTAssertTrue(resumedAfterReconnect)
        let notes = try await store.privateNoteStore.notes(for: planDocID)
        XCTAssertEqual(notes.map(\.body), ["Protected note"])
    }

    // MARK: - 8. Clean Root Replacement Clears Old ReviewInboxStore & Monitor Baselines Across All Paths

    func testCleanRootReplacementResetsReviewInboxStoreAndMonitorBaselinesAcrossAllPaths() async throws {
        enum ObservationPath: CaseIterable {
            case automaticSnapshot
            case monitorRescan
            case mcpGrant
            case openDocument
            case reconnectLibrary
        }

        for path in ObservationPath.allCases {
            let workspace = try makeTempDirectory(prefix: "M4CleanReset-\(path)")
            defer { try? FileManager.default.removeItem(at: workspace) }

            let dirPath = workspace.appendingPathComponent("CleanWorkspace", isDirectory: true)
            let backupA = workspace.appendingPathComponent("CleanWorkspaceBackupA", isDirectory: true)
            let separateB = workspace.appendingPathComponent("CleanWorkspaceSeparateB", isDirectory: true)
            let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

            let planAText = "# Old Directory Plan\n\nOld retained content that must not leak.\n"
            let oldOnlyText = "# Old Only\n\nExists only in DirA.\n"
            let planBText = "# Replacement Directory Plan\n\nFresh unrelated content.\n"
            let newOnlyText = "# New Only\n\nExists only in DirB.\n"
            _ = try writeUTF8(planAText, to: "plan.md", in: dirPath)
            _ = try writeUTF8(oldOnlyText, to: "old-only.md", in: dirPath)

            let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }

            let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
            let planDocID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
            let oldOnlyDocID = DocumentID(libraryID: lib.id, relativePath: "old-only.md")
            let newOnlyDocID = DocumentID(libraryID: lib.id, relativePath: "new-only.md")
            await store.lastMonitoringTask?.value
            let indexed = await waitUntil {
                guard await reviewStore.documentState(for: planDocID) != nil else { return false }
                return await reviewStore.documentState(for: oldOnlyDocID) != nil
            }
            XCTAssertTrue(indexed, "Path \(path): initial baseline should index DirA.")

            // Populate ReviewInboxStore (retained last-read source + Inbox submission) with NO M4 data.
            let planARev = sha256(planAText)
            _ = try await reviewStore.markRead(
                documentID: planDocID,
                expectedRevision: planARev,
                sourceText: planAText
            )
            _ = try await reviewStore.applyReviewRequest(
                documentID: planDocID,
                expectedRevision: planARev
            )
            await store.refreshReviewInboxFromStore()
            let retainedBefore = await reviewStore.retainedLastReadSource(for: planDocID)
            XCTAssertEqual(retainedBefore?.text, planAText)
            XCTAssertEqual(store.reviewInboxEntries.map(\.documentID), [planDocID])

            let edits = AgentEditStore(stateURL: store.mcpAccessStore.stateURL)
            try FileManager.default.createDirectory(at: edits.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode([lib.id, UUID()].map {
                AgentEdit(id: UUID(), libraryID: $0, path: "plan.md", operation: .update, previousRevision: nil,
                          resultingRevision: planARev, timestamp: Date(), metadata: nil)
            }).write(to: edits.fileURL)
            XCTAssertEqual(try edits.records().count, 2)

            let scanner = LibrarySnapshotScanner()
            let snapA = try await scanner.scanSnapshot(for: lib).get()

            // Prepare unrelated DirB with overlapping `plan.md` and distinct `new-only.md`.
            let targetDirB: URL
            if path == .reconnectLibrary {
                _ = try writeUTF8(planBText, to: "plan.md", in: separateB)
                _ = try writeUTF8(newOnlyText, to: "new-only.md", in: separateB)
                targetDirB = separateB
            } else {
                try FileManager.default.moveItem(at: dirPath, to: backupA)
                _ = try writeUTF8(planBText, to: "plan.md", in: dirPath)
                _ = try writeUTF8(newOnlyText, to: "new-only.md", in: dirPath)
                targetDirB = dirPath
            }

            let expectedIdentityB = try XCTUnwrap(LibraryRootIdentity.capture(at: targetDirB))

            switch path {
            case .automaticSnapshot:
                let snapB = try await scanner.scanSnapshot(for: lib).get()
                let recAB = LibraryReconciler.reconcile(previous: snapA, current: snapB)
                await store.applySuccessfulSnapshot(snapB, reconciliation: recAB, isInitialBaseline: false)

            case .monitorRescan:
                // The real scanner refuses the new folder first. The app then resets and asks for a fresh scan.
                _ = await store.changeMonitor.rescan(libraryID: lib.id)

            case .mcpGrant:
                XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: lib.id))
                await store.cleanReplacementResetTasks[lib.id]?.value

            case .openDocument:
                store.openDocument(planDocID, recordHistory: false, userInitiated: true)
                await store.loadTask?.value
                await store.cleanReplacementResetTasks[lib.id]?.value

            case .reconnectLibrary:
                store.reconnectLibrary(id: lib.id, to: separateB)
                await store.lastMonitoringTask?.value
            }

            let expectedPlanBRev = sha256(planBText)
            let rebaselined = await waitUntil {
                let state = await reviewStore.documentState(for: planDocID)
                guard state?.currentRevision == expectedPlanBRev else { return false }
                return await reviewStore.documentState(for: newOnlyDocID) != nil
            }
            XCTAssertTrue(rebaselined, "Path \(path): replacement folder should establish a fresh baseline.")

            // Inbox and the change monitor keep separate baselines. An old entry in either could report false changes.
            let expectedRevisions = [planDocID: expectedPlanBRev, newOnlyDocID: sha256(newOnlyText)]
            let published = await waitUntil {
                store.libraryBaselines[lib.id]?.documents.mapValues(\.revision) == expectedRevisions
            }
            XCTAssertTrue(published, "Path \(path): the saved baseline must describe only the new folder.")
            if path == .monitorRescan {
                let watched = await waitUntil {
                    await store.changeMonitor.baseline(for: lib.id)?.documents.mapValues(\.revision) == expectedRevisions
                }
                XCTAssertTrue(watched, "The monitor must start over with the new folder.")
                let cleared = await waitUntil { store.reviewInboxEntries.isEmpty }
                XCTAssertTrue(cleared)
            }

            XCTAssertEqual(store.library(for: lib.id)?.rootIdentity, expectedIdentityB)
            XCTAssertTrue(store.reviewInboxEntries.isEmpty, "Path \(path): old Inbox entries must be cleared.")
            let remaining = try edits.records()
            XCTAssertEqual(remaining.count, 1, "Path \(path): other libraries keep their edits.")
            XCTAssertFalse(remaining.contains { $0.libraryID == lib.id }, "Path \(path): old agent edits must be cleared.")

            let oldOnlyState = await reviewStore.documentState(for: oldOnlyDocID)
            XCTAssertNil(oldOnlyState, "Path \(path): old directory files must not linger as deleted tombstones.")

            let retainedAfter = await reviewStore.retainedLastReadSource(for: planDocID)
            XCTAssertNil(retainedAfter, "Path \(path): old retained last-read source must not leak into DirB.")

            let rawPlanBState = await reviewStore.documentState(for: planDocID)
            let planBState = try XCTUnwrap(rawPlanBState)
            XCTAssertEqual(planBState.origin, .baseline, "Path \(path): DirB plan.md must start as fresh baseline.")
            XCTAssertEqual(planBState.status, .baseline)
            XCTAssertEqual(planBState.revisionGeneration, 0)
            XCTAssertNil(planBState.lastReadRevision)
            XCTAssertNil(planBState.lastReviewRequestedRevision)
            XCTAssertFalse(planBState.isPendingInInbox)
            XCTAssertFalse(planBState.hasChangesSinceLastRead)
        }
    }

    func testFailedReplacementSaveKeepsOldEditsAndRefreshRetries() async throws {
        let workspace = try makeTempDirectory(prefix: "M4FailedIdentitySave")
        let support = workspace.appendingPathComponent("Support", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
            try? FileManager.default.removeItem(at: workspace)
        }
        let root = workspace.appendingPathComponent("Plans", isDirectory: true)
        try writeUTF8("# Old\n", to: "old.md", in: root)
        let (store, persistence, _) = try makeStore(appSupportDir: support)
        defer { store.shutdownMonitoring() }
        let id = try XCTUnwrap(store.addLibrary(url: root)).id
        func names() -> [String] { store.documentsByLibrary[id]?.map(\.relativePath) ?? [] }
        let indexed = await waitUntil { names() == ["old.md"] }
        XCTAssertTrue(indexed)
        store.saveImmediately()
        let library = try XCTUnwrap(store.library(for: id))
        XCTAssertNotNil(library.rootIdentity)

        let edits = AgentEditStore(stateURL: store.mcpAccessStore.stateURL)
        func record(_ path: String) throws {
            try edits.append(DocumentWriteResult(
                libraryID: id, path: path, format: .markdown, operation: .create, preview: false, applied: true,
                previousRevision: nil, revision: sha256(path), byteCount: 1, diff: DocumentWriteDiff(
                    unifiedDiff: "", truncated: false, addedLines: 1, removedLines: 0, totalHunks: 1,
                    hasChanges: true, priorBytes: 0, newBytes: 1
                )
            ), in: library, metadata: nil)
        }
        try record("old.md")
        // Load the old edits into Changes, then leave it before the folder is replaced.
        store.selectRecentlyChanged()
        let listed = await waitUntil { store.recentFeed.contains { $0.agentName != nil } }
        XCTAssertTrue(listed)
        store.selectReviewInbox()

        // The activity folder stays writable, so only saving the registration fails.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: support.path)
        try FileManager.default.moveItem(at: root, to: workspace.appendingPathComponent("Old"))
        try writeUTF8("# New\n", to: "new.md", in: root)
        store.scanLibrary(id: id)
        let paused = await waitUntil {
            store.offlineLibraryIDs.contains(id) && store.statusBanner?.message.contains("Refresh") == true
        }
        XCTAssertTrue(paused)
        // The folder stays watched, so a plain rescan would report no change. Refresh has to start over.
        let monitoring = await store.changeMonitor.isMonitoring(libraryID: id)
        XCTAssertTrue(monitoring)
        XCTAssertFalse(names().contains("new.md"))
        XCTAssertEqual(store.library(for: id)?.rootIdentity, library.rootIdentity)
        XCTAssertNil(store.library(for: id)?.pendingReviewReset)
        try record("delayed.md")
        XCTAssertEqual(try edits.records().map(\.path), ["old.md", "delayed.md"])

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: support.path)
        store.refreshAllLibraries()
        let recovered = await waitUntil { names() == ["new.md"] && !store.offlineLibraryIDs.contains(id) }
        XCTAssertTrue(recovered)
        // Checked before any new history read can finish.
        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentFeed.map(\.relativePath), ["new.md"])
        XCTAssertNil(store.recentFeed.first?.agentName)
        XCTAssertEqual(persistence.load().libraries.first?.rootIdentity, LibraryRootIdentity.capture(at: root))
        XCTAssertTrue(try edits.records().isEmpty)
        try record("delayed.md")
        XCTAssertTrue(try edits.records().isEmpty)
    }

    func testFailedReconnectStopsScanningAndRetriesReplacementReset() async throws {
        for refresh in [true, false] {
            let root = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let original = root.appendingPathComponent("Original")
            let replacement = root.appendingPathComponent("Replacement")
            try writeUTF8("Old", to: "Plan.md", in: original)
            try writeUTF8("New", to: "Plan.md", in: replacement)
            let library = LibraryRecord(displayName: "Plans", rootPath: original.path, rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: original)))
            let (store, persistence, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
            defer { store.shutdownMonitoring() }
            let queue = MCPReviewQueue(stateURL: persistence.fileURL)
            _ = try await store.changeMonitor.startMonitoring(library).get()
            store.reconnectLibrary(id: library.id, to: replacement)
            // Block the queued reset before the main actor yields.
            if FileManager.default.fileExists(atPath: queue.lockFileURL.path) { try FileManager.default.removeItem(at: queue.lockFileURL) }
            try FileManager.default.createDirectory(at: queue.lockFileURL, withIntermediateDirectories: true)
            await store.lastMonitoringTask?.value
            XCTAssertTrue(store.offlineLibraryIDs.contains(library.id))
            XCTAssertFalse(store.scanningLibraryIDs.contains(library.id))
            XCTAssertEqual(store.cleanReplacementResetState[library.id], .needsReviewResetAndBaseline)
            store.librariesNeedingFreshScan.insert(library.id)
            var results: [Bool] = []
            store.scanLibrary(id: library.id) { results.append($0) }
            await store.lastMonitoringTask?.value
            XCTAssertEqual(results, [false])
            XCTAssertTrue(store.librariesNeedingFreshScan.contains(library.id))
            store.refreshOfflineLibraries([library.id])
            await store.lastMonitoringTask?.value
            XCTAssertFalse(store.scanningLibraryIDs.contains(library.id))
            XCTAssertTrue(store.statusBanner?.message.contains("Reconnect the folder to try again") == true)
            try FileManager.default.removeItem(at: queue.lockFileURL)
            if refresh { store.refreshOfflineLibraries([library.id]) }
            else { store.reconnectLibrary(id: library.id, to: replacement) }
            await store.lastMonitoringTask?.value
            XCTAssertNil(store.library(for: library.id)?.pendingReviewReset)
            let snapshot = await store.changeMonitor.snapshot(for: library.id)
            XCTAssertEqual(snapshot?.documents.values.first?.revision, sha256("New"))
        }
    }

    func testInterruptedReplacementRetriesFailedQueueResetBeforeIdenticalFileCanBeReviewed() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let support = workspace.appendingPathComponent("Support")
        let original = workspace.appendingPathComponent("Original", isDirectory: true)
        let replacement = workspace.appendingPathComponent("Replacement", isDirectory: true)
        let text = "# Identical\n"
        try writeUTF8(text, to: "plan.md", in: original)
        try writeUTF8(text, to: "plan.md", in: replacement)
        let library = LibraryRecord(displayName: "Plans", rootPath: original.path,
                                    rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: original)))
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let revision = sha256(text)
        let scanner = LibrarySnapshotScanner()
        let (store, persistence, inbox) = try makeStore(appSupportDir: support, libraries: [library])
        let initial = try await scanner.scanSnapshot(for: library).get()
        await store.applySuccessfulSnapshot(initial, reconciliation: nil, isInitialBaseline: true)
        _ = try await inbox.markRead(documentID: id, expectedRevision: revision, sourceText: text)
        _ = try await inbox.applyReviewRequest(documentID: id, expectedRevision: revision)
        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try queue.submit(library: library, path: id.relativePath, revision: revision))

        // No suspension between reconnect and shutdown. The reset task cannot have run yet.
        store.reconnectLibrary(id: library.id, to: replacement)
        store.shutdownMonitoring()
        XCTAssertEqual(persistence.load().libraries.first?.pendingReviewReset, .queueAndInbox)
        try FileManager.default.removeItem(at: queue.lockFileURL)
        try FileManager.default.createDirectory(at: queue.lockFileURL, withIntermediateDirectories: false)
        let failed = try makeStore(appSupportDir: support).store
        await failed.cleanReplacementResetTasks[library.id]?.value
        XCTAssertTrue(failed.offlineLibraryIDs.contains(library.id))
        XCTAssertFalse(failed.setMCPAccessLevel(.readWrite, for: library.id))
        try FileManager.default.removeItem(at: queue.lockFileURL)
        await failed.drainMCPReviewQueue()
        await failed.refreshReviewInboxFromStore()
        XCTAssertTrue(failed.reviewInboxEntries.isEmpty)
        XCTAssertEqual(try queue.pendingRequests().count, 1)
        XCTAssertEqual(persistence.load().libraries.first?.pendingReviewReset, .queueAndInbox)
        failed.shutdownMonitoring()

        let (reopened, _, recoveredInbox) = try makeStore(appSupportDir: support)
        defer { reopened.shutdownMonitoring() }
        await reopened.cleanReplacementResetTasks[library.id]?.value
        let current = try XCTUnwrap(reopened.library(for: library.id))
        let snapshot = try await scanner.scanSnapshot(for: current).get()
        await reopened.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        await reopened.drainMCPReviewQueue()
        let saved = try XCTUnwrap(persistence.load().libraries.first { $0.id == library.id })
        XCTAssertEqual(saved.rootIdentity, LibraryRootIdentity.capture(at: replacement))
        XCTAssertNil(saved.pendingReviewReset)
        XCTAssertTrue(try queue.pendingRequests().isEmpty)
        let state = await recoveredInbox.documentState(for: id)
        XCTAssertEqual(state?.status, .baseline)
        XCTAssertNil(state?.lastReadRevision)
        XCTAssertTrue(reopened.reviewInboxEntries.isEmpty)
    }

    func testDeletionWhileClosedHidesSharedCommentsWithEitherBaselineMissing() async throws {
        for missingMonitor in [true, false] {
            let workspace = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: workspace) }
            let support = workspace.appendingPathComponent("Support")
            let root = workspace.appendingPathComponent("Plans", isDirectory: true)
            let text = "# Rollback\n"
            let file = try writeUTF8(text, to: "plan.md", in: root)
            let library = LibraryRecord(displayName: "Plans", rootPath: root.path,
                                        rootIdentity: try XCTUnwrap(LibraryRootIdentity.capture(at: root)))
            let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
            let scanner = LibrarySnapshotScanner()
            let before = try await scanner.scanSnapshot(for: library).get()
            let (store, _, inbox) = try makeStore(appSupportDir: support, libraries: [library])
            await store.applySuccessfulSnapshot(before, reconciliation: nil, isInitialBaseline: true)
            let anchor = try captureAnchor(in: text, quote: "Rollback", surface: .markdownSource, revision: sha256(text))
            _ = try await store.sharedCommentStore.startThread(documentID: id, anchor: anchor, body: "Old feedback")
            store.saveImmediately()
            store.shutdownMonitoring()
            if !missingMonitor { try await inbox.removeLibrary(library.id) }
            try FileManager.default.removeItem(at: file)

            let reopened = try makeStore(appSupportDir: support, libraries: [library],
                                         baselines: missingMonitor ? [:] : [library.id: before.baseline]).store
            defer { reopened.shutdownMonitoring() }
            let absent = try await scanner.scanSnapshot(for: library).get()
            await reopened.applySuccessfulSnapshot(absent,
                                                   reconciliation: missingMonitor ? nil : LibraryReconciler.reconcile(previous: before, current: absent),
                                                   isInitialBaseline: missingMonitor)
            let hidden = try await reopened.sharedCommentStore.threads(for: id)
            XCTAssertTrue(hidden.isEmpty)
            try writeUTF8(text, to: "plan.md", in: root)
            let returned = try await scanner.scanSnapshot(for: library).get()
            await reopened.applySuccessfulSnapshot(returned,
                                                   reconciliation: LibraryReconciler.reconcile(previous: absent, current: returned),
                                                   isInitialBaseline: false)
            let visible = try await reopened.sharedCommentStore.threads(for: id)
            XCTAssertTrue(visible.isEmpty)
        }
    }
}
