import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class M4ReplacedRootTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "M4ReplacedRootTests") throws -> URL {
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

    private func sha256(_ text: String) -> String {
        DocumentRevisionHasher.sha256Hex(data: Data(text.utf8))
    }

    private func makeAnchor(quote: String, in text: String, revision: String) throws -> TextQuoteAnchor {
        let nsText = text as NSString
        let range = nsText.range(of: quote)
        XCTAssertNotEqual(range.location, NSNotFound)
        return try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: text,
                range: range,
                surface: .markdownSource,
                revision: revision
            )
        )
    }

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = [],
        currentDocument: DocumentID? = nil,
        baselines: [UUID: LibraryBaseline] = [:],
        autoLaunchRestore: Bool = false
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty || !baselines.isEmpty || currentDocument != nil {
            try persistence.save(
                AppStateSnapshot(
                    libraries: libraries,
                    selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                    currentDocument: currentDocument,
                    appearance: .default,
                    libraryBaselines: baselines
                )
            )
        }
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: LibraryChangeMonitor(),
            reviewInboxStore: reviewStore,
            autoLaunchRestore: autoLaunchRestore
        )
        return (store, persistence, reviewStore)
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        pollIntervalMilliseconds: Int = 20,
        condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(pollIntervalMilliseconds))
        }
        return await condition()
    }

    // MARK: - 1. Automatic Snapshot Blocks Replaced Root With M4 State & Recovers on Original Restore

    func testInPlaceReplacedRootBlocksAutomaticSnapshotPreservesM4DataAndRecoversOnOriginalRestore() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReplacedSnapshot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("Workspace", isDirectory: true)
        let backupOriginal = workspace.appendingPathComponent("WorkspaceOriginalBackup", isDirectory: true)
        let movedImpostor = workspace.appendingPathComponent("WorkspaceImpostorMoved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)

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
        let planAnchor = try makeAnchor(quote: "Confidential migration", in: planAText, revision: sha256(planAText))
        let extraAnchor = try makeAnchor(quote: "Private runbook", in: extraAText, revision: sha256(extraAText))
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
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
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
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)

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
            let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport)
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

            let anchor = try makeAnchor(quote: "Alpha private details", in: planAText, revision: sha256(planAText))
            let extraAnchor = try makeAnchor(quote: "Only in Alpha", in: extraAText, revision: sha256(extraAText))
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
            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libID))
            store.saveImmediately()
        }

        // Replace directory in-place while app is closed.
        try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        _ = try writeUTF8(planBText, to: "plan.md", in: dirPath)

        // Relaunch with autoLaunchRestore enabled (restores currentDocument + starts cold-start monitoring).
        let (relaunched, persistence, _) = try makeStore(appSupportDir: appSupport, autoLaunchRestore: true)
        defer { relaunched.shutdownMonitoring() }

        await relaunched.restoreOnLaunchTask?.value
        await relaunched.loadTask?.value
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
    }

    // MARK: - 3. Non-Off MCP Grant Blocks Replaced Root With M4 State While Revoke Still Works

    func testSetMCPAccessLevelBlocksReplacedRootWithM4StateBeforeReconnectWhileRevokeStillWorks() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReplacedMCPGrant")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirPath = workspace.appendingPathComponent("SharedProject", isDirectory: true)
        let backupOriginal = workspace.appendingPathComponent("SharedProjectBackup", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)

        let planAText = "# Secret Spec\n\nInternal rollback sequence.\n"
        let planBText = "# Replacement Spec\n\nPublic roadmap.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirPath)

        let originalIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: dirPath))
        let (store, persistence, _) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirPath))
        let docID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        await store.lastMonitoringTask?.value

        let anchor = try makeAnchor(quote: "Internal rollback", in: planAText, revision: sha256(planAText))
        _ = try await store.privateNoteStore.createNote(documentID: docID, anchor: anchor, body: "Private secret")
        _ = try await store.sharedCommentStore.startThread(documentID: docID, anchor: anchor, body: "DirA shared feedback")
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: lib.id))

        // Open A/plan.md before swap to also verify stale loaded document is cleared on blocked grant.
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await store.loadTask?.value
        XCTAssertEqual(store.loadedDocument?.id, docID)

        // Swap the folder in-place at the registered path.
        try FileManager.default.moveItem(at: dirPath, to: backupOriginal)
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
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

        // Attempting to re-grant while impostor is still mounted continues to fail closed.
        XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: lib.id))
        XCTAssertEqual(store.mcpAccessLevel(for: lib.id), .off)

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
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)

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
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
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

        try FileManager.default.moveItem(at: dirPath, to: backupB)
        try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
        _ = try writeUTF8(docCText, to: "third.md", in: dirPath)
        let identityC = try XCTUnwrap(LibraryRootIdentity.capture(at: dirPath))

        let scanner = LibrarySnapshotScanner()
        let liveLib = try XCTUnwrap(store.library(for: lib.id))
        let snapC = try await scanner.scanSnapshot(for: liveLib).get()
        await store.applySuccessfulSnapshot(snapC, reconciliation: nil, isInitialBaseline: false)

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
        let workspace = try makeTempDirectory(prefix: "M4ReplacedCorruptAndDraft")
        defer { try? FileManager.default.removeItem(at: workspace) }

        // Subcase A: Corrupted notes.json blocks replaced-root snapshot and grant, while same-root happy path still works.
        do {
            let appSupport = workspace.appendingPathComponent("CorruptSupport", isDirectory: true)
            let dirPath = workspace.appendingPathComponent("CorruptRoot", isDirectory: true)
            let backupOriginal = workspace.appendingPathComponent("CorruptOriginal", isDirectory: true)
            let movedImpostor = workspace.appendingPathComponent("CorruptImpostor", isDirectory: true)
            try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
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
            try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
            _ = try writeUTF8("# Impostor\n", to: "plan.md", in: dirPath)

            XCTAssertFalse(store.setMCPAccessLevel(.readWrite, for: lib.id))
            XCTAssertEqual(store.statusBanner?.kind, .warning)
            XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))

            let scanner = LibrarySnapshotScanner()
            let snapImpostor = try await scanner.scanSnapshot(for: lib).get()
            await store.applySuccessfulSnapshot(snapImpostor, reconciliation: nil, isInitialBaseline: false)
            XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))
            XCTAssertNil(store.documentsByLibrary[lib.id])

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
            try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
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
            try FileManager.default.createDirectory(at: dirPath, withIntermediateDirectories: true)
            _ = try writeUTF8("# Impostor\n", to: "plan.md", in: dirPath)

            XCTAssertFalse(store.setMCPAccessLevel(.readOnly, for: lib.id))
            XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))

            let scanner = LibrarySnapshotScanner()
            let snapImpostor = try await scanner.scanSnapshot(for: lib).get()
            await store.applySuccessfulSnapshot(snapImpostor, reconciliation: nil, isInitialBaseline: false)
            XCTAssertTrue(store.offlineLibraryIDs.contains(lib.id))

            let draft = await store.editorDraftStore.loadDraft(for: docID)
            XCTAssertEqual(draft?.editedText, "# Drafted Plan\n\nUnpublished local edit.\n")
        }
    }
}
