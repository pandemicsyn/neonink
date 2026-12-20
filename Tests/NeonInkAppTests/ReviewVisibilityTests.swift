import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class ReviewVisibilityTests: XCTestCase {
    private actor DiskVerifyCounter {
        private(set) var count: Int = 0

        func increment() {
            count += 1
        }
    }

    // MARK: - Helpers

    private func makeTempDirectory(prefix: String) throws -> URL {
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
        libraries: [LibraryRecord]
    ) throws -> (store: AppStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        try persistence.save(
            AppStateSnapshot(
                libraries: libraries,
                selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                currentDocument: nil,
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
        return (store, reviewStore)
    }

    private func reconcileLibrary(
        _ library: LibraryRecord,
        into store: AppStore,
        previousSnapshot: LibrarySnapshot? = nil
    ) async throws -> LibrarySnapshot {
        let scanner = LibrarySnapshotScanner()
        let snapshot = try await scanner.scanSnapshot(for: library).get()
        let reconciliation = previousSnapshot.map {
            LibraryReconciler.reconcile(previous: $0, current: snapshot)
        }
        await store.applySuccessfulSnapshot(
            snapshot,
            reconciliation: reconciliation,
            isInitialBaseline: previousSnapshot == nil
        )
        return snapshot
    }

    private func flushDocumentWork(_ store: AppStore) async {
        for _ in 0..<4 {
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

    private func installDiskVerifyCounter(on controller: DocumentReviewController) -> DiskVerifyCounter {
        let counter = DiskVerifyCounter()
        controller.diskVerifier = { documentID, library, expectedRevision in
            await counter.increment()
            return await DocumentReviewDiskVerifier.verifyOffMain(
                documentID: documentID,
                in: library,
                expectedRevision: expectedRevision
            )
        }
        return counter
    }

    private func makeHostedWindow<V: View>(
        rootView: V,
        size: NSSize = NSSize(width: 1200, height: 760)
    ) -> (window: NSWindow, hostingView: NSHostingView<V>) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(origin: .zero, size: size)
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        return (window, hostingView)
    }

    private func pumpUI(hostingView: NSView, cycles: Int = 4) async {
        for _ in 0..<cycles {
            hostingView.layoutSubtreeIfNeeded()
            await Task.yield()
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        hostingView.layoutSubtreeIfNeeded()
    }

    private func waitUntil(
        hostingView: NSView,
        timeout: TimeInterval = 5.0,
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            hostingView.layoutSubtreeIfNeeded()
            if await condition() {
                return true
            }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        hostingView.layoutSubtreeIfNeeded()
        return await condition()
    }

    private func findFirstTextView(in root: NSView) -> NSTextView? {
        if let textView = root as? NSTextView {
            return textView
        }
        for subview in root.subviews {
            if let found = findFirstTextView(in: subview) {
                return found
            }
        }
        return nil
    }

    private func selectPassage(
        _ phrase: String,
        in hostingView: NSView,
        store: AppStore
    ) async throws {
        let foundReady = await waitUntil(hostingView: hostingView) {
            self.findFirstTextView(in: hostingView) != nil && store.passageSelection.isReady
        }
        XCTAssertTrue(foundReady, "Expected hosted SelectableReaderView text view and passage controller to become ready.")

        let textView = try XCTUnwrap(findFirstTextView(in: hostingView))
        let visibleText = textView.string as NSString
        let range = visibleText.range(of: phrase)
        XCTAssertNotEqual(range.location, NSNotFound, "Expected phrase '\(phrase)' in rendered reader text.")

        textView.setSelectedRange(range)
        await pumpUI(hostingView: hostingView)
        XCTAssertTrue(store.passageSelection.hasActionableSelection)
    }

    private func openPassivePersonalDocument(
        text: String = "# Rollout Plan\n\nVerify rollback steps before cutover.\n",
        relativePath: String = "plan.md",
        selectedTab: ReaderInspectorTab,
        showOutline: Bool,
        isDistractionFree: Bool
    ) async throws -> (
        tempRoot: URL,
        libraryDir: URL,
        appSupportDir: URL,
        library: LibraryRecord,
        documentID: DocumentID,
        initialSnapshot: LibrarySnapshot,
        store: AppStore,
        revisionReviewStore: RevisionReviewStore,
        diskCounter: DiskVerifyCounter
    ) {
        let tempRoot = try makeTempDirectory(prefix: "ReviewVisibility")
        let libraryDir = tempRoot.appendingPathComponent("Notes", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        _ = try writeUTF8(text, to: relativePath, in: libraryDir)
        let library = LibraryRecord(displayName: "Notes", rootPath: libraryDir.path)
        let documentID = DocumentID(libraryID: library.id, relativePath: relativePath)
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        let initialSnapshot = try await reconcileLibrary(library, into: store)
        let revisionReviewStore = try XCTUnwrap(store.revisionReviewStore)
        let diskCounter = installDiskVerifyCounter(on: store.documentReview)

        store.selectedInspectorTab = selectedTab
        store.showOutline = showOutline
        store.isDistractionFree = isDistractionFree
        store.openDocument(documentID, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        await store.documentReview.waitForPendingTasks()

        return (
            tempRoot,
            libraryDir,
            appSupportDir,
            library,
            documentID,
            initialSnapshot,
            store,
            revisionReviewStore,
            diskCounter
        )
    }

    // MARK: - 1. Centralized Visible Review Transition Refresh

    func testPassiveReadThenAnnotateButtonVerifiesDiskAndPinsCurrentBaseline() async throws {
        let env = try await openPassivePersonalDocument(
            selectedTab: .outline,
            showOutline: true,
            isDistractionFree: false
        )
        defer { try? FileManager.default.removeItem(at: env.tempRoot) }

        let readerView = ReaderContainerView(store: env.store)
        let (window, hostingView) = makeHostedWindow(rootView: readerView)
        defer {
            window.contentView = nil
            window.close()
        }

        await pumpUI(hostingView: hostingView)
        await env.store.documentReview.waitForPendingTasks()

        // Passive read populates state.document without disk verification or baseline pinning.
        XCTAssertNotNil(env.store.documentReview.state.document)
        XCTAssertNil(env.store.documentReview.state.document?.version.baseline)
        let passiveDiskChecks = await env.diskCounter.count
        let passiveTracked = await env.revisionReviewStore.hasTrackedRecord(for: env.documentID)
        XCTAssertEqual(passiveDiskChecks, 0)
        XCTAssertFalse(passiveTracked)

        try await selectPassage("Verify rollback steps", in: hostingView, store: env.store)

        // Annotate button reveals Review even though state.document is already non-nil.
        readerView.captureCurrentPassageForReview()

        let pinned = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            return env.store.documentReview.state.document?.version.baseline != nil
        }
        XCTAssertTrue(pinned, "Revealing Review via Annotate button must verify disk and pin baseline.")

        let loadedRevision = try XCTUnwrap(env.store.loadedDocument?.contentRevision)
        XCTAssertEqual(env.store.documentReview.state.document?.version.baseline?.revision.revision, loadedRevision)
        let baseline = await env.revisionReviewStore.baseline(for: env.documentID)
        XCTAssertEqual(baseline?.authority.revision, loadedRevision)

        let verifyCountAfterReveal = await env.diskCounter.count
        XCTAssertEqual(verifyCountAfterReveal, 1, "Visible Review transition should trigger a single disk verification.")

        // No refresh loop after baseline pin updates ReviewInspectorState.
        await pumpUI(hostingView: hostingView, cycles: 6)
        await env.store.documentReview.waitForPendingTasks()
        let verifyCountAfterSettle = await env.diskCounter.count
        XCTAssertEqual(verifyCountAfterSettle, 1)
    }

    func testPassiveReadThenAnnotateShortcutCommandVerifiesDiskAndPinsCurrentBaseline() async throws {
        let env = try await openPassivePersonalDocument(
            selectedTab: .outline,
            showOutline: true,
            isDistractionFree: false
        )
        defer { try? FileManager.default.removeItem(at: env.tempRoot) }

        let readerView = ReaderContainerView(store: env.store)
        let (window, hostingView) = makeHostedWindow(rootView: readerView)
        defer {
            window.contentView = nil
            window.close()
        }

        await pumpUI(hostingView: hostingView)
        await env.store.documentReview.waitForPendingTasks()

        XCTAssertNotNil(env.store.documentReview.state.document)
        XCTAssertNil(env.store.documentReview.state.document?.version.baseline)
        let passiveChecks = await env.diskCounter.count
        XCTAssertEqual(passiveChecks, 0)

        try await selectPassage("Verify rollback steps", in: hostingView, store: env.store)

        // ⌥⌘N ("Annotate Selection in Review") command handler.
        NeonInkCommands.performAnnotateSelectionInReviewCommand(on: env.store)

        let pinned = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            return env.store.documentReview.state.document?.version.baseline != nil
        }
        XCTAssertTrue(pinned, "Revealing Review via ⌥⌘N must verify disk and pin baseline.")

        let loadedRevision = try XCTUnwrap(env.store.loadedDocument?.contentRevision)
        XCTAssertEqual(env.store.documentReview.state.document?.version.baseline?.revision.revision, loadedRevision)
        let verifyCount = await env.diskCounter.count
        XCTAssertEqual(verifyCount, 1)
    }

    func testPassiveReadThenShowInspectorVerifiesDiskAndPinsAndCatchesStaleDiskEdits() async throws {
        let env = try await openPassivePersonalDocument(
            selectedTab: .review,
            showOutline: false,
            isDistractionFree: false
        )
        defer { try? FileManager.default.removeItem(at: env.tempRoot) }

        let readerView = ReaderContainerView(store: env.store)
        let (window, hostingView) = makeHostedWindow(rootView: readerView)
        defer {
            window.contentView = nil
            window.close()
        }

        await pumpUI(hostingView: hostingView)
        await env.store.documentReview.waitForPendingTasks()

        // Hidden Review inspector must not verify disk or pin baseline.
        XCTAssertNotNil(env.store.documentReview.state.document)
        XCTAssertNil(env.store.documentReview.state.document?.version.baseline)
        let hiddenChecks = await env.diskCounter.count
        let hiddenTracked = await env.revisionReviewStore.hasTrackedRecord(for: env.documentID)
        XCTAssertEqual(hiddenChecks, 0)
        XCTAssertFalse(hiddenTracked)

        // Show Inspector (⌥⌘O toggle) reveals Review directly.
        env.store.showOutline.toggle()

        let pinned = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            return env.store.documentReview.state.document?.version.baseline != nil
        }
        XCTAssertTrue(pinned, "Revealing Review via Show Inspector must verify disk and pin baseline.")
        let countAfterFirstReveal = await env.diskCounter.count
        XCTAssertEqual(countAfterFirstReveal, 1)

        // Hide Review, mutate file externally on disk without rescan, then reveal again via Show Inspector.
        env.store.showOutline = false
        await pumpUI(hostingView: hostingView)
        _ = try writeUTF8("# Rollout Plan\n\nExternally edited while Review was hidden.\n", to: "plan.md", in: env.libraryDir)

        env.store.showOutline = true
        let detectedStale = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            if case .staleOnDisk = env.store.documentReview.state.document?.availability {
                return true
            }
            return false
        }
        XCTAssertTrue(detectedStale, "Re-revealing Review via Show Inspector must re-verify live disk bytes.")
        let countAfterStaleReveal = await env.diskCounter.count
        XCTAssertEqual(countAfterStaleReveal, 2)
    }

    func testExitingDistractionFreeInMainContentViewRefreshesAndPinsWithoutHiddenPinning() async throws {
        let env = try await openPassivePersonalDocument(
            selectedTab: .review,
            showOutline: true,
            isDistractionFree: true
        )
        defer { try? FileManager.default.removeItem(at: env.tempRoot) }

        let coordinator = AppSceneCoordinator()
        let draftSession = ReviewInspectorDraftSession()
        let mainView = MainContentView(
            store: env.store,
            coordinator: coordinator,
            initialSettingsTab: nil,
            reviewDraftSession: draftSession,
            onEnsureDelegateConfigured: {}
        )
        let (window, hostingView) = makeHostedWindow(rootView: mainView)
        defer {
            window.contentView = nil
            window.close()
        }

        await pumpUI(hostingView: hostingView)
        await env.store.documentReview.waitForPendingTasks()

        // While distraction-free, toggling showOutline must NOT pin or hash disk.
        env.store.showOutline = false
        await pumpUI(hostingView: hostingView)
        env.store.showOutline = true
        await pumpUI(hostingView: hostingView)
        await env.store.documentReview.waitForPendingTasks()

        let distractionFreeChecks = await env.diskCounter.count
        let distractionFreeTracked = await env.revisionReviewStore.hasTrackedRecord(for: env.documentID)
        XCTAssertEqual(distractionFreeChecks, 0)
        XCTAssertFalse(distractionFreeTracked)
        XCTAssertNil(env.store.documentReview.state.document?.version.baseline)

        // Exiting distraction-free swaps MainContentView to NavigationSplitView with initial visible Review.
        env.store.isDistractionFree = false

        let pinned = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            return env.store.documentReview.state.document?.version.baseline != nil
        }
        XCTAssertTrue(pinned, "Exiting distraction-free with Review tab active must refresh, verify disk, and pin baseline.")

        let loadedRevision = try XCTUnwrap(env.store.loadedDocument?.contentRevision)
        XCTAssertEqual(env.store.documentReview.state.document?.version.baseline?.revision.revision, loadedRevision)
        let verifyCountAfterExit = await env.diskCounter.count
        XCTAssertEqual(verifyCountAfterExit, 1)

        // Show Review command while already visible must not loop or trigger extra disk hashing.
        NeonInkCommands.performShowReviewCommand(on: env.store)
        await pumpUI(hostingView: hostingView, cycles: 5)
        await env.store.documentReview.waitForPendingTasks()
        let verifyCountAfterSettle = await env.diskCounter.count
        XCTAssertEqual(verifyCountAfterSettle, 1)
    }

    // MARK: - 2. Per-Document Unsent Draft Preservation & Safety

    func testUnsentReviewDraftsSurviveTabSwitchesHidingAndDistractionFreeInSameWindow() async throws {
        let env = try await openPassivePersonalDocument(
            text: "# Plan A\n\nAlpha rollout step.\n",
            relativePath: "plan-a.md",
            selectedTab: .review,
            showOutline: true,
            isDistractionFree: false
        )
        defer { try? FileManager.default.removeItem(at: env.tempRoot) }

        _ = try writeUTF8("# Plan B\n\nBeta rollout step.\n", to: "plan-b.md", in: env.libraryDir)
        _ = try await reconcileLibrary(env.library, into: env.store, previousSnapshot: env.initialSnapshot)

        let docB = DocumentID(libraryID: env.library.id, relativePath: "plan-b.md")
        let docAKey = DocumentReviewFormatting.documentKey(for: env.documentID)
        let docBKey = DocumentReviewFormatting.documentKey(for: docB)

        let coordinator = AppSceneCoordinator()
        let draftSession = ReviewInspectorDraftSession()
        let mainView = MainContentView(
            store: env.store,
            coordinator: coordinator,
            initialSettingsTab: nil,
            reviewDraftSession: draftSession,
            onEnsureDelegateConfigured: {}
        )
        let (window, hostingView) = makeHostedWindow(rootView: mainView)
        defer {
            window.contentView = nil
            window.close()
        }

        let ready = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            return env.store.documentReview.state.document?.documentID == docAKey
        }
        XCTAssertTrue(ready)

        let docAContext = try XCTUnwrap(env.store.documentReview.state.document)
        let selA = ReviewSelectionContext(
            selectionID: "sel-a",
            documentID: docAKey,
            revision: docAContext.version.currentRevision,
            quote: "Alpha rollout step."
        )
        let selB = ReviewSelectionContext(
            selectionID: "sel-b",
            documentID: docBKey,
            revision: ReviewRevisionToken(revision: "rev-b", revisionGeneration: 1),
            quote: "Beta rollout step."
        )

        let noteID = UUID()
        let threadID = UUID()
        let existingNote = ReviewPrivateNoteItem(
            id: noteID,
            quote: "Alpha rollout step.",
            body: "Original private note",
            timestampLabel: "1m ago"
        )

        // Populate unsent private note composer, private note edit, and shared thread reply on doc A,
        // plus a separate shared comment draft on doc B.
        draftSession.draftStore.openComposer(for: docAKey, selection: selA)
        draftSession.draftStore.updateComposerBody("Unsent private note on Plan A", for: docAKey)
        draftSession.draftStore.beginEditingNote(existingNote, documentID: docAKey)
        draftSession.draftStore.updateNoteEditBody("Edited private note draft", noteID: noteID, documentID: docAKey)
        draftSession.draftStore.openReply(for: threadID, documentID: docAKey)
        draftSession.draftStore.updateReplyBody("Unsent reply on Plan A", threadID: threadID, documentID: docAKey)

        draftSession.draftStore.openComposer(for: docBKey, selection: selB, audience: .sharedComment)
        draftSession.draftStore.updateComposerBody("Unsent shared comment on Plan B", for: docBKey)

        // Re-opening composer with .sharedComment over unsent private text must never silently switch audience.
        draftSession.draftStore.openComposer(for: docAKey, selection: selA, audience: .sharedComment)
        XCTAssertEqual(draftSession.draftStore.bucket(for: docAKey).composer.audience, .privateNote)

        // Switch tabs (Outline -> Backlinks), hide inspector, enter & exit distraction-free, then return to Review.
        env.store.selectedInspectorTab = .outline
        await pumpUI(hostingView: hostingView)

        env.store.selectedInspectorTab = .backlinks
        await pumpUI(hostingView: hostingView)

        env.store.showOutline = false
        await pumpUI(hostingView: hostingView)

        env.store.isDistractionFree = true
        await pumpUI(hostingView: hostingView)

        env.store.isDistractionFree = false
        env.store.showOutline = true
        env.store.selectedInspectorTab = .review
        await pumpUI(hostingView: hostingView)

        let bucketA = draftSession.draftStore.bucket(for: docAKey)
        XCTAssertTrue(bucketA.composer.isExpanded)
        XCTAssertEqual(bucketA.composer.audience, .privateNote)
        XCTAssertEqual(bucketA.composer.body, "Unsent private note on Plan A")
        XCTAssertEqual(bucketA.noteEdits[noteID]?.body, "Edited private note draft")
        XCTAssertEqual(bucketA.replies[threadID]?.body, "Unsent reply on Plan A")

        let bucketB = draftSession.draftStore.bucket(for: docBKey)
        XCTAssertTrue(bucketB.composer.isExpanded)
        XCTAssertEqual(bucketB.composer.audience, .sharedComment)
        XCTAssertEqual(bucketB.composer.body, "Unsent shared comment on Plan B")

        // Review drafts stay strictly in memory (never written into library or appSupport).
        let libraryContents = try FileManager.default.contentsOfDirectory(atPath: env.libraryDir.path)
        XCTAssertEqual(Set(libraryContents), Set(["plan-a.md", "plan-b.md"]))
        let appSupportEnumerator = FileManager.default.enumerator(atPath: env.appSupportDir.path)
        var draftFilesOnDisk: [String] = []
        while let path = appSupportEnumerator?.nextObject() as? String {
            if path.localizedCaseInsensitiveContains("reviewdraft") {
                draftFilesOnDisk.append(path)
            }
        }
        XCTAssertTrue(draftFilesOnDisk.isEmpty)
    }

    func testParentReconcilesCompletedAndFailedOperationsWhileReviewHiddenAndEnforcesRevisionSafety() async throws {
        let env = try await openPassivePersonalDocument(
            text: "# Safety Plan\n\nPreserve private note across revision changes.\n",
            relativePath: "safety.md",
            selectedTab: .review,
            showOutline: true,
            isDistractionFree: false
        )
        defer { try? FileManager.default.removeItem(at: env.tempRoot) }

        let docKey = DocumentReviewFormatting.documentKey(for: env.documentID)
        let draftSession = ReviewInspectorDraftSession()
        let readerView = ReaderContainerView(store: env.store, reviewDraftSession: draftSession)
        let (window, hostingView) = makeHostedWindow(rootView: readerView)
        defer {
            window.contentView = nil
            window.close()
        }

        let ready = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            return env.store.documentReview.state.document?.version.baseline != nil
        }
        XCTAssertTrue(ready)

        try await selectPassage("Preserve private note", in: hostingView, store: env.store)

        let selV1 = try XCTUnwrap(env.store.documentReview.state.activeSelectionForCurrentDocument)
        draftSession.draftStore.openComposer(for: docKey, selection: selV1)
        draftSession.draftStore.updateComposerBody("Private note submitted before hiding Review", for: docKey)

        let submitOp = UUID()
        let createAction = try XCTUnwrap(
            draftSession.draftStore.prepareCreateAnnotationAction(
                state: env.store.documentReview.state,
                operationID: submitOp
            )
        )
        env.store.documentReview.send(createAction)

        // Hide Review immediately before operation settles; parent reconciliation must clear on completion.
        env.store.selectedInspectorTab = .outline
        env.store.showOutline = false
        await pumpUI(hostingView: hostingView)

        let clearedWhileHidden = await waitUntil(hostingView: hostingView) {
            await env.store.documentReview.waitForPendingTasks()
            return !draftSession.draftStore.bucket(for: docKey).composer.isExpanded
                && draftSession.draftStore.bucket(for: docKey).composer.body.isEmpty
        }
        XCTAssertTrue(
            clearedWhileHidden,
            "Completed review operation must clear the composer draft via parent reconciliation even when Review is hidden."
        )
        XCTAssertEqual(draftSession.draftStore.bucket(for: docKey).composer.audience, .privateNote)

        // Start a fresh unsent private draft, hide Review, then simulate an external revision update on disk.
        try await selectPassage("Preserve private note", in: hostingView, store: env.store)
        let freshSelV1 = try XCTUnwrap(env.store.documentReview.state.activeSelectionForCurrentDocument)
        draftSession.draftStore.openComposer(for: docKey, selection: freshSelV1)
        draftSession.draftStore.updateComposerBody("Keep this private note safe across rev2", for: docKey)

        env.store.selectedInspectorTab = .backlinks
        await pumpUI(hostingView: hostingView)

        let updatedText = "# Safety Plan\n\nPreserve private note across revision changes (v2).\n"
        _ = try writeUTF8(updatedText, to: "safety.md", in: env.libraryDir)
        _ = try await reconcileLibrary(env.library, into: env.store, previousSnapshot: env.initialSnapshot)
        await flushDocumentWork(env.store)
        await env.store.documentReview.waitForPendingTasks()

        env.store.showOutline = true
        env.store.selectedInspectorTab = .review
        await pumpUI(hostingView: hostingView)
        await env.store.documentReview.waitForPendingTasks()

        // Unsent text and private-by-default audience are preserved, while old rev1 selection cannot submit.
        let preserved = draftSession.draftStore.bucket(for: docKey).composer
        XCTAssertTrue(preserved.isExpanded)
        XCTAssertEqual(preserved.audience, .privateNote)
        XCTAssertEqual(preserved.body, "Keep this private note safe across rev2")
        XCTAssertNil(env.store.documentReview.state.activeSelectionForCurrentDocument)
        XCTAssertFalse(draftSession.draftStore.canSubmitComposer(state: env.store.documentReview.state))

        // Explicit check: stale failure clears only pendingOperationID while keeping draft text & audience.
        let docV2 = try XCTUnwrap(env.store.documentReview.state.document)
        let failedOp = UUID()
        let v2Selection = ReviewSelectionContext(
            selectionID: "sel-v2",
            documentID: docKey,
            revision: docV2.version.currentRevision,
            quote: "Preserve private note"
        )
        let readyV2State = ReviewInspectorState(document: docV2, currentSelection: v2Selection)
        XCTAssertNotNil(
            draftSession.draftStore.prepareCreateAnnotationAction(state: readyV2State, operationID: failedOp)
        )
        let failedState = ReviewInspectorState(
            document: docV2,
            currentSelection: v2Selection,
            operations: ReviewInspectorOperationState(
                failure: ReviewInspectorFailure(
                    operationID: failedOp,
                    documentID: docKey,
                    scope: .composer,
                    message: "Simulated failure"
                )
            )
        )
        draftSession.reconcile(with: failedState)
        let afterFailure = draftSession.draftStore.bucket(for: docKey).composer
        XCTAssertEqual(afterFailure.audience, .privateNote)
        XCTAssertEqual(afterFailure.body, "Keep this private note safe across rev2")
        XCTAssertNil(afterFailure.pendingOperationID)
    }
}
