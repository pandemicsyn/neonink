import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class ReviewVisibilityTests: XCTestCase, DocumentReviewStoreTestSupport {
    private static func settleHostingView(
        _ hostingView: NSView,
        store: AppStore,
        turns: Int = 2
    ) async {
        for _ in 0..<turns {
            hostingView.layoutSubtreeIfNeeded()
            await Task.yield()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
            await store.documentReview.waitForPendingTasks()
        }
        hostingView.layoutSubtreeIfNeeded()
    }

    private static func host<V: View>(_ rootView: V, size: NSSize) -> (window: NSWindow, hostingView: NSHostingView<V>) {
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

    private func assertAppSupportOmitsDraftStrings(
        _ forbiddenStrings: [String],
        in appSupportDir: URL,
        libraries: [LibraryRecord],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let files = try directorySnapshot(at: appSupportDir)
        // Finding this profile’s own state proves the search looked in the right place.
        let state = try XCTUnwrap(
            files["state.json"],
            "The saved app state wasn’t searched", file: file, line: line
        )
        let savedLibraries = try JSONDecoder().decode(AppStateSnapshot.self, from: state).libraries.map(\.id)
        XCTAssertEqual(savedLibraries, libraries.map(\.id), file: file, line: line)
        for (path, data) in files {
            let contents = String(decoding: data, as: UTF8.self)
            for forbidden in forbiddenStrings {
                XCTAssertFalse(
                    contents.contains(forbidden),
                    "Unsent draft string '\(forbidden)' leaked to disk at \(path)",
                    file: file,
                    line: line
                )
            }
        }
    }

    @MainActor
    private struct HostedFixture<V: View> {
        let tempRoot: URL
        let libraryDir: URL
        let appSupportDir: URL
        let library: LibraryRecord
        let documentID: DocumentID
        let initialSnapshot: LibrarySnapshot
        let store: AppStore
        let revisionReviewStore: RevisionReviewStore
        let diskCounter: DiskVerifyCounter
        let draftSession: ReviewInspectorDraftSession
        let rootView: V
        let window: NSWindow
        let hostingView: NSHostingView<V>

        func tearDown() {
            window.contentView = nil
            window.close()
            try? FileManager.default.removeItem(at: tempRoot)
        }

        func waitUntil(
            timeout: TimeInterval = 5.0,
            condition: @MainActor () async -> Bool
        ) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            var fastTurns = 0
            while Date() < deadline {
                hostingView.layoutSubtreeIfNeeded()
                if await condition() {
                    return true
                }
                await Task.yield()
                await mainQueueTurn()
                if fastTurns < 16 {
                    fastTurns += 1
                } else {
                    try? await Task.sleep(nanoseconds: 2_000_000)
                }
            }
            hostingView.layoutSubtreeIfNeeded()
            return await condition()
        }

        func settleUI(turns: Int = 2, file: StaticString = #filePath, line: UInt = #line) async {
            await ReviewVisibilityTests.settleHostingView(hostingView, store: store, turns: turns)
            if store.documentReview.state.isLoading {
                let loaded = await waitUntil {
                    await store.documentReview.waitForPendingTasks()
                    return !store.documentReview.state.isLoading
                }
                XCTAssertTrue(loaded, "Review is still loading", file: file, line: line)
                hostingView.layoutSubtreeIfNeeded()
            }
        }

        func waitForBaselinePin() async -> Bool {
            await waitUntil {
                await store.documentReview.waitForPendingTasks()
                return store.documentReview.state.document?.version.baseline != nil
                    && !store.documentReview.state.isLoading
            }
        }

        func findFirstTextView(in root: NSView) -> NSTextView? {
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

        func selectPassage(_ phrase: String) async throws {
            let foundReady = await waitUntil {
                findFirstTextView(in: hostingView) != nil && store.passageSelection.isReady
            }
            XCTAssertTrue(foundReady, "Expected hosted SelectableReaderView text view and passage controller to become ready.")

            let textView = try XCTUnwrap(findFirstTextView(in: hostingView))
            let range = (textView.string as NSString).range(of: phrase)
            XCTAssertNotEqual(range.location, NSNotFound, "Expected phrase '\(phrase)' in rendered reader text.")

            textView.setSelectedRange(range)
            let selectionSynced = await waitUntil {
                store.passageSelection.hasActionableSelection
                    && store.documentReview.state.activeSelectionForCurrentDocument != nil
            }
            XCTAssertTrue(selectionSynced)
        }
    }

    private func makeHostedFixture<V: View>(
        text: String = "# Rollout Plan\n\nVerify rollback steps before cutover.\n",
        relativePath: String = "plan.md",
        extraFiles: [String: String] = [:],
        selectedTab: ReaderInspectorTab,
        showOutline: Bool,
        isDistractionFree: Bool,
        size: NSSize = NSSize(width: 1200, height: 760),
        buildRootView: @MainActor (AppStore, ReviewInspectorDraftSession) -> V
    ) async throws -> HostedFixture<V> {
        let tempRoot = try makeTempDirectory(prefix: "ReviewVisibility")
        do {
            let libraryDir = tempRoot.appendingPathComponent("Notes", isDirectory: true)
            let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
            try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

            _ = try writeUTF8(text, to: relativePath, in: libraryDir)
            for (path, content) in extraFiles {
                _ = try writeUTF8(content, to: path, in: libraryDir)
            }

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

            let draftSession = ReviewInspectorDraftSession()
            let rootView = buildRootView(store, draftSession)
            let (window, hostingView) = Self.host(rootView, size: size)

            return HostedFixture(
                tempRoot: tempRoot,
                libraryDir: libraryDir,
                appSupportDir: appSupportDir,
                library: library,
                documentID: documentID,
                initialSnapshot: initialSnapshot,
                store: store,
                revisionReviewStore: revisionReviewStore,
                diskCounter: diskCounter,
                draftSession: draftSession,
                rootView: rootView,
                window: window,
                hostingView: hostingView
            )
        } catch {
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }
    }

    private func makeHostedReaderFixture(
        text: String = "# Rollout Plan\n\nVerify rollback steps before cutover.\n",
        relativePath: String = "plan.md",
        selectedTab: ReaderInspectorTab,
        showOutline: Bool,
        isDistractionFree: Bool
    ) async throws -> HostedFixture<ReaderContainerView> {
        let fixture = try await makeHostedFixture(
            text: text,
            relativePath: relativePath,
            selectedTab: selectedTab,
            showOutline: showOutline,
            isDistractionFree: isDistractionFree
        ) { store, draftSession in
            ReaderContainerView(store: store, reviewDraftSession: draftSession)
        }
        // These tests annotate passages in the saved rendering. Enter Read
        // through the same mode control a user gets after an ordinary open.
        let live = await fixture.waitUntil { fixture.store.sourceEditor.mode == .live }
        XCTAssertTrue(live)
        fixture.store.sourceEditor.selectMode(.read)
        let reading = await fixture.waitUntil {
            fixture.store.sourceEditor.mode == .read && fixture.store.passageSelection.isReady
        }
        XCTAssertTrue(reading)
        return fixture
    }

    private func makeHostedMainContentFixture(
        text: String = "# Rollout Plan\n\nVerify rollback steps before cutover.\n",
        relativePath: String = "plan.md",
        extraFiles: [String: String] = [:],
        selectedTab: ReaderInspectorTab,
        showOutline: Bool,
        isDistractionFree: Bool
    ) async throws -> HostedFixture<MainContentView> {
        try await makeHostedFixture(
            text: text,
            relativePath: relativePath,
            extraFiles: extraFiles,
            selectedTab: selectedTab,
            showOutline: showOutline,
            isDistractionFree: isDistractionFree
        ) { store, draftSession in
            MainContentView(
                store: store,
                coordinator: AppSceneCoordinator(),
                initialSettingsTab: nil,
                reviewDraftSession: draftSession,
                onEnsureDelegateConfigured: {}
            )
        }
    }

    // MARK: - 1. Centralized Visible Review Transition Refresh

    func testRoutineRefreshCannotSkipVerificationWhenInspectorReopens() async throws {
        let root = try makeTempDirectory(prefix: "ReviewReopen")
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appendingPathComponent("Docs")
        try writeUTF8("# Original", to: "Plan.md", in: docs)
        let library = LibraryRecord(displayName: "Docs", rootPath: docs.path)
        let id = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let (store, _) = try makeStore(appSupportDir: root.appendingPathComponent("Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        _ = try await reconcileLibrary(library, into: store)
        store.openDocument(id, userInitiated: false)
        await flushDocumentWork(store)
        let controller = store.documentReview
        store.selectedInspectorTab = .review
        store.showOutline = true
        await controller.waitForPendingTasks()
        await controller.reviewDidBecomeVisible()
        XCTAssertEqual(controller.state.document?.availability.isAvailable, true)

        XCTAssertFalse(controller.state.isLoading)
        let cancelled = Task.immediate { await controller.refresh() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertFalse(controller.state.isLoading, "An abandoned refresh must not leave the inspector loading.")

        store.showOutline = false
        try writeUTF8("# Edited outside Neon Ink", to: "Plan.md", in: docs)
        store.showOutline = true
        // Start a routine refresh while the visibility refresh is awaiting the Inbox.
        let reopening = Task.immediate { await controller.reviewDidBecomeVisible() }
        await controller.refresh()
        await reopening.value
        guard case .staleOnDisk = controller.state.document?.availability else {
            return XCTFail("The routine refresh reused verification from before the inspector reopened.")
        }
    }

    func testPassiveReadThenAnnotateButtonVerifiesDiskAndPinsCurrentBaseline() async throws {
        let fixture = try await makeHostedReaderFixture(
            selectedTab: .outline,
            showOutline: true,
            isDistractionFree: false
        )
        defer { fixture.tearDown() }

        await fixture.settleUI()

        // Passive read populates state.document without disk verification or baseline pinning.
        XCTAssertNotNil(fixture.store.documentReview.state.document)
        XCTAssertNil(fixture.store.documentReview.state.document?.version.baseline)
        let passiveDiskChecks = await fixture.diskCounter.count
        let passiveTracked = await fixture.revisionReviewStore.hasTrackedRecord(for: fixture.documentID)
        XCTAssertEqual(passiveDiskChecks, 0)
        XCTAssertFalse(passiveTracked)

        try await fixture.selectPassage("Verify rollback steps")

        // Annotate button reveals Review even though state.document is already non-nil.
        XCTAssertTrue(fixture.store.passageSelection.requestSelectionAction(.privateNote))

        let pinned = await fixture.waitForBaselinePin()
        XCTAssertTrue(pinned, "Revealing Review via Annotate button must verify disk and pin baseline.")

        let loadedRevision = try XCTUnwrap(fixture.store.loadedDocument?.contentRevision)
        XCTAssertEqual(fixture.store.documentReview.state.document?.version.baseline?.revision.revision, loadedRevision)
        let baseline = await fixture.revisionReviewStore.baseline(for: fixture.documentID)
        XCTAssertEqual(baseline?.authority.revision, loadedRevision)

        let verifyCountAfterReveal = await fixture.diskCounter.count
        XCTAssertEqual(verifyCountAfterReveal, 1, "Visible Review transition should trigger a single disk verification.")

        // No refresh loop after baseline pin updates ReviewInspectorState.
        await fixture.settleUI(turns: 4)
        let verifyCountAfterSettle = await fixture.diskCounter.count
        XCTAssertEqual(verifyCountAfterSettle, 1)
    }

    func testPassiveReadThenAnnotateShortcutCommandVerifiesDiskAndPinsCurrentBaseline() async throws {
        let fixture = try await makeHostedReaderFixture(
            selectedTab: .outline,
            showOutline: true,
            isDistractionFree: false
        )
        defer { fixture.tearDown() }

        await fixture.settleUI()

        XCTAssertNotNil(fixture.store.documentReview.state.document)
        XCTAssertNil(fixture.store.documentReview.state.document?.version.baseline)
        let passiveChecks = await fixture.diskCounter.count
        XCTAssertEqual(passiveChecks, 0)

        try await fixture.selectPassage("Verify rollback steps")

        NeonInkCommands.performAnnotateSelectionInReviewCommand(on: fixture.store)

        let pinned = await fixture.waitForBaselinePin()
        XCTAssertTrue(pinned, "Revealing Review via ⌥⌘N must verify disk and pin baseline.")

        // The command also opens a private note on the selected passage.
        let docKey = DocumentReviewFormatting.documentKey(for: fixture.documentID)
        let composerOpened = await fixture.waitUntil { fixture.draftSession.draftStore.bucket(for: docKey).composer.isExpanded }
        XCTAssertTrue(composerOpened)
        let composer = fixture.draftSession.draftStore.bucket(for: docKey).composer
        XCTAssertEqual(composer.audience, .privateNote)
        XCTAssertEqual(composer.capturedSelection?.quote, "Verify rollback steps")

        let loadedRevision = try XCTUnwrap(fixture.store.loadedDocument?.contentRevision)
        XCTAssertEqual(fixture.store.documentReview.state.document?.version.baseline?.revision.revision, loadedRevision)
        let verifyCount = await fixture.diskCounter.count
        XCTAssertEqual(verifyCount, 1)
    }

    func testPassiveReadThenShowInspectorVerifiesDiskAndPinsAndCatchesStaleDiskEdits() async throws {
        let fixture = try await makeHostedReaderFixture(
            selectedTab: .review,
            showOutline: false,
            isDistractionFree: false
        )
        defer { fixture.tearDown() }

        await fixture.settleUI()

        // Hidden Review inspector must not verify disk or pin baseline.
        XCTAssertNotNil(fixture.store.documentReview.state.document)
        XCTAssertNil(fixture.store.documentReview.state.document?.version.baseline)
        let hiddenChecks = await fixture.diskCounter.count
        let hiddenTracked = await fixture.revisionReviewStore.hasTrackedRecord(for: fixture.documentID)
        XCTAssertEqual(hiddenChecks, 0)
        XCTAssertFalse(hiddenTracked)

        // Show Inspector (⌥⌘O toggle) reveals Review directly.
        fixture.store.showOutline.toggle()

        let pinned = await fixture.waitForBaselinePin()
        XCTAssertTrue(pinned, "Revealing Review via Show Inspector must verify disk and pin baseline.")
        let countAfterFirstReveal = await fixture.diskCounter.count
        XCTAssertEqual(countAfterFirstReveal, 1)

        // Hide Review, mutate file externally on disk without rescan, then reveal again via Show Inspector.
        fixture.store.showOutline = false
        await fixture.settleUI()
        _ = try writeUTF8("# Rollout Plan\n\nExternally edited while Review was hidden.\n", to: "plan.md", in: fixture.libraryDir)

        fixture.store.showOutline = true
        let detectedStale = await fixture.waitUntil {
            await fixture.store.documentReview.waitForPendingTasks()
            if case .staleOnDisk = fixture.store.documentReview.state.document?.availability {
                return !fixture.store.documentReview.state.isLoading
            }
            return false
        }
        XCTAssertTrue(detectedStale, "Re-revealing Review via Show Inspector must re-verify live disk bytes.")
        let countAfterStaleReveal = await fixture.diskCounter.count
        XCTAssertEqual(countAfterStaleReveal, 2)
    }

    func testRecentlyChangedOpensTheNewlyHighlightedRowFromTheReader() async throws {
        let fixture = try await makeHostedMainContentFixture(
            extraFiles: ["other.md": "# Another document\n"],
            selectedTab: .review, showOutline: false, isDistractionFree: false
        )
        defer { fixture.tearDown() }
        await fixture.settleUI()
        let window = fixture.window
        let store = fixture.store
        let coordinator = fixture.rootView.coordinator
        // Nothing stands in for the note while its editor opens.
        let opened = await fixture.waitUntil { store.sourceEditor.mode == .live && fixture.findFirstTextView(in: fixture.hostingView) != nil }
        XCTAssertTrue(opened)
        let reader = try XCTUnwrap(fixture.findFirstTextView(in: fixture.hostingView))
        XCTAssertTrue(window.makeFirstResponder(reader))
        coordinator.showPane(.recentlyChanged, in: store)
        let ready = await fixture.waitUntil {
            coordinator.requestedPaneFocus == nil && store.recentChanges.visibleItems.count == 2
        }
        XCTAssertTrue(ready)
        await fixture.settleUI()

        // With two rows, Down always moves away from the currently open document.
        try window.sendPaneKey("\u{f701}", 125, modifiers: [.numericPad, .function])
        await fixture.settleUI()
        XCTAssertEqual(store.currentDocumentID, fixture.documentID)

        // A rename can replace the highlighted row without changing the list count.
        try FileManager.default.moveItem(
            at: fixture.libraryDir.appendingPathComponent("other.md"),
            to: fixture.libraryDir.appendingPathComponent("other-renamed.md")
        )
        _ = try await reconcileLibrary(fixture.library, into: store, previousSnapshot: fixture.initialSnapshot)
        await store.recentChanges.refreshTask?.value
        await fixture.settleUI()
        XCTAssertTrue(store.recentChanges.visibleItems.contains { $0.relativePath == "other-renamed.md" })
        try window.sendPaneKey("\r", 36)
        await store.loadTask?.value
        XCTAssertEqual(store.currentDocumentID?.relativePath, "other-renamed.md")
    }

    func testExitingDistractionFreeInMainContentViewRefreshesAndPinsWithoutHiddenPinning() async throws {
        let fixture = try await makeHostedMainContentFixture(
            selectedTab: .review,
            showOutline: true,
            isDistractionFree: true
        )
        defer { fixture.tearDown() }

        await fixture.settleUI()

        // While distraction-free, toggling showOutline must NOT pin or hash disk.
        fixture.store.showOutline = false
        await fixture.settleUI()
        fixture.store.showOutline = true
        await fixture.settleUI()

        let distractionFreeChecks = await fixture.diskCounter.count
        let distractionFreeTracked = await fixture.revisionReviewStore.hasTrackedRecord(for: fixture.documentID)
        XCTAssertEqual(distractionFreeChecks, 0)
        XCTAssertFalse(distractionFreeTracked)
        XCTAssertNil(fixture.store.documentReview.state.document?.version.baseline)

        // Exiting distraction-free swaps MainContentView to NavigationSplitView with initial visible Review.
        fixture.store.isDistractionFree = false

        let pinned = await fixture.waitForBaselinePin()
        XCTAssertTrue(pinned, "Exiting distraction-free with Review tab active must refresh, verify disk, and pin baseline.")

        let loadedRevision = try XCTUnwrap(fixture.store.loadedDocument?.contentRevision)
        XCTAssertEqual(fixture.store.documentReview.state.document?.version.baseline?.revision.revision, loadedRevision)
        let verifyCountAfterExit = await fixture.diskCounter.count
        XCTAssertEqual(verifyCountAfterExit, 1)

        // Show Review command while already visible must not loop or trigger extra disk hashing.
        NeonInkCommands.performShowReviewCommand(on: fixture.store)
        await fixture.settleUI(turns: 4)
        let verifyCountAfterSettle = await fixture.diskCounter.count
        XCTAssertEqual(verifyCountAfterSettle, 1)
    }

    // MARK: - 2. Per-Document Unsent Draft Preservation & Safety

    func testUnsentReviewDraftsSurviveTabSwitchesHidingAndDistractionFreeInSameWindow() async throws {
        let fixture = try await makeHostedMainContentFixture(
            text: "# Plan A\n\nAlpha rollout step.\n",
            relativePath: "plan-a.md",
            extraFiles: ["plan-b.md": "# Plan B\n\nBeta rollout step.\n"],
            selectedTab: .review,
            showOutline: true,
            isDistractionFree: false
        )
        defer { fixture.tearDown() }

        let libraryBefore = try directorySnapshot(at: fixture.libraryDir)
        XCTAssertEqual(Set(libraryBefore.keys), ["plan-a.md", "plan-b.md"])
        let docB = DocumentID(libraryID: fixture.library.id, relativePath: "plan-b.md")
        let docAKey = DocumentReviewFormatting.documentKey(for: fixture.documentID)
        let docBKey = DocumentReviewFormatting.documentKey(for: docB)

        let ready = await fixture.waitUntil {
            await fixture.store.documentReview.waitForPendingTasks()
            return fixture.store.documentReview.state.document?.documentID == docAKey
                && !fixture.store.documentReview.state.isLoading
        }
        XCTAssertTrue(ready)

        let docAContext = try XCTUnwrap(fixture.store.documentReview.state.document)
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
        fixture.draftSession.draftStore.openComposer(for: docAKey, selection: selA)
        fixture.draftSession.draftStore.updateComposerBody("Unsent private note on Plan A", for: docAKey)
        fixture.draftSession.draftStore.beginEditingNote(existingNote, documentID: docAKey)
        fixture.draftSession.draftStore.updateNoteEditBody("Edited private note draft", noteID: noteID, documentID: docAKey)
        fixture.draftSession.draftStore.openReply(for: threadID, documentID: docAKey)
        fixture.draftSession.draftStore.updateReplyBody("Unsent reply on Plan A", threadID: threadID, documentID: docAKey)

        fixture.draftSession.draftStore.openComposer(for: docBKey, selection: selB, audience: .sharedComment)
        fixture.draftSession.draftStore.updateComposerBody("Unsent shared comment on Plan B", for: docBKey)

        // Re-opening composer with .sharedComment over unsent private text must never silently switch audience.
        fixture.draftSession.draftStore.openComposer(for: docAKey, selection: selA, audience: .sharedComment)
        XCTAssertEqual(fixture.draftSession.draftStore.bucket(for: docAKey).composer.audience, .privateNote)

        // Switch tabs (Outline -> Backlinks), hide inspector, enter & exit distraction-free, then return to Review.
        fixture.store.selectedInspectorTab = .outline
        await fixture.settleUI()

        fixture.store.selectedInspectorTab = .backlinks
        await fixture.settleUI()

        fixture.store.showOutline = false
        await fixture.settleUI()

        fixture.store.isDistractionFree = true
        await fixture.settleUI()

        fixture.store.isDistractionFree = false
        fixture.store.showOutline = true
        fixture.store.selectedInspectorTab = .review
        await fixture.settleUI()

        let bucketA = fixture.draftSession.draftStore.bucket(for: docAKey)
        XCTAssertTrue(bucketA.composer.isExpanded)
        XCTAssertEqual(bucketA.composer.audience, .privateNote)
        XCTAssertEqual(bucketA.composer.body, "Unsent private note on Plan A")
        XCTAssertEqual(bucketA.noteEdits[noteID]?.body, "Edited private note draft")
        XCTAssertEqual(bucketA.replies[threadID]?.body, "Unsent reply on Plan A")

        let bucketB = fixture.draftSession.draftStore.bucket(for: docBKey)
        XCTAssertTrue(bucketB.composer.isExpanded)
        XCTAssertEqual(bucketB.composer.audience, .sharedComment)
        XCTAssertEqual(bucketB.composer.body, "Unsent shared comment on Plan B")

        // Review drafts stay strictly in memory (never written into library or appSupport).
        let libraryContents = try FileManager.default.contentsOfDirectory(atPath: fixture.libraryDir.path)
        XCTAssertEqual(Set(libraryContents), Set(["plan-a.md", "plan-b.md"]))
        XCTAssertEqual(try directorySnapshot(at: fixture.libraryDir), libraryBefore)
        try assertAppSupportOmitsDraftStrings(
            [
                "Unsent private note on Plan A",
                "Edited private note draft",
                "Unsent reply on Plan A",
                "Unsent shared comment on Plan B"
            ],
            in: fixture.appSupportDir,
            libraries: [fixture.library]
        )
    }

    func testParentReconcilesCompletedAndFailedOperationsWhileReviewHiddenAndEnforcesRevisionSafety() async throws {
        let fixture = try await makeHostedReaderFixture(
            text: "# Safety Plan\n\nPreserve private note across revision changes.\n",
            relativePath: "safety.md",
            selectedTab: .review,
            showOutline: true,
            isDistractionFree: false
        )
        defer { fixture.tearDown() }

        let docKey = DocumentReviewFormatting.documentKey(for: fixture.documentID)
        let ready = await fixture.waitForBaselinePin()
        XCTAssertTrue(ready)

        try await fixture.selectPassage("Preserve private note")

        let selV1 = try XCTUnwrap(fixture.store.documentReview.state.activeSelectionForCurrentDocument)
        fixture.draftSession.draftStore.openComposer(for: docKey, selection: selV1)
        fixture.draftSession.draftStore.updateComposerBody("Private note submitted before hiding Review", for: docKey)

        let submitOp = UUID()
        let createAction = try XCTUnwrap(
            fixture.draftSession.draftStore.prepareCreateAnnotationAction(
                state: fixture.store.documentReview.state,
                operationID: submitOp
            )
        )
        fixture.store.documentReview.send(createAction)

        // Hide Review immediately before operation settles; parent reconciliation must clear on completion.
        fixture.store.selectedInspectorTab = .outline
        fixture.store.showOutline = false
        fixture.hostingView.layoutSubtreeIfNeeded()
        await fixture.store.documentReview.waitForPendingTasks()

        let clearedWhileHidden = await fixture.waitUntil {
            await fixture.store.documentReview.waitForPendingTasks()
            return !fixture.draftSession.draftStore.bucket(for: docKey).composer.isExpanded
                && fixture.draftSession.draftStore.bucket(for: docKey).composer.body.isEmpty
        }
        XCTAssertTrue(
            clearedWhileHidden,
            "Completed review operation must clear the composer draft via parent reconciliation even when Review is hidden."
        )
        XCTAssertEqual(fixture.draftSession.draftStore.bucket(for: docKey).composer.audience, .privateNote)

        // Start a fresh unsent private draft, hide Review, then simulate an external revision update on disk.
        try await fixture.selectPassage("Preserve private note")
        let freshSelV1 = try XCTUnwrap(fixture.store.documentReview.state.activeSelectionForCurrentDocument)
        fixture.draftSession.draftStore.openComposer(for: docKey, selection: freshSelV1)
        fixture.draftSession.draftStore.updateComposerBody("Keep this private note safe across rev2", for: docKey)

        // The file changes before this save, so it fails while Review is hidden.
        // Only the parent view can unlock the draft.
        let updatedText = "# Safety Plan\n\nPreserve private note across revision changes (v2).\n"
        _ = try writeUTF8(updatedText, to: "safety.md", in: fixture.libraryDir)
        XCTAssertFalse(fixture.store.showOutline)
        let hiddenFailureOp = UUID()
        let failingAction = try XCTUnwrap(
            fixture.draftSession.draftStore.prepareCreateAnnotationAction(
                state: fixture.store.documentReview.state,
                operationID: hiddenFailureOp
            )
        )
        XCTAssertEqual(fixture.draftSession.draftStore.bucket(for: docKey).composer.pendingOperationID, hiddenFailureOp)
        fixture.store.documentReview.send(failingAction)
        let unlockedWhileHidden = await fixture.waitUntil {
            await fixture.store.documentReview.waitForPendingTasks()
            return fixture.store.documentReview.state.operations.failure?.operationID == hiddenFailureOp
                && fixture.draftSession.draftStore.bucket(for: docKey).composer.pendingOperationID == nil
        }
        XCTAssertTrue(unlockedWhileHidden, "A save that fails while Review is hidden must unlock its draft.")
        let unlocked = fixture.draftSession.draftStore.bucket(for: docKey).composer
        XCTAssertTrue(unlocked.isExpanded)
        XCTAssertEqual(unlocked.audience, .privateNote)
        XCTAssertEqual(unlocked.body, "Keep this private note safe across rev2")

        fixture.store.selectedInspectorTab = .backlinks
        await fixture.settleUI()

        _ = try await reconcileLibrary(fixture.library, into: fixture.store, previousSnapshot: fixture.initialSnapshot)
        await flushDocumentWork(fixture.store)
        await fixture.store.documentReview.waitForPendingTasks()

        let updatedRevision = try XCTUnwrap(fixture.store.loadedDocument?.contentRevision)
        fixture.store.showOutline = true
        fixture.store.selectedInspectorTab = .review
        let refreshedV2 = await fixture.waitUntil {
            await fixture.store.documentReview.waitForPendingTasks()
            return fixture.store.documentReview.state.document?.version.currentRevision.revision == updatedRevision
                && !fixture.store.documentReview.state.isLoading
        }
        XCTAssertTrue(refreshedV2)
        await fixture.settleUI()

        // Unsent text and private-by-default audience are preserved, while old rev1 selection cannot submit.
        let preserved = fixture.draftSession.draftStore.bucket(for: docKey).composer
        XCTAssertTrue(preserved.isExpanded)
        XCTAssertEqual(preserved.audience, .privateNote)
        XCTAssertEqual(preserved.body, "Keep this private note safe across rev2")
        XCTAssertNil(fixture.store.documentReview.state.activeSelectionForCurrentDocument)
        XCTAssertFalse(fixture.draftSession.draftStore.canSubmitComposer(state: fixture.store.documentReview.state))

        // Explicit check: stale failure clears only pendingOperationID while keeping draft text & audience.
        let docV2 = try XCTUnwrap(fixture.store.documentReview.state.document)
        let failedOp = UUID()
        let v2Selection = ReviewSelectionContext(
            selectionID: "sel-v2",
            documentID: docKey,
            revision: docV2.version.currentRevision,
            quote: "Preserve private note"
        )
        let readyV2State = ReviewInspectorState(document: docV2, currentSelection: v2Selection)
        XCTAssertFalse(fixture.draftSession.draftStore.canSubmitComposer(state: readyV2State))
        fixture.draftSession.draftStore.useCurrentSelection(state: readyV2State)
        XCTAssertNotNil(
            fixture.draftSession.draftStore.prepareCreateAnnotationAction(state: readyV2State, operationID: failedOp)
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
        fixture.draftSession.reconcile(with: failedState)
        let afterFailure = fixture.draftSession.draftStore.bucket(for: docKey).composer
        XCTAssertEqual(afterFailure.audience, .privateNote)
        XCTAssertEqual(afterFailure.body, "Keep this private note safe across rev2")
        XCTAssertNil(afterFailure.pendingOperationID)
    }

    func testAppLifetimeDraftSessionSurvivesMainWindowCloseReopenWithoutCrossLibraryLeakage() async throws {
        let tempRoot = try makeTempDirectory(prefix: "ReviewDraftWindowReopen")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libraryADir = tempRoot.appendingPathComponent("LibraryA", isDirectory: true)
        let libraryBDir = tempRoot.appendingPathComponent("LibraryB", isDirectory: true)
        let appSupportDir = tempRoot.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryADir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libraryBDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: appSupportDir, withIntermediateDirectories: true)

        // Identical relative path ("plan.md") across two libraries to verify strict per-library isolation.
        _ = try writeUTF8("# Library A Plan\n\nAlpha rollback checklist.\n", to: "plan.md", in: libraryADir)
        _ = try writeUTF8("# Library B Plan\n\nBeta rollback checklist.\n", to: "plan.md", in: libraryBDir)

        let librariesBefore = try [libraryADir, libraryBDir].map(directorySnapshot(at:))
        XCTAssertEqual(librariesBefore.map { Array($0.keys) }, [["plan.md"], ["plan.md"]])

        let libraryA = LibraryRecord(displayName: "Library A", rootPath: libraryADir.path)
        let libraryB = LibraryRecord(displayName: "Library B", rootPath: libraryBDir.path)
        let docA = DocumentID(libraryID: libraryA.id, relativePath: "plan.md")
        let docB = DocumentID(libraryID: libraryB.id, relativePath: "plan.md")
        let docAKey = DocumentReviewFormatting.documentKey(for: docA)
        let docBKey = DocumentReviewFormatting.documentKey(for: docB)

        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [libraryA, libraryB])
        _ = try await reconcileLibrary(libraryA, into: store)
        _ = try await reconcileLibrary(libraryB, into: store)
        store.selectedInspectorTab = .review
        store.showOutline = true
        store.isDistractionFree = false
        store.openDocument(docA, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        await store.documentReview.waitForPendingTasks()

        // Shared app-lifetime session & scene coordinator matching NeonInkApp ownership.
        let appDraftSession = ReviewInspectorDraftSession()
        let coordinator = AppSceneCoordinator()
        let size = NSSize(width: 1200, height: 760)

        func mountMainWindow() -> (NSWindow, NSHostingView<MainContentView>) {
            let rootView = MainContentView(
                store: store,
                coordinator: coordinator,
                initialSettingsTab: nil,
                reviewDraftSession: appDraftSession,
                onEnsureDelegateConfigured: {}
            )
            return Self.host(rootView, size: size)
        }

        // 1. Open initial main window and create unsent drafts in Library A and Library B.
        let (firstWindow, firstHostingView) = mountMainWindow()
        await Self.settleHostingView(firstHostingView, store: store)

        let docAContext = try XCTUnwrap(store.documentReview.state.document)
        XCTAssertEqual(docAContext.documentID, docAKey)

        let selA = ReviewSelectionContext(
            selectionID: "sel-a",
            documentID: docAKey,
            revision: docAContext.version.currentRevision,
            quote: "Alpha rollback checklist."
        )
        let noteID = UUID()
        let threadID = UUID()
        let existingNote = ReviewPrivateNoteItem(
            id: noteID,
            quote: "Alpha rollback checklist.",
            body: "Original private note",
            timestampLabel: "1m ago"
        )

        appDraftSession.draftStore.openComposer(for: docAKey, selection: selA)
        appDraftSession.draftStore.updateComposerBody("Unsent private draft in Library A", for: docAKey)
        appDraftSession.draftStore.beginEditingNote(existingNote, documentID: docAKey)
        appDraftSession.draftStore.updateNoteEditBody("Edited private note in Library A", noteID: noteID, documentID: docAKey)
        appDraftSession.draftStore.openReply(for: threadID, documentID: docAKey)
        appDraftSession.draftStore.updateReplyBody("Unsent reply in Library A", threadID: threadID, documentID: docAKey)

        // Open identically named document in Library B and record a separate shared draft.
        store.openDocument(docB, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        await Self.settleHostingView(firstHostingView, store: store)

        let docBContext = try XCTUnwrap(store.documentReview.state.document)
        XCTAssertEqual(docBContext.documentID, docBKey)
        let selB = ReviewSelectionContext(
            selectionID: "sel-b",
            documentID: docBKey,
            revision: docBContext.version.currentRevision,
            quote: "Beta rollback checklist."
        )
        appDraftSession.draftStore.openComposer(for: docBKey, selection: selB, audience: .sharedComment)
        appDraftSession.draftStore.updateComposerBody("Unsent shared draft in Library B", for: docBKey)

        // Queue a pending transient confirmation on Library B to verify document-switch cleanup after reopen.
        let transientTarget = ReviewAnnotationTarget(id: UUID(), kind: .privateNote)
        appDraftSession.draftStore.requestDeleteConfirmation(target: transientTarget, documentID: docBKey)
        let pendingDelete = try XCTUnwrap(appDraftSession.draftStore.bucket(for: docBKey).pendingDelete)
        XCTAssertEqual(pendingDelete.target, transientTarget)
        XCTAssertNil(pendingDelete.pendingOperationID)

        // 2. Close and tear down the first main window (app stays running in menu bar).
        firstWindow.contentView = nil
        firstWindow.close()

        // Switch document back to Library A while the window is closed (e.g. menu bar / agent flow).
        store.openDocument(docA, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        await store.documentReview.waitForPendingTasks()

        // 3. Reopen a brand-new MainContentView window sharing the app-lifetime draft session.
        let (reopenedWindow, reopenedHostingView) = mountMainWindow()
        defer {
            reopenedWindow.contentView = nil
            reopenedWindow.close()
        }
        await Self.settleHostingView(reopenedHostingView, store: store)

        // Library A drafts survived window close/reopen intact and remained private (never auto-shared).
        let restoredBucketA = appDraftSession.draftStore.bucket(for: docAKey)
        XCTAssertTrue(restoredBucketA.composer.isExpanded)
        XCTAssertEqual(restoredBucketA.composer.audience, .privateNote)
        XCTAssertEqual(restoredBucketA.composer.body, "Unsent private draft in Library A")
        XCTAssertEqual(restoredBucketA.noteEdits[noteID]?.body, "Edited private note in Library A")
        XCTAssertEqual(restoredBucketA.replies[threadID]?.body, "Unsent reply in Library A")

        // Library B drafts stayed strictly isolated under Library B's key, and its transient delete confirmation cleared.
        let restoredBucketB = appDraftSession.draftStore.bucket(for: docBKey)
        XCTAssertTrue(restoredBucketB.composer.isExpanded)
        XCTAssertEqual(restoredBucketB.composer.audience, .sharedComment)
        XCTAssertEqual(restoredBucketB.composer.body, "Unsent shared draft in Library B")
        XCTAssertNil(restoredBucketB.pendingDelete)
        XCTAssertNil(restoredBucketB.noteEdits[noteID])
        XCTAssertNil(restoredBucketB.replies[threadID])

        // No review draft persistence files written to either library or app support.
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: libraryADir.path)),
            Set(["plan.md"])
        )
        XCTAssertEqual(
            Set(try FileManager.default.contentsOfDirectory(atPath: libraryBDir.path)),
            Set(["plan.md"])
        )
        XCTAssertEqual(try [libraryADir, libraryBDir].map(directorySnapshot(at:)), librariesBefore)
        try assertAppSupportOmitsDraftStrings(
            [
                "Unsent private draft in Library A",
                "Edited private note in Library A",
                "Unsent reply in Library A",
                "Unsent shared draft in Library B"
            ],
            in: appSupportDir,
            libraries: [libraryA, libraryB]
        )
    }
}
