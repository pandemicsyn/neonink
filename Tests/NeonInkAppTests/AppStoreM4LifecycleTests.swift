import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkMCP
import XCTest

@MainActor
final class AppStoreM4LifecycleTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    // MARK: - 1. Inspector Tab, Store Wiring & RevisionReviewStore Error Surfacing

    func testInspectorTabAndM4StoresWireFromPersistenceAndSurfaceRevisionStoreOpenError() async throws {
        XCTAssertEqual(ReaderInspectorTab.review.displayName, "Review")
        XCTAssertTrue(ReaderInspectorTab.allCases.contains(.review))

        let workspace = try makeTempDirectory(prefix: "M4WiringAndError")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let healthyAppSupport = workspace.appendingPathComponent("Healthy", isDirectory: true)
        let (healthyStore, healthyPersistence, _) = try makeStore(appSupportDir: healthyAppSupport)
        defer { healthyStore.shutdownMonitoring() }

        let expectedStateURL = healthyPersistence.fileURL.standardizedFileURL
        XCTAssertEqual(healthyStore.privateNoteStore.stateURL, expectedStateURL)
        XCTAssertEqual(healthyStore.sharedCommentStore.stateURL, expectedStateURL)
        XCTAssertEqual(healthyStore.editorDraftStore.stateURL, expectedStateURL)
        XCTAssertEqual(healthyStore.revisionReviewStore?.stateURL, expectedStateURL)
        XCTAssertNil(healthyStore.revisionReviewStoreErrorMessage)
        XCTAssertEqual(healthyStore.passageSelection.status, .detached)

        // Corrupt RevisionReview/state.json -> AppStore must initialize gracefully with nil store + error message + banner on launch.
        let brokenAppSupport = workspace.appendingPathComponent("Broken", isDirectory: true)
        // Keep the library list healthy so only the review store fails at launch.
        try PersistenceStore(fileURL: brokenAppSupport.appendingPathComponent("state.json")).save(AppStateSnapshot(libraries: []))
        let revDir = brokenAppSupport.appendingPathComponent("RevisionReview", isDirectory: true)
        try FileManager.default.createDirectory(at: revDir, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(
            to: revDir.appendingPathComponent("state.json", isDirectory: false),
            options: .atomic
        )

        let (manual, persistence, _) = try makeStore(appSupportDir: brokenAppSupport)
        XCTAssertNil(manual.revisionReviewStore)
        XCTAssertNotNil(manual.revisionReviewStoreErrorMessage)
        manual.shutdownMonitoring()

        let brokenStore = AppStore(persistence: persistence)
        defer { brokenStore.shutdownMonitoring() }

        XCTAssertNil(brokenStore.revisionReviewStore)
        XCTAssertNil(brokenStore.revisionReviewStoreErrorMessage)
        await brokenStore.restoreOnLaunchTask?.value
        XCTAssertNil(brokenStore.revisionReviewStore)
        XCTAssertNotNil(brokenStore.revisionReviewStoreErrorMessage)
        XCTAssertEqual(brokenStore.statusBanner?.kind, .warning)
        let warning = try XCTUnwrap(brokenStore.statusBanner?.message)
        XCTAssertEqual(warning, "Neon Ink couldn’t open your review history and approvals. Quit and reopen Neon Ink to try again.")
        XCTAssertFalse(warning.contains(revDir.path))
        XCTAssertFalse(warning.contains("state.json"))
    }

    func testInboxOpenFailureOffersARetryAtLaunch() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let persistence = PersistenceStore(fileURL: root.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: []))
        let inbox = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        try FileManager.default.createDirectory(at: inbox.storageDirectoryURL, withIntermediateDirectories: true)
        try Data("Invalid review data".utf8).write(to: inbox.stateFileURL)
        let store = AppStore(persistence: persistence)
        defer { store.shutdownMonitoring() }
        await store.restoreOnLaunchTask?.value
        XCTAssertNil(store.reviewInboxStore)
        XCTAssertEqual(store.reviewStoreErrorMessage, "Neon Ink couldn’t open your Inbox. Quit and reopen Neon Ink to try again.")
        XCTAssertEqual(store.statusBanner?.message, store.reviewStoreErrorMessage)
    }

    func testFirstSaveRequiresNoSurvivingLibraryDataAndRejectsConflictingRemoval() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let persistence = PersistenceStore(fileURL: workspace.appendingPathComponent("state.json"))
        let drafts = workspace.appendingPathComponent("Drafts")
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        let journal = drafts.appendingPathComponent(".draft.cycle-journal.\(UUID()).json")
        try Data("recovery".utf8).write(to: journal)
        let blocked = AppStore(persistence: persistence, autoLaunchRestore: false)
        XCTAssertThrowsError(try blocked.persistCurrentState())
        blocked.shutdownMonitoring()
        XCTAssertEqual(persistence.loadResult(), .missing)
        try FileManager.default.removeItem(at: journal)

        let fresh = AppStore(persistence: persistence, autoLaunchRestore: false)
        try fresh.persistCurrentState()
        fresh.shutdownMonitoring()
        XCTAssertEqual(persistence.registeredLibraries(), [])

        let library = LibraryRecord(displayName: "Notes", rootPath: workspace.path)
        var conflicting = AppStateSnapshot(libraries: [library])
        conflicting.pendingLibraryRemovals = [library.id]
        try persistence.save(conflicting)
        XCTAssertEqual(persistence.loadResult(), .invalid)
        XCTAssertFalse(persistence.hasPendingRemoval(library.id))
    }

    func testAutomaticLaunchReopensApprovalsAndFinishesEarlyRemovalDuringShutdown() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let library = LibraryRecord(displayName: "Offline", rootPath: workspace.appendingPathComponent("Offline").path)
        let doc = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let authority = DocumentRevisionAuthority(revision: sha256("Plan"), revisionGeneration: 1)
        let (seed, persistence, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        let revisions = try XCTUnwrap(seed.revisionReviewStore)
        _ = try await revisions.approveByHuman(documentID: doc, expected: authority, current: authority)
        let orphan = DocumentID(libraryID: UUID(), relativePath: "orphan.md")
        _ = try await revisions.approveByHuman(documentID: orphan, expected: authority, current: authority)
        seed.shutdownMonitoring()

        let store = AppStore(persistence: persistence)
        XCTAssertNil(store.revisionReviewStore)
        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value
        XCTAssertNil(store.revisionReviewStoreErrorMessage)
        let reopened = try XCTUnwrap(store.revisionReviewStore)
        let approved = await reopened.isRevisionApproved(documentID: doc, current: authority)
        XCTAssertTrue(approved)
        XCTAssertTrue(try reopened.hasRecords(forLibraryID: orphan.libraryID))
        store.shutdownMonitoring()

        let removing = AppStore(persistence: persistence)
        removing.removeLibrary(id: library.id)
        removing.shutdownMonitoring()
        await removing.flushPendingLibraryRemovalCleanup()
        let afterRemoval = try await RevisionReviewStore.open(stateURL: persistence.fileURL)
        XCTAssertFalse(try afterRemoval.hasRecords(forLibraryID: library.id))
    }

    // MARK: - 2. Batch Swaps, Chains & Overwrite Protection Across All M4 Stores

    func testBatchSwapAndOverwriteMigrateAnnotationsRevisionReviewAndDraftsWithoutClobbering() async throws {
        let workspace = try makeTempDirectory(prefix: "M4SwapAndOverwrite")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let textA = "# Alpha\n\nAlpha rollout paragraph.\n"
        let textB = "# Beta\n\nBeta rollback paragraph.\n"
        let textX = "# Source X\n\nIncoming file X content.\n"
        let textY = "# Stale Y\n\nOld file Y to be overwritten.\n"

        let urlA = try writeUTF8(textA, to: "a.md", in: libRoot)
        let urlB = try writeUTF8(textB, to: "b.md", in: libRoot)
        let urlX = try writeUTF8(textX, to: "x.md", in: libRoot)
        let urlY = try writeUTF8(textY, to: "y.md", in: libRoot)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let docX = DocumentID(libraryID: library.id, relativePath: "x.md")
        let docY = DocumentID(libraryID: library.id, relativePath: "y.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let revisionStore = try XCTUnwrap(store.revisionReviewStore)

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)

        // Seed private notes, shared comments, baselines/approvals, and drafts on A, B, X, and Y.
        let anchorA = try captureAnchor(in: textA, quote: "Alpha rollout", surface: .markdownSource, revision: sha256(textA))
        let anchorB = try captureAnchor(in: textB, quote: "Beta rollback", surface: .markdownSource, revision: sha256(textB))
        let anchorX = try captureAnchor(in: textX, quote: "Incoming file X", surface: .markdownSource, revision: sha256(textX))
        let anchorY = try captureAnchor(in: textY, quote: "Old file Y", surface: .markdownSource, revision: sha256(textY))

        _ = try await store.privateNoteStore.createNote(documentID: docA, anchor: anchorA, body: "Private A")
        _ = try await store.privateNoteStore.createNote(documentID: docB, anchor: anchorB, body: "Private B")
        _ = try await store.privateNoteStore.createNote(documentID: docX, anchor: anchorX, body: "Private X")
        _ = try await store.privateNoteStore.createNote(documentID: docY, anchor: anchorY, body: "Stale Private Y")

        _ = try await store.sharedCommentStore.startThread(documentID: docA, anchor: anchorA, body: "Shared A")
        _ = try await store.sharedCommentStore.startThread(documentID: docB, anchor: anchorB, body: "Shared B")
        _ = try await store.sharedCommentStore.startThread(documentID: docX, anchor: anchorX, body: "Shared X")
        _ = try await store.sharedCommentStore.startThread(documentID: docY, anchor: anchorY, body: "Stale Shared Y")

        for (doc, text) in [(docA, textA), (docB, textB), (docX, textX), (docY, textY)] {
            let rawState = await reviewStore.documentState(for: doc)
            let state = try XCTUnwrap(rawState)
            let auth = DocumentRevisionAuthority(reviewState: state)
            _ = try await revisionStore.captureBaselineIfNeeded(
                for: state,
                expected: auth,
                sourceText: text,
                trigger: .reviewStarted
            )
            _ = try await revisionStore.approveByHuman(for: state, expected: auth)
        }

        let seededX = await reviewStore.documentState(for: docX)
        let originalX = try DocumentRevisionAuthority(reviewState: XCTUnwrap(seededX))

        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: docA, baseRawData: Data(textA.utf8), editedText: "Draft A", version: 1)
        )
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: docB, baseRawData: Data(textB.utf8), editedText: "Draft B", version: 1)
        )
        // Destination Y already has an unsaved draft; overwriting Y on disk must NEVER discard Y's draft.
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: docY, baseRawData: Data(textY.utf8), editedText: "Unsaved Draft Y", version: 1)
        )

        // Perform on-disk swap A <-> B (preserving inodes) AND overwrite X -> Y in the same batch!
        let tmpSwap = libRoot.appendingPathComponent(".tmp-swap-\(UUID().uuidString)", isDirectory: false)
        try FileManager.default.moveItem(at: urlA, to: tmpSwap)
        try FileManager.default.moveItem(at: urlB, to: urlA)
        try FileManager.default.moveItem(at: tmpSwap, to: urlB)
        try FileManager.default.removeItem(at: urlY)
        try FileManager.default.moveItem(at: urlX, to: urlY)

        let nextSnap = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: baselineSnap, current: nextSnap)
        await store.applySuccessfulSnapshot(nextSnap, reconciliation: rec, isInitialBaseline: false)

        // Verify A <-> B swap across PrivateNoteStore, SharedCommentStore, RevisionReviewStore, and EditorDraftStore.
        let notesAtA = try await store.privateNoteStore.notes(for: docA)
        let notesAtB = try await store.privateNoteStore.notes(for: docB)
        XCTAssertEqual(notesAtA.map(\.body), ["Private B"])
        XCTAssertEqual(notesAtB.map(\.body), ["Private A"])

        let threadsAtA = try await store.sharedCommentStore.threads(for: docA)
        let threadsAtB = try await store.sharedCommentStore.threads(for: docB)
        XCTAssertEqual(threadsAtA.first?.messages.first?.body, "Shared B")
        XCTAssertEqual(threadsAtB.first?.messages.first?.body, "Shared A")

        let baselineAtA = await revisionStore.baseline(for: docA)
        let baselineAtB = await revisionStore.baseline(for: docB)
        XCTAssertEqual(baselineAtA?.authority.revision, sha256(textB))
        XCTAssertEqual(baselineAtB?.authority.revision, sha256(textA))

        // Approvals follow the same moves, and nothing stays approved at X.
        for (doc, text) in [(docA, textB), (docB, textA), (docY, textX)] {
            let movedState = await reviewStore.documentState(for: doc)
            let state = try XCTUnwrap(movedState)
            XCTAssertEqual(state.currentRevision, sha256(text))
            let approved = await revisionStore.isRevisionApproved(for: state)
            XCTAssertTrue(approved, doc.relativePath)
        }
        let approvedAtX = await revisionStore.isRevisionApproved(documentID: docX, current: originalX)
        XCTAssertFalse(approvedAtX)

        let draftAtA = await store.editorDraftStore.loadDraft(for: docA)
        let draftAtB = await store.editorDraftStore.loadDraft(for: docB)
        XCTAssertEqual(draftAtA?.editedText, "Draft B")
        XCTAssertEqual(draftAtB?.editedText, "Draft A")

        // Verify X -> Y overwrite dropped Y's stale notes/comments/baseline instead of merging or misassociating them,
        // while preserving Y's existing unsaved draft!
        let notesAtX = try await store.privateNoteStore.notes(for: docX)
        let notesAtY = try await store.privateNoteStore.notes(for: docY)
        XCTAssertTrue(notesAtX.isEmpty)
        XCTAssertEqual(notesAtY.map(\.body), ["Private X"])

        let threadsAtX = try await store.sharedCommentStore.threads(for: docX)
        let threadsAtY = try await store.sharedCommentStore.threads(for: docY)
        XCTAssertTrue(threadsAtX.isEmpty)
        XCTAssertEqual(threadsAtY.count, 1)
        XCTAssertEqual(threadsAtY.first?.messages.first?.body, "Shared X")

        let baselineAtY = await revisionStore.baseline(for: docY)
        XCTAssertEqual(baselineAtY?.authority.revision, sha256(textX))

        let draftAtY = await store.editorDraftStore.loadDraft(for: docY)
        XCTAssertEqual(draftAtY?.editedText, "Unsaved Draft Y")
    }

    func testReconciliationWithoutInboxKeepsTombstoneGenerationWithoutReadingBaselineText() async throws {
        let root = try makeTempDirectory(prefix: "MetadataOnly")
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("Library")
        let support = root.appendingPathComponent("Support")
        let library = LibraryRecord(displayName: "Test", rootPath: folder.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let persistence = PersistenceStore(fileURL: support.appendingPathComponent("state.json"))
        try FileManager.default.createDirectory(at: persistence.reviewStorageDirectoryURL, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: persistence.reviewStorageDirectoryURL.appendingPathComponent("review.sqlite"))
        let store = AppStore(persistence: persistence, autoLaunchRestore: false)
        defer { store.shutdownMonitoring() }
        store.libraries = [library]
        XCTAssertNil(store.reviewInboxStore)
        let revisions = try XCTUnwrap(store.revisionReviewStore)
        let original = DocumentRevisionAuthority(revision: sha256("First"), revisionGeneration: 41)
        _ = try await revisions.captureBaselineIfNeeded(documentID: id, expected: original, current: original,
                                                        sourceText: "First", trigger: .reviewStarted)
        _ = try await revisions.approveByHuman(documentID: id, expected: original, current: original)
        let before = await revisions.snapshotReadCount

        let file = try writeUTF8("Second", to: id.relativePath, in: folder)
        let changed = try await scanSnapshot(for: library)
        _ = await store.reconcileM4Stores(for: changed, reconciliation: .init(libraryID: library.id, modified: [id]),
                                          reviewSummary: nil, isInitialBaseline: false, activeExclusions: [], isCurrent: { true })
        let observed = await revisions.reconciliationMetadata(for: id)
        XCTAssertEqual(observed?.latestAuthority?.revisionGeneration, 42)
        let stillApproved = await revisions.isRevisionApproved(documentID: id, current: original)
        XCTAssertFalse(stillApproved)

        try FileManager.default.removeItem(at: file)
        let removed = try await scanSnapshot(for: library)
        _ = await store.reconcileM4Stores(for: removed, reconciliation: .init(libraryID: library.id, removed: [id]),
                                          reviewSummary: nil, isInitialBaseline: false, activeExclusions: [], isCurrent: { true })
        let tombstone = await revisions.reconciliationMetadata(for: id)
        XCTAssertEqual(tombstone?.isDeleted, true)
        XCTAssertEqual(tombstone?.latestAuthority?.revisionGeneration, 42)

        _ = try writeUTF8("First", to: id.relativePath, in: folder)
        let recreated = try await scanSnapshot(for: library)
        _ = await store.reconcileM4Stores(for: recreated, reconciliation: .init(libraryID: library.id, added: [id]),
                                          reviewSummary: nil, isInitialBaseline: false, activeExclusions: [], isCurrent: { true })
        let latest = await revisions.reconciliationMetadata(for: id)
        XCTAssertEqual(latest?.latestAuthority, DocumentRevisionAuthority(revision: original.revision, revisionGeneration: 43))
        let stale = try await revisions.approveByHuman(documentID: id, expected: original, current: original)
        XCTAssertNotNil(stale.rejection)
        let after = await revisions.snapshotReadCount
        XCTAssertEqual(after, before)
    }

    // MARK: - 3. Deletion, Recreation, Exclusions & Revert Invalidation

    func testDeletionRecreationExclusionsAndRevertInvalidationWithZeroUntrackedPersistence() async throws {
        let workspace = try makeTempDirectory(prefix: "M4DeleteRecreateRevert")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let trackedV1 = "# Tracked\n\nRollback procedure v1.\n"
        let trackedV2 = "# Tracked\n\nRollback procedure v2.\n"
        let deletableText = "# Deletable\n\nTemporary plan.\n"
        let recreatedText = "# Deletable\n\nBrand new unrelated plan.\n"
        let excludedText = "# Draft\n\nExcluded folder note.\n"
        let personalText = "# Personal\n\nQuiet Sunday note.\n"

        _ = try writeUTF8(trackedV1, to: "tracked.md", in: libRoot)
        let deletableURL = try writeUTF8(deletableText, to: "deletable.md", in: libRoot)
        _ = try writeUTF8(excludedText, to: "drafts/secret.md", in: libRoot)
        _ = try writeUTF8(personalText, to: "personal.md", in: libRoot)

        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
        let trackedID = DocumentID(libraryID: library.id, relativePath: "tracked.md")
        let deletableID = DocumentID(libraryID: library.id, relativePath: "deletable.md")
        let excludedID = DocumentID(libraryID: library.id, relativePath: "drafts/secret.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let revisionStore = try XCTUnwrap(store.revisionReviewStore)

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        // Baseline scan must not persist unnecessary RevisionReview state for untouched documents.
        XCTAssertFalse(FileManager.default.fileExists(atPath: revisionStore.storeFileURL.path))

        // Editing an untracked personal note must NOT create RevisionReview/state.json.
        _ = try writeUTF8("# Personal\n\nUpdated quiet Sunday note.\n", to: "personal.md", in: libRoot)
        let snapPersonal = try await scanSnapshot(for: library)
        let recPersonal = LibraryReconciler.reconcile(previous: snap1, current: snapPersonal)
        await store.applySuccessfulSnapshot(snapPersonal, reconciliation: recPersonal, isInitialBaseline: false)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: revisionStore.storeFileURL.path),
            "Editing untracked personal notes must not persist per-record RevisionReview state."
        )

        // Seed annotations, baselines, approvals, and drafts on tracked, deletable, and excluded docs.
        let deletableAnchor = try captureAnchor(in: deletableText, quote: "Temporary plan", surface: .markdownSource, revision: sha256(deletableText))
        let excludedAnchor = try captureAnchor(in: excludedText, quote: "Excluded folder note", surface: .markdownSource, revision: sha256(excludedText))
        let trackedAnchor = try captureAnchor(in: trackedV1, quote: "Rollback procedure v1", surface: .markdownSource, revision: sha256(trackedV1))

        _ = try await store.privateNoteStore.createNote(documentID: deletableID, anchor: deletableAnchor, body: "Old private")
        _ = try await store.sharedCommentStore.startThread(documentID: deletableID, anchor: deletableAnchor, body: "Old shared")
        _ = try await store.privateNoteStore.createNote(documentID: excludedID, anchor: excludedAnchor, body: "Excluded private")
        _ = try await store.sharedCommentStore.startThread(documentID: excludedID, anchor: excludedAnchor, body: "Excluded shared")
        _ = try await store.sharedCommentStore.startThread(documentID: trackedID, anchor: trackedAnchor, body: "Check rollback")

        for (doc, text) in [(trackedID, trackedV1), (deletableID, deletableText), (excludedID, excludedText)] {
            let rawState = await reviewStore.documentState(for: doc)
            let state = try XCTUnwrap(rawState)
            let auth = DocumentRevisionAuthority(reviewState: state)
            _ = try await revisionStore.captureBaselineIfNeeded(for: state, expected: auth, sourceText: text, trigger: .reviewStarted)
            _ = try await revisionStore.approveByHuman(for: state, expected: auth)
        }

        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: deletableID, baseRawData: Data(deletableText.utf8), editedText: "Recovered draft", version: 1)
        )

        // Exclude `drafts/` -> excluded doc's notes, comments, baseline, and approval MUST be preserved.
        store.libraries[0].exclusions = ["drafts/"]
        let snapExcluded = try await scanSnapshot(for: store.libraries[0])
        let recExcluded = LibraryReconciler.reconcile(previous: snapPersonal, current: snapExcluded)
        await store.applySuccessfulSnapshot(snapExcluded, reconciliation: recExcluded, isInitialBaseline: false)

        let excludedNotes = try await store.privateNoteStore.notes(for: excludedID)
        let excludedThreads = try await store.sharedCommentStore.threads(for: excludedID)
        XCTAssertEqual(excludedNotes.count, 1)
        XCTAssertEqual(excludedThreads.count, 1)
        let excludedBaseline = await revisionStore.baseline(for: excludedID)
        XCTAssertNotNil(excludedBaseline)
        let excludedState = await reviewStore.documentState(for: excludedID)
        XCTAssertEqual(excludedState?.presence, .excluded)

        // Including the same bytes again keeps the original approval.
        store.libraries[0].exclusions = library.exclusions
        let snapIncluded = try await scanSnapshot(for: store.libraries[0])
        let recIncluded = LibraryReconciler.reconcile(previous: snapExcluded, current: snapIncluded)
        await store.applySuccessfulSnapshot(snapIncluded, reconciliation: recIncluded, isInitialBaseline: false)
        let rawIncludedState = await reviewStore.documentState(for: excludedID)
        let includedState = try XCTUnwrap(rawIncludedState)
        XCTAssertEqual(includedState.presence, .present)
        let includedApproval = await revisionStore.isRevisionApproved(for: includedState)
        XCTAssertTrue(includedApproval)

        // Delete `deletable.md` and modify `tracked.md` (v1 -> v2) in one batch.
        try FileManager.default.removeItem(at: deletableURL)
        _ = try writeUTF8(trackedV2, to: "tracked.md", in: libRoot)
        let snapDeleted = try await scanSnapshot(for: store.libraries[0])
        let recDeleted = LibraryReconciler.reconcile(previous: snapIncluded, current: snapDeleted)
        await store.applySuccessfulSnapshot(snapDeleted, reconciliation: recDeleted, isInitialBaseline: false)

        // Deleted doc loses stale notes/comments/approval/baseline, while preserving recoverable draft!
        let notesAfterDelete = try await store.privateNoteStore.notes(for: deletableID)
        let threadsAfterDelete = try await store.sharedCommentStore.threads(for: deletableID)
        XCTAssertTrue(notesAfterDelete.isEmpty)
        XCTAssertTrue(threadsAfterDelete.isEmpty)
        let deletedBaseline = await revisionStore.baseline(for: deletableID)
        XCTAssertNil(deletedBaseline)
        let preservedDraft = await store.editorDraftStore.loadDraft(for: deletableID)
        XCTAssertEqual(preservedDraft?.editedText, "Recovered draft")

        // Modified tracked doc keeps shared thread attached and invalidates prior approval.
        let trackedThreads = try await store.sharedCommentStore.threads(for: trackedID)
        XCTAssertEqual(trackedThreads.count, 1)
        let rawTrackedStateV2 = await reviewStore.documentState(for: trackedID)
        let trackedStateV2 = try XCTUnwrap(rawTrackedStateV2)
        let approvalV2 = await revisionStore.currentApprovalStatus(for: trackedStateV2)
        if case .invalidatedByChange = approvalV2 {
            // expected
        } else {
            XCTFail("Expected approval to be invalidated after change, got \(approvalV2)")
        }

        // Recreate `deletable.md` and revert `tracked.md` (v2 -> v1):
        // - recreated file gets no stale comments/approval and clears deleted tombstone
        // - reverted tracked file stays invalidated because revisionGeneration incremented!
        _ = try writeUTF8(recreatedText, to: "deletable.md", in: libRoot)
        _ = try writeUTF8(trackedV1, to: "tracked.md", in: libRoot)
        let snapRecreated = try await scanSnapshot(for: store.libraries[0])
        let recRecreated = LibraryReconciler.reconcile(previous: snapDeleted, current: snapRecreated)
        await store.applySuccessfulSnapshot(snapRecreated, reconciliation: recRecreated, isInitialBaseline: false)

        let rawRecreatedState = await reviewStore.documentState(for: deletableID)
        let recreatedState = try XCTUnwrap(rawRecreatedState)
        let recreatedApproval = await revisionStore.currentApprovalStatus(for: recreatedState)
        XCTAssertEqual(recreatedApproval, .notApproved)
        let recreatedThreads = try await store.sharedCommentStore.threads(for: deletableID)
        XCTAssertTrue(recreatedThreads.isEmpty)
        let draftStillPreserved = await store.editorDraftStore.loadDraft(for: deletableID)
        XCTAssertEqual(draftStillPreserved?.editedText, "Recovered draft")

        let rawTrackedStateReverted = await reviewStore.documentState(for: trackedID)
        let trackedStateReverted = try XCTUnwrap(rawTrackedStateReverted)
        let approvalReverted = await revisionStore.currentApprovalStatus(for: trackedStateReverted)
        XCTAssertFalse(approvalReverted.isApproved, "Reverting A -> B -> A must not resurrect prior approval.")
    }

    // MARK: - 4. Human Save Reload Preserves Anchor, Invalidates Approval & Avoids Inbox

    func testReloadAfterHumanSavePreservesReadingPositionAndAvoidsInboxEntry() async throws {
        let workspace = try makeTempDirectory(prefix: "M4HumanSaveReload")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let v1 = "# Plan\n\nIntro paragraph.\n\n## Rollout\n\nTarget paragraph to keep in view.\n"
        let v2 = "# Plan\n\nIntro paragraph.\n\nAdded context paragraph above.\n\n## Rollout\n\nTarget paragraph to keep in view.\n"
        _ = try writeUTF8(v1, to: "plan.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let revisionStore = try XCTUnwrap(store.revisionReviewStore)

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)

        let rawInitialState = await reviewStore.documentState(for: docID)
        let initialState = try XCTUnwrap(rawInitialState)
        let initialAuth = DocumentRevisionAuthority(reviewState: initialState)
        _ = try await revisionStore.approveByHuman(for: initialState, expected: initialAuth)

        store.openDocument(docID, userInitiated: true)
        await flushDocumentWork(store)

        let original = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
        let targetOffset = original.range(of: "Target paragraph").location
        store.reportReadingPosition(characterOffset: targetOffset, scrollFraction: 0.65)
        XCTAssertEqual(store.currentDocumentRevision, sha256(v1))

        // Simulate human save writing v2 directly to disk and invoking reloadAfterHumanSave.
        _ = try writeUTF8(v2, to: "plan.md", in: libRoot)
        store.reloadAfterHumanSave(docID, saved: .init(revision: sha256(v2), data: Data(v2.utf8)))
        await store.humanSaveRescanTasks[library.id]?.value
        await flushDocumentWork(store)

        let updated = await waitUntil {
            guard let state = await reviewStore.documentState(for: docID) else { return false }
            return state.currentRevision == self.sha256(v2) && store.currentDocumentRevision == self.sha256(v2)
                && state.isCurrentRevisionRead
        }
        XCTAssertTrue(updated)
        XCTAssertEqual(store.loadedDocument?.sourceText, v2)
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertNil(store.currentDocumentComparison)
        let retained = await reviewStore.retainedLastReadSource(for: docID)
        XCTAssertEqual(retained?.text, v2)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty, "Human save must never create an Inbox entry.")
        let reloaded = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
        let movedOffset = reloaded.range(of: "Target paragraph").location
        XCTAssertGreaterThan(movedOffset, targetOffset)
        XCTAssertEqual(store.currentLiveAnchor.characterOffset, movedOffset, "The reading position must follow its paragraph.")

        let rawPostSaveState = await reviewStore.documentState(for: docID)
        let postSaveState = try XCTUnwrap(rawPostSaveState)
        XCTAssertEqual(postSaveState.status, .baseline)
        let approvalAfterSave = await revisionStore.currentApprovalStatus(for: postSaveState)
        guard case .invalidatedByChange(let previous, let current) = approvalAfterSave else {
            return XCTFail("Human save must invalidate prior approval, got \(approvalAfterSave)")
        }
        XCTAssertEqual(previous.authority, initialAuth)
        XCTAssertEqual(current, DocumentRevisionAuthority(reviewState: postSaveState))
    }

    func testIntermediateWatcherSnapshotDoesNotAcknowledgeOrForgetANewerSave() async throws {
        let workspace = try makeTempDirectory(prefix: "M4IntermediateScan")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Docs", isDirectory: true)
        let library = LibraryRecord(displayName: "Docs", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        try writeUTF8("# Plan\n", to: id.relativePath, in: root)
        let (store, _, inbox) = try makeStore(appSupportDir: workspace.appendingPathComponent("State"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let baseline = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baseline, reconciliation: nil, isInitialBaseline: true)
        store.openDocument(id, userInitiated: true)
        await flushDocumentWork(store)

        let intermediate = "# Plan\n\nDraft.\n"
        let final = "# Plan\r\n\r\nFinal.\r\n"
        try writeUTF8(intermediate, to: id.relativePath, in: root)
        let earlierScan = try await scanSnapshot(for: library)
        try writeUTF8(final, to: id.relativePath, in: root)
        let savedScan = try await scanSnapshot(for: library)
        // The editor completed its second write before the first scan was delivered.
        store.pendingEditorSaves[id] = .init(
            revision: sha256(final), data: Data(final.utf8), identity: savedScan.documents[id]?.filesystemIdentity
        )
        await store.applySuccessfulSnapshot(
            earlierScan, reconciliation: LibraryReconciler.reconcile(previous: baseline, current: earlierScan),
            isInitialBaseline: false
        )
        await flushDocumentWork(store)
        let earlierState = await inbox.documentState(for: id)
        XCTAssertEqual(earlierState?.currentRevision, sha256(intermediate))
        XCTAssertEqual(earlierState?.isCurrentRevisionRead, false)
        XCTAssertEqual(store.pendingEditorSaves[id]?.revision, sha256(final))
        XCTAssertEqual(store.currentDocumentRevision, sha256(final))
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertNil(store.currentDocumentComparison)
        XCTAssertFalse(store.canCompareCurrentDocumentChanges)

        await store.applySuccessfulSnapshot(
            savedScan, reconciliation: LibraryReconciler.reconcile(previous: earlierScan, current: savedScan),
            isInitialBaseline: false
        )
        await flushDocumentWork(store)
        let savedState = await inbox.documentState(for: id)
        let prior = await inbox.retainedLastReadSource(for: id)
        XCTAssertEqual(savedState?.isCurrentRevisionRead, true)
        XCTAssertEqual(prior?.text, final)
        XCTAssertNil(store.pendingEditorSaves[id])
        XCTAssertNil(store.readerChangeNotice)
        XCTAssertFalse(store.changedSinceReading.contains(id))
    }

    func testExternalEditOvertakingEditorSaveStaysUnread() async throws {
        let workspace = try makeTempDirectory(prefix: "SaveRace")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let original = "# Original\n"
        let saved = "# Saved\n"
        let other = "# New external edit\n"
        _ = try writeUTF8(original, to: "plan.md", in: root)
        let library = LibraryRecord(displayName: "Docs", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let (store, _, inbox) = try makeStore(appSupportDir: workspace.appendingPathComponent("State"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(first, reconciliation: nil, isInitialBaseline: true)
        store.openDocument(id, userInitiated: true)
        await flushDocumentWork(store)
        _ = try writeUTF8(saved, to: "plan.md", in: root)
        _ = try writeUTF8(other, to: "plan.md", in: root)
        store.reloadAfterHumanSave(id, saved: .init(revision: sha256(saved), data: Data(saved.utf8)))
        await store.humanSaveRescanTasks[library.id]?.value
        let settled = await waitUntil {
            let state = await inbox.documentState(for: id)
            return state?.currentRevision == self.sha256(other) && store.currentDocumentRevision == self.sha256(other)
        }
        XCTAssertTrue(settled)
        await flushDocumentWork(store)
        let state = await inbox.documentState(for: id)
        XCTAssertEqual(state?.isCurrentRevisionRead, false)
        XCTAssertEqual(store.readerChangeNotice?.currentText, other)
        XCTAssertEqual(store.readerChangeNotice?.priorText, original)
        XCTAssertNil(store.pendingEditorSaves[id])
    }

    func testSaveReceiptDoesNotMarkAnIdenticalReplacementFileRead() async throws {
        let workspace = try makeTempDirectory(prefix: "SaveReplacement")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        let library = LibraryRecord(displayName: "Docs", rootPath: root.path)
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let (store, _, inbox) = try makeStore(appSupportDir: workspace.appendingPathComponent("State"), libraries: [library])
        defer { store.shutdownMonitoring() }
        try writeUTF8("# Original\n", to: id.relativePath, in: root)
        let baseline = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baseline, reconciliation: nil, isInitialBaseline: true)
        store.openDocument(id, userInitiated: true)
        await flushDocumentWork(store)

        let text = "# Saved\n"
        try writeUTF8(text, to: id.relativePath, in: root)
        let saved = try await scanSnapshot(for: library)
        let identity = try XCTUnwrap(saved.documents[id]?.filesystemIdentity)
        try writeUTF8(text, to: id.relativePath, in: root)
        let replacement = try await scanSnapshot(for: library)
        XCTAssertNotEqual(identity, replacement.documents[id]?.filesystemIdentity)
        store.reloadAfterHumanSave(id, saved: .init(revision: sha256(text), data: Data(text.utf8), identity: identity))
        await store.humanSaveRescanTasks[library.id]?.value
        let settled = await waitUntil {
            await inbox.documentState(for: id)?.currentRevision == self.sha256(text)
        }
        XCTAssertTrue(settled)
        await flushDocumentWork(store)
        let state = await inbox.documentState(for: id)
        XCTAssertEqual(state?.isCurrentRevisionRead, false)
        XCTAssertNil(store.pendingEditorSaves[id])
        XCTAssertEqual(store.readerChangeNotice?.priorText, "# Original\n")
        XCTAssertEqual(store.readerChangeNotice?.currentText, text)
        XCTAssertTrue(store.canCompareCurrentDocumentChanges)
    }

    // MARK: - 5. Library Removal, Launch Pruning & MCP Feedback Wiring

    func testRemoveLibraryAndRelaunchPruningCleanM4StoresWithoutTouchingUserFilesOrOfflineLibraries() async throws {
        let workspace = try makeTempDirectory(prefix: "M4LibraryRemoval")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let rootOffline = workspace.appendingPathComponent("LibOffline", isDirectory: true)
        let rootOfflineMoved = workspace.appendingPathComponent("LibOfflineMoved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [rootA, rootB, rootOffline] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let textA = "# Alpha\n\nAlpha passage.\n"
        let textB = "# Beta\n\nBeta passage.\n"
        let textOffline = "# Offline\n\nOffline passage.\n"
        _ = try writeUTF8(textA, to: "a.md", in: rootA)
        _ = try writeUTF8(textB, to: "b.md", in: rootB)
        _ = try writeUTF8(textOffline, to: "offline.md", in: rootOffline)

        let beforeA = try directorySnapshot(at: rootA)
        let beforeB = try directorySnapshot(at: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)
        let libOffline = LibraryRecord(displayName: "Offline", rootPath: rootOffline.path)

        let docA = DocumentID(libraryID: libA.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: libB.id, relativePath: "b.md")
        let docOffline = DocumentID(libraryID: libOffline.id, relativePath: "offline.md")

        let (store, persistence, reviewStore) = try makeStore(
            appSupportDir: appSupport,
            libraries: [libA, libB, libOffline]
        )
        defer { store.shutdownMonitoring() }
        let revisionStore = try XCTUnwrap(store.revisionReviewStore)

        for lib in [libA, libB, libOffline] {
            let snap = try await scanSnapshot(for: lib)
            await store.applySuccessfulSnapshot(snap, reconciliation: nil, isInitialBaseline: true)
        }

        for (doc, text, quote) in [
            (docA, textA, "Alpha passage"),
            (docB, textB, "Beta passage"),
            (docOffline, textOffline, "Offline passage")
        ] {
            let anchor = try captureAnchor(in: text, quote: quote, surface: .markdownSource, revision: sha256(text))
            _ = try await store.privateNoteStore.createNote(documentID: doc, anchor: anchor, body: "Private \(quote)")
            _ = try await store.sharedCommentStore.startThread(documentID: doc, anchor: anchor, body: "Shared \(quote)")
            let rawState = await reviewStore.documentState(for: doc)
            let state = try XCTUnwrap(rawState)
            let auth = DocumentRevisionAuthority(reviewState: state)
            _ = try await revisionStore.approveByHuman(for: state, expected: auth)
            _ = try await store.editorDraftStore.save(
                EditorDraft(documentID: doc, baseRawData: Data(text.utf8), editedText: "Draft \(quote)", version: 1)
            )
        }

        // Remove libA -> must purge libA from all 4 M4 stores while keeping libB, libOffline, and disk files untouched.
        store.removeLibrary(id: libA.id)
        let interrupted = persistence.load()
        XCTAssertEqual(interrupted.pendingLibraryRemovals, [libA.id])
        XCTAssertEqual(store.statusBanner?.message, "Removed “\(libA.displayName)” from Neon Ink. Your files and folders are unchanged.")
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertTrue(store.statusBanner?.message.contains("cleared this library’s unsaved changes") == true)
        XCTAssertTrue(persistence.load().pendingLibraryRemovals.isEmpty)

        let notesA = try await store.privateNoteStore.allNotes(in: libA.id)
        let threadsA = try await store.sharedCommentStore.allThreads(in: libA.id)
        let draftsA = await store.editorDraftStore.listDrafts(forLibraryID: libA.id)
        let approvalA = await revisionStore.currentApprovalStatus(
            for: docA,
            current: DocumentRevisionAuthority(revision: sha256(textA), revisionGeneration: 0)
        )
        XCTAssertTrue(notesA.isEmpty)
        XCTAssertTrue(threadsA.isEmpty)
        XCTAssertTrue(draftsA.isEmpty)
        XCTAssertEqual(approvalA, .notApproved)
        XCTAssertEqual(try savedRegistry(persistence).libraries.map(\.id), [libB.id, libOffline.id])

        let notesB = try await store.privateNoteStore.allNotes(in: libB.id)
        let threadsB = try await store.sharedCommentStore.allThreads(in: libB.id)
        let draftsB = await store.editorDraftStore.listDrafts(forLibraryID: libB.id)
        XCTAssertEqual(notesB.count, 1)
        XCTAssertEqual(threadsB.count, 1)
        XCTAssertEqual(draftsB.count, 1)
        XCTAssertEqual(try directorySnapshot(at: rootA), beforeA)
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeB)

        try persistence.save(interrupted)
        // Seed orphaned libA records again and move libOffline away, then verify relaunch pruning
        // removes orphaned libA while preserving registered offline libOffline.
        let orphanAnchor = try captureAnchor(in: textA, quote: "Alpha passage", surface: .markdownSource, revision: sha256(textA))
        _ = try await store.privateNoteStore.createNote(documentID: docA, anchor: orphanAnchor, body: "Orphan")
        _ = try await store.sharedCommentStore.startThread(documentID: docA, anchor: orphanAnchor, body: "Orphan")
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: docA, baseRawData: Data(textA.utf8), editedText: "Orphan Draft", version: 2)
        )
        try FileManager.default.moveItem(at: rootOffline, to: rootOfflineMoved)

        let (relaunched, _, _) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }
        relaunched.restoreOnLaunch()
        await relaunched.restoreOnLaunchTask?.value

        let registry = try savedRegistry(persistence)
        XCTAssertEqual(registry.libraries.map(\.id), [libB.id, libOffline.id])
        XCTAssertTrue(registry.pendingLibraryRemovals.isEmpty)
        let prunedNotesA = try await relaunched.privateNoteStore.allNotes(in: libA.id)
        let prunedThreadsA = try await relaunched.sharedCommentStore.allThreads(in: libA.id)
        let prunedDraftsA = await relaunched.editorDraftStore.listDrafts(forLibraryID: libA.id)
        XCTAssertTrue(prunedNotesA.isEmpty)
        XCTAssertTrue(prunedThreadsA.isEmpty)
        XCTAssertTrue(prunedDraftsA.isEmpty)

        let offlineNotes = try await relaunched.privateNoteStore.allNotes(in: libOffline.id)
        let offlineThreads = try await relaunched.sharedCommentStore.allThreads(in: libOffline.id)
        let offlineDrafts = await relaunched.editorDraftStore.listDrafts(forLibraryID: libOffline.id)
        XCTAssertEqual(offlineNotes.count, 1)
        XCTAssertEqual(offlineThreads.count, 1)
        XCTAssertEqual(offlineDrafts.count, 1)

        relaunched.saveImmediately()
        relaunched.shutdownMonitoring()
        store.shutdownMonitoring()

        let future = AppStateSnapshot(schemaVersion: AppStateSnapshot.currentSchemaVersion + 1, libraries: [libB])
        let duplicate = AppStateSnapshot(libraries: [libB, libB])
        let inputs: [Data?] = [Data("{corrupt".utf8), try JSONEncoder().encode(future), try JSONEncoder().encode(duplicate), nil]
        for input in inputs {
            if let input {
                try input.write(to: persistence.fileURL, options: .atomic)
            } else {
                try FileManager.default.removeItem(at: persistence.fileURL)
            }
            for _ in 0..<2 {
                let launch = AppStore(persistence: PersistenceStore(fileURL: persistence.fileURL))
                await launch.restoreOnLaunchTask?.value
                XCTAssertTrue(launch.libraries.isEmpty)
                XCTAssertTrue(launch.statusBanner?.message.contains("library list") == true)
                XCTAssertThrowsError(try launch.persistCurrentState())
                launch.saveImmediately()
                launch.shutdownMonitoring()
                XCTAssertEqual(try? Data(contentsOf: persistence.fileURL), input)
                XCTAssertTrue(try launch.privateNoteStore.hasRecords(forLibraryID: libB.id))
                XCTAssertTrue(try launch.sharedCommentStore.hasRecords(forLibraryID: libB.id))
                XCTAssertTrue(try launch.editorDraftStore.hasRecords(forLibraryID: libB.id))
                XCTAssertTrue(try XCTUnwrap(launch.revisionReviewStore).hasRecords(forLibraryID: libB.id))
                let review = await launch.reviewInboxStore?.documentState(for: docB)
                XCTAssertNotNil(review)
            }
        }
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeB)
    }

    func testMakeMCPToolHandlerWiresSharedCommentsExcludesPrivateNotesAndDoesNotRetainStore() async throws {
        let workspace = try makeTempDirectory(prefix: "M4MCPFeedbackHandler")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let docText = "# Spec\n\nRollback steps go here.\n"
        let docRev = sha256(docText)
        _ = try writeUTF8(docText, to: "spec.md", in: libRoot)
        let library = LibraryRecord(displayName: "SpecLib", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "spec.md")

        weak var weakStore: AppStore?
        let handler: MCPLiveToolHandler

        do {
            let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
            weakStore = store
            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

            let anchor = try captureAnchor(in: docText, quote: "Rollback steps", surface: .markdownSource, revision: docRev)
            _ = try await store.privateNoteStore.createNote(documentID: docID, anchor: anchor, body: "Strictly private note")
            let thread = try await store.sharedCommentStore.startThread(
                documentID: docID,
                anchor: anchor,
                body: "Please add rollback steps."
            )

            handler = store.makeMCPToolHandler()

            let comments = try await handler.getComments(
                MCPGetCommentsRequest(libraryID: library.id, path: "spec.md")
            )
            XCTAssertEqual(comments.threads.count, 1)
            XCTAssertEqual(comments.threads.first?.threadID, thread.id)

            let reply = try await handler.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: library.id,
                    path: "spec.md",
                    expectedRevision: docRev,
                    threadID: thread.id,
                    body: "Added rollback steps."
                )
            )
            XCTAssertEqual(reply.thread.threadID, thread.id)

            let persistedThreads = try await store.sharedCommentStore.threads(for: docID)
            XCTAssertEqual(persistedThreads.first?.messages.count, 2)
            XCTAssertEqual(persistedThreads.first?.messages.last?.author, .agent)
            store.shutdownMonitoring()
        }

        // Optimized builds could otherwise release the handler before the check.
        defer { withExtendedLifetime(handler) {} }
        let released = await waitUntil(timeout: 2.0) {
            weakStore == nil
        }
        XCTAssertTrue(released, "MCPLiveToolHandler onFeedbackChange callback must not retain AppStore.")
    }

    // MARK: - 6. Atomic Annotation Reconciliation: New File at Old Path, Unannotated Overwrite & Content-Only Fast Path

    func testRenameWithNewFileAtOldPathAndUnannotatedOverwriteReconcileAnnotationsAtomically() async throws {
        let workspace = try makeTempDirectory(prefix: "M4NewFileAtOldPathAndOverwrite")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let textA = "# Alpha\n\nOriginal alpha paragraph.\n"
        let textNewA = "# Brand New Alpha\n\nCompletely unrelated new document.\n"
        let textStale = "# Stale Target\n\nOld target content.\n"
        let textClean = "# Clean Source\n\nUnannotated incoming content.\n"

        let urlA = try writeUTF8(textA, to: "a.md", in: libRoot)
        let urlMoved = libRoot.appendingPathComponent("moved.md", isDirectory: false)
        let urlStale = try writeUTF8(textStale, to: "stale.md", in: libRoot)
        let urlClean = try writeUTF8(textClean, to: "clean.md", in: libRoot)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docMoved = DocumentID(libraryID: library.id, relativePath: "moved.md")
        let docStale = DocumentID(libraryID: library.id, relativePath: "stale.md")
        let docClean = DocumentID(libraryID: library.id, relativePath: "clean.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)

        let anchorA = try captureAnchor(in: textA, quote: "Original alpha", surface: .markdownSource, revision: sha256(textA))
        let anchorStale = try captureAnchor(in: textStale, quote: "Old target", surface: .markdownSource, revision: sha256(textStale))

        let noteA = try await store.privateNoteStore.createNote(documentID: docA, anchor: anchorA, body: "Private A")
        _ = try await store.privateNoteStore.createNote(documentID: docStale, anchor: anchorStale, body: "Stale Private")

        var threadA = try await store.sharedCommentStore.startThread(documentID: docA, anchor: anchorA, body: "Shared A")
        threadA = try await store.sharedCommentStore.reply(
            documentID: docA,
            threadID: threadA.id,
            body: "Agent reply",
            author: .agent
        )
        threadA = try await store.sharedCommentStore.resolveThread(documentID: docA, threadID: threadA.id)
        _ = try await store.sharedCommentStore.startThread(documentID: docStale, anchor: anchorStale, body: "Stale Shared")

        // In one batch:
        // 1. Move a.md -> moved.md (preserving inode) AND write a brand-new file at a.md.
        // 2. Overwrite annotated stale.md with unannotated clean.md.
        try FileManager.default.moveItem(at: urlA, to: urlMoved)
        _ = try writeUTF8(textNewA, to: "a.md", in: libRoot)
        try FileManager.default.removeItem(at: urlStale)
        try FileManager.default.moveItem(at: urlClean, to: urlStale)

        let nextSnap = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: baselineSnap, current: nextSnap)
        await store.applySuccessfulSnapshot(nextSnap, reconciliation: rec, isInitialBaseline: false)

        // Incoming a.md -> moved.md preserves exact note/thread metadata without being dropped.
        let notesAtMoved = try await store.privateNoteStore.notes(for: docMoved)
        XCTAssertEqual(notesAtMoved.map(\.id), [noteA.id])
        XCTAssertEqual(notesAtMoved.map(\.body), ["Private A"])

        let threadsAtMoved = try await store.sharedCommentStore.threads(for: docMoved)
        XCTAssertEqual(threadsAtMoved.count, 1)
        XCTAssertEqual(threadsAtMoved[0].id, threadA.id)
        XCTAssertEqual(threadsAtMoved[0].messages, threadA.messages)
        XCTAssertTrue(threadsAtMoved[0].isResolved)

        // New file created at old path a.md starts clean with zero stale annotations.
        let notesAtNewA = try await store.privateNoteStore.notes(for: docA)
        let threadsAtNewA = try await store.sharedCommentStore.threads(for: docA)
        XCTAssertTrue(notesAtNewA.isEmpty)
        XCTAssertTrue(threadsAtNewA.isEmpty)

        // Unannotated clean.md overwriting stale.md deletes stale.md's annotations.
        let notesAtStale = try await store.privateNoteStore.notes(for: docStale)
        let threadsAtStale = try await store.sharedCommentStore.threads(for: docStale)
        let notesAtClean = try await store.privateNoteStore.notes(for: docClean)
        let threadsAtClean = try await store.sharedCommentStore.threads(for: docClean)
        XCTAssertTrue(notesAtStale.isEmpty)
        XCTAssertTrue(threadsAtStale.isEmpty)
        XCTAssertTrue(notesAtClean.isEmpty)
        XCTAssertTrue(threadsAtClean.isEmpty)

        // No temporary staging identities exist in persisted storage.
        let rawPrivate = try String(contentsOf: store.privateNoteStore.storageFileURL, encoding: .utf8)
        let rawShared = try String(contentsOf: store.sharedCommentStore.storageFileURL, encoding: .utf8)
        XCTAssertFalse(rawPrivate.contains("__neonink_rename_staging__"))
        XCTAssertFalse(rawShared.contains("__neonink_rename_staging__"))
    }

    func testContentOnlyChangesSkipAnnotationStoreReadsAndUnexclusionPreservesAnnotations() async throws {
        let workspace = try makeTempDirectory(prefix: "M4ContentOnlyAndUnexclude")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let docV1 = "# Guide\n\nInitial content.\n"
        let docV2 = "# Guide\n\nUpdated content only.\n"
        let excludedText = "# Hidden\n\nSecret draft passage.\n"
        _ = try writeUTF8(docV1, to: "guide.md", in: libRoot)
        _ = try writeUTF8(excludedText, to: "drafts/hidden.md", in: libRoot)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let excludedID = DocumentID(libraryID: library.id, relativePath: "drafts/hidden.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        let excludedAnchor = try captureAnchor(in: excludedText, quote: "Secret draft", surface: .markdownSource, revision: sha256(excludedText))
        let excludedNote = try await store.privateNoteStore.createNote(documentID: excludedID, anchor: excludedAnchor, body: "Keep hidden note")
        let excludedThread = try await store.sharedCommentStore.startThread(documentID: excludedID, anchor: excludedAnchor, body: "Keep hidden thread")

        // Exclude then un-exclude `drafts/` -> annotations must survive both transitions.
        store.libraries[0].exclusions = ["drafts/"]
        let snapExcluded = try await scanSnapshot(for: store.libraries[0])
        let recExcluded = LibraryReconciler.reconcile(previous: snap1, current: snapExcluded)
        await store.applySuccessfulSnapshot(snapExcluded, reconciliation: recExcluded, isInitialBaseline: false)

        store.libraries[0].exclusions = []
        let snapRestored = try await scanSnapshot(for: store.libraries[0])
        let recRestored = LibraryReconciler.reconcile(previous: snapExcluded, current: snapRestored)
        await store.applySuccessfulSnapshot(snapRestored, reconciliation: recRestored, isInitialBaseline: false)

        let restoredNotes = try await store.privateNoteStore.notes(for: excludedID)
        let restoredThreads = try await store.sharedCommentStore.threads(for: excludedID)
        XCTAssertEqual(restoredNotes, [excludedNote])
        XCTAssertEqual(restoredThreads, [excludedThread])

        // Replace both annotation files with invalid JSON, then perform a content-only change on guide.md:
        // because there are no renames/deletes/recreations, neither annotation store should be read.
        try Data("{corrupt".utf8).write(to: store.privateNoteStore.storageFileURL, options: .atomic)
        try Data("{corrupt".utf8).write(to: store.sharedCommentStore.storageFileURL, options: .atomic)

        _ = try writeUTF8(docV2, to: "guide.md", in: libRoot)
        let snapEdited = try await scanSnapshot(for: store.libraries[0])
        let recEdited = LibraryReconciler.reconcile(previous: snapRestored, current: snapEdited)
        await store.applySuccessfulSnapshot(snapEdited, reconciliation: recEdited, isInitialBaseline: false)

        XCTAssertNil(
            store.statusBanner,
            "Content-only edits with no renames, deletions, or recreations must not read annotation stores."
        )
    }

    // MARK: - 7. Temporary Deletion Tombstoning, Exact-Revision Return, MCP Isolation & Unsupported Paths

    func testTemporaryDeletionPreservesAnnotationsForSameRevisionReturnAndIsolatesUnrelatedReuseAndMCP() async throws {
        let workspace = try makeTempDirectory(prefix: "M4TemporaryDeletionReturn")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Repo", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let planV1 = "# Migration Plan\n\nStep 1: drain connections before rollback.\n"
        let planV2 = "# Migration Plan\n\nStep 1: drain connections before rollback.\n\nStep 2: verify canary metrics.\n"
        let unrelatedPlan = "# Completely Unrelated Document\n\nDifferent content reusing the same path.\n"
        let planV1Rev = sha256(planV1)
        let unrelatedRev = sha256(unrelatedPlan)

        let planURL = try writeUTF8(planV1, to: "docs/plan.md", in: libRoot)
        let library = LibraryRecord(displayName: "Repo", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "docs/plan.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }
        let revisionStore = try XCTUnwrap(store.revisionReviewStore)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

        let snapV1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snapV1, reconciliation: nil, isInitialBaseline: true)

        // Seed a private note and a resolved shared thread with an agent reply on v1.
        let anchorV1 = try captureAnchor(in: planV1, quote: "drain connections", surface: .markdownSource, revision: planV1Rev)
        let privateNote = try await store.privateNoteStore.createNote(
            documentID: planID,
            anchor: anchorV1,
            body: "Private reminder: check shadow traffic."
        )
        var sharedThread = try await store.sharedCommentStore.startThread(
            documentID: planID,
            anchor: anchorV1,
            body: "How do we roll back if draining stalls?"
        )
        sharedThread = try await store.sharedCommentStore.reply(
            documentID: planID,
            threadID: sharedThread.id,
            body: "Added a timeout and fallback step.",
            author: .agent
        )
        sharedThread = try await store.sharedCommentStore.resolveThread(
            documentID: planID,
            threadID: sharedThread.id
        )

        // Edit in place to v2 (annotations remain attached; deletion will later capture exact last revision v2).
        _ = try writeUTF8(planV2, to: "docs/plan.md", in: libRoot)
        let snapV2 = try await scanSnapshot(for: library)
        let recV1ToV2 = LibraryReconciler.reconcile(previous: snapV1, current: snapV2)
        await store.applySuccessfulSnapshot(snapV2, reconciliation: recV1ToV2, isInitialBaseline: false)

        let rawStateV2 = await reviewStore.documentState(for: planID)
        let stateV2 = try XCTUnwrap(rawStateV2)
        let authV2 = DocumentRevisionAuthority(reviewState: stateV2)
        _ = try await revisionStore.approveByHuman(for: stateV2, expected: authV2)

        // 1. Simulate `git checkout main` (docs/plan.md disappears temporarily).
        try FileManager.default.removeItem(at: planURL)
        let snapDeleted = try await scanSnapshot(for: library)
        let recDeleted = LibraryReconciler.reconcile(previous: snapV2, current: snapDeleted)
        await store.applySuccessfulSnapshot(snapDeleted, reconciliation: recDeleted, isInitialBaseline: false)

        // Active queries hide tombstoned annotations while per-library presence probes still report data.
        let notesWhileDeleted = try await store.privateNoteStore.notes(for: planID)
        let threadsWhileDeleted = try await store.sharedCommentStore.threads(for: planID)
        XCTAssertTrue(notesWhileDeleted.isEmpty)
        XCTAssertTrue(threadsWhileDeleted.isEmpty)
        XCTAssertTrue(try store.privateNoteStore.hasRecords(forLibraryID: library.id))
        XCTAssertTrue(try store.sharedCommentStore.hasRecords(forLibraryID: library.id))

        // 2. Simulate unrelated file created at the same path (`git checkout other-branch`):
        //    neither local reads nor MCP may attach or disclose tombstoned annotations.
        _ = try writeUTF8(unrelatedPlan, to: "docs/plan.md", in: libRoot)
        let snapUnrelated = try await scanSnapshot(for: library)
        let recUnrelated = LibraryReconciler.reconcile(previous: snapDeleted, current: snapUnrelated)
        await store.applySuccessfulSnapshot(snapUnrelated, reconciliation: recUnrelated, isInitialBaseline: false)

        let notesOnUnrelated = try await store.privateNoteStore.notes(for: planID)
        let threadsOnUnrelated = try await store.sharedCommentStore.threads(for: planID)
        XCTAssertTrue(notesOnUnrelated.isEmpty)
        XCTAssertTrue(threadsOnUnrelated.isEmpty)

        let mcpHandler = store.makeMCPToolHandler()
        let mcpCommentsUnrelated = try await mcpHandler.getComments(
            MCPGetCommentsRequest(libraryID: library.id, path: "docs/plan.md")
        )
        XCTAssertTrue(mcpCommentsUnrelated.threads.isEmpty)
        do {
            _ = try await mcpHandler.replyToComment(
                MCPReplyToCommentRequest(
                    libraryID: library.id,
                    path: "docs/plan.md",
                    expectedRevision: unrelatedRev,
                    threadID: sharedThread.id,
                    body: "Should not reply to tombstoned thread"
                )
            )
            XCTFail("Expected threadNotFound on unrelated file at reused path")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error, MCPFeedbackError.threadNotFound(threadID: sharedThread.id).toolExecutionError)
        }

        // 3. Simulate switching back via main + app relaunch + returning exact v2 bytes (fresh inode).
        try FileManager.default.removeItem(at: planURL)
        let snapDeletedAgain = try await scanSnapshot(for: library)
        let recDeletedAgain = LibraryReconciler.reconcile(previous: snapUnrelated, current: snapDeletedAgain)
        await store.applySuccessfulSnapshot(snapDeletedAgain, reconciliation: recDeletedAgain, isInitialBaseline: false)
        store.saveImmediately()

        let (relaunched, _, relaunchedReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }
        let relaunchedRevisionStore = try XCTUnwrap(relaunched.revisionReviewStore)

        _ = try writeUTF8(planV2, to: "docs/plan.md", in: libRoot)
        let snapReturnedV2 = try await scanSnapshot(for: library)
        let recReturnedV2 = LibraryReconciler.reconcile(previous: snapDeletedAgain, current: snapReturnedV2)
        await relaunched.applySuccessfulSnapshot(snapReturnedV2, reconciliation: recReturnedV2, isInitialBaseline: false)

        // Exact content restores private notes. Reappearing files cannot republish feedback.
        let restoredNotes = try await relaunched.privateNoteStore.notes(for: planID)
        let restoredThreads = try await relaunched.sharedCommentStore.threads(for: planID)
        XCTAssertEqual(restoredNotes, [privateNote])
        XCTAssertTrue(restoredThreads.isEmpty)

        // Approval still requires a fresh human decision after deletion/recreation.
        let rawReturnedState = await relaunchedReviewStore.documentState(for: planID)
        let returnedState = try XCTUnwrap(rawReturnedState)
        let approvalAfterReturn = await relaunchedRevisionStore.currentApprovalStatus(for: returnedState)
        XCTAssertEqual(approvalAfterReturn, .notApproved)

        let returnedComments = try await relaunched.makeMCPToolHandler().getComments(
            MCPGetCommentsRequest(libraryID: library.id, path: "docs/plan.md", includeResolved: true)
        )
        XCTAssertTrue(returnedComments.threads.isEmpty)
        XCTAssertTrue(try relaunched.sharedCommentStore.hasRecords(forLibraryID: library.id))

        // Only confirmation for the still-visible, byte-identical document may republish the thread.
        relaunched.selectedInspectorTab = .review
        relaunched.showOutline = true
        relaunched.openDocument(planID, userInitiated: true)
        await flushDocumentWork(relaunched)
        await relaunched.documentReview.reviewDidBecomeVisible()
        let session = try XCTUnwrap(SharedCommentRecovery.Session(store: relaunched))
        let available = try await relaunched.sharedCommentStore.hasRecoverableThreads(
            for: planID, revision: session.version.revision
        )
        XCTAssertTrue(available)
        relaunched.showOutline = false
        let staleConfirmation = try await session.restoreAfterConfirmation(in: relaunched)
        XCTAssertFalse(staleConfirmation)
        relaunched.showOutline = true

        // The file can also change on disk while the confirmation is open.
        _ = try writeUTF8(unrelatedPlan, to: "docs/plan.md", in: libRoot)
        do {
            _ = try await session.restoreAfterConfirmation(in: relaunched)
            XCTFail("A changed file must not republish comments")
        } catch is CancellationError {}
        _ = try writeUTF8(planV2, to: "docs/plan.md", in: libRoot)
        let stillHidden = try await relaunched.makeMCPToolHandler().getComments(
            MCPGetCommentsRequest(libraryID: library.id, path: "docs/plan.md", includeResolved: true)
        )
        XCTAssertTrue(stillHidden.threads.isEmpty)
        let stillAvailable = try await relaunched.sharedCommentStore.hasRecoverableThreads(
            for: planID, revision: session.version.revision
        )
        XCTAssertTrue(stillAvailable)
        let confirmed = try await session.restoreAfterConfirmation(in: relaunched)
        XCTAssertTrue(confirmed)
        let sharedAgain = try await relaunched.makeMCPToolHandler().getComments(
            MCPGetCommentsRequest(libraryID: library.id, path: "docs/plan.md", includeResolved: true)
        )
        XCTAssertEqual(sharedAgain.threads.map(\.threadID), [sharedThread.id])
        XCTAssertEqual(sharedAgain.threads.first?.messages.count, 2)

        // Explicit library removal purges active and tombstoned annotations completely.
        try FileManager.default.removeItem(at: planURL)
        let snapDeletedBeforeRemove = try await scanSnapshot(for: library)
        let recDeletedBeforeRemove = LibraryReconciler.reconcile(previous: snapReturnedV2, current: snapDeletedBeforeRemove)
        await relaunched.applySuccessfulSnapshot(snapDeletedBeforeRemove, reconciliation: recDeletedBeforeRemove, isInitialBaseline: false)
        XCTAssertTrue(try relaunched.privateNoteStore.hasRecords(forLibraryID: library.id))
        XCTAssertTrue(try relaunched.sharedCommentStore.hasRecords(forLibraryID: library.id))

        relaunched.removeLibrary(id: library.id)
        await relaunched.flushPendingLibraryRemovalCleanup()
        XCTAssertFalse(try relaunched.privateNoteStore.hasRecords(forLibraryID: library.id))
        XCTAssertFalse(try relaunched.sharedCommentStore.hasRecords(forLibraryID: library.id))
    }

    func testUnsupportedFilesystemPathInSnapshotDoesNotAbortValidAnnotationReconciliation() async throws {
        let workspace = try makeTempDirectory(prefix: "M4UnsupportedPathSnapshot")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let textA = "# Alpha\n\nAlpha content.\n"
        let textB = "# Beta\n\nBeta content.\n"
        let textTarget = "# Target\n\nStale target content.\n"
        let textSource = "# Moving\n\nMoving content.\n"
        let textWeird = "# Weird\n\nValid macOS filename with backslash.\n"

        let urlA = try writeUTF8(textA, to: "a.md", in: libRoot)
        let urlB = try writeUTF8(textB, to: "b.md", in: libRoot)
        let urlTarget = try writeUTF8(textTarget, to: "target.md", in: libRoot)
        let urlSource = try writeUTF8(textSource, to: "src.md", in: libRoot)
        let urlWeirdDelete = try writeUTF8(textWeird, to: "delete\\me.md", in: libRoot)
        let urlWeirdOverwrite = try writeUTF8("# Overwrite\n\nIncoming weird file.\n", to: "incoming\\weird.md", in: libRoot)

        let library = LibraryRecord(displayName: "WeirdPaths", rootPath: libRoot.path)
        let docA = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docB = DocumentID(libraryID: library.id, relativePath: "b.md")
        let docTarget = DocumentID(libraryID: library.id, relativePath: "target.md")
        let docSource = DocumentID(libraryID: library.id, relativePath: "src.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        let anchorA = try captureAnchor(in: textA, quote: "Alpha content", surface: .markdownSource, revision: sha256(textA))
        let anchorB = try captureAnchor(in: textB, quote: "Beta content", surface: .markdownSource, revision: sha256(textB))
        let anchorTarget = try captureAnchor(in: textTarget, quote: "Stale target content", surface: .markdownSource, revision: sha256(textTarget))
        let anchorSource = try captureAnchor(in: textSource, quote: "Moving content", surface: .markdownSource, revision: sha256(textSource))

        let noteA = try await store.privateNoteStore.createNote(documentID: docA, anchor: anchorA, body: "Note A")
        let noteB = try await store.privateNoteStore.createNote(documentID: docB, anchor: anchorB, body: "Note B")
        _ = try await store.privateNoteStore.createNote(documentID: docTarget, anchor: anchorTarget, body: "Stale target note")
        let noteSource = try await store.privateNoteStore.createNote(documentID: docSource, anchor: anchorSource, body: "Note Source")

        let threadA = try await store.sharedCommentStore.startThread(documentID: docA, anchor: anchorA, body: "Thread A")
        let threadB = try await store.sharedCommentStore.startThread(documentID: docB, anchor: anchorB, body: "Thread B")
        _ = try await store.sharedCommentStore.startThread(documentID: docTarget, anchor: anchorTarget, body: "Stale target thread")
        _ = try await store.sharedCommentStore.startThread(documentID: docSource, anchor: anchorSource, body: "Thread Source")

        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: docA, baseRawData: Data(textA.utf8), editedText: "Draft A", version: 1)
        )
        _ = try await store.editorDraftStore.save(
            EditorDraft(documentID: docSource, baseRawData: Data(textSource.utf8), editedText: "Draft Source", version: 1)
        )

        // In one snapshot batch:
        // - delete `delete\me.md` (unsupported path)
        // - swap `a.md` <-> `b.md`
        // - overwrite `target.md` with `incoming\weird.md`
        // - rename `src.md` -> `moved\weird.md`
        try FileManager.default.removeItem(at: urlWeirdDelete)
        let tmpSwap = libRoot.appendingPathComponent(".tmp-swap-\(UUID().uuidString)", isDirectory: false)
        try FileManager.default.moveItem(at: urlA, to: tmpSwap)
        try FileManager.default.moveItem(at: urlB, to: urlA)
        try FileManager.default.moveItem(at: tmpSwap, to: urlB)
        try FileManager.default.removeItem(at: urlTarget)
        try FileManager.default.moveItem(at: urlWeirdOverwrite, to: urlTarget)
        let urlMovedWeird = libRoot.appendingPathComponent("moved\\weird.md", isDirectory: false)
        try FileManager.default.moveItem(at: urlSource, to: urlMovedWeird)

        let snap2 = try await scanSnapshot(for: library)
        let rec1To2 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec1To2, isInitialBaseline: false)

        XCTAssertNil(store.statusBanner, "Unsupported filesystem paths must not abort reconciliation or surface errors.")

        let relocatedDraft = await store.editorDraftStore.loadDraft(for: docB)
        let preservedDraft = await store.editorDraftStore.loadDraft(for: docSource)
        XCTAssertEqual(relocatedDraft?.editedText, "Draft A")
        XCTAssertEqual(preservedDraft?.editedText, "Draft Source")

        let notesAtA = try await store.privateNoteStore.notes(for: docA)
        let notesAtB = try await store.privateNoteStore.notes(for: docB)
        let threadsAtA = try await store.sharedCommentStore.threads(for: docA)
        let threadsAtB = try await store.sharedCommentStore.threads(for: docB)
        XCTAssertEqual(notesAtA.map(\.id), [noteB.id])
        XCTAssertEqual(notesAtB.map(\.id), [noteA.id])
        XCTAssertEqual(threadsAtA.map(\.id), [threadB.id])
        XCTAssertEqual(threadsAtB.map(\.id), [threadA.id])

        // Overwritten target.md dropped stale annotations even though incoming source had an unsupported path.
        let targetNotes = try await store.privateNoteStore.notes(for: docTarget)
        let targetThreads = try await store.sharedCommentStore.threads(for: docTarget)
        XCTAssertTrue(targetNotes.isEmpty)
        XCTAssertTrue(targetThreads.isEmpty)

        // src.md is hidden while parked at moved\weird.md, and restores if moved back to src.md at the same revision.
        let hiddenSrcNotes = try await store.privateNoteStore.notes(for: docSource)
        let hiddenSrcThreads = try await store.sharedCommentStore.threads(for: docSource)
        XCTAssertTrue(hiddenSrcNotes.isEmpty)
        XCTAssertTrue(hiddenSrcThreads.isEmpty)

        try FileManager.default.removeItem(at: urlMovedWeird)
        _ = try writeUTF8(textSource, to: "src.md", in: libRoot)
        let snap3 = try await scanSnapshot(for: library)
        let rec2To3 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        await store.applySuccessfulSnapshot(snap3, reconciliation: rec2To3, isInitialBaseline: false)

        let restoredSrcNotes = try await store.privateNoteStore.notes(for: docSource)
        let restoredSrcThreads = try await store.sharedCommentStore.threads(for: docSource)
        XCTAssertEqual(restoredSrcNotes.map(\.id), [noteSource.id])
        XCTAssertTrue(restoredSrcThreads.isEmpty)
    }

    func testLaunchPreservesUnlistedAndOfflineTombstonesWithoutRemovalIntent() async throws {
        let workspace = try makeTempDirectory(prefix: "M4PruneTombstones")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootOrphan = workspace.appendingPathComponent("Orphan", isDirectory: true)
        let rootOffline = workspace.appendingPathComponent("Offline", isDirectory: true)
        let rootOfflineMoved = workspace.appendingPathComponent("OfflineMoved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootOrphan, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootOffline, withIntermediateDirectories: true)

        let orphanText = "# Orphan\n\nOrphan passage.\n"
        let offlineText = "# Offline\n\nOffline passage.\n"
        let offlineURL = try writeUTF8(offlineText, to: "offline.md", in: rootOffline)

        let orphanLib = LibraryRecord(displayName: "Orphan", rootPath: rootOrphan.path)
        let offlineLib = LibraryRecord(displayName: "Offline", rootPath: rootOffline.path)
        let orphanDoc = DocumentID(libraryID: orphanLib.id, relativePath: "orphan.md")
        let offlineDoc = DocumentID(libraryID: offlineLib.id, relativePath: "offline.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [offlineLib])
        defer { store.shutdownMonitoring() }

        let snapOffline = try await scanSnapshot(for: offlineLib)
        await store.applySuccessfulSnapshot(snapOffline, reconciliation: nil, isInitialBaseline: true)

        let orphanAnchor = try captureAnchor(in: orphanText, quote: "Orphan passage", surface: .markdownSource, revision: sha256(orphanText))
        let offlineAnchor = try captureAnchor(in: offlineText, quote: "Offline passage", surface: .markdownSource, revision: sha256(offlineText))

        // Seed tombstoned-only records for both an unregistered orphan library and a registered offline library.
        _ = try await store.privateNoteStore.createNote(documentID: orphanDoc, anchor: orphanAnchor, body: "Orphan private")
        _ = try await store.sharedCommentStore.startThread(documentID: orphanDoc, anchor: orphanAnchor, body: "Orphan shared")
        _ = try await store.privateNoteStore.applyReconciliation(tombstones: [orphanDoc: sha256(orphanText)])
        _ = try await store.sharedCommentStore.applyReconciliation(tombstones: [orphanDoc: sha256(orphanText)])

        _ = try await store.privateNoteStore.createNote(documentID: offlineDoc, anchor: offlineAnchor, body: "Offline private")
        _ = try await store.sharedCommentStore.startThread(documentID: offlineDoc, anchor: offlineAnchor, body: "Offline shared")
        try FileManager.default.removeItem(at: offlineURL)
        let snapOfflineDeleted = try await scanSnapshot(for: offlineLib)
        let recOfflineDeleted = LibraryReconciler.reconcile(previous: snapOffline, current: snapOfflineDeleted)
        await store.applySuccessfulSnapshot(snapOfflineDeleted, reconciliation: recOfflineDeleted, isInitialBaseline: false)
        store.saveImmediately()

        try FileManager.default.moveItem(at: rootOffline, to: rootOfflineMoved)

        let (relaunched, _, _) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }
        relaunched.restoreOnLaunch()
        await relaunched.restoreOnLaunchTask?.value

        XCTAssertTrue(try relaunched.privateNoteStore.hasRecords(forLibraryID: orphanLib.id))
        XCTAssertTrue(try relaunched.sharedCommentStore.hasRecords(forLibraryID: orphanLib.id))
        XCTAssertTrue(try relaunched.privateNoteStore.hasRecords(forLibraryID: offlineLib.id))
        XCTAssertTrue(try relaunched.sharedCommentStore.hasRecords(forLibraryID: offlineLib.id))
        // Presence also counts deleted records. None of them may become visible again.
        for id in [orphanDoc, offlineDoc] {
            let notes = try await relaunched.privateNoteStore.notes(for: id)
            let threads = try await relaunched.sharedCommentStore.threads(for: id)
            XCTAssertTrue(notes.isEmpty, id.relativePath)
            XCTAssertTrue(threads.isEmpty, id.relativePath)
        }
    }
}
