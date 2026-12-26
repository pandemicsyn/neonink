import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkMCP
import XCTest

@MainActor
final class AppStoreMCPReviewTests: XCTestCase {
    func testSupersededRescanCannotClearReplacementTracking() async throws {
        try await checkRescanReplacement { store, _ in store.stopMCPReviewQueueMonitoring() }
    }

    func testSnapshotReplacementCancelsSupersededRescan() async throws {
        try await checkRescanReplacement { store, id in
            // Publishing a snapshot permits a new drain without stopping monitoring.
            store.mcpRescanScheduledLibraryIDs.remove(id)
        }
    }

    private func checkRescanReplacement(_ allowReplacement: (AppStore, UUID) -> Void) async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        let libraryID = UUID()
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        var resume: CheckedContinuation<Void, Never>?
        store.scheduleMCPRescan(for: libraryID) { _ in
            await withCheckedContinuation { continuation in
                resume = continuation
                signal.finish()
            }
        }
        let old = try XCTUnwrap(store.mcpRescanTasks[libraryID]?.task)
        for await _ in started {}
        allowReplacement(store, libraryID)
        store.scheduleMCPRescan(for: libraryID) { _ in
            try? await Task.sleep(for: .seconds(30))
        }
        let replacement = try XCTUnwrap(store.mcpRescanTasks[libraryID]?.task)
        defer { replacement.cancel() }
        XCTAssertTrue(old.isCancelled)
        resume?.resume()
        await old.value
        store.scheduleMCPRescan(for: libraryID) { _ in XCTFail("Duplicate rescan") }
        XCTAssertTrue(store.mcpRescanScheduledLibraryIDs.contains(libraryID))
        XCTAssertEqual(store.mcpRescanTasks[libraryID]?.task, replacement)
        store.stopMCPReviewQueueMonitoring()
        XCTAssertTrue(replacement.isCancelled)
        await replacement.value
    }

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

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // Establish silent baseline so inbox starts empty.
        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        // Start MCP review queue monitoring on the open app and grant read/write access.
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
        store.startMCPReviewQueueMonitoring()

        // In-process tool handler backed by AppStore's shared MCPReviewQueue submits a review
        // request WITHOUT modifying `plan.md`.
        let handler = store.makeMCPToolHandler()
        let response = try await handler.requestReview(
            MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: planRev)
        )
        XCTAssertTrue(response.created)
        XCTAssertEqual(response.revision, planRev)

        // Open app wakes up automatically via direct in-process wake and surfaces `plan.md` in Needs Review.
        let surfaced = await waitUntil {
            store.reviewInboxEntries.contains { $0.documentID == planID }
        }
        XCTAssertTrue(surfaced, "Open app must wake and surface review request even when the file on disk did not change.")

        let entry = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertEqual(entry.changeKind, .reviewRequested)
        XCTAssertTrue(entry.isReviewRequested)
        XCTAssertTrue(entry.isUnread)
        XCTAssertTrue(entry.needsReview)
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)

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

        // Seed requests persisted just before the prior app stopped.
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
        // submitting for that already-reviewed revision must NOT open it in the pending inbox!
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
        XCTAssertEqual(manualAfterReq?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(manualAfterReq?.isPendingInInbox, false, "Review request for an already-reviewed revision must not reopen it.")
        XCTAssertEqual(manualAfterReq?.status, .baseline)
        XCTAssertTrue(try queueAfterRestart.pendingRequests().isEmpty)
        XCTAssertFalse(try queueAfterRestart.submit(library: library, path: "manual.md", revision: sha256(reviewedDocText)))

        // And a repeated explicit request with richer metadata for already-reviewed `bench.html` v2
        // must also leave it `.reviewed` without reopening.
        XCTAssertTrue(
            try queueAfterRestart.submit(
                library: library,
                path: "reports/bench.html",
                revision: sha256(v2),
                requestedAt: Date(),
                metadata: ReviewSubmissionMetadata(title: "Late Title", message: "Should not reopen"),
                isAutomatic: false
            )
        )
        await restartedStore.drainMCPReviewQueue()
        let v2StillReviewed = await restartedReviewStore.documentState(for: reportID)
        XCTAssertEqual(v2StillReviewed?.status, .reviewed)
        XCTAssertEqual(v2StillReviewed?.isPendingInInbox, false)
        XCTAssertTrue(try queueAfterRestart.pendingRequests().isEmpty)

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
            let pendingEmpty = (try? externalQueue.pendingRequests().isEmpty) ?? false
            return state.isCurrentRevisionReviewRequested && state.status == .unread && pendingEmpty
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

        let docAText = "# Race Doc A\n"
        let docB2Text = "<!doctype html><html><body><h1>Reconnected Report</h1></body></html>"
        _ = try writeUTF8(docAText, to: "race.md", in: rootA)
        _ = try writeUTF8("# Old Root\n", to: "old.md", in: rootB1)
        _ = try writeUTF8(docB2Text, to: "report.html", in: rootB1)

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

        // A real directory move keeps the request, even if the old path disappears mid-drain.
        XCTAssertTrue(try externalQueue.submit(library: libB, path: "report.html", revision: sha256(docB2Text)))
        try FileManager.default.moveItem(at: rootB1, to: rootB2)
        let drainTaskB = Task { await store.drainMCPReviewQueue() }
        store.reconnectLibrary(id: libB.id, to: rootB2)
        await drainTaskB.value
        await store.lastMonitoringTask?.value

        let reportID = DocumentID(libraryID: libB.id, relativePath: "report.html")
        let settled = await waitUntil {
            guard let state = await reviewStore.documentState(for: reportID) else { return false }
            let pendingEmpty = (try? externalQueue.pendingRequests(forLibraryID: libB.id).isEmpty) ?? false
            return state.isCurrentRevisionReviewRequested && state.status == .unread && pendingEmpty
        }
        XCTAssertTrue(settled, "A pending request should follow the original folder when it moves.")
        XCTAssertTrue(try externalQueue.pendingRequests(forLibraryID: libB.id).isEmpty)
    }

    func testConcurrentDrainCannotCarryPendingRequestIntoIdenticalReplacement() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPReplacement")
        defer { try? FileManager.default.removeItem(at: workspace) }
        let original = workspace.appendingPathComponent("Original", isDirectory: true)
        let replacement = workspace.appendingPathComponent("Replacement", isDirectory: true)
        let text = "# Same bytes"
        for root in [original, replacement] {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            _ = try writeUTF8(text, to: "plan.md", in: root)
        }
        let library = LibraryRecord(displayName: "Project", rootPath: original.path)
        let (store, persistence, review) = try makeStore(
            appSupportDir: workspace.appendingPathComponent("Support"), libraries: [library]
        )
        defer { store.shutdownMonitoring() }
        let snapshot = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try queue.submit(library: library, path: "plan.md", revision: sha256(text)))
        let drain = Task { await store.drainMCPReviewQueue() }
        store.reconnectLibrary(id: library.id, to: replacement)
        await drain.value
        await store.lastMonitoringTask?.value
        let id = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let settled = await waitUntil {
            guard store.library(for: library.id)?.rootIdentity == LibraryRootIdentity.capture(at: replacement),
                  store.cleanReplacementResetState[library.id] == nil else { return false }
            return await review.documentState(for: id)?.status == .baseline
        }
        XCTAssertTrue(settled)
        await store.drainMCPReviewQueue()
        let state = await review.documentState(for: id)
        XCTAssertEqual(state?.isCurrentRevisionReviewRequested, false)
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: library.id).isEmpty)
        XCTAssertFalse(queue.hasAcknowledged(libraryID: library.id, path: "plan.md", revision: sha256(text)))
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

    // MARK: - 6. Launch Pruning, Synchronous Removal Filtering, Shutdown Cancellation & Combined Lifecycle

    func testRemovedLibraryReviewEntriesClearSynchronouslyAndPruneOnRelaunchPreservingOfflineAndInvalidState() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPRelaunchPruning")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootRemoved = workspace.appendingPathComponent("Removed", isDirectory: true)
        let rootOffline = workspace.appendingPathComponent("Offline", isDirectory: true)
        let rootOfflineMoved = workspace.appendingPathComponent("OfflineMoved", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        for dir in [rootA, rootRemoved, rootOffline] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let alphaText = "# Alpha Plan\n"
        let removedText = "# Removed Plan\n"
        let offlineText = "# Offline Plan\n"
        _ = try writeUTF8(alphaText, to: "alpha.md", in: rootA)
        _ = try writeUTF8(removedText, to: "removed.md", in: rootRemoved)
        _ = try writeUTF8(offlineText, to: "offline.md", in: rootOffline)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libRemoved = LibraryRecord(displayName: "Removed", rootPath: rootRemoved.path)
        let libOffline = LibraryRecord(displayName: "Offline", rootPath: rootOffline.path)

        let (store, persistence, reviewStore) = try makeStore(
            appSupportDir: appSupport,
            libraries: [libA, libRemoved, libOffline]
        )
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapRemoved = try await scanSnapshot(for: libRemoved)
        let snapOffline = try await scanSnapshot(for: libOffline)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapRemoved, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapOffline, reconciliation: nil, isInitialBaseline: true)

        let externalQueue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertTrue(try externalQueue.submit(library: libA, path: "alpha.md", revision: sha256(alphaText)))
        XCTAssertTrue(try externalQueue.submit(library: libRemoved, path: "removed.md", revision: sha256(removedText)))
        await store.drainMCPReviewQueue()
        XCTAssertEqual(store.reviewInboxEntries.count, 2)
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 2)

        // 1. Synchronous removal filtering: removing libRemoved immediately removes it from inbox & badge.
        store.removeLibrary(id: libRemoved.id)
        XCTAssertEqual(store.reviewInboxEntries.map(\.documentID.libraryID), [libA.id])
        XCTAssertEqual(store.reviewInboxCounts.needsReview, 1)
        await store.flushPendingLibraryRemovalCleanup()

        // 2. Simulate termination beating async removal cleanup by seeding orphaned state for libRemoved
        //    directly into ReviewInboxStore and MCPReviewQueue while state.json only lists [libA, libOffline].
        //    Also move libOffline's folder away and stage a valid pending MCP request for libOffline.
        try FileManager.default.moveItem(at: rootOffline, to: rootOfflineMoved)
        _ = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snapRemoved, reconciliation: nil, activeExclusions: [])
        )
        _ = try await reviewStore.applyReviewRequest(
            documentID: DocumentID(libraryID: libRemoved.id, relativePath: "removed.md"),
            expectedRevision: sha256(removedText)
        )
        XCTAssertTrue(try externalQueue.submit(library: libRemoved, path: "removed.md", revision: sha256(removedText)))
        XCTAssertTrue(try externalQueue.submit(library: libOffline, path: "offline.md", revision: sha256(offlineText)))

        // Even before relaunch pruning, refreshReviewInboxFromStore must filter out unregistered libraries.
        await store.refreshReviewInboxFromStore()
        XCTAssertEqual(store.reviewInboxEntries.map(\.documentID.libraryID), [libA.id])
        XCTAssertFalse(store.reviewInboxEntries.contains { $0.libraryName == "Library" })

        // 3. Relaunch with valid state.json -> prunes libRemoved from ReviewInboxStore and MCPReviewQueue,
        //    while preserving libOffline's durable review state and pending MCP review request!
        let (relaunched, _, relaunchedReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }
        relaunched.restoreOnLaunch()
        await relaunched.restoreOnLaunchTask?.value

        let removedStateAfterRelaunch = await relaunchedReviewStore.libraryState(for: libRemoved.id)
        let offlineStateAfterRelaunch = await relaunchedReviewStore.libraryState(for: libOffline.id)
        XCTAssertNil(removedStateAfterRelaunch, "Orphaned removed-library review state must be pruned on relaunch.")
        XCTAssertTrue(try externalQueue.pendingRequests(forLibraryID: libRemoved.id).isEmpty)
        XCTAssertNotNil(offlineStateAfterRelaunch, "Registered offline library review state must NOT be pruned.")
        XCTAssertEqual(
            try externalQueue.pendingRequests(forLibraryID: libOffline.id).count,
            1,
            "Pending MCP review request for an offline registered library must NOT be purged."
        )
        XCTAssertEqual(relaunched.reviewInboxEntries.map(\.documentID.libraryID), [libA.id])
        XCTAssertEqual(relaunched.reviewInboxCounts.needsReview, 1)

        // 4. Corrupt state.json on launch must NOT purge valid review state or pending MCP requests.
        let validStateData = try Data(contentsOf: persistence.fileURL)
        try Data("{corrupted".utf8).write(to: persistence.fileURL, options: .atomic)
        let (corruptStore, _, corruptReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { corruptStore.shutdownMonitoring() }
        corruptStore.restoreOnLaunch()
        await corruptStore.restoreOnLaunchTask?.value

        let alphaAfterCorrupt = await corruptReviewStore.libraryState(for: libA.id)
        let offlineAfterCorrupt = await corruptReviewStore.libraryState(for: libOffline.id)
        XCTAssertNotNil(alphaAfterCorrupt, "Corrupt state.json must not purge durable review state.")
        XCTAssertNotNil(offlineAfterCorrupt)
        XCTAssertEqual(try externalQueue.pendingRequests(forLibraryID: libOffline.id).count, 1)
        XCTAssertTrue(corruptStore.reviewInboxEntries.isEmpty, "No orphaned entries may leak into inbox UI.")

        // 5. Missing state.json on launch must NOT purge valid review state or pending MCP requests.
        try FileManager.default.removeItem(at: persistence.fileURL)
        let (missingStore, _, missingReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { missingStore.shutdownMonitoring() }
        missingStore.restoreOnLaunch()
        await missingStore.restoreOnLaunchTask?.value

        let alphaAfterMissing = await missingReviewStore.libraryState(for: libA.id)
        XCTAssertNotNil(alphaAfterMissing, "Missing state.json must not purge durable review state.")
        XCTAssertEqual(try externalQueue.pendingRequests(forLibraryID: libOffline.id).count, 1)

        // 6. Stale in-memory state (state.json has [libA, libOffline], in-memory only has [libA]) must NOT purge libOffline.
        try validStateData.write(to: persistence.fileURL, options: .atomic)
        let (staleStore, _, staleReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { staleStore.shutdownMonitoring() }
        staleStore.libraries = [libA]
        staleStore.restoreOnLaunch()
        await staleStore.restoreOnLaunchTask?.value

        let offlineAfterStale = await staleReviewStore.libraryState(for: libOffline.id)
        XCTAssertNotNil(offlineAfterStale, "Stale in-memory app state must not purge libraries persisted in state.json.")
        XCTAssertEqual(try externalQueue.pendingRequests(forLibraryID: libOffline.id).count, 1)

        // 7. Removing the LAST library writes valid empty state.json -> relaunch prunes all remaining orphaned entries.
        try persistence.save(AppStateSnapshot(libraries: []))
        let (emptyRelaunch, _, emptyReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { emptyRelaunch.shutdownMonitoring() }
        emptyRelaunch.restoreOnLaunch()
        await emptyRelaunch.restoreOnLaunchTask?.value

        let alphaAfterEmpty = await emptyReviewStore.libraryState(for: libA.id)
        let offlineAfterEmpty = await emptyReviewStore.libraryState(for: libOffline.id)
        XCTAssertNil(alphaAfterEmpty)
        XCTAssertNil(offlineAfterEmpty)
        XCTAssertTrue(try externalQueue.pendingRequests().isEmpty)
        XCTAssertTrue(emptyRelaunch.reviewInboxEntries.isEmpty)
    }

    func testShutdownMonitoringCancelsInFlightRestoreAndRefreshWithoutRestartingMonitoringOrDraining() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPShutdownCancellation")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let rootB = workspace.appendingPathComponent("Beta", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        let alphaText = "# Alpha\n"
        let betaText = "# Beta\n"
        _ = try writeUTF8(alphaText, to: "alpha.md", in: rootA)
        _ = try writeUTF8(betaText, to: "beta.md", in: rootB)

        let libA = LibraryRecord(displayName: "Alpha", rootPath: rootA.path)
        let libB = LibraryRecord(displayName: "Beta", rootPath: rootB.path)

        // Case 1: shutdownMonitoring cancels in-flight refreshReviewInbox without draining queued MCP requests or restarting monitoring.
        do {
            let appSupport = workspace.appendingPathComponent("RefreshCase", isDirectory: true)
            let barrier = ReviewScanBarrier()
            let scanner = LibrarySnapshotScanner(beforeOpenRootForTesting: {
                barrier.onBeforeOpenRoot()
            })
            let monitor = LibraryChangeMonitor(scanner: scanner)
            let persistence = PersistenceStore(fileURL: appSupport.appendingPathComponent("state.json"))
            try persistence.save(AppStateSnapshot(libraries: [libA, libB]))
            let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
            let store = AppStore(
                persistence: persistence,
                changeMonitor: monitor,
                reviewInboxStore: reviewStore,
                autoLaunchRestore: false
            )

            // Establish baseline for libB and stage a pending MCP request for libB.
            let snapB = try await scanSnapshot(for: libB)
            await store.applySuccessfulSnapshot(snapB, reconciliation: nil, isInitialBaseline: true)
            let queue = MCPReviewQueue(stateURL: persistence.fileURL)
            XCTAssertTrue(try queue.submit(library: libB, path: "beta.md", revision: sha256(betaText)))

            barrier.arm()
            store.refreshReviewInbox()
            let refreshTask = store.refreshReviewInboxTask
            await barrier.waitUntilEntered()

            // Shut down monitoring while refreshReviewInbox is mid-scan on libA.
            store.shutdownMonitoring()
            XCTAssertFalse(store.isRefreshingReviewInbox)
            XCTAssertNil(store.refreshReviewInboxTask)

            barrier.releasePausedScan()
            await refreshTask?.value

            let isMonitoringA = await monitor.isMonitoring(libraryID: libA.id)
            let isMonitoringB = await monitor.isMonitoring(libraryID: libB.id)
            XCTAssertFalse(isMonitoringA, "refreshReviewInbox must not leave monitoring active after shutdown.")
            XCTAssertFalse(isMonitoringB, "refreshReviewInbox must not start monitoring libB after shutdown.")
            XCTAssertEqual(
                try queue.pendingRequests(forLibraryID: libB.id).count,
                1,
                "Cancelled refreshReviewInbox must not drain MCP review requests after shutdown."
            )
        }

        // Case 2: shutdownMonitoring cancels in-flight restoreOnLaunch without leaving watchers running.
        do {
            let appSupport = workspace.appendingPathComponent("RestoreCase", isDirectory: true)
            let barrier = ReviewScanBarrier()
            let scanner = LibrarySnapshotScanner(beforeOpenRootForTesting: {
                barrier.onBeforeOpenRoot()
            })
            let monitor = LibraryChangeMonitor(scanner: scanner)
            let persistence = PersistenceStore(fileURL: appSupport.appendingPathComponent("state.json"))
            try persistence.save(AppStateSnapshot(libraries: [libA]))
            let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
            let store = AppStore(
                persistence: persistence,
                changeMonitor: monitor,
                reviewInboxStore: reviewStore,
                autoLaunchRestore: false
            )

            barrier.arm()
            store.restoreOnLaunch()
            let restoreTask = store.restoreOnLaunchTask
            await barrier.waitUntilEntered()

            store.shutdownMonitoring()
            XCTAssertNil(store.restoreOnLaunchTask)

            barrier.releasePausedScan()
            await restoreTask?.value

            let isMonitoringA = await monitor.isMonitoring(libraryID: libA.id)
            XCTAssertFalse(isMonitoringA, "restoreOnLaunch must stop monitoring if shutdown occurs mid-launch.")
        }
    }

    func testSharedLibraryWithPendingMCPReviewThroughFailedRemovalReconnectAndRelaunchWithoutRegistration() async throws {
        try XCTSkipIf(geteuid() == 0, "POSIX permission failure simulation requires non-root user.")

        let workspace = try makeTempDirectory(prefix: "MCPCombinedLifecycle")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootShared = workspace.appendingPathComponent("SharedProject", isDirectory: true)
        let rootSharedMoved = workspace.appendingPathComponent("SharedProjectMoved", isDirectory: true)
        let rootSurvivor = workspace.appendingPathComponent("SurvivorNotes", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootShared, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootSurvivor, withIntermediateDirectories: true)

        let planV1 = "# Migration Plan\n\nInitial version.\n"
        let planV2 = "# Migration Plan\n\nUpdated after reconnect.\n"
        let survivorNote = "# Personal Note\n\nStays private.\n"
        _ = try writeUTF8(planV1, to: "plan.md", in: rootShared)
        _ = try writeUTF8(survivorNote, to: "note.md", in: rootSurvivor)

        let beforeSurvivor = try directorySnapshot(at: rootSurvivor)

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport)
        defer { store.shutdownMonitoring() }

        let sharedLib = try XCTUnwrap(store.addLibrary(url: rootShared))
        let survivorLib = try XCTUnwrap(store.addLibrary(url: rootSurvivor))
        await store.lastMonitoringTask?.value

        let snapShared = try await scanSnapshot(for: sharedLib)
        let snapSurvivor = try await scanSnapshot(for: survivorLib)
        await store.applySuccessfulSnapshot(snapShared, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapSurvivor, reconciliation: nil, isInitialBaseline: true)

        // Share sharedLib Read & Write and queue a durable pending MCP review request while temporarily offline.
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: sharedLib.id))
        let serverView = MCPAccessStore(stateURL: persistence.fileURL)
        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        XCTAssertNoThrow(try serverView.authorize(libraryID: sharedLib.id, write: true))

        store.offlineLibraryIDs.insert(sharedLib.id)
        XCTAssertTrue(try queue.submit(library: sharedLib, path: "plan.md", revision: sha256(planV1)))
        XCTAssertEqual(try queue.pendingRequests(forLibraryID: sharedLib.id).count, 1)

        // Phase 1: Failed removal (locked MCP/ + AppSupport/) -> aborts cleanly, keeps grant & pending request intact.
        let mcpDir = serverView.accessFileURL.deletingLastPathComponent()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupport.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: mcpDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: appSupport.path)

        store.removeLibrary(id: sharedLib.id)
        XCTAssertNotNil(store.library(for: sharedLib.id))
        XCTAssertEqual(store.mcpAccessLevel(for: sharedLib.id), .readWrite)
        XCTAssertEqual(store.statusBanner?.kind, .warning)
        XCTAssertEqual(
            try queue.pendingRequests(forLibraryID: sharedLib.id).count,
            1,
            "Failed removal must not purge durable pending MCP review requests."
        )

        // Phase 2: Restore permissions & move folder -> reconnectLibrary revokes MCP access while preserving library & applying pending review.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: appSupport.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mcpDir.path)
        try FileManager.default.moveItem(at: rootShared, to: rootSharedMoved)

        store.reconnectLibrary(id: sharedLib.id, to: rootSharedMoved)
        await store.lastMonitoringTask?.value

        XCTAssertEqual(store.mcpAccessLevel(for: sharedLib.id), .off)
        XCTAssertThrowsError(try serverView.authorize(libraryID: sharedLib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        let planID = DocumentID(libraryID: sharedLib.id, relativePath: "plan.md")
        let surfacedAfterReconnect = await waitUntil {
            store.reviewInboxEntries.contains { $0.documentID == planID }
        }
        XCTAssertTrue(surfacedAfterReconnect, "Pending MCP review request must surface after reconnect.")

        // Phase 3: Re-grant Read & Write, stage a new pending v2 request, and remove cleanly.
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: sharedLib.id))
        _ = try writeUTF8(planV2, to: "plan.md", in: rootSharedMoved)
        let beforeMoved = try directorySnapshot(at: rootSharedMoved)
        store.offlineLibraryIDs.insert(sharedLib.id)
        let reconnectedRecord = try XCTUnwrap(store.library(for: sharedLib.id))
        XCTAssertTrue(try queue.submit(library: reconnectedRecord, path: "plan.md", revision: sha256(planV2)))

        store.removeLibrary(id: sharedLib.id)
        XCTAssertNil(store.library(for: sharedLib.id))
        XCTAssertFalse(store.reviewInboxEntries.contains { $0.documentID.libraryID == sharedLib.id })
        XCTAssertThrowsError(try serverView.authorize(libraryID: sharedLib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }
        await store.flushPendingLibraryRemovalCleanup()
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: sharedLib.id).isEmpty)
        let removedReviewState = await reviewStore.libraryState(for: sharedLib.id)
        XCTAssertNil(removedReviewState)

        // Phase 4: Simulate termination beating async cleanup by re-seeding orphaned review & queue entries
        //          while state.json only registers survivorLib, then relaunch and verify pruning & isolation.
        let snapMoved = try await scanSnapshot(for: reconnectedRecord)
        _ = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snapMoved, reconciliation: nil, activeExclusions: [])
        )
        _ = try await reviewStore.applyReviewRequest(documentID: planID, expectedRevision: sha256(planV2))
        XCTAssertTrue(try queue.submit(library: reconnectedRecord, path: "plan.md", revision: sha256(planV2)))

        let (relaunched, _, relaunchedReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { relaunched.shutdownMonitoring() }
        relaunched.restoreOnLaunch()
        await relaunched.restoreOnLaunchTask?.value

        XCTAssertEqual(relaunched.libraries.map(\.id), [survivorLib.id])
        let orphanedReview = await relaunchedReviewStore.libraryState(for: sharedLib.id)
        XCTAssertNil(orphanedReview)
        XCTAssertTrue(try queue.pendingRequests(forLibraryID: sharedLib.id).isEmpty)
        XCTAssertTrue(relaunched.reviewInboxEntries.isEmpty)
        XCTAssertEqual(relaunched.reviewInboxCounts.needsReview, 0)
        XCTAssertThrowsError(try serverView.authorize(libraryID: sharedLib.id, write: false)) {
            XCTAssertEqual($0 as? MCPAccessError, .accessDenied)
        }

        // User library folders stayed strictly untouched throughout.
        XCTAssertEqual(try directorySnapshot(at: rootSharedMoved), beforeMoved)
        XCTAssertEqual(try directorySnapshot(at: rootSurvivor), beforeSurvivor)
    }

    func testUndiscoverableMatchingFileBoundsCatchUpRescansPerRequestID() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPBoundedCatchUpRescan")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Existing\n", to: "existing.md", in: libRoot)
        let packageDocText = "# Inside Package\n\nRejected by MCP package descendant policy.\n"
        _ = try writeUTF8(packageDocText, to: "Bundle.rtfd/notes.md", in: libRoot)
        let undiscoverableText = "# Undiscoverable By Controlled Scanner\n\nValid non-package file.\n"
        _ = try writeUTF8(undiscoverableText, to: "undiscoverable.md", in: libRoot)

        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
        let scanCounter = AtomicScanCounter()
        let scanner = LibrarySnapshotScanner(
            beforeOpenRootForTesting: {
                scanCounter.increment()
            },
            filterDiscoveredItemsForTesting: { items in
                items.filter { $0.relativePath != "undiscoverable.md" }
            }
        )
        // Discover fresh.md through the queue's catch-up scan alone.
        let monitor = LibraryChangeMonitor(scanner: scanner, deliverLiveEvents: false)

        let persistence = PersistenceStore(fileURL: appSupport.appendingPathComponent("state.json"))
        try persistence.save(AppStateSnapshot(libraries: [library]))
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let store = AppStore(
            persistence: persistence,
            changeMonitor: monitor,
            reviewInboxStore: reviewStore,
            autoLaunchRestore: false
        )
        defer { store.shutdownMonitoring() }

        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value
        let baselined = await waitUntil { store.reviewBaselineEstablished }
        XCTAssertTrue(baselined)

        let scansAfterBaseline = scanCounter.value
        let externalQueue = MCPReviewQueue(stateURL: persistence.fileURL)

        // 1. Package descendant paths are rejected by on-disk policy (`validateOnDisk` returns `.stale`)
        //    and must be discarded with ZERO catch-up rescans.
        let packageRevision = sha256(packageDocText)
        let packageRequest = MCPReviewRequest(
            libraryID: library.id,
            path: "Bundle.rtfd/notes.md",
            revision: packageRevision
        )
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(packageRequest, in: library),
            .stale(currentDiskRevision: nil),
            "Package descendant paths must remain rejected by on-disk path policy."
        )
        XCTAssertTrue(
            try externalQueue.submit(
                library: library,
                path: "Bundle.rtfd/notes.md",
                revision: packageRevision
            )
        )

        await store.drainMCPReviewQueue()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(
            scanCounter.value,
            scansAfterBaseline,
            "Rejected package descendant paths must trigger zero catch-up rescans."
        )
        XCTAssertNil(store.mcpRescanTasks[library.id])
        XCTAssertTrue(try externalQueue.pendingRequests(forLibraryID: library.id).isEmpty)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        // 2. A valid non-package file matching on disk that the controlled scanner omits from
        //    snapshots triggers at most one bounded catch-up rescan for its request ID.
        let undiscoverableRevision = sha256(undiscoverableText)
        let undiscoverableRequest = MCPReviewRequest(
            libraryID: library.id,
            path: "undiscoverable.md",
            revision: undiscoverableRevision
        )
        XCTAssertEqual(
            MCPReviewQueue.validateOnDisk(undiscoverableRequest, in: library),
            .matchesCurrentDisk
        )
        XCTAssertTrue(
            try externalQueue.submit(
                library: library,
                path: "undiscoverable.md",
                revision: undiscoverableRevision
            )
        )

        // First drain triggers at most one bounded catch-up rescan for this request ID.
        await store.drainMCPReviewQueue()
        let firstRescanCompleted = await waitUntil {
            scanCounter.value >= scansAfterBaseline + 1 && store.mcpRescanTasks[library.id] == nil
        }
        XCTAssertTrue(firstRescanCompleted)

        // Give any accidental follow-up rescan loop time to fire if unbounded.
        try? await Task.sleep(for: .milliseconds(100))
        let scansAfterFirstCatchUp = scanCounter.value
        XCTAssertEqual(
            scansAfterFirstCatchUp,
            scansAfterBaseline + 1,
            "An undiscoverable matching file must trigger at most one catch-up rescan for its request ID."
        )
        XCTAssertEqual(
            try externalQueue.pendingRequests(forLibraryID: library.id).map(\.path),
            ["undiscoverable.md"]
        )

        // Subsequent drains for the same pending request ID must trigger ZERO additional rescans.
        await store.drainMCPReviewQueue()
        await store.drainMCPReviewQueue()
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(
            scanCounter.value,
            scansAfterFirstCatchUp,
            "Repeated drains must not trigger additional rescans once the per-request bound is exhausted."
        )

        // 3. A distinct new request ID for a discoverable file in the same library still gets
        //    its catch-up rescan and applies cleanly.
        let freshText = "# Fresh Discoverable\n"
        _ = try writeUTF8(freshText, to: "fresh.md", in: libRoot)
        let freshID = DocumentID(libraryID: library.id, relativePath: "fresh.md")
        XCTAssertTrue(try externalQueue.submit(library: library, path: "fresh.md", revision: sha256(freshText)))
        await store.drainMCPReviewQueue()

        let freshApplied = await waitUntil {
            guard let state = await reviewStore.documentState(for: freshID) else { return false }
            let pendingPaths = (try? externalQueue.pendingRequests(forLibraryID: library.id).map(\.path)) ?? []
            return state.isCurrentRevisionReviewRequested
                && state.status == .unread
                && pendingPaths == ["undiscoverable.md"]
        }
        XCTAssertTrue(
            freshApplied,
            "A different request ID in the same library must still be allowed to trigger catch-up rescan."
        )
        XCTAssertGreaterThanOrEqual(scanCounter.value, scansAfterFirstCatchUp + 1)
        XCTAssertEqual(
            try externalQueue.pendingRequests(forLibraryID: library.id).map(\.path),
            ["undiscoverable.md"]
        )
    }

    // MARK: - 7. Embedded Tool Handler: Direct Wake Catch-Up, Store Lifetime, Grants & Multi-Handler

    func testMakeMCPToolHandlerDirectWakeCatchesUpAfterExternalWriteToDisk() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPHandlerDirectWakeCatchUp")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Existing\n", to: "existing.md", in: libRoot)
        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        store.restoreOnLaunch()
        await store.restoreOnLaunchTask?.value
        let baselined = await waitUntil { store.reviewBaselineEstablished }
        XCTAssertTrue(baselined)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

        let handler = store.makeMCPToolHandler()

        // Write an external HTML report directly to disk and immediately request review through
        // the embedded tool handler without manually draining the queue.
        let externalHTML = "<!doctype html><html><body><h1>External Benchmark</h1></body></html>"
        _ = try writeUTF8(externalHTML, to: "reports/external.html", in: libRoot)
        let externalID = DocumentID(libraryID: library.id, relativePath: "reports/external.html")

        let response = try await handler.requestReview(
            MCPRequestReviewRequest(
                libraryID: library.id,
                path: "reports/external.html",
                expectedRevision: sha256(externalHTML)
            )
        )
        XCTAssertTrue(response.created)

        let surfaced = await waitUntil {
            guard let state = await reviewStore.documentState(for: externalID) else { return false }
            return state.isCurrentRevisionReviewRequested
                && state.status == .unread
                && store.reviewInboxEntries.contains { $0.documentID == externalID }
        }
        XCTAssertTrue(
            surfaced,
            "Direct wake from makeMCPToolHandler() must trigger catch-up rescan and surface external writes."
        )
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)
    }

    func testMakeMCPToolHandlerDoesNotRetainAppStoreAndPersistsAcrossRestart() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPHandlerStoreLifetime")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let planText = "# Crash Recovery Plan\n\nSubmitted while store is tearing down.\n"
        _ = try writeUTF8(planText, to: "plan.md", in: libRoot)
        let planRev = sha256(planText)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        weak var weakStore: AppStore?
        let survivingHandler: MCPLiveToolHandler

        do {
            let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
            weakStore = store
            XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
            store.startMCPReviewQueueMonitoring()
            survivingHandler = store.makeMCPToolHandler()
            store.shutdownMonitoring()
        }

        let released = await waitUntil(timeoutSeconds: 2.0) {
            weakStore == nil
        }
        XCTAssertTrue(released, "MCPLiveToolHandler from makeMCPToolHandler() must not retain AppStore.")

        // Calling the handler after AppStore deallocates still verifies grants and persists durably.
        let response = try await survivingHandler.requestReview(
            MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: planRev)
        )
        XCTAssertTrue(response.created)

        // Relaunching AppStore drains the durable pending request into the Review Inbox.
        let (restartedStore, _, restartedReviewStore) = try makeStore(appSupportDir: appSupport)
        defer { restartedStore.shutdownMonitoring() }
        restartedStore.restoreOnLaunch()
        await restartedStore.restoreOnLaunchTask?.value

        let drained = await waitUntil {
            guard let state = await restartedReviewStore.documentState(for: planID) else { return false }
            return state.isCurrentRevisionReviewRequested
                && state.status == .unread
                && restartedStore.reviewInboxEntries.contains { $0.documentID == planID }
        }
        XCTAssertTrue(drained, "Durable pending request submitted after store teardown must drain on relaunch.")
        XCTAssertTrue(try restartedStore.mcpReviewQueue.pendingRequests().isEmpty)
    }

    func testMakeMCPToolHandlerEnforcesGrantsRevisionsAndStaleGrants() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPHandlerGrantsAndStale")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let libMoved = workspace.appendingPathComponent("LibMoved", isDirectory: true)
        let libReplacement = workspace.appendingPathComponent("LibReplacement", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: libReplacement, withIntermediateDirectories: true)

        let planV1 = "# Plan\n\n## Rollout\n\nInitial steps.\n"
        _ = try writeUTF8(planV1, to: "plan.md", in: libRoot)
        _ = try writeUTF8("# Draft\n", to: "drafts/wip.md", in: libRoot)
        _ = try writeUTF8(planV1, to: "plan.md", in: libReplacement)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)

        // Create handler ONCE before any grant mutations to verify every call re-checks live grants.
        let handler = store.makeMCPToolHandler()

        // 1. Default private (`.off`) library is hidden and denied.
        let initialLibs = try await handler.listLibraries(MCPListLibrariesRequest())
        XCTAssertTrue(initialLibs.libraries.isEmpty)
        do {
            _ = try await handler.readDocument(MCPReadDocumentRequest(libraryID: library.id, path: "plan.md"))
            XCTFail("Private library read must fail closed.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
        }

        // 2. Grant `.readOnly` -> reads succeed, writes & requestReview fail with `.writeAccessRequired`.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: library.id))
        let readResult = try await handler.readDocument(MCPReadDocumentRequest(libraryID: library.id, path: "plan.md"))
        XCTAssertEqual(readResult.revision, sha256(planV1))

        do {
            _ = try await handler.requestReview(
                MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: readResult.revision)
            )
            XCTFail("Read-only grant must reject requestReview.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .writeAccessRequired)
        }
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)

        // 3. Upgrade to `.readWrite` -> stale expectedRevision returns `.conflict` with currentRevision
        //    without enqueueing; matching revision succeeds.
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
        let staleRevision = sha256("# Outdated\n")
        do {
            _ = try await handler.requestReview(
                MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: staleRevision)
            )
            XCTFail("Stale expectedRevision must return conflict.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .conflict)
            XCTAssertEqual(error.currentRevision, readResult.revision)
        }
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)

        // 4. Updating exclusions immediately blocks newly excluded paths on the existing handler.
        store.updateLibraryExclusions(id: library.id, exclusions: library.exclusions + ["drafts"])
        do {
            _ = try await handler.readDocument(MCPReadDocumentRequest(libraryID: library.id, path: "drafts/wip.md"))
            XCTFail("Newly excluded path must be blocked immediately.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .invalidPath)
        }

        // 5. Downgrading `.readWrite` -> `.readOnly` immediately blocks writes & review requests.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: library.id))
        do {
            _ = try await handler.requestReview(
                MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: readResult.revision)
            )
            XCTFail("Downgraded grant must reject requestReview immediately.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .writeAccessRequired)
        }

        // 6. Re-grant `.readWrite`, then swap the directory root on disk -> stale inode grant fails closed.
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
        try FileManager.default.moveItem(at: libRoot, to: libMoved)
        try FileManager.default.moveItem(at: libReplacement, to: libRoot)
        do {
            _ = try await handler.readDocument(MCPReadDocumentRequest(libraryID: library.id, path: "plan.md"))
            XCTFail("Swapped directory root must invalidate stale grant.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
        }
        let libsAfterSwap = try await handler.listLibraries(MCPListLibrariesRequest())
        XCTAssertTrue(libsAfterSwap.libraries.isEmpty)

        // 7. Reconnecting to the moved folder revokes the old grant; re-granting restores access,
        //    and revoking/removing immediately denies access again.
        store.reconnectLibrary(id: library.id, to: libMoved)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.mcpAccessLevel(for: library.id), .off)
        do {
            _ = try await handler.readDocument(MCPReadDocumentRequest(libraryID: library.id, path: "plan.md"))
            XCTFail("Reconnect must revoke prior grant until user explicitly re-shares.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
        }

        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))
        let postReconnectRead = try await handler.readDocument(
            MCPReadDocumentRequest(libraryID: library.id, path: "plan.md")
        )
        XCTAssertEqual(postReconnectRead.revision, sha256(planV1))

        store.removeLibrary(id: library.id)
        await store.flushPendingLibraryRemovalCleanup()
        do {
            _ = try await handler.readDocument(MCPReadDocumentRequest(libraryID: library.id, path: "plan.md"))
            XCTFail("Removed library must fail closed on existing handler.")
        } catch let error as MCPToolExecutionError {
            XCTAssertEqual(error.code, .accessDenied)
        }
    }

    func testMultiWindowSharedAppStoreAndMultipleHandlersWakeIdempotently() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMultiHandlerWake")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let docAText = "# Doc A\n"
        let docBText = "# Doc B\n"
        let docCText = "# Doc C\n"
        _ = try writeUTF8(docAText, to: "a.md", in: libRoot)
        _ = try writeUTF8(docBText, to: "b.md", in: libRoot)
        _ = try writeUTF8(docCText, to: "c.md", in: libRoot)

        let library = LibraryRecord(displayName: "Shared", rootPath: libRoot.path)
        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

        // Repeated startMCPReviewQueueMonitoring() calls (e.g. multiple windows appearing) stay idempotent
        // and register a single wake stream on the shared queue.
        store.startMCPReviewQueueMonitoring()
        store.startMCPReviewQueueMonitoring()
        XCTAssertEqual(store.mcpReviewQueue.wakeSubscriberCountForTesting, 1)

        // Multiple handlers created from the same AppStore submit concurrently (including duplicates).
        let handler1 = store.makeMCPToolHandler()
        let handler2 = store.makeMCPToolHandler()
        let revA = sha256(docAText)
        let revB = sha256(docBText)
        let revC = sha256(docCText)

        let results = try await withThrowingTaskGroup(of: MCPRequestReviewResponse.self) { group in
            group.addTask {
                try await handler1.requestReview(
                    MCPRequestReviewRequest(libraryID: library.id, path: "a.md", expectedRevision: revA)
                )
            }
            group.addTask {
                try await handler2.requestReview(
                    MCPRequestReviewRequest(libraryID: library.id, path: "a.md", expectedRevision: revA)
                )
            }
            group.addTask {
                try await handler2.requestReview(
                    MCPRequestReviewRequest(libraryID: library.id, path: "b.md", expectedRevision: revB)
                )
            }
            var collected: [MCPRequestReviewResponse] = []
            for try await item in group {
                collected.append(item)
            }
            return collected
        }

        XCTAssertEqual(results.filter { $0.path == "a.md" && $0.created }.count, 1)
        XCTAssertEqual(results.filter { $0.path == "b.md" && $0.created }.count, 1)

        let surfacedAB = await waitUntil {
            let paths = Set(store.reviewInboxEntries.map(\.documentID.relativePath))
            return paths == ["a.md", "b.md"]
        }
        XCTAssertTrue(surfacedAB, "Concurrent submissions from multiple handlers must wake and surface all items.")
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)

        // Stopping monitoring cleans up the wake stream; submitting while stopped persists durably,
        // and restarting monitoring immediately drains the queued item.
        store.stopMCPReviewQueueMonitoring()
        let unsubscribed = await waitUntil {
            store.mcpReviewQueue.wakeSubscriberCountForTesting == 0
        }
        XCTAssertTrue(unsubscribed, "stopMCPReviewQueueMonitoring must clean up wakeStream via onTermination.")

        let resC = try await handler1.requestReview(
            MCPRequestReviewRequest(libraryID: library.id, path: "c.md", expectedRevision: revC)
        )
        XCTAssertTrue(resC.created)
        XCTAssertEqual(try store.mcpReviewQueue.pendingRequests(forLibraryID: library.id).map(\.path), ["c.md"])

        store.startMCPReviewQueueMonitoring()
        XCTAssertEqual(store.mcpReviewQueue.wakeSubscriberCountForTesting, 1)
        let surfacedC = await waitUntil {
            Set(store.reviewInboxEntries.map(\.documentID.relativePath)) == ["a.md", "b.md", "c.md"]
        }
        XCTAssertTrue(surfacedC, "Restarting monitoring must drain durable requests submitted while stopped.")
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)
    }

    // MARK: - 8. Metadata & Automatic Submission Pass-Through, Same-Revision Enrichment & Modified Clearing

    func testDrainPassesMetadataAndAutomaticFlagNotifiesUIOnEnrichmentAndClearsModifiedWithoutReviewingNewBytes() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPMetadataEnrichmentDrain")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let planV1 = "# Migration Plan\n\nInitial agent draft.\n"
        _ = try writeUTF8(planV1, to: "plan.md", in: libRoot)
        let planV1Rev = sha256(planV1)

        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let (store, persistence, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        let queue = MCPReviewQueue(stateURL: persistence.fileURL)
        let session = ReviewSessionReference(
            provider: "codex",
            id: "11111111-2222-3333-4444-555555555555"
        )
        let autoMeta = ReviewSubmissionMetadata(agent: "Codex", session: session)

        // 1. Automatic submission on MCP write drains with `isAutomatic: true` and `metadata`.
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "plan.md",
                revision: planV1Rev,
                requestedAt: Date(timeIntervalSince1970: 1_760_010_000),
                metadata: autoMeta,
                isAutomatic: true
            )
        )
        await store.drainMCPReviewQueue()

        let rawAutoState = await reviewStore.documentState(for: planID)
        let autoState = try XCTUnwrap(rawAutoState)
        XCTAssertTrue(autoState.isAutomaticSubmission)
        XCTAssertFalse(autoState.isCurrentRevisionReviewRequested)
        XCTAssertEqual(autoState.submissionMetadata, autoMeta)

        let autoRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertTrue(autoRow.isAutomaticSubmission)
        XCTAssertFalse(autoRow.isReviewRequested)
        XCTAssertEqual(autoRow.agentName, "Codex")
        XCTAssertNotNil(autoRow.conversationAction)

        // 2. Same-revision explicit `request_review` enriches title/message and notifies UI!
        let explicitMeta = ReviewSubmissionMetadata(
            title: "Migration Plan",
            message: "Please verify rollback steps."
        )
        XCTAssertTrue(
            try queue.submit(
                library: library,
                path: "plan.md",
                revision: planV1Rev,
                requestedAt: Date(timeIntervalSince1970: 1_760_010_010),
                metadata: explicitMeta,
                isAutomatic: false
            )
        )
        await store.drainMCPReviewQueue()

        let rawEnrichedState = await reviewStore.documentState(for: planID)
        let enrichedState = try XCTUnwrap(rawEnrichedState)
        XCTAssertFalse(enrichedState.isAutomaticSubmission)
        XCTAssertTrue(enrichedState.isCurrentRevisionReviewRequested)
        XCTAssertEqual(enrichedState.submissionMetadata?.title, "Migration Plan")
        XCTAssertEqual(enrichedState.submissionMetadata?.message, "Please verify rollback steps.")
        XCTAssertEqual(enrichedState.submissionMetadata?.agent, "Codex")
        XCTAssertEqual(enrichedState.submissionMetadata?.session, session)

        XCTAssertEqual(store.reviewInboxEntries.filter { $0.documentID == planID }.count, 1)
        let enrichedRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertFalse(enrichedRow.isAutomaticSubmission)
        XCTAssertTrue(enrichedRow.isReviewRequested)
        XCTAssertEqual(enrichedRow.submittedTitle, "Migration Plan")
        XCTAssertEqual(enrichedRow.submissionMessage, "Please verify rollback steps.")
        XCTAssertEqual(enrichedRow.agentName, "Codex")
        XCTAssertNotNil(enrichedRow.conversationAction)

        // 3. Non-agent edit on disk marks the pending submission modified without losing metadata,
        //    and clearing it via AppStore moves it out of Needs Review without marking v2 reviewed.
        let planV2 = "# Migration Plan\n\nHuman local edit after agent submission.\n"
        _ = try writeUTF8(planV2, to: "plan.md", in: libRoot)
        let snapV2 = try await scanSnapshot(for: library)
        let recV12 = LibraryReconciler.reconcile(previous: baselineSnap, current: snapV2)
        await store.applySuccessfulSnapshot(snapV2, reconciliation: recV12, isInitialBaseline: false)

        let modifiedRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertTrue(modifiedRow.isModifiedSinceSubmission)
        XCTAssertTrue(modifiedRow.needsReview)
        XCTAssertEqual(modifiedRow.submittedTitle, "Migration Plan")
        XCTAssertEqual(modifiedRow.agentName, "Codex")

        store.markInboxEntryReviewed(modifiedRow)
        let clearedInUI = await waitUntil {
            guard let row = store.reviewInboxEntries.first(where: { $0.documentID == planID }) else { return false }
            return !row.needsReview && row.isReviewed
        }
        XCTAssertTrue(clearedInUI, "Clearing modified-since-submission row must move it to Reviewed in UI.")

        let rawClearedState = await reviewStore.documentState(for: planID)
        let clearedState = try XCTUnwrap(rawClearedState)
        XCTAssertEqual(clearedState.status, .reviewed)
        XCTAssertFalse(clearedState.isPendingInInbox)
        XCTAssertTrue(clearedState.isModifiedSinceSubmission)
        XCTAssertFalse(clearedState.isCurrentRevisionReviewed)
        XCTAssertEqual(clearedState.lastReviewedRevision, planV1Rev)
    }

    func testReviewingAnUnopenedSubmissionKeepsUndoInTheInbox() async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Project", isDirectory: true)
        let text = "# Migration Plan\n"
        try writeUTF8(text, to: "plan.md", in: root)
        let library = LibraryRecord(displayName: "Project", rootPath: root.path)
        let plan = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let (store, _, reviewStore) = try makeStore(
            appSupportDir: workspace.appendingPathComponent("Support"),
            libraries: [library]
        )
        defer { store.shutdownMonitoring() }
        let snapshot = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snapshot, reconciliation: nil, isInitialBaseline: true)
        _ = try await reviewStore.applyReviewRequest(documentID: plan, expectedRevision: sha256(text))
        await store.refreshReviewInboxFromStore()
        store.middlePane = .reviewInbox
        let row = try XCTUnwrap(store.visibleInbox.first)
        XCTAssertTrue(row.isUnreadPendingReview)

        store.markInboxEntryReviewed(row)
        let hasUndo = await waitUntil { store.inboxReviewReceipt != nil }
        XCTAssertTrue(hasUndo)
        let receipt = try XCTUnwrap(store.inboxReviewReceipt)
        XCTAssertEqual(receipt.id, row.id)
        XCTAssertEqual(store.inboxDecisionAnnouncement(for: receipt), "plan.md reviewed in Inbox. Undo is available.")
        XCTAssertNil(store.inboxDecisionAnnouncement(for: row))
        XCTAssertTrue(store.visibleInbox.isEmpty)
        XCTAssertNil(store.readerReviewReceipt)
        XCTAssertNil(store.currentDocumentID)

        store.reviewInboxScope = .library(UUID())
        XCTAssertNil(store.inboxReviewReceipt)
        XCTAssertEqual(store.inboxDecisionAnnouncement(for: receipt), "plan.md reviewed in Inbox.")
        store.reviewInboxScope = .library(library.id)
        XCTAssertEqual(store.inboxReviewReceipt?.id, row.id)
        store.reopenInboxEntryReview(receipt)
        let restored = await waitUntil { store.inboxReviewReceipt == nil && store.visibleInbox.first?.id == row.id }
        XCTAssertTrue(restored)
        XCTAssertEqual(store.inboxDecisionAnnouncement(for: row), "plan.md returned to Needs Review.")
        XCTAssertNil(store.inboxDecisionAnnouncement(for: receipt))
        XCTAssertTrue(try XCTUnwrap(store.visibleInbox.first).isUnreadPendingReview)
        XCTAssertNil(store.currentDocumentID)

        store.openDocument(plan, keepMiddlePane: true)
        await flushDocumentWork(store)
        store.markCurrentDocumentReviewed()
        let hasReaderUndo = await waitUntil { store.readerReviewReceipt?.id == row.id }
        XCTAssertTrue(hasReaderUndo)
        XCTAssertNil(store.inboxReviewReceipt)
        let readerReceipt = try XCTUnwrap(store.readerReviewReceipt)
        XCTAssertTrue(readerReceipt.isRead)
        XCTAssertEqual(store.inboxDecisionAnnouncement(for: readerReceipt), "plan.md reviewed in Inbox. Undo is available.")

        try writeUTF8("# Revised Plan\n", to: "plan.md", in: root)
        let revision = try await scanSnapshot(for: library)
        let reconciliation = LibraryReconciler.reconcile(previous: snapshot, current: revision)
        await store.applySuccessfulSnapshot(revision, reconciliation: reconciliation, isInitialBaseline: false)
        XCTAssertNil(store.readerReviewReceipt)
        XCTAssertNil(store.inboxReviewReceipt)
        XCTAssertNil(store.inboxDecisionAnnouncement(for: readerReceipt))
    }

    // MARK: - 9. Same-Bytes Reversion & Delete/Recreate Explicit Re-Request Regressions

    func testReviewedDirectDiskRequestRevertedToSameBytesAllowsExplicitReRequestAtNewGeneration() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPRevertSameBytesReRequest")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let contentA = "# Rollout Plan\n\nRevision A bytes.\n"
        let contentB = "# Rollout Plan\n\nIntermediate disk edit B.\n"
        let revA = sha256(contentA)
        let revB = sha256(contentB)

        _ = try writeUTF8(contentA, to: "plan.md", in: libRoot)
        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snapA0 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snapA0, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

        let handler = store.makeMCPToolHandler()

        // 1. Explicit direct-disk request_review at A (gen 0) with no metadata.
        let firstResponse = try await handler.requestReview(
            MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: revA, meta: nil)
        )
        XCTAssertTrue(firstResponse.created)
        XCTAssertEqual(firstResponse.revision, revA)
        await store.drainMCPReviewQueue()

        let rawInitialState = await reviewStore.documentState(for: planID)
        let initialState = try XCTUnwrap(rawInitialState)
        XCTAssertEqual(initialState.currentRevision, revA)
        XCTAssertEqual(initialState.revisionGeneration, 0)
        XCTAssertEqual(initialState.status, .unread)
        XCTAssertTrue(initialState.isCurrentRevisionReviewRequested)

        // 2. Reviewer marks gen 0 reviewed via AppStore.
        let initialRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        store.markInboxEntryReviewed(initialRow)
        let markedReviewed = await waitUntil {
            guard let row = store.reviewInboxEntries.first(where: { $0.documentID == planID }) else { return false }
            return !row.needsReview && row.isReviewed
        }
        XCTAssertTrue(markedReviewed)
        let rawReviewedState = await reviewStore.documentState(for: planID)
        let reviewedState = try XCTUnwrap(rawReviewedState)
        XCTAssertEqual(reviewedState.status, .reviewed)
        XCTAssertTrue(reviewedState.isCurrentRevisionReviewed)
        XCTAssertEqual(reviewedState.lastReviewedRevision, revA)

        // 3. Disk edit to B -> reconcile advances to gen 1 without reopening the reviewed submission.
        _ = try writeUTF8(contentB, to: "plan.md", in: libRoot)
        let snapB1 = try await scanSnapshot(for: library)
        let recAB = LibraryReconciler.reconcile(previous: snapA0, current: snapB1)
        await store.applySuccessfulSnapshot(snapB1, reconciliation: recAB, isInitialBaseline: false)

        let rawStateB = await reviewStore.documentState(for: planID)
        let stateB = try XCTUnwrap(rawStateB)
        XCTAssertEqual(stateB.currentRevision, revB)
        XCTAssertEqual(stateB.revisionGeneration, 1)
        XCTAssertEqual(stateB.status, .reviewed)
        XCTAssertFalse(stateB.isCurrentRevisionReviewed)
        XCTAssertTrue(stateB.isModifiedSinceSubmission)

        // 4. Disk reversion back to A -> reconcile advances to gen 2 with identical bytes A.
        _ = try writeUTF8(contentA, to: "plan.md", in: libRoot)
        let snapA2 = try await scanSnapshot(for: library)
        let recBA = LibraryReconciler.reconcile(previous: snapB1, current: snapA2)
        await store.applySuccessfulSnapshot(snapA2, reconciliation: recBA, isInitialBaseline: false)

        let rawStateA2BeforeRequest = await reviewStore.documentState(for: planID)
        let stateA2BeforeRequest = try XCTUnwrap(rawStateA2BeforeRequest)
        XCTAssertEqual(stateA2BeforeRequest.currentRevision, revA)
        XCTAssertEqual(stateA2BeforeRequest.revisionGeneration, 2)
        XCTAssertEqual(stateA2BeforeRequest.status, .reviewed)
        XCTAssertFalse(stateA2BeforeRequest.isCurrentRevisionReviewed)
        XCTAssertTrue(stateA2BeforeRequest.isModifiedSinceSubmission)

        // 5. Explicit request_review of A again with no metadata must enqueue and surface gen 2 in Inbox.
        let secondResponse = try await handler.requestReview(
            MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: revA, meta: nil)
        )
        XCTAssertTrue(secondResponse.created)
        XCTAssertEqual(secondResponse.revision, revA)
        await store.drainMCPReviewQueue()

        let rawStateA2AfterRequest = await reviewStore.documentState(for: planID)
        let stateA2AfterRequest = try XCTUnwrap(rawStateA2AfterRequest)
        XCTAssertEqual(stateA2AfterRequest.currentRevision, revA)
        XCTAssertEqual(stateA2AfterRequest.revisionGeneration, 2)
        XCTAssertEqual(stateA2AfterRequest.status, .unread)
        XCTAssertTrue(stateA2AfterRequest.isPendingInInbox)
        XCTAssertTrue(stateA2AfterRequest.isCurrentRevisionReviewRequested)
        XCTAssertFalse(stateA2AfterRequest.isCurrentRevisionReviewed)
        XCTAssertFalse(stateA2AfterRequest.isModifiedSinceSubmission)
        XCTAssertNil(stateA2AfterRequest.submissionMetadata)
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)

        XCTAssertEqual(store.reviewInboxEntries.filter { $0.documentID == planID }.count, 1)
        let resurfacedRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertTrue(resurfacedRow.needsReview)
        XCTAssertTrue(resurfacedRow.isUnread)
        XCTAssertTrue(resurfacedRow.isReviewRequested)
        XCTAssertFalse(resurfacedRow.isModifiedSinceSubmission)
    }

    func testReviewedDirectDiskRequestDeletedAndRecreatedWithSameBytesAllowsExplicitReRequestAtNewGeneration() async throws {
        let workspace = try makeTempDirectory(prefix: "MCPDeleteRecreateSameBytesReRequest")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let contentA = "# Rollout Plan\n\nSame bytes across delete and recreate.\n"
        let revA = sha256(contentA)

        let planURL = try writeUTF8(contentA, to: "plan.md", in: libRoot)
        let library = LibraryRecord(displayName: "Project", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snapA0 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snapA0, reconciliation: nil, isInitialBaseline: true)
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: library.id))

        let handler = store.makeMCPToolHandler()

        // 1. Explicit direct-disk request_review at A (gen 0) with no metadata, then mark reviewed.
        let firstResponse = try await handler.requestReview(
            MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: revA, meta: nil)
        )
        XCTAssertTrue(firstResponse.created)
        await store.drainMCPReviewQueue()

        let initialRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        store.markInboxEntryReviewed(initialRow)
        let markedReviewed = await waitUntil {
            guard let row = store.reviewInboxEntries.first(where: { $0.documentID == planID }) else { return false }
            return !row.needsReview && row.isReviewed
        }
        XCTAssertTrue(markedReviewed)

        // 2. Delete file from disk -> reconcile marks deleted and clears prior submission.
        try FileManager.default.removeItem(at: planURL)
        let snapDeleted = try await scanSnapshot(for: library)
        let recDeleted = LibraryReconciler.reconcile(previous: snapA0, current: snapDeleted)
        await store.applySuccessfulSnapshot(snapDeleted, reconciliation: recDeleted, isInitialBaseline: false)

        let rawDeletedState = await reviewStore.documentState(for: planID)
        let deletedState = try XCTUnwrap(rawDeletedState)
        XCTAssertEqual(deletedState.presence, .deleted)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        // 3. Recreate same path with exact same bytes A -> reconcile advances to gen 1 (.baseline).
        _ = try writeUTF8(contentA, to: "plan.md", in: libRoot)
        let snapRecreated = try await scanSnapshot(for: library)
        let recRecreated = LibraryReconciler.reconcile(previous: snapDeleted, current: snapRecreated)
        await store.applySuccessfulSnapshot(snapRecreated, reconciliation: recRecreated, isInitialBaseline: false)

        let rawRecreatedState = await reviewStore.documentState(for: planID)
        let recreatedState = try XCTUnwrap(rawRecreatedState)
        XCTAssertEqual(recreatedState.presence, .present)
        XCTAssertEqual(recreatedState.currentRevision, revA)
        XCTAssertEqual(recreatedState.revisionGeneration, 1)
        XCTAssertEqual(recreatedState.status, .baseline)
        XCTAssertFalse(recreatedState.isCurrentRevisionReviewed)
        XCTAssertTrue(store.reviewInboxEntries.isEmpty)

        // 4. Explicit request_review of A again with no metadata must enqueue and surface gen 1 in Inbox.
        let secondResponse = try await handler.requestReview(
            MCPRequestReviewRequest(libraryID: library.id, path: "plan.md", expectedRevision: revA, meta: nil)
        )
        XCTAssertTrue(secondResponse.created)
        XCTAssertEqual(secondResponse.revision, revA)
        await store.drainMCPReviewQueue()

        let rawResurfacedState = await reviewStore.documentState(for: planID)
        let resurfacedState = try XCTUnwrap(rawResurfacedState)
        XCTAssertEqual(resurfacedState.currentRevision, revA)
        XCTAssertEqual(resurfacedState.revisionGeneration, 1)
        XCTAssertEqual(resurfacedState.status, .unread)
        XCTAssertTrue(resurfacedState.isPendingInInbox)
        XCTAssertTrue(resurfacedState.isCurrentRevisionReviewRequested)
        XCTAssertFalse(resurfacedState.isCurrentRevisionReviewed)
        XCTAssertFalse(resurfacedState.isModifiedSinceSubmission)
        XCTAssertNil(resurfacedState.submissionMetadata)
        XCTAssertTrue(try store.mcpReviewQueue.pendingRequests().isEmpty)

        XCTAssertEqual(store.reviewInboxEntries.filter { $0.documentID == planID }.count, 1)
        let resurfacedRow = try XCTUnwrap(store.reviewInboxEntries.first { $0.documentID == planID })
        XCTAssertTrue(resurfacedRow.needsReview)
        XCTAssertTrue(resurfacedRow.isUnread)
        XCTAssertTrue(resurfacedRow.isReviewRequested)
        XCTAssertFalse(resurfacedRow.isModifiedSinceSubmission)
    }
}

private final class AtomicScanCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

// MARK: - Deterministic Scan Barrier

private final class ReviewScanBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    private var hasEntered = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private let release = DispatchSemaphore(value: 0)

    func arm() {
        lock.lock()
        armed = true
        hasEntered = false
        lock.unlock()
    }

    func onBeforeOpenRoot() {
        let shouldPause: Bool
        let waitersToResume: [CheckedContinuation<Void, Never>]
        lock.lock()
        shouldPause = armed && !hasEntered
        if shouldPause {
            hasEntered = true
            waitersToResume = enteredWaiters
            enteredWaiters.removeAll()
        } else {
            waitersToResume = []
        }
        lock.unlock()

        for waiter in waitersToResume {
            waiter.resume()
        }
        if shouldPause {
            release.wait()
        }
    }

    func waitUntilEntered() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if hasEntered {
                lock.unlock()
                continuation.resume()
                return
            }
            enteredWaiters.append(continuation)
            lock.unlock()
        }
    }

    func releasePausedScan() {
        release.signal()
    }
}
