import Darwin
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class M4ReconnectTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    func testReconnectKeepsCollectionScopeWhenTwoLibrariesHaveTheSameNotePath() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let vault = workspace.appendingPathComponent("Northlight")
        let other = workspace.appendingPathComponent("Studio")
        let moved = workspace.appendingPathComponent("New location")
        let path = "Trips/Iceland.md"
        let text = "# Northlight\n\n- [ ] Pack #trip/north\n"
        let studioText = "# Studio\n\n- [ ] Develop #trip\n"
        try writeUTF8(text, to: path, in: vault)
        let duplicate = try writeUTF8(studioText, to: path, in: other)
        let libraries = [vault, other].map {
            LibraryRecord(displayName: $0.lastPathComponent, rootPath: $0.path, rootIdentity: LibraryRootIdentity.capture(at: $0))
        }
        let id = DocumentID(libraryID: libraries[0].id, relativePath: path)
        let search = SavedSearch(name: "Packing", query: "tag:trip has:task", scope: .library(id.libraryID))
        var snapshot = AppStateSnapshot(libraries: libraries, selectedSidebar: .collection(search.id), currentDocument: id)
        snapshot.savedSearches = [search]
        let persistence = PersistenceStore(fileURL: workspace.appendingPathComponent("Support/state.json"))
        try persistence.save(snapshot)
        try FileManager.default.moveItem(at: vault, to: moved)

        let store = AppStore(persistence: persistence)
        defer { store.shutdownMonitoring() }
        let offline = await waitUntil {
            store.offlineLibraryIDs.contains(id.libraryID) && store.documentsByLibrary[libraries[1].id]?.count == 1
        }
        XCTAssertTrue(offline)
        XCTAssertEqual(store.activeCollection, search)
        XCTAssertEqual(store.currentDocumentID, id)
        XCTAssertNil(store.loadedDocument)
        XCTAssertTrue(store.visibleDocuments.isEmpty)

        store.reconnectLibrary(id: id.libraryID, to: moved)
        let restored = await waitUntil {
            store.loadedDocument?.id == id && store.visibleDocuments.map(\.id) == [id]
        }
        XCTAssertTrue(restored)
        XCTAssertEqual(store.currentDocumentID, id)
        XCTAssertEqual(store.loadedDocument?.sourceText, text)
        XCTAssertEqual(store.activeCollection, search)
        let saved = persistence.load()
        XCTAssertEqual(saved.selectedSidebar, .collection(search.id))
        XCTAssertEqual(saved.savedSearches, [search])
        XCTAssertEqual(try Data(contentsOf: moved.appendingPathComponent(path)), Data(text.utf8))
        XCTAssertEqual(try Data(contentsOf: duplicate), Data(studioText.utf8))
    }

    func testFailedIdentityCaptureDoesNotRegisterOrSaveLibrary() throws {
        let workspace = try makeTempDirectory(prefix: "MissingRootIdentity")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let (store, persistence, _) = try makeStore(appSupportDir: workspace.appendingPathComponent("Support"))
        defer { store.shutdownMonitoring() }
        store.saveImmediately()
        let before = try Data(contentsOf: persistence.fileURL)
        let selection = store.selectedSidebar
        var attempted = false
        let added = store.addLibrary(url: root, customName: nil) { _ in
            attempted = true
            return nil
        }
        XCTAssertTrue(attempted)
        XCTAssertNil(added)
        XCTAssertTrue(store.libraries.isEmpty)
        XCTAssertEqual(store.selectedSidebar, selection)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(try Data(contentsOf: persistence.fileURL), before)
    }

    /// Waits for the first scan and for Inbox to know the note.
    private func waitForInitialReview(
        of id: DocumentID, in store: AppStore, _ reviewStore: ReviewInboxStore,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        await store.lastMonitoringTask?.value
        let indexed = await waitUntil { await reviewStore.documentState(for: id) != nil }
        XCTAssertTrue(indexed, file: file, line: line)
    }

    // MARK: - 1. Safe Real Moved Root Across Relaunch

    func testSafeRealMovedRootPreservesM4DataAcrossRelaunchAndRevokesMCPGrant() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectMoved")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirA = workspace.appendingPathComponent("DirA", isDirectory: true)
        let dirAMoved = workspace.appendingPathComponent("DirAMoved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planText = "# Migration Plan\n\nRoll back using snapshot restore.\n"
        let extraText = "# Extra Notes\n\nKeep private checklist.\n"
        _ = try writeUTF8(planText, to: "plan.md", in: dirA)
        _ = try writeUTF8(extraText, to: "extra.md", in: dirA)

        let originalIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: dirA))
        let libID: UUID
        let planDocID: DocumentID
        let extraDocID: DocumentID
        let approvedAuthority: DocumentRevisionAuthority

        do {
            let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }

            let lib = try XCTUnwrap(store.addLibrary(url: dirA))
            libID = lib.id
            planDocID = DocumentID(libraryID: libID, relativePath: "plan.md")
            extraDocID = DocumentID(libraryID: libID, relativePath: "extra.md")
            XCTAssertEqual(lib.rootIdentity, originalIdentity)

            await waitForInitialReview(of: planDocID, in: store, reviewStore)

            let planAnchor = try captureAnchor(in: planText, quote: "snapshot restore", surface: .markdownSource, revision: sha256(planText))
            let extraAnchor = try captureAnchor(in: extraText, quote: "private checklist", surface: .markdownSource, revision: sha256(extraText))
            _ = try await store.privateNoteStore.createNote(documentID: planDocID, anchor: planAnchor, body: "Private plan note")
            _ = try await store.privateNoteStore.createNote(documentID: extraDocID, anchor: extraAnchor, body: "Private extra note")
            _ = try await store.sharedCommentStore.startThread(documentID: planDocID, anchor: planAnchor, body: "Shared rollout question")

            let revisionStore = try XCTUnwrap(store.revisionReviewStore)
            let rawReviewState = await reviewStore.documentState(for: planDocID)
            let reviewState = try XCTUnwrap(rawReviewState)
            approvedAuthority = DocumentRevisionAuthority(reviewState: reviewState)
            _ = try await revisionStore.captureBaselineIfNeeded(
                for: reviewState,
                expected: approvedAuthority,
                sourceText: planText,
                trigger: .reviewStarted
            )
            _ = try await revisionStore.approveByHuman(for: reviewState, expected: approvedAuthority)

            _ = try await store.editorDraftStore.save(
                EditorDraft(
                    documentID: planDocID,
                    baseRawData: Data(planText.utf8),
                    editedText: "# Migration Plan\n\nLocal draft edit.\n",
                    version: 1
                )
            )

            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libID))
            store.saveImmediately()
        }

        // Move folder on disk while app is closed so old root is unavailable on relaunch.
        try FileManager.default.moveItem(at: dirA, to: dirAMoved)

        let (relaunched, persistence, relaunchedReviews) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }

        let savedReconcile = await relaunchedReviews.libraryState(for: libID)?.lastReconciledAt
        XCTAssertNotNil(savedReconcile)
        relaunched.reconnectLibrary(id: libID, to: dirAMoved)
        await relaunched.lastMonitoringTask?.value
        let reconciled = await waitUntil {
            relaunched.documentsByLibrary[libID]?.contains(where: { $0.id == planDocID }) == true
        }
        XCTAssertTrue(reconciled)

        let canonicalMovedPath = LibraryFileSystem.canonicalDirectoryURL(for: dirAMoved).path
        XCTAssertEqual(relaunched.library(for: libID)?.rootPath, canonicalMovedPath)
        XCTAssertEqual(relaunched.library(for: libID)?.rootIdentity?.matches(originalIdentity), true)

        // M3 contract: reconnecting must still revoke prior MCP grants.
        XCTAssertEqual(relaunched.mcpAccessLevel(for: libID), .off)
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        XCTAssertThrowsError(try serverView.authorize(libraryID: libID, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }

        // All M4 data must survive the real moved-root reconnect intact.
        let notesPlan = try await relaunched.privateNoteStore.notes(for: planDocID)
        let notesExtra = try await relaunched.privateNoteStore.notes(for: extraDocID)
        XCTAssertEqual(notesPlan.map(\.body), ["Private plan note"])
        XCTAssertEqual(notesExtra.map(\.body), ["Private extra note"])

        let threadsPlan = try await relaunched.sharedCommentStore.threads(for: planDocID)
        XCTAssertEqual(threadsPlan.count, 1)
        XCTAssertEqual(threadsPlan.first?.messages.first?.body, "Shared rollout question")

        let revisionStore = try XCTUnwrap(relaunched.revisionReviewStore)
        let baseline = await revisionStore.baseline(for: planDocID)
        XCTAssertEqual(baseline?.authority.revision, sha256(planText))
        // The approval has to match the note Inbox knows now, not only the authority saved before the move.
        let reviewed = await waitUntil {
            await relaunchedReviews.libraryState(for: libID)?.lastReconciledAt != savedReconcile
        }
        XCTAssertTrue(reviewed, "Inbox never read the moved folder")
        let liveState = await relaunchedReviews.documentState(for: planDocID)
        let reviewState = try XCTUnwrap(liveState)
        XCTAssertEqual(DocumentRevisionAuthority(reviewState: reviewState), approvedAuthority)
        let approvalStatus = await revisionStore.currentApprovalStatus(for: reviewState)
        XCTAssertTrue(approvalStatus.isApproved)

        let draft = await relaunched.editorDraftStore.loadDraft(for: planDocID)
        XCTAssertEqual(draft?.editedText, "# Migration Plan\n\nLocal draft edit.\n")

        // After explicit re-grant on the moved folder, MCP feedback exposes shared threads only.
        XCTAssertTrue(relaunched.setMCPAccessLevel(.readOnly, for: libID))
        let feedback = MCPFeedbackService(accessStore: serverView, commentStore: relaunched.sharedCommentStore)
        let response = try await feedback.getComments(MCPGetCommentsRequest(libraryID: libID, path: "plan.md"))
        XCTAssertEqual(response.threads.count, 1)
        XCTAssertEqual(response.threads.first?.messages.first?.body, "Shared rollout question")
    }

    // MARK: - 2. Different Root With Same Relative Path Fails Closed (Online, Offline & Relaunch)

    func testDifferentRootWithSameRelativePathFailsClosedPreservesDataAndRegistration() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectDifferentRoot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirA = workspace.appendingPathComponent("DirA", isDirectory: true)
        let dirB = workspace.appendingPathComponent("DirB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# DirA Plan\n\nConfidential architecture details.\n"
        let extraAText = "# DirA Extra\n\nOnly exists in DirA.\n"
        let planBText = "# DirB Plan\n\nUnrelated workspace plan.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirA)
        _ = try writeUTF8(extraAText, to: "extra.md", in: dirA)
        _ = try writeUTF8(planBText, to: "plan.md", in: dirB)

        let canonicalDirAPath = LibraryFileSystem.canonicalDirectoryURL(for: dirA).path
        let libID: UUID
        let planDocID: DocumentID
        let extraDocID: DocumentID
        let approvedAuthority: DocumentRevisionAuthority

        do {
            let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }

            let lib = try XCTUnwrap(store.addLibrary(url: dirA))
            libID = lib.id
            planDocID = DocumentID(libraryID: libID, relativePath: "plan.md")
            extraDocID = DocumentID(libraryID: libID, relativePath: "extra.md")
            await waitForInitialReview(of: planDocID, in: store, reviewStore)

            let planAnchor = try captureAnchor(in: planAText, quote: "Confidential architecture", surface: .markdownSource, revision: sha256(planAText))
            let extraAnchor = try captureAnchor(in: extraAText, quote: "Only exists in DirA", surface: .markdownSource, revision: sha256(extraAText))
            _ = try await store.privateNoteStore.createNote(documentID: planDocID, anchor: planAnchor, body: "DirA private note")
            _ = try await store.privateNoteStore.createNote(documentID: extraDocID, anchor: extraAnchor, body: "DirA extra private note")
            _ = try await store.sharedCommentStore.startThread(documentID: planDocID, anchor: planAnchor, body: "DirA shared comment")
            _ = try await store.sharedCommentStore.startThread(documentID: extraDocID, anchor: extraAnchor, body: "DirA extra shared comment")

            let revisionStore = try XCTUnwrap(store.revisionReviewStore)
            let rawReviewState = await reviewStore.documentState(for: planDocID)
            let reviewState = try XCTUnwrap(rawReviewState)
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
                    editedText: "DirA unsaved draft",
                    version: 1
                )
            )
            store.saveImmediately()

            // Attempt 1 (old root still online): reconnect to unrelated DirB must fail closed.
            store.reconnectLibrary(id: libID, to: dirB)
            XCTAssertEqual(store.statusBanner?.kind, .warning)
            XCTAssertTrue(store.statusBanner?.message.contains("original folder") == true)
            XCTAssertTrue(store.statusBanner?.message.contains("own library") == true)
            XCTAssertEqual(store.library(for: libID)?.rootPath, canonicalDirAPath)
            XCTAssertEqual(persistence.load().libraries.first(where: { $0.id == libID })?.rootPath, canonicalDirAPath)
        }

        try FileManager.default.removeItem(at: dirA)

        let (relaunched, persistence, _) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }

        // Attempt 2 (old root unavailable after relaunch): reconnect to unrelated DirB must still fail closed.
        relaunched.reconnectLibrary(id: libID, to: dirB)
        XCTAssertEqual(relaunched.statusBanner?.kind, .warning)
        XCTAssertTrue(relaunched.statusBanner?.message.contains("original folder") == true)
        XCTAssertEqual(relaunched.library(for: libID)?.rootPath, canonicalDirAPath)
        XCTAssertEqual(persistence.load().libraries.first(where: { $0.id == libID })?.rootPath, canonicalDirAPath)

        // Original M4 data for both plan.md and extra.md must remain intact (never purged as missing).
        let notesPlan = try await relaunched.privateNoteStore.notes(for: planDocID)
        let notesExtra = try await relaunched.privateNoteStore.notes(for: extraDocID)
        XCTAssertEqual(notesPlan.map(\.body), ["DirA private note"])
        XCTAssertEqual(notesExtra.map(\.body), ["DirA extra private note"])

        let threadsPlan = try await relaunched.sharedCommentStore.threads(for: planDocID)
        let threadsExtra = try await relaunched.sharedCommentStore.threads(for: extraDocID)
        XCTAssertEqual(threadsPlan.first?.messages.first?.body, "DirA shared comment")
        XCTAssertEqual(threadsExtra.first?.messages.first?.body, "DirA extra shared comment")

        let revisionStore = try XCTUnwrap(relaunched.revisionReviewStore)
        let baseline = await revisionStore.baseline(for: planDocID)
        XCTAssertEqual(baseline?.authority.revision, sha256(planAText))
        let approvalStatus = await revisionStore.currentApprovalStatus(for: planDocID, current: approvedAuthority)
        XCTAssertTrue(approvalStatus.isApproved)

        let draft = await relaunched.editorDraftStore.loadDraft(for: planDocID)
        XCTAssertEqual(draft?.editedText, "DirA unsaved draft")
    }

    // MARK: - 3. No Private or M4 Data Surfaced After Agent Regrant

    func testNoPrivateOrM4DataSurfacedAfterAgentRegrantOrSeparateLibraryRegistration() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectAgentPrivacy")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirA = workspace.appendingPathComponent("DirA", isDirectory: true)
        let dirB = workspace.appendingPathComponent("DirB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# Secret Project\n\nInternal rollback credentials.\n"
        let planBText = "# Public Project\n\nPublic rollout steps.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirA)
        _ = try writeUTF8(planBText, to: "plan.md", in: dirB)

        let canonicalDirAPath = LibraryFileSystem.canonicalDirectoryURL(for: dirA).path
        let libAID: UUID
        let docAID: DocumentID

        do {
            let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }

            let libA = try XCTUnwrap(store.addLibrary(url: dirA))
            libAID = libA.id
            docAID = DocumentID(libraryID: libAID, relativePath: "plan.md")
            await waitForInitialReview(of: docAID, in: store, reviewStore)

            let anchorA = try captureAnchor(in: planAText, quote: "Internal rollback", surface: .markdownSource, revision: sha256(planAText))
            _ = try await store.privateNoteStore.createNote(documentID: docAID, anchor: anchorA, body: "Private secret note")
            _ = try await store.sharedCommentStore.startThread(documentID: docAID, anchor: anchorA, body: "DirA-only shared feedback")
            _ = try await store.editorDraftStore.save(
                EditorDraft(documentID: docAID, baseRawData: Data(planAText.utf8), editedText: "DirA private draft", version: 1)
            )
            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libAID))
            store.saveImmediately()
        }

        // Original root disappears; relaunch and try to reconnect L to unrelated DirB.
        try FileManager.default.removeItem(at: dirA)

        let (relaunched, persistence, _) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }

        relaunched.reconnectLibrary(id: libAID, to: dirB)
        XCTAssertEqual(relaunched.statusBanner?.kind, .warning)
        XCTAssertEqual(relaunched.library(for: libAID)?.rootPath, canonicalDirAPath)

        // Attempting to re-grant agent access on L fails closed because L is still bound to offline DirA.
        XCTAssertFalse(relaunched.setMCPAccessLevel(.readWrite, for: libAID))
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        let feedback = MCPFeedbackService(accessStore: serverView, commentStore: relaunched.sharedCommentStore)
        do {
            _ = try await feedback.getComments(MCPGetCommentsRequest(libraryID: libAID, path: "plan.md"))
            XCTFail("Expected getComments on blocked offline library to fail closed.")
        } catch let error as MCPFeedbackError {
            XCTAssertEqual(error, .accessDenied)
        }

        // Adding DirB as its own separate library and granting agent access exposes zero M4 data from DirA.
        let libB = try XCTUnwrap(relaunched.addLibrary(url: dirB))
        await relaunched.lastMonitoringTask?.value
        XCTAssertNotEqual(libB.id, libAID)
        XCTAssertTrue(relaunched.setMCPAccessLevel(.readWrite, for: libB.id))

        let dirBComments = try await feedback.getComments(MCPGetCommentsRequest(libraryID: libB.id, path: "plan.md"))
        XCTAssertTrue(dirBComments.threads.isEmpty)
        let dirBNotes = try await relaunched.privateNoteStore.allNotes(in: libB.id)
        XCTAssertTrue(dirBNotes.isEmpty)
        let dirBThreads = try await relaunched.sharedCommentStore.allThreads(in: libB.id)
        XCTAssertTrue(dirBThreads.isEmpty)
        let dirBDrafts = await relaunched.editorDraftStore.listDrafts(forLibraryID: libB.id)
        XCTAssertTrue(dirBDrafts.isEmpty)

        // DirA's original registration and M4 data remain completely intact.
        XCTAssertEqual(relaunched.library(for: libAID)?.rootPath, canonicalDirAPath)
        let retainedNotesA = try await relaunched.privateNoteStore.notes(for: docAID)
        let retainedThreadsA = try await relaunched.sharedCommentStore.threads(for: docAID)
        let retainedDraftA = await relaunched.editorDraftStore.loadDraft(for: docAID)
        XCTAssertEqual(retainedNotesA.map(\.body), ["Private secret note"])
        XCTAssertEqual(retainedThreadsA.first?.messages.first?.body, "DirA-only shared feedback")
        XCTAssertEqual(retainedDraftA?.editedText, "DirA private draft")
    }

    // MARK: - 4. In-Place Root Swap Protection

    func testInPlaceRootSwapBlocksSwappedPathAndAllowsRealBackupFolder() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectInPlaceSwap")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let dirA = workspace.appendingPathComponent("DirA", isDirectory: true)
        let dirABackup = workspace.appendingPathComponent("DirABackup", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)

        let planAText = "# Original\n\nOriginal paragraph.\n"
        _ = try writeUTF8(planAText, to: "plan.md", in: dirA)

        let (store, _, _) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirA))
        await store.lastMonitoringTask?.value
        let docID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
        let anchor = try captureAnchor(in: planAText, quote: "Original paragraph", surface: .markdownSource, revision: sha256(planAText))
        _ = try await store.privateNoteStore.createNote(documentID: docID, anchor: anchor, body: "Pinned private note")

        // Swap directory in-place: move real DirA to DirABackup and create a new DirA at the same path.
        try FileManager.default.moveItem(at: dirA, to: dirABackup)
        _ = try writeUTF8("# Impostor\n\nDifferent folder at same path.\n", to: "plan.md", in: dirA)

        // Reconnect to the impostor directory at the same path must fail closed.
        store.reconnectLibrary(id: lib.id, to: dirA)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(
            store.library(for: lib.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: dirA).path
        )
        XCTAssertEqual(
            store.library(for: lib.id)?.rootIdentity,
            LibraryRootIdentity.capture(at: dirABackup)
        )

        // Reconnect to the real moved directory (DirABackup) must succeed and retain the note.
        store.reconnectLibrary(id: lib.id, to: dirABackup)
        await store.lastMonitoringTask?.value
        let reconnected = await waitUntil {
            store.documentsByLibrary[lib.id]?.contains(where: { $0.id == docID }) == true
        }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(
            store.library(for: lib.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: dirABackup).path
        )
        let notes = try await store.privateNoteStore.notes(for: docID)
        XCTAssertEqual(notes.map(\.body), ["Pinned private note"])
    }

    // MARK: - 5. Per-Store Coverage & Clean Library Cross-Root Reconnect

    func testEachM4StoreBlocksCrossRootReconnectWhileCleanLibraryAllowsReplacement() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectPerStore")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        let dirNote = workspace.appendingPathComponent("DirNote", isDirectory: true)
        let dirShared = workspace.appendingPathComponent("DirShared", isDirectory: true)
        let dirBaseline = workspace.appendingPathComponent("DirBaseline", isDirectory: true)
        let dirApproval = workspace.appendingPathComponent("DirApproval", isDirectory: true)
        let dirDraft = workspace.appendingPathComponent("DirDraft", isDirectory: true)
        let dirCleanA = workspace.appendingPathComponent("DirCleanA", isDirectory: true)
        let dirCleanB = workspace.appendingPathComponent("DirCleanB", isDirectory: true)
        let dirCleanC = workspace.appendingPathComponent("DirCleanC", isDirectory: true)
        let dirUnrelated = workspace.appendingPathComponent("DirUnrelated", isDirectory: true)

        let planText = "# Plan\n\nRollout section.\n"
        for dir in [dirNote, dirShared, dirBaseline, dirApproval, dirDraft, dirCleanA, dirCleanB, dirCleanC, dirUnrelated] {
            _ = try writeUTF8(planText, to: "plan.md", in: dir)
        }

        let (store, _, _) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }
        let revisionStore = try XCTUnwrap(store.revisionReviewStore)

        let libNote = try XCTUnwrap(store.addLibrary(url: dirNote))
        let libShared = try XCTUnwrap(store.addLibrary(url: dirShared))
        let libBaseline = try XCTUnwrap(store.addLibrary(url: dirBaseline))
        let libApproval = try XCTUnwrap(store.addLibrary(url: dirApproval))
        let libDraft = try XCTUnwrap(store.addLibrary(url: dirDraft))
        let libClean = try XCTUnwrap(store.addLibrary(url: dirCleanA))
        await store.lastMonitoringTask?.value

        let anchor = try captureAnchor(in: planText, quote: "Rollout section", surface: .markdownSource, revision: sha256(planText))
        let authority = DocumentRevisionAuthority(revision: sha256(planText), revisionGeneration: 1)

        _ = try await store.privateNoteStore.createNote(
            documentID: DocumentID(libraryID: libNote.id, relativePath: "plan.md"),
            anchor: anchor,
            body: "Only private note"
        )
        _ = try await store.sharedCommentStore.startThread(
            documentID: DocumentID(libraryID: libShared.id, relativePath: "plan.md"),
            anchor: anchor,
            body: "Only shared comment"
        )
        _ = try await revisionStore.captureBaselineIfNeeded(
            documentID: DocumentID(libraryID: libBaseline.id, relativePath: "plan.md"),
            expected: authority,
            current: authority,
            sourceText: planText,
            trigger: .reviewStarted
        )
        _ = try await revisionStore.approveByHuman(
            documentID: DocumentID(libraryID: libApproval.id, relativePath: "plan.md"),
            expected: authority,
            current: authority
        )
        _ = try await store.editorDraftStore.save(
            EditorDraft(
                documentID: DocumentID(libraryID: libDraft.id, relativePath: "plan.md"),
                baseRawData: Data(planText.utf8),
                editedText: "Only draft",
                version: 1
            )
        )

        // Each library with M4 data in even a single store must block reconnect to DirUnrelated.
        for (lib, originalDir) in [
            (libNote, dirNote),
            (libShared, dirShared),
            (libBaseline, dirBaseline),
            (libApproval, dirApproval),
            (libDraft, dirDraft)
        ] {
            let previousWarning = store.statusBanner?.id
            store.reconnectLibrary(id: lib.id, to: dirUnrelated)
            let warning = try XCTUnwrap(store.statusBanner)
            XCTAssertNotEqual(warning.id, previousWarning, "\(lib.displayName) needs its own warning")
            XCTAssertEqual(warning.kind, .warning)
            XCTAssertTrue(warning.message.contains("“\(lib.displayName)”"), warning.message)
            XCTAssertEqual(
                store.library(for: lib.id)?.rootPath,
                LibraryFileSystem.canonicalDirectoryURL(for: originalDir).path
            )
        }

        // Clean library (no M4 data of its own, even though sibling libraries populated every M4 store)
        // must still be allowed to reconnect to a replacement folder while revoking MCP access.
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: libClean.id))
        store.reconnectLibrary(id: libClean.id, to: dirCleanB)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(
            store.library(for: libClean.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: dirCleanB).path
        )
        XCTAssertEqual(
            store.library(for: libClean.id)?.rootIdentity,
            LibraryRootIdentity.capture(at: dirCleanB)
        )
        XCTAssertEqual(store.mcpAccessLevel(for: libClean.id), .off)

        // Once M4 work is created on the newly bound DirCleanB, subsequent cross-root reconnect to DirCleanC blocks.
        _ = try await store.privateNoteStore.createNote(
            documentID: DocumentID(libraryID: libClean.id, relativePath: "plan.md"),
            anchor: anchor,
            body: "Note on DirCleanB"
        )
        store.reconnectLibrary(id: libClean.id, to: dirCleanC)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(
            store.library(for: libClean.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: dirCleanB).path
        )
    }

    // MARK: - 6. Corrupt Store Fail-Closed & Legacy Bookmark Fallback

    func testCorruptedM4StoreAndUnverifiableLegacyRecordFailClosedWhileLegacyBookmarkMoveSucceeds() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectEdgeCases")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let planText = "# Legacy\n\nImportant clause.\n"
        let anchor = try captureAnchor(in: planText, quote: "Important clause", surface: .markdownSource, revision: sha256(planText))

        // Subcase A: Corrupted notes.json fails closed on cross-root reconnect, while real move still succeeds.
        do {
            let appSupport = workspace.appendingPathComponent("CorruptSupport", isDirectory: true)
            let dirA = workspace.appendingPathComponent("CorruptA", isDirectory: true)
            let dirAMoved = workspace.appendingPathComponent("CorruptAMoved", isDirectory: true)
            let dirB = workspace.appendingPathComponent("CorruptB", isDirectory: true)
            for dir in [dirA, dirB] {
                _ = try writeUTF8(planText, to: "plan.md", in: dir)
            }

            let (store, _, _) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }
            let lib = try XCTUnwrap(store.addLibrary(url: dirA))
            await store.lastMonitoringTask?.value

            try FileManager.default.createDirectory(
                at: store.privateNoteStore.storageFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data("{corrupt".utf8).write(to: store.privateNoteStore.storageFileURL, options: .atomic)

            store.reconnectLibrary(id: lib.id, to: dirB)
            XCTAssertEqual(store.statusBanner?.kind, .warning)
            XCTAssertEqual(
                store.library(for: lib.id)?.rootPath,
                LibraryFileSystem.canonicalDirectoryURL(for: dirA).path
            )

            try FileManager.default.moveItem(at: dirA, to: dirAMoved)
            store.reconnectLibrary(id: lib.id, to: dirAMoved)
            await store.lastMonitoringTask?.value
            XCTAssertEqual(
                store.library(for: lib.id)?.rootPath,
                LibraryFileSystem.canonicalDirectoryURL(for: dirAMoved).path
            )
        }

        // Subcase B: Legacy record with nil rootIdentity + valid bookmarkData moved while closed succeeds.
        do {
            let appSupport = workspace.appendingPathComponent("LegacyBookmarkSupport", isDirectory: true)
            let dirA = workspace.appendingPathComponent("LegacyBookmarkA", isDirectory: true)
            let dirAMoved = workspace.appendingPathComponent("LegacyBookmarkAMoved", isDirectory: true)
            _ = try writeUTF8(planText, to: "plan.md", in: dirA)

            let canonicalA = LibraryFileSystem.canonicalDirectoryURL(for: dirA)
            let bookmark = try canonicalA.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            let legacyLib = LibraryRecord(
                displayName: "LegacyBookmark",
                rootPath: canonicalA.path,
                bookmarkData: bookmark,
                rootIdentity: nil
            )
            let docID = DocumentID(libraryID: legacyLib.id, relativePath: "plan.md")

            let noteStore = PrivateNoteStore(stateURL: appSupport.appendingPathComponent("state.json"))
            _ = try await noteStore.createNote(documentID: docID, anchor: anchor, body: "Legacy bookmark note")

            try FileManager.default.moveItem(at: dirA, to: dirAMoved)

            let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [legacyLib])
            defer { store.shutdownMonitoring() }

            store.reconnectLibrary(id: legacyLib.id, to: dirAMoved)
            await store.lastMonitoringTask?.value
            XCTAssertEqual(
                store.library(for: legacyLib.id)?.rootPath,
                LibraryFileSystem.canonicalDirectoryURL(for: dirAMoved).path
            )
            XCTAssertNotNil(store.library(for: legacyLib.id)?.rootIdentity)
            let notes = try await store.privateNoteStore.notes(for: docID)
            XCTAssertEqual(notes.map(\.body), ["Legacy bookmark note"])
        }

        // Subcase C: Legacy record with nil rootIdentity, nil bookmarkData, and missing old root fails closed with M4 data.
        do {
            let appSupport = workspace.appendingPathComponent("LegacyNoBookmarkSupport", isDirectory: true)
            let missingDirA = workspace.appendingPathComponent("MissingLegacyA", isDirectory: true)
            let dirB = workspace.appendingPathComponent("LegacyReplacementB", isDirectory: true)
            _ = try writeUTF8(planText, to: "plan.md", in: dirB)

            let legacyLib = LibraryRecord(
                displayName: "LegacyNoBookmark",
                rootPath: missingDirA.path,
                bookmarkData: nil,
                rootIdentity: nil
            )
            let docID = DocumentID(libraryID: legacyLib.id, relativePath: "plan.md")

            let noteStore = PrivateNoteStore(stateURL: appSupport.appendingPathComponent("state.json"))
            _ = try await noteStore.createNote(documentID: docID, anchor: anchor, body: "Unverifiable legacy note")

            let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [legacyLib])
            defer { store.shutdownMonitoring() }

            store.reconnectLibrary(id: legacyLib.id, to: dirB)
            XCTAssertEqual(store.statusBanner?.kind, .warning)
            XCTAssertEqual(store.library(for: legacyLib.id)?.rootPath, missingDirA.path)
            let notes = try await store.privateNoteStore.notes(for: docID)
            XCTAssertEqual(notes.map(\.body), ["Unverifiable legacy note"])
        }
    }

    func testReusedPathDoesNotBindAnUnverifiedLibraryWithPrivateNotesOnRelaunch() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes")
        let moved = workspace.appendingPathComponent("Moved")
        let text = "Private passage"
        try writeUTF8(text, to: "plan.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let persistence = PersistenceStore(fileURL: workspace.appendingPathComponent("Support/state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library], currentDocument: id))
        let notes = PrivateNoteStore(stateURL: persistence.fileURL)
        let anchor = try captureAnchor(in: text, quote: text, surface: .markdownSource, revision: sha256(text))
        _ = try await notes.createNote(documentID: id, anchor: anchor, body: "Keep private")
        try FileManager.default.moveItem(at: root, to: moved)
        try writeUTF8(text, to: "plan.md", in: root)
        XCTAssertNotEqual(try XCTUnwrap(LibraryRootIdentity.capture(at: moved)), try XCTUnwrap(LibraryRootIdentity.capture(at: root)))

        let store = AppStore(persistence: persistence)
        defer { store.shutdownMonitoring() }
        await store.restoreOnLaunchTask?.value
        let offline = await waitUntil { store.offlineLibraryIDs.contains(library.id) }
        XCTAssertTrue(offline)
        XCTAssertNil(store.loadedDocument)
        XCTAssertNil(try XCTUnwrap(store.library(for: library.id)).rootIdentity)
        store.reconnectLibrary(id: library.id, to: root)
        XCTAssertNil(try XCTUnwrap(store.library(for: library.id)).rootIdentity)
        store.saveImmediately()
        XCTAssertNil(try XCTUnwrap(persistence.load().libraries.first).rootIdentity)
        let preserved = try await notes.notes(for: id)
        XCTAssertEqual(preserved.map(\.body), ["Keep private"])
    }

    // MARK: - 7. Unbound Legacy Reconnect vs Known Clean Replacement & Stale Loaded Document Guard

    func testUnboundLegacyReconnectRestoresActiveDocumentAndClearsStaleLoadedDocumentWhileKnownReplacementClearsSelection() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectLegacyAndClean")
        defer { try? FileManager.default.removeItem(at: workspace) }

        // Subcase A: Legacy record with no identity/bookmark and no M4 state moved while offline
        // preserves baseline and restores its active document on reconnect.
        do {
            let appSupport = workspace.appendingPathComponent("LegacyMovedSupport", isDirectory: true)
            let originalRoot = workspace.appendingPathComponent("LegacyOriginal", isDirectory: true)
            let movedRoot = workspace.appendingPathComponent("LegacyMoved", isDirectory: true)

            let guideText = "# Legacy Guide\n\nRestored after offline move.\n"
            _ = try writeUTF8(guideText, to: "guide.md", in: originalRoot)

            let legacyLib = LibraryRecord(
                displayName: "LegacyWorkspace",
                rootPath: originalRoot.path,
                bookmarkData: nil,
                rootIdentity: nil
            )
            let guideID = DocumentID(libraryID: legacyLib.id, relativePath: "guide.md")
            let initialSnapshot = try await LibrarySnapshotScanner().scanSnapshot(for: legacyLib).get()
            try FileManager.default.moveItem(at: originalRoot, to: movedRoot)

            let (store, _, _) = try makeStore(
                appSupportDir: appSupport,
                libraries: [legacyLib],
                currentDocument: guideID,
                baselines: [legacyLib.id: initialSnapshot.baseline]
            )
            defer { store.shutdownMonitoring() }

            store.offlineLibraryIDs.insert(legacyLib.id)
            store.openDocument(guideID, recordHistory: false, userInitiated: false)
            await store.loadTask?.value
            XCTAssertNil(store.loadedDocument)

            // Rename the note too. Only the saved baseline can connect the old path to the new one.
            let renamedID = DocumentID(libraryID: legacyLib.id, relativePath: "Renamed.md")
            try FileManager.default.moveItem(
                at: movedRoot.appendingPathComponent("guide.md"), to: movedRoot.appendingPathComponent("Renamed.md")
            )
            store.reconnectLibrary(id: legacyLib.id, to: movedRoot)
            await store.lastMonitoringTask?.value
            let reopened = await waitUntil { store.loadedDocument?.id == renamedID }
            XCTAssertTrue(reopened)

            XCTAssertEqual(
                store.library(for: legacyLib.id)?.rootPath,
                LibraryFileSystem.canonicalDirectoryURL(for: movedRoot).path
            )
            XCTAssertEqual(
                store.library(for: legacyLib.id)?.rootIdentity,
                LibraryRootIdentity.capture(at: movedRoot)
            )
            XCTAssertEqual(store.currentDocumentID, renamedID)
            XCTAssertEqual(store.loadedDocument?.sourceText, guideText)
        }

        // Subcase B: Unbound legacy reconnect with no M4 state never retains a stale old loaded document
        // when the previously loaded file is absent from the reconnected folder.
        do {
            let appSupport = workspace.appendingPathComponent("LegacyStaleDocSupport", isDirectory: true)
            let oldRoot = workspace.appendingPathComponent("LegacyOldRoot", isDirectory: true)
            let replacementRoot = workspace.appendingPathComponent("LegacyReplacementRoot", isDirectory: true)

            let oldGuideText = "# Old Guide\n\nMust never stay loaded under another folder.\n"
            _ = try writeUTF8(oldGuideText, to: "guide.md", in: oldRoot)
            _ = try writeUTF8("# Replacement\n\nDifferent folder contents.\n", to: "other.md", in: replacementRoot)

            let (store, _, _) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }

            let lib = try XCTUnwrap(store.addLibrary(url: oldRoot))
            let guideID = DocumentID(libraryID: lib.id, relativePath: "guide.md")
            await store.lastMonitoringTask?.value

            store.openDocument(guideID, recordHistory: false, userInitiated: false)
            await store.loadTask?.value
            XCTAssertEqual(store.loadedDocument?.sourceText, oldGuideText)

            // Simulate an unbound legacy record whose prior folder vanished before reconnect.
            store.libraries[0].rootIdentity = nil
            store.libraries[0].bookmarkData = nil
            try FileManager.default.removeItem(at: oldRoot)

            store.reconnectLibrary(id: lib.id, to: replacementRoot)
            XCTAssertNil(store.loadedDocument, "Stale loaded document must be unloaded immediately on reconnect.")
            await store.lastMonitoringTask?.value
            await store.loadTask?.value

            XCTAssertNil(store.loadedDocument)
            XCTAssertNil(store.currentDocumentID)
            XCTAssertEqual(
                store.library(for: lib.id)?.rootPath,
                LibraryFileSystem.canonicalDirectoryURL(for: replacementRoot).path
            )
        }

        // Subcase C: Positively known replaced root (bound identity mismatch) with no M4 state
        // clears stale loaded document, active selection, and baseline.
        do {
            let appSupport = workspace.appendingPathComponent("KnownReplacementSupport", isDirectory: true)
            let dirA = workspace.appendingPathComponent("BoundDirA", isDirectory: true)
            let dirB = workspace.appendingPathComponent("BoundDirB", isDirectory: true)

            let planAText = "# DirA Plan\n\nOriginal directory content.\n"
            let planBText = "# DirB Plan\n\nReplacement directory content.\n"
            _ = try writeUTF8(planAText, to: "plan.md", in: dirA)
            _ = try writeUTF8(planBText, to: "plan.md", in: dirB)

            let (store, _, _) = try makeStore(appSupportDir: appSupport)
            defer { store.shutdownMonitoring() }

            let lib = try XCTUnwrap(store.addLibrary(url: dirA))
            let planID = DocumentID(libraryID: lib.id, relativePath: "plan.md")
            await store.lastMonitoringTask?.value

            store.openDocument(planID, recordHistory: false, userInitiated: false)
            await store.loadTask?.value
            XCTAssertEqual(store.loadedDocument?.sourceText, planAText)

            store.reconnectLibrary(id: lib.id, to: dirB)
            XCTAssertNil(store.loadedDocument)
            XCTAssertNil(store.currentDocumentID)
            XCTAssertNil(store.library(for: lib.id)?.lastDocumentPath)
            XCTAssertNil(store.libraryBaselines[lib.id])
            await store.lastMonitoringTask?.value
            await store.loadTask?.value

            XCTAssertNil(store.loadedDocument)
            XCTAssertNil(store.currentDocumentID)
            XCTAssertEqual(
                store.library(for: lib.id)?.rootIdentity,
                LibraryRootIdentity.capture(at: dirB)
            )
        }
    }

    // MARK: - 8. Non-Regular FIFO Store File Fails Closed Without Blocking

    func testNonRegularFIFOM4StoreFailsClosedWithoutBlockingRootGuard() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ReconnectFIFO")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let appSupport = workspace.appendingPathComponent("FIFOSupport", isDirectory: true)
        let dirA = workspace.appendingPathComponent("FIFODirA", isDirectory: true)
        let dirAMoved = workspace.appendingPathComponent("FIFODirAMoved", isDirectory: true)
        let dirB = workspace.appendingPathComponent("FIFODirB", isDirectory: true)
        for dir in [dirA, dirB] {
            _ = try writeUTF8("# Plan\n\nBody.\n", to: "plan.md", in: dir)
        }

        let (store, _, _) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let lib = try XCTUnwrap(store.addLibrary(url: dirA))
        await store.lastMonitoringTask?.value

        try FileManager.default.createDirectory(
            at: store.privateNoteStore.storageFileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        XCTAssertEqual(Darwin.mkfifo(store.privateNoteStore.storageFileURL.path, 0o600), 0)

        if case .unverifiable = store.inspectM4LibraryDataPresence(for: lib.id) {
            // Expected fail-closed result without blocking on a writerless FIFO.
        } else {
            XCTFail("Expected FIFO M4 store file to report unverifiable without blocking.")
        }

        store.reconnectLibrary(id: lib.id, to: dirB)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(
            store.library(for: lib.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: dirA).path
        )

        // Same-root move still succeeds on the fast path without opening the FIFO.
        try FileManager.default.moveItem(at: dirA, to: dirAMoved)
        store.reconnectLibrary(id: lib.id, to: dirAMoved)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(
            store.library(for: lib.id)?.rootPath,
            LibraryFileSystem.canonicalDirectoryURL(for: dirAMoved).path
        )
    }

    // MARK: - 9. Deferred Legacy Root Identity Capture on Launch

    func testLegacyRootIdentityCaptureDeferredFromInitToRestoreOnLaunch() async throws {
        let workspace = try makeTempDirectory(prefix: "M4DeferredLegacyIdentity")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        let dir = workspace.appendingPathComponent("LegacyDir", isDirectory: true)
        _ = try writeUTF8("# Legacy\n\nBody.\n", to: "doc.md", in: dir)

        let canonicalDir = LibraryFileSystem.canonicalDirectoryURL(for: dir)
        let expectedIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: canonicalDir))
        let legacyLib = LibraryRecord(
            displayName: "LegacyLib",
            rootPath: canonicalDir.path,
            bookmarkData: nil,
            rootIdentity: nil
        )

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [legacyLib])
        defer { store.shutdownMonitoring() }

        // AppStore.init must not synchronously stat/resolve legacy library roots on the main thread.
        XCTAssertNil(store.library(for: legacyLib.id)?.rootIdentity)

        // Launch must return before it reads the folder. The identity arrives while the restore task runs.
        store.restoreOnLaunch()
        XCTAssertNil(store.library(for: legacyLib.id)?.rootIdentity)
        await store.restoreOnLaunchTask?.value
        XCTAssertEqual(store.library(for: legacyLib.id)?.rootIdentity, expectedIdentity)
    }
}
