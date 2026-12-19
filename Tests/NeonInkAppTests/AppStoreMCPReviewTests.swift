import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class AppStoreMCPReviewTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkAppMCPReviewTests") throws -> URL {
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

    private func directorySnapshot(at root: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        )
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true {
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                result[relative] = try Data(contentsOf: url)
            }
        }
        return result
    }

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = [],
        baselines: [UUID: LibraryBaseline] = [:]
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty || !baselines.isEmpty {
            try persistence.save(
                AppStateSnapshot(
                    libraries: libraries,
                    selectedSidebar: libraries.first.map { .library($0.id) } ?? .allLibraries,
                    currentDocument: nil,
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
            autoLaunchRestore: false
        )
        return (store, persistence, reviewStore)
    }

    private func scanSnapshot(for library: LibraryRecord) async throws -> LibrarySnapshot {
        let scanner = LibrarySnapshotScanner()
        return try await scanner.scanSnapshot(for: library).get()
    }

    private func flushDocumentWork(_ store: AppStore) async {
        for _ in 0..<4 {
            let load = store.loadTask
            await load?.value
            let render = store.renderTask
            await render?.value
            let markRead = store.markReadTask
            await markRead?.value
            if store.loadTask == nil || (store.loadTask == load && store.renderTask == render && store.markReadTask == markRead) {
                break
            }
        }
    }

    private func waitUntil(
        timeoutSeconds: TimeInterval = 3.0,
        pollIntervalMilliseconds: UInt64 = 20,
        condition: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if await condition() {
                return true
            }
            try? await Task.sleep(for: .milliseconds(Int(pollIntervalMilliseconds)))
        }
        return await condition()
    }

    // MARK: - 1. Wake Open App Even When File Is Unchanged

    func testOpenAppWakesOnMCPReviewRequestEvenWhenFileUnchanged() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPWakeUnchanged")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let planText = "# Migration Plan\n\nExisting baseline document.\n"
        _ = try writeUTF8(planText, to: "plan.md", in: libRoot)
        let planRev = sha256(planText)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // Establish silent baseline so inbox starts empty.
        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        // Start MCP review queue monitoring on the open app.
        store.startMCPReviewQueueMonitoring()

        // Separate process / queue instance submits review request WITHOUT modifying `plan.md`.
        let externalQueue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try externalQueue.submit(library: library, path: "plan.md", revision: planRev))

        // Open app wakes up automatically and surfaces `plan.md` in Needs Review.
        let surfaced = await waitUntil {
            store.reviewInboxEntries.contains { $0.documentID == planID }
        }
        XCTAssertTrue(surfaced, "Open app must wake and surface review request even when the file on disk did not change.")

        let entry = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertEqual(entry.changeKind, .reviewRequested)
        XCTAssertTrue(entry.isReviewRequested)
        XCTAssertTrue(entry.isUnread)
        XCTAssertTrue(entry.needsReview)
        XCTAssertTrue(try externalQueue.pendingRequests().isEmpty)

        // Opening the file marks it read (`.readPendingReview`) — NEVER auto-reviewed or auto-approved!
        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)

        let afterRead = await reviewStore.documentState(for: planID)
        XCTAssertEqual(afterRead?.status, .readPendingReview)
        XCTAssertEqual(afterRead?.isCurrentRevisionRead, true)
        XCTAssertEqual(afterRead?.isCurrentRevisionReviewed, false)
    }

    // MARK: - 2. Cold-Start Baseline + Direct-On-Disk Markdown & HTML

    func testColdStartBaselinePromotesDirectOnDiskMarkdownAndHTMLWithoutFloodingExistingNotes() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPColdStartBaseline")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let oldNote = "# Personal Note\n\nTen-year archive entry.\n"
        let agentPlan = "# Rollout Plan\n\nWritten directly to disk by an agent.\n"
        let agentReport = "<!doctype html><html><body><h1>Benchmark</h1><p>p99 4.2ms</p></body></html>"

        _ = try writeUTF8(oldNote, to: "notes/archive.md", in: libRoot)
        _ = try writeUTF8(agentPlan, to: "plans/rollout.md", in: libRoot)
        let reportURL = try writeUTF8(agentReport, to: "reports/bench.html", in: libRoot)

        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
        let oldNoteID = DocumentID(libraryID: library.id, relativePath: "notes/archive.md")
        let planID = DocumentID(libraryID: library.id, relativePath: "plans/rollout.md")
        let reportID = DocumentID(libraryID: library.id, relativePath: "reports/bench.html")

        // App is closed: agent submits durable review requests for both Markdown and standalone HTML.
        let stateURL = appSupport.appendingPathComponent("state.json")
        let externalQueue = MCPReviewQueue(stateURL: stateURL)
        XCTAssertTrue(try externalQueue.submit(library: library, path: "plans/rollout.md", revision: sha256(agentPlan)))
        XCTAssertTrue(try externalQueue.submit(library: library, path: "reports/bench.html", revision: sha256(agentReport)))

        // App cold-starts and runs initial baseline scan.
        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value

        let settled = await waitUntil {
            store.reviewInboxEntries.count == 2 && store.reviewBaselineEstablished
        }
        XCTAssertTrue(settled, "Cold-start baseline must surface only requested docs while keeping existing notes quiet.")

        // Existing note remains silent baseline.
        let archiveState = await reviewStore.documentState(for: oldNoteID)
        XCTAssertEqual(archiveState?.status, .baseline)
        XCTAssertFalse(store.reviewInboxEntries.contains { $0.documentID == oldNoteID })

        // Both Markdown plan and HTML report appear in inbox as unread & needs review.
        let planRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        let reportRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == reportID })
        XCTAssertEqual(planRow.format, .markdown)
        XCTAssertEqual(reportRow.format, .html)
        XCTAssertTrue(planRow.isUnread && planRow.needsReview && planRow.isReviewRequested)
        XCTAssertTrue(reportRow.isUnread && reportRow.needsReview && reportRow.isReviewRequested)

        // Opening the standalone HTML report opens isolated preview; still unread until navigation finishes,
        // and once navigation finishes becomes `.readPendingReview` (never reviewed/approved).
        store.openDocument(reportID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertEqual(store.presentationMode, .isolatedHTML)
        let beforeNavFinish = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(beforeNavFinish?.status, .unread)

        store.handleIsolatedHTMLNavigationDidFinish(
            url: reportURL,
            contentRevision: store.currentDocumentRevision,
            for: reportID
        )
        await flushDocumentWork(store)

        let afterNavFinish = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(afterNavFinish?.status, .readPendingReview)
        XCTAssertEqual(afterNavFinish?.isCurrentRevisionReviewed, false)
    }

    // MARK: - 3. Stale Revisions, Already Reviewed Versions, Re-Review On Change & Restart Dedup

    func testStaleRevisionsAlreadyReviewedVersionsReReviewOnChangeAndDedupAcrossRestart() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPLifecycleFull")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let v1 = "<!doctype html><html><body><h1>Report v1</h1></body></html>"
        let v2 = "<!doctype html><html><body><h1>Report v2</h1></body></html>"
        let v3 = "<!doctype html><html><body><h1>Report v3</h1></body></html>"

        _ = try writeUTF8(v1, to: "reports/bench.html", in: libRoot)
        let library = LibraryRecord(displayName: "Reports", rootPath: libRoot.path)
        let reportID = DocumentID(libraryID: library.id, relativePath: "reports/bench.html")
        let stateURL = appSupport.appendingPathComponent("state.json")

        // Part A: Stale revision queued before cold start is discarded without promoting newer v2 on baseline.
        let externalQueue = MCPReviewQueue(stateURL: stateURL)
        XCTAssertTrue(try externalQueue.submit(library: library, path: "reports/bench.html", revision: sha256(v1)))
        _ = try writeUTF8(v2, to: "reports/bench.html", in: libRoot)

        do {
            let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
            defer { store.shutdownMonitoring() }

            let baselineV2 = try await scanSnapshot(for: library)
            await store.applySuccessfulSnapshot(baselineV2, reconciliation: nil, isInitialBaseline: true)

            XCTAssertTrue(try externalQueue.pendingRequests().isEmpty, "Stale v1 request must be discarded.")
            let stateAfterStale = await reviewStore.documentState(for: reportID)
            XCTAssertEqual(stateAfterStale?.currentRevision, sha256(v2))
            XCTAssertEqual(stateAfterStale?.status, .baseline)

            // Now submit valid v2, mark reviewed explicitly, then submit duplicate v2 after already reviewed!
            XCTAssertTrue(try externalQueue.submit(library: library, path: "reports/bench.html", revision: sha256(v2)))
            await store.drainMCPReviewQueue()

            let v2Pending = await reviewStore.documentState(for: reportID)
            XCTAssertEqual(v2Pending?.status, .unread)

            _ = try await reviewStore.markReviewed(documentID: reportID, expectedRevision: sha256(v2))
            let v2Reviewed = await reviewStore.documentState(for: reportID)
            XCTAssertEqual(v2Reviewed?.status, .reviewed)

            // Deleting disposable search index does not affect queue dedup or review inbox state.
            try? SearchIndex.deleteDatabase(at: persistence.searchDatabaseURL)
        }

        // Part B: Restart app -> dedup across restart prevents duplicate submission of v2,
        // and already-reviewed version stays `.reviewed`.
        let queueAfterRestart = MCPReviewQueue(stateURL: stateURL)
        XCTAssertFalse(
            try queueAfterRestart.submit(library: library, path: "reports/bench.html", revision: sha256(v2)),
            "Same (library, path, revision) must deduplicate across restart."
        )

        // Also test a freshly reviewed file where no prior MCP request was submitted yet:
        // submitting for that already-reviewed revision keeps it `.reviewed`!
        let reviewedDocText = "# Reviewed Manually\n"
        _ = try writeUTF8(reviewedDocText, to: "manual.md", in: libRoot)
        let manualID = DocumentID(libraryID: library.id, relativePath: "manual.md")

        let (restartedStore, _, restartedReviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { restartedStore.shutdownMonitoring() }

        let snapWithManual = try await scanSnapshot(for: library)
        await restartedStore.applySuccessfulSnapshot(snapWithManual, reconciliation: nil, isInitialBaseline: false)
        _ = try await restartedReviewStore.markReviewed(documentID: manualID, expectedRevision: sha256(reviewedDocText))

        XCTAssertTrue(try queueAfterRestart.submit(library: library, path: "manual.md", revision: sha256(reviewedDocText)))
        await restartedStore.drainMCPReviewQueue()
        let manualAfterReq = await restartedReviewStore.documentState(for: manualID)
        XCTAssertEqual(manualAfterReq?.status, .reviewed, "Review request for an already-reviewed revision must leave it reviewed.")
        XCTAssertTrue(try queueAfterRestart.pendingRequests().isEmpty)
        XCTAssertFalse(try queueAfterRestart.submit(library: library, path: "manual.md", revision: sha256(reviewedDocText)))

        // Part C: Re-review on change — updating `bench.html` to v3 and requesting review makes it pending again!
        _ = try writeUTF8(v3, to: "reports/bench.html", in: libRoot)
        XCTAssertTrue(try queueAfterRestart.submit(library: library, path: "reports/bench.html", revision: sha256(v3)))

        let snapV3 = try await scanSnapshot(for: library)
        let recV23 = LibraryReconciler.reconcile(previous: snapWithManual, current: snapV3)
        await restartedStore.applySuccessfulSnapshot(snapV3, reconciliation: recV23, isInitialBaseline: false)

        let v3State = await restartedReviewStore.documentState(for: reportID)
        XCTAssertEqual(v3State?.currentRevision, sha256(v3))
        XCTAssertEqual(v3State?.status, .unread)
        XCTAssertEqual(v3State?.isCurrentRevisionReviewed, false)
        XCTAssertEqual(v3State?.isCurrentRevisionReviewRequested, true)
        XCTAssertTrue(try queueAfterRestart.pendingRequests().isEmpty)
    }

    // MARK: - 4. Direct Write + Immediate Request Race & Read/Review Separation

    func testDirectOnDiskWriteBeforeWatcherScanTriggersCatchUpRescanAndAppliesRequest() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPDirectWriteRace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Existing\n", to: "existing.md", in: libRoot)
        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value
        let baselined = await waitUntil { store.reviewBaselineEstablished }
        XCTAssertTrue(baselined)

        // Write a brand-new HTML report directly on disk AND immediately submit via queue
        // and invoke drain immediately (simulating queue wake beating FSEvents debounce).
        let liveHTML = "<!doctype html><html><body><h1>Live Report</h1></body></html>"
        _ = try writeUTF8(liveHTML, to: "reports/live.html", in: libRoot)
        let liveID = DocumentID(libraryID: library.id, relativePath: "reports/live.html")

        let externalQueue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try externalQueue.submit(library: library, path: "reports/live.html", revision: sha256(liveHTML)))
        await store.drainMCPReviewQueue()

        let applied = await waitUntil {
            guard let state = await reviewStore.documentState(for: liveID) else { return false }
            return state.isCurrentRevisionReviewRequested && state.status == .unread
        }
        XCTAssertTrue(applied, "Catch-up rescan must reconcile newly written direct-on-disk HTML and apply its review request.")
        XCTAssertTrue(try externalQueue.pendingRequests().isEmpty)
    }

    func testBaselineReadDocumentPreservesReadStatusAndOfflineLibraryDefersRequest() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPReadSeparationOffline")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let guideText = "# Architecture Guide\n\nAlready read by human.\n"
        _ = try writeUTF8(guideText, to: "guide.md", in: libRoot)
        let guideRev = sha256(guideText)

        let library = LibraryRecord(displayName: "Docs", rootPath: libRoot.path)
        let guideID = DocumentID(libraryID: library.id, relativePath: "guide.md")

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)

        // Human opens and reads the baseline document.
        store.openDocument(guideID, userInitiated: true)
        await flushDocumentWork(store)
        let afterRead = await reviewStore.documentState(for: guideID)
        XCTAssertEqual(afterRead?.status, .baseline)
        XCTAssertEqual(afterRead?.isCurrentRevisionRead, true)

        // Simulate library temporarily offline while review request arrives -> request stays queued.
        store.offlineLibraryIDs.insert(library.id)
        let externalQueue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try externalQueue.submit(library: library, path: "guide.md", revision: guideRev))
        await store.drainMCPReviewQueue()
        XCTAssertEqual(try externalQueue.pendingRequests().count, 1, "Offline library must keep request pending until reconnect.")

        // Library comes back online and reconciles -> request applies and preserves read status!
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: .empty(libraryID: library.id), isInitialBaseline: false)
        XCTAssertTrue(try externalQueue.pendingRequests().isEmpty)

        let finalState = await reviewStore.documentState(for: guideID)
        XCTAssertEqual(finalState?.status, .readPendingReview, "Read/review separation must be preserved.")
        XCTAssertEqual(finalState?.isCurrentRevisionRead, true)
        XCTAssertEqual(finalState?.isCurrentRevisionReviewed, false)
        XCTAssertEqual(finalState?.isCurrentRevisionReviewRequested, true)
    }

    // MARK: - 5. Library Removal Purge, Concurrent Drain Race & Weak Wake Stream

    func testRemoveLibraryPurgesPendingAndAcknowledgedMCPReviewRequestsWithoutTouchingUserFiles() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPRemoveLibraryPurge")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let a1Text = "# Alpha One\n"
        let a2Text = "<!doctype html><html><body><p>Alpha Two</p></body></html>"
        let b1Text = "# Beta One\n"
        let b2Text = "<!doctype html><html><body><p>Beta Two</p></body></html>"

        _ = try writeUTF8(a1Text, to: "a1.md", in: rootA)
        _ = try writeUTF8(a2Text, to: "a2.html", in: rootA)
        _ = try writeUTF8(b1Text, to: "b1.md", in: rootB)
        _ = try writeUTF8(b2Text, to: "b2.html", in: rootB)

        let beforeRootA = try directorySnapshot(at: rootA)
        let beforeRootB = try directorySnapshot(at: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)

        let externalQueue = MCPReviewQueue(stateURL: persistence.fileURL)

        // Create acknowledged receipts for both libA and libB.
        XCTAssertTrue(try externalQueue.submit(library: libA, path: "a1.md", revision: sha256(a1Text)))
        XCTAssertTrue(try externalQueue.submit(library: libB, path: "b1.md", revision: sha256(b1Text)))
        await store.drainMCPReviewQueue()
        XCTAssertTrue(externalQueue.hasAcknowledged(libraryID: libA.id, path: "a1.md", revision: sha256(a1Text)))
        XCTAssertTrue(externalQueue.hasAcknowledged(libraryID: libB.id, path: "b1.md", revision: sha256(b1Text)))

        // Also stage pending requests for both libA and libB (kept pending by offline state).
        store.offlineLibraryIDs.insert(libA.id)
        store.offlineLibraryIDs.insert(libB.id)
        XCTAssertTrue(try externalQueue.submit(library: libA, path: "a2.html", revision: sha256(a2Text)))
        XCTAssertTrue(try externalQueue.submit(library: libB, path: "b2.html", revision: sha256(b2Text)))
        XCTAssertEqual(try externalQueue.pendingRequests(forLibraryID: libA.id).count, 1)
        XCTAssertEqual(try externalQueue.pendingRequests(forLibraryID: libB.id).count, 1)

        // Remove libA through AppStore and wait for removal cleanup.
        store.removeLibrary(id: libA.id)
        await store.lastRemoveLibraryTask?.value

        // libA's pending requests, acknowledged receipts, and review inbox state must be completely purged.
        XCTAssertTrue(try externalQueue.pendingRequests(forLibraryID: libA.id).isEmpty)
        XCTAssertFalse(externalQueue.hasAcknowledged(libraryID: libA.id, path: "a1.md", revision: sha256(a1Text)))
        XCTAssertFalse(externalQueue.hasAcknowledged(libraryID: libA.id, path: "a2.html", revision: sha256(a2Text)))
        let libAReviewState = await reviewStore.libraryState(for: libA.id)
        XCTAssertNil(libAReviewState)

        // libB's pending and acknowledged entries must remain intact.
        XCTAssertEqual(try externalQueue.pendingRequests(forLibraryID: libB.id).count, 1)
        XCTAssertTrue(externalQueue.hasAcknowledged(libraryID: libB.id, path: "b1.md", revision: sha256(b1Text)))

        // Neither library's files on disk were modified or deleted.
        XCTAssertEqual(try directorySnapshot(at: rootA), beforeRootA)
        XCTAssertEqual(try directorySnapshot(at: rootB), beforeRootB)
    }

    func testConcurrentDrainRacingWithRemoveLibraryAndReconnectDoesNotRecreateOrMisclassifyEntries() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPConcurrentDrainRace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB1 = workspace.appendingPathComponent("LibB1", isDirectory: true)
        let rootB2 = workspace.appendingPathComponent("LibB2", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB2, withIntermediateDirectories: true)

        let docAText = "# Race Doc A\n"
        let docB2Text = "<!doctype html><html><body><h1>Reconnected Report</h1></body></html>"
        _ = try writeUTF8(docAText, to: "race.md", in: rootA)
        _ = try writeUTF8("# Old Root\n", to: "old.md", in: rootB1)
        _ = try writeUTF8(docB2Text, to: "report.html", in: rootB2)

        let beforeRootA = try directorySnapshot(at: rootA)

        let libA = LibraryRecord(displayName: "A", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "B", rootPath: rootB1.path)

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB1 = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB1, reconciliation: nil, isInitialBaseline: true)

        let externalQueue = MCPReviewQueue(stateURL: persistence.fileURL)

        // Part A: Start drain concurrently with removing libA -> must never recreate queue or review state.
        XCTAssertTrue(try externalQueue.submit(library: libA, path: "race.md", revision: sha256(docAText)))
        let drainTaskA = Task { await store.drainMCPReviewQueue() }
        store.removeLibrary(id: libA.id)
        await drainTaskA.value
        await store.lastRemoveLibraryTask?.value

        XCTAssertTrue(try externalQueue.pendingRequests(forLibraryID: libA.id).isEmpty)
        XCTAssertFalse(externalQueue.hasAcknowledged(libraryID: libA.id, path: "race.md", revision: sha256(docAText)))
        let libAState = await reviewStore.libraryState(for: libA.id)
        XCTAssertNil(libAState)
        XCTAssertEqual(try directorySnapshot(at: rootA), beforeRootA)

        // Part B: Start drain while libB points at rootB1 (missing report.html), and immediately
        // reconnect libB to rootB2 across the await -> stale rootB1 validation must not discard
        // the request, and rootB2's snapshot must surface report.html.
        XCTAssertTrue(try externalQueue.submit(library: libB, path: "report.html", revision: sha256(docB2Text)))
        let drainTaskB = Task { await store.drainMCPReviewQueue() }
        store.reconnectLibrary(id: libB.id, to: rootB2)
        await drainTaskB.value
        await store.lastMonitoringTask?.value

        let reportID = DocumentID(libraryID: libB.id, relativePath: "report.html")
        let settled = await waitUntil {
            guard let state = await reviewStore.documentState(for: reportID) else { return false }
            return state.isCurrentRevisionReviewRequested && state.status == .unread
        }
        XCTAssertTrue(settled, "Reconnecting a library during a concurrent drain must not discard requests against the old root.")
        XCTAssertTrue(try externalQueue.pendingRequests(forLibraryID: libB.id).isEmpty)
    }

    func testStartMCPReviewQueueMonitoringDoesNotRetainAppStoreAcrossWakeStream() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPWeakWakeStream")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        weak var weakStore: AppStore?

        do {
            let (store, _, _) = try makeStore(appSupportDir: appSupport)
            weakStore = store
            store.startMCPReviewQueueMonitoring()
            // Allow the initial drain inside the wake task to run and suspend on `for await _ in wakeStream`.
            try? await Task.sleep(for: .milliseconds(50))
            // Intentionally do NOT call `shutdownMonitoring()` before releasing `store`.
        }

        let released = await waitUntil(timeoutSeconds: 2.0) {
            weakStore == nil
        }
        XCTAssertTrue(released, "AppStore must not be retained across the MCP review queue wake stream.")
    }
}
