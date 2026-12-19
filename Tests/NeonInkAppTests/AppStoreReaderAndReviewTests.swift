import AppKit
import Foundation
import MarkdownKit
@testable import NeonInk
import NeonInkCore
import WebKit
import XCTest

@MainActor
final class AppStoreReaderAndReviewTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkAppStoreTests") throws -> URL {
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

    @discardableResult
    private func writeTinyPNG(to relativePath: String, in root: URL) throws -> URL {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: 1,
            pixelsHigh: 1,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ), let data = rep.representation(using: .png, properties: [:]) else {
            throw XCTSkip("Could not create synthetic 1x1 PNG.")
        }
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    private func makeStore(
        appSupportDir: URL,
        libraries: [LibraryRecord] = [],
        currentDocument: DocumentID? = nil,
        baselines: [UUID: LibraryBaseline] = [:]
    ) throws -> (store: AppStore, persistence: PersistenceStore, reviewStore: ReviewInboxStore) {
        let persistence = PersistenceStore(fileURL: appSupportDir.appendingPathComponent("state.json"))
        if !libraries.isEmpty || currentDocument != nil || !baselines.isEmpty {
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
            autoLaunchRestore: false
        )
        return (store, persistence, reviewStore)
    }

    private func flushDocumentWork(_ store: AppStore) async {
        // Loop because loadTask schedules renderTask and renderTask schedules markReadTask.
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

    private func scanSnapshot(for library: LibraryRecord) async throws -> LibrarySnapshot {
        let scanner = LibrarySnapshotScanner()
        return try await scanner.scanSnapshot(for: library).get()
    }

    private func extractImageSources(from document: DocumentNode) -> [String?] {
        var sources: [String?] = []
        func walk(_ node: MarkdownNode) {
            if let img = node as? ImageNode {
                sources.append(img.source)
            }
            for child in node.children {
                walk(child)
            }
        }
        walk(document)
        return sources
    }

    // MARK: - B2 (P0): Exact Revision Read Replay

    func testB2OpenModifiedDocumentBeforeReconciliationReplaysExactRevisionReadAndRetainsDiffSource() async throws {
        let workspace = try makeTempDirectory(prefix: "B2ModifiedBeforeReconcile")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let textV1 = "# Migration Plan\n\nVersion one rollout steps.\n"
        let textV2 = "# Migration Plan\n\nVersion two rollout steps with rollback checklist.\n"
        let textV3 = "# Migration Plan\n\nVersion three rollout steps with telemetry verification.\n"

        _ = try writeUTF8(textV1, to: "plan.md", in: libRoot)
        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // 1. Establish baseline at R1 and read R1.
        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)

        let stateR1 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR1?.status, .baseline)
        XCTAssertEqual(stateR1?.isCurrentRevisionRead, true)
        let retainedR1 = await reviewStore.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedR1?.text, textV1)

        // 2. Write R2 externally and open plan.md BEFORE watcher reconciles R2!
        _ = try writeUTF8(textV2, to: "plan.md", in: libRoot)
        let expectedRev2 = DocumentRevisionHasher.sha256Hex(data: Data(textV2.utf8))

        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.loadedDocument?.contentRevision, expectedRev2)
        XCTAssertEqual(store.currentDocumentRevision, expectedRev2)
        XCTAssertTrue(store.hasDeferredReadReceipt, "Rejected staleRevision markRead must stash a deferred read receipt.")
        XCTAssertEqual(store.currentDocumentComparison?.priorText, textV1)
        XCTAssertEqual(store.currentDocumentComparison?.currentText, textV2)

        // 3. Reconcile R2 snapshot -> deferred read receipt must replay once for exact R2.
        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec12.modified, [planID])

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)

        XCTAssertFalse(store.hasDeferredReadReceipt, "Deferred read receipt must clear after replay.")
        let stateR2 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR2?.currentRevision, expectedRev2)
        XCTAssertEqual(stateR2?.status, .readPendingReview, "Replayed read must mark R2 readPendingReview, never reviewed.")
        XCTAssertEqual(stateR2?.isCurrentRevisionRead, true)
        XCTAssertEqual(stateR2?.isCurrentRevisionReviewed, false)
        let retainedR2 = await reviewStore.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedR2?.revision, expectedRev2)
        XCTAssertEqual(retainedR2?.text, textV2)

        // 4. Next revision R3 arrives -> Compare Changes Since Last Read has R2 -> R3!
        _ = try writeUTF8(textV3, to: "plan.md", in: libRoot)
        let snap3 = try await scanSnapshot(for: library)
        let rec23 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        await store.applySuccessfulSnapshot(snap3, reconciliation: rec23, isInitialBaseline: false)
        await flushDocumentWork(store)

        let stateR3 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(stateR3?.status, .unread, "External reload of R3 must not auto-mark R3 read.")
        XCTAssertEqual(stateR3?.canDiffSinceLastRead, true)
        XCTAssertEqual(store.currentDocumentComparison?.priorText, textV2)
        XCTAssertEqual(store.currentDocumentComparison?.currentText, textV3)
    }

    func testB2OpenBaselineDocumentBeforeInitialBaselineReconciliationCapturesRetainedLastReadSource() async throws {
        let workspace = try makeTempDirectory(prefix: "B2BaselineBeforeReconcile")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let baseText = "# Existing Personal Note\n\nBaseline content before initial scan completes.\n"
        _ = try writeUTF8(baseText, to: "note.md", in: libRoot)
        let library = LibraryRecord(displayName: "Notes", rootPath: libRoot.path)
        let noteID = DocumentID(libraryID: library.id, relativePath: "note.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // Mark library as currently scanning (simulating addLibrary / launch before initial baseline arrives).
        store.scanningLibraryIDs.insert(library.id)

        store.openDocument(noteID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertTrue(store.hasDeferredReadReceipt, "Opening before initial baseline must stash deferred receipt on unknownDocument.")
        let preState = await reviewStore.documentState(for: noteID)
        XCTAssertNil(preState)

        // Initial baseline scan completes.
        let baselineSnap = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)

        XCTAssertFalse(store.hasDeferredReadReceipt)
        let postState = await reviewStore.documentState(for: noteID)
        XCTAssertEqual(postState?.status, .baseline, "Initial baseline document must stay silent (.baseline).")
        XCTAssertEqual(postState?.isCurrentRevisionRead, true)
        let retained = await reviewStore.retainedLastReadSource(for: noteID)
        XCTAssertEqual(retained?.text, baseText, "Retained last-read source must be captured after baseline reconciliation.")
    }

    func testB2DeferredReceiptClearedOnNavigationOrRevisionAdvanceAndSurvivesSingleStaleSnapshot() async throws {
        let workspace = try makeTempDirectory(prefix: "B2DeferredGuards")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let v1 = "# Plan\n\nVersion 1.\n"
        let v2 = "# Plan\n\nVersion 2.\n"
        let v3 = "# Plan\n\nVersion 3.\n"
        let other = "# Other\n\nUnrelated document.\n"
        _ = try writeUTF8(v1, to: "plan.md", in: libRoot)
        _ = try writeUTF8(other, to: "other.md", in: libRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let otherID = DocumentID(libraryID: library.id, relativePath: "other.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        // Case A: Navigate away before R2 reconciles -> deferred receipt cleared, R2 stays unread.
        _ = try writeUTF8(v2, to: "plan.md", in: libRoot)
        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt)

        store.openDocument(otherID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertFalse(store.hasDeferredReadReceipt, "Navigating away must clear deferred read receipt.")

        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)

        let planAfterNavAway = await reviewStore.documentState(for: planID)
        XCTAssertEqual(planAfterNavAway?.status, .unread, "R2 must remain unread after navigating away before reconciliation.")

        // Case B: Open plan at R3 before reconcile, disk advances to R4 -> deferred receipt cleared, R4 NOT auto-read.
        let v4 = "# Plan\n\nVersion 4.\n"
        _ = try writeUTF8(v3, to: "plan.md", in: libRoot)
        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt)

        _ = try writeUTF8(v4, to: "plan.md", in: libRoot)
        let snap4 = try await scanSnapshot(for: library)
        let rec24 = LibraryReconciler.reconcile(previous: snap2, current: snap4)
        await store.applySuccessfulSnapshot(snap4, reconciliation: rec24, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertFalse(store.hasDeferredReadReceipt)
        let planAfterAdvance = await reviewStore.documentState(for: planID)
        XCTAssertEqual(planAfterAdvance?.status, .unread, "Advancing past the opened revision must never mark the newer revision read.")
        XCTAssertEqual(store.loadedDocument?.sourceText, v4)

        // Case C: Stale in-flight snapshot (snap4) arrives before snap5 -> deferred receipt for v5 survives once and replays on snap5!
        let v5 = "# Plan\n\nVersion 5.\n"
        _ = try writeUTF8(v5, to: "plan.md", in: libRoot)
        store.openDocument(planID, userInitiated: true)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt)

        // Deliver a stale snapshot still at v4 (same revision that caused rejection)
        await store.applySuccessfulSnapshot(snap4, reconciliation: .empty(libraryID: library.id), isInitialBaseline: false)
        XCTAssertTrue(store.hasDeferredReadReceipt, "First stale snapshot matching rejectedStoreRevision must not drop deferred receipt.")

        // Deliver actual v5 snapshot -> replays exact v5 read!
        let snap5 = try await scanSnapshot(for: library)
        let rec45 = LibraryReconciler.reconcile(previous: snap4, current: snap5)
        await store.applySuccessfulSnapshot(snap5, reconciliation: rec45, isInitialBaseline: false)
        XCTAssertFalse(store.hasDeferredReadReceipt)
        let planAtV5 = await reviewStore.documentState(for: planID)
        XCTAssertEqual(planAtV5?.status, .readPendingReview)
        let retainedV5 = await reviewStore.retainedLastReadSource(for: planID)
        XCTAssertEqual(retainedV5?.text, v5)
    }

    // MARK: - B3 (P1): Cold-Start & Live Rename (Markdown + HTML + Relative Assets)

    func testB3ColdStartRenameOfMarkdownAndHTMLDocumentsLoadsRenamedPathPreservesAnchorAndDoesNotAutoRead() async throws {
        let workspace = try makeTempDirectory(prefix: "B3ColdStartRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let mdText = """
        # Rollout Plan

        Introductory context paragraph.

        ## Rollback Checklist

        Verify canary health before promoting traffic to the primary cluster.
        """
        let htmlText = "<!doctype html><html><body><h1>Benchmark</h1><p>Latency 11ms</p></body></html>"

        let oldMDURL = try writeUTF8(mdText, to: "plans/migration.md", in: libRoot)
        let oldHTMLURL = try writeUTF8(htmlText, to: "reports/bench.html", in: libRoot)

        let savedAnchor = ReadingAnchor(
            headingPath: ["Rollout Plan", "Rollback Checklist"],
            snippet: "Verify canary health before promoting traffic",
            characterOffset: 78,
            scrollFraction: 0.62
        )

        let library = LibraryRecord(
            displayName: "Projects",
            rootPath: libRoot.path,
            lastDocumentPath: "plans/migration.md",
            readingPositions: ["plans/migration.md": savedAnchor]
        )
        let oldMDID = DocumentID(libraryID: library.id, relativePath: "plans/migration.md")
        let newMDID = DocumentID(libraryID: library.id, relativePath: "plans/migration-v2.md")
        let oldHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench.html")
        let newHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench-final.html")

        // Capture pre-quit baseline snapshot and reconcile ReviewInboxStore before "quitting".
        let baselineSnap = try await scanSnapshot(for: library)
        do {
            let (preQuitStore, _, _) = try makeStore(
                appSupportDir: appSupport,
                libraries: [library],
                currentDocument: oldMDID,
                baselines: [library.id: baselineSnap.baseline]
            )
            await preQuitStore.applySuccessfulSnapshot(baselineSnap, reconciliation: nil, isInitialBaseline: true)
            preQuitStore.shutdownMonitoring()
        }

        // Rename both files while app is closed (and edit the HTML file in-place during rename, preserving inode).
        let newMDURL = libRoot.appendingPathComponent("plans/migration-v2.md")
        try FileManager.default.moveItem(at: oldMDURL, to: newMDURL)
        let newHTMLURL = libRoot.appendingPathComponent("reports/bench-final.html")
        try FileManager.default.moveItem(at: oldHTMLURL, to: newHTMLURL)
        let updatedHTMLText = "<!doctype html><html><body><h1>Benchmark</h1><p>Latency 9ms</p></body></html>"
        try Data(updatedHTMLText.utf8).write(to: newHTMLURL, options: [])

        // Part 1: Cold-start relaunch with renamed Markdown document.
        let (storeMD, _, reviewStoreMD) = try makeStore(
            appSupportDir: appSupport,
            libraries: [library],
            currentDocument: oldMDID,
            baselines: [library.id: baselineSnap.baseline]
        )
        defer { storeMD.shutdownMonitoring() }

        // Simulate restoreOnLaunch opening old path (fails -> loadedDocument == nil).
        storeMD.openDocument(oldMDID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(storeMD)
        XCTAssertNil(storeMD.loadedDocument)

        let coldStartSnap = try await scanSnapshot(for: library)
        let coldStartRec = LibraryReconciler.reconcile(baseline: baselineSnap.baseline, current: coldStartSnap)
        XCTAssertEqual(coldStartRec.renamed[oldMDID], newMDID)
        XCTAssertEqual(coldStartRec.renamed[oldHTMLID], newHTMLID)

        await storeMD.applySuccessfulSnapshot(coldStartSnap, reconciliation: coldStartRec, isInitialBaseline: false)
        await flushDocumentWork(storeMD)

        XCTAssertEqual(storeMD.currentDocumentID, newMDID)
        XCTAssertEqual(storeMD.loadedDocument?.id, newMDID)
        XCTAssertEqual(
            storeMD.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newMDURL.resolvingSymlinksInPath().path
        )
        XCTAssertNotNil(storeMD.renderedDocument)
        XCTAssertFalse(storeMD.isLoadingDocument)
        XCTAssertEqual(storeMD.libraries.first?.readingPositions[newMDID.relativePath], savedAnchor)
        XCTAssertEqual(storeMD.currentLiveAnchor, savedAnchor)

        // Modified HTML must remain unread in ReviewInboxStore.
        let htmlReviewState = await reviewStoreMD.documentState(for: newHTMLID)
        XCTAssertEqual(htmlReviewState?.status, .unread)

        // Part 2: Cold-start relaunch with renamed + modified HTML document.
        let appSupport2 = workspace.appendingPathComponent("AppSupport2", isDirectory: true)
        let htmlLib = LibraryRecord(
            displayName: "ProjectsHTML",
            rootPath: libRoot.path,
            lastDocumentPath: "reports/bench.html"
        )
        let htmlOldID2 = DocumentID(libraryID: htmlLib.id, relativePath: "reports/bench.html")
        let htmlNewID2 = DocumentID(libraryID: htmlLib.id, relativePath: "reports/bench-final.html")
        let fakeOldBaseline = LibraryBaseline(
            libraryID: htmlLib.id,
            metadata: [
                DocumentRevisionMetadata(
                    documentID: htmlOldID2,
                    revision: DocumentRevisionHasher.sha256Hex(data: Data(htmlText.utf8)),
                    filesystemIdentity: LibraryFileSystem.fileIdentity(of: newHTMLURL),
                    fileSize: Int64(htmlText.utf8.count),
                    modifiedAt: nil
                )
            ]
        )

        let (storeHTML, _, reviewStoreHTML) = try makeStore(
            appSupportDir: appSupport2,
            libraries: [htmlLib],
            currentDocument: htmlOldID2,
            baselines: [htmlLib.id: fakeOldBaseline]
        )
        defer { storeHTML.shutdownMonitoring() }

        // Seed ReviewInboxStore with old baseline before cold start.
        _ = try await reviewStoreHTML.reconcile(
            ReviewLibrarySnapshot(
                libraryID: htmlLib.id,
                documents: [
                    ReviewSnapshotDocument(
                        id: htmlOldID2,
                        title: "bench",
                        format: .html,
                        contentRevision: DocumentRevisionHasher.sha256Hex(data: Data(htmlText.utf8)),
                        filesystemIdentity: LibraryFileSystem.fileIdentity(of: newHTMLURL)
                    )
                ]
            )
        )

        storeHTML.openDocument(htmlOldID2, recordHistory: false, userInitiated: false)
        await flushDocumentWork(storeHTML)
        XCTAssertNil(storeHTML.loadedDocument)

        let snapHTML = try await scanSnapshot(for: htmlLib)
        let recHTML = LibraryReconciler.reconcile(baseline: fakeOldBaseline, current: snapHTML)
        XCTAssertEqual(recHTML.renamed[htmlOldID2], htmlNewID2)
        XCTAssertTrue(recHTML.modified.contains(htmlNewID2))

        await storeHTML.applySuccessfulSnapshot(snapHTML, reconciliation: recHTML, isInitialBaseline: false)
        await flushDocumentWork(storeHTML)

        XCTAssertEqual(storeHTML.currentDocumentID, htmlNewID2)
        XCTAssertEqual(storeHTML.loadedDocument?.id, htmlNewID2)
        XCTAssertEqual(
            storeHTML.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newHTMLURL.resolvingSymlinksInPath().path
        )
        XCTAssertEqual(storeHTML.presentationMode, .isolatedHTML)
        XCTAssertFalse(storeHTML.isLoadingDocument)

        // Must NOT auto-mark-read a renamed+modified HTML report!
        let htmlState2 = await reviewStoreHTML.documentState(for: htmlNewID2)
        XCTAssertEqual(htmlState2?.status, .unread)
    }

    func testB3LiveRenameUpdatesLoadedDocumentRelativeAssetsAndHTMLPreviewWithoutAutoRead() async throws {
        let workspace = try makeTempDirectory(prefix: "B3LiveRename")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let mdContent = """
        # Architecture Note

        ![Diagram](chart.png)

        See [Sibling](sibling.md) for follow-up details.
        """
        let oldMDURL = try writeUTF8(mdContent, to: "dirA/note.md", in: libRoot)
        let pngA = try writeTinyPNG(to: "dirA/chart.png", in: libRoot)
        let pngB = try writeTinyPNG(to: "dirB/chart.png", in: libRoot)
        _ = try writeUTF8("# Sibling A\n", to: "dirA/sibling.md", in: libRoot)
        _ = try writeUTF8("# Sibling B\n", to: "dirB/sibling.md", in: libRoot)

        let htmlV1 = "<!doctype html><html><body><p>Bench v1</p></body></html>"
        let oldHTMLURL = try writeUTF8(htmlV1, to: "reports/bench.html", in: libRoot)

        let library = LibraryRecord(displayName: "Workspace", rootPath: libRoot.path)
        let oldMDID = DocumentID(libraryID: library.id, relativePath: "dirA/note.md")
        let newMDID = DocumentID(libraryID: library.id, relativePath: "dirB/note.md")
        let siblingBID = DocumentID(libraryID: library.id, relativePath: "dirB/sibling.md")
        let oldHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench.html")
        let newHTMLID = DocumentID(libraryID: library.id, relativePath: "reports/bench-final.html")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        // Open dirA/note.md and verify image resolves to dirA/chart.png.
        store.openDocument(oldMDID, userInitiated: true)
        await flushDocumentWork(store)

        let initialSources = extractImageSources(from: try XCTUnwrap(store.loadedDocument?.parsedDocument))
        XCTAssertEqual(initialSources, [pngA.resolvingSymlinksInPath().standardizedFileURL.absoluteString])

        // Move dirA/note.md -> dirB/note.md live!
        let newMDURL = libRoot.appendingPathComponent("dirB/note.md")
        try FileManager.default.moveItem(at: oldMDURL, to: newMDURL)

        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        XCTAssertEqual(rec12.renamed[oldMDID], newMDID)
        XCTAssertTrue(rec12.modified.isEmpty)

        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, newMDID)
        XCTAssertEqual(store.loadedDocument?.id, newMDID)
        XCTAssertEqual(
            store.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newMDURL.resolvingSymlinksInPath().path
        )
        let movedSources = extractImageSources(from: try XCTUnwrap(store.loadedDocument?.parsedDocument))
        XCTAssertEqual(
            movedSources,
            [pngB.resolvingSymlinksInPath().standardizedFileURL.absoluteString],
            "Live move to another directory must re-resolve relative local image paths against the new folder."
        )

        // Relative link tap now resolves against dirB/note.md -> dirB/sibling.md!
        store.handleLinkTap(rawHref: "sibling.md")
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentID, siblingBID)

        // Live rename + edit of an open HTML report: updates loadedDocument.id/fileURL without auto-reading!
        store.openDocument(oldHTMLID, userInitiated: true)
        await flushDocumentWork(store)
        store.handleIsolatedHTMLNavigationDidFinish(
            url: oldHTMLURL,
            contentRevision: store.currentDocumentRevision,
            for: oldHTMLID
        )
        await flushDocumentWork(store)

        let newHTMLURL = libRoot.appendingPathComponent("reports/bench-final.html")
        try FileManager.default.moveItem(at: oldHTMLURL, to: newHTMLURL)
        let htmlV2 = "<!doctype html><html><body><p>Bench v2</p></body></html>"
        try Data(htmlV2.utf8).write(to: newHTMLURL, options: [])

        let snap3 = try await scanSnapshot(for: library)
        let rec23 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        XCTAssertEqual(rec23.renamed[oldHTMLID], newHTMLID)
        XCTAssertEqual(rec23.modified, [newHTMLID])

        await store.applySuccessfulSnapshot(snap3, reconciliation: rec23, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, newHTMLID)
        XCTAssertEqual(store.loadedDocument?.id, newHTMLID)
        XCTAssertEqual(
            store.loadedDocument?.fileURL.resolvingSymlinksInPath().path,
            newHTMLURL.resolvingSymlinksInPath().path
        )
        let htmlState = await reviewStore.documentState(for: newHTMLID)
        XCTAssertEqual(htmlState?.status, .unread, "Live rename+edit of HTML report must not auto-mark the new revision read.")
    }

    func testB3CrossFormatIdentityRenameRejectedConsistentlyInReconcilerAndReviewStore() async throws {
        let workspace = try makeTempDirectory(prefix: "B3CrossFormat")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let reviewDir = workspace.appendingPathComponent("Review", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let mdURL = try writeUTF8("<p>Converted file</p>\n", to: "note.md", in: libRoot)
        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let mdID = DocumentID(libraryID: library.id, relativePath: "note.md")
        let htmlID = DocumentID(libraryID: library.id, relativePath: "note.html")

        let snap1 = try await scanSnapshot(for: library)
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: reviewDir)
        _ = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snap1, activeExclusions: library.exclusions)
        )

        // Rename note.md -> note.html in place (same inode!).
        let htmlURL = libRoot.appendingPathComponent("note.html")
        try FileManager.default.moveItem(at: mdURL, to: htmlURL)

        let snap2 = try await scanSnapshot(for: library)
        let rec = LibraryReconciler.reconcile(previous: snap1, current: snap2)

        XCTAssertTrue(rec.renamed.isEmpty, "Pass 1 identity match must enforce oldID.format == newID.format.")
        XCTAssertEqual(rec.removed, [mdID])
        XCTAssertEqual(rec.added, [htmlID])

        let reviewSummary = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: snap2, reconciliation: rec, activeExclusions: library.exclusions)
        )
        XCTAssertTrue(reviewSummary.renamedDocuments.isEmpty, "ReviewInboxStore offline identity matching must also enforce format equality.")
        XCTAssertEqual(reviewSummary.deletedDocuments, [mdID])
        XCTAssertEqual(reviewSummary.addedDocuments, [htmlID])
    }

    // MARK: - No Auto-Read & Stale Completions

    func testNoAutoReadOnSidebarLibrarySwitchAndSourceToggleAfterRestore() async throws {
        let workspace = try makeTempDirectory(prefix: "NoAutoRead")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let rootA = workspace.appendingPathComponent("LibA", isDirectory: true)
        let rootB = workspace.appendingPathComponent("LibB", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rootB, withIntermediateDirectories: true)

        _ = try writeUTF8("# Doc A\n\nAlpha.\n", to: "a.md", in: rootA)
        _ = try writeUTF8("# Doc B\n\nBeta v1.\n", to: "b.md", in: rootB)

        let libA = LibraryRecord(displayName: "A", rootPath: rootA.path, lastDocumentPath: "a.md")
        let libB = LibraryRecord(displayName: "B", rootPath: rootB.path, lastDocumentPath: "b.md")
        let docBID = DocumentID(libraryID: libB.id, relativePath: "b.md")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [libA, libB])
        defer { store.shutdownMonitoring() }

        let snapA = try await scanSnapshot(for: libA)
        let snapB1 = try await scanSnapshot(for: libB)
        await store.applySuccessfulSnapshot(snapA, reconciliation: nil, isInitialBaseline: true)
        await store.applySuccessfulSnapshot(snapB1, reconciliation: nil, isInitialBaseline: true)

        // Update b.md to v2 so it becomes .unread in ReviewInboxStore.
        _ = try writeUTF8("# Doc B\n\nBeta v2 unread.\n", to: "b.md", in: rootB)
        let snapB2 = try await scanSnapshot(for: libB)
        let recB = LibraryReconciler.reconcile(previous: snapB1, current: snapB2)
        await store.applySuccessfulSnapshot(snapB2, reconciliation: recB, isInitialBaseline: false)

        let stateBeforeSwitch = await reviewStore.documentState(for: docBID)
        XCTAssertEqual(stateBeforeSwitch?.status, .unread)

        // Switch sidebar from LibA to LibB -> automatically restores b.md, MUST NOT auto-mark-read!
        store.selectSidebar(.library(libB.id))
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, docBID)
        XCTAssertEqual(store.loadedDocument?.id, docBID)
        let stateAfterSwitch = await reviewStore.documentState(for: docBID)
        XCTAssertEqual(stateAfterSwitch?.status, .unread, "Sidebar library switch restoring lastDocumentID must not auto-mark unread revisions read.")

        // Toggling source view on a restored (userInitiated: false) doc must also not auto-mark read.
        XCTAssertTrue(store.toggleSourceView())
        await flushDocumentWork(store)
        let stateAfterToggle = await reviewStore.documentState(for: docBID)
        XCTAssertEqual(stateAfterToggle?.status, .unread)
    }

    func testStaleCompletionsAndClearActiveDocumentNeverLeaveLoadingOrRenderingStuck() async throws {
        let workspace = try makeTempDirectory(prefix: "StaleCompletions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let largeA = "# Doc A\n\n" + String(repeating: "Alpha paragraph content for render timing.\n\n", count: 80)
        let docBText = "# Doc B\n\nFinal selected document.\n"
        _ = try writeUTF8(largeA, to: "a.md", in: libRoot)
        _ = try writeUTF8(docBText, to: "b.md", in: libRoot)

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let docAID = DocumentID(libraryID: library.id, relativePath: "a.md")
        let docBID = DocumentID(libraryID: library.id, relativePath: "b.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        // Fire rapid opens: A -> B without awaiting A.
        store.openDocument(docAID, userInitiated: true)
        store.openDocument(docBID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.currentDocumentID, docBID)
        XCTAssertEqual(store.loadedDocument?.id, docBID)
        XCTAssertTrue(store.renderedDocument?.attributedString.string.contains("Final selected document.") == true)
        XCTAssertFalse(store.isLoadingDocument)
        XCTAssertFalse(store.isRenderingDocument)

        // Rapid overlapping re-renders with changing widths -> latest wins cleanly.
        store.reRenderPreservingAnchor(contentWidth: 520)
        store.reRenderPreservingAnchor(contentWidth: 680)
        await flushDocumentWork(store)
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNotNil(store.renderedDocument)

        // Clearing active document mid-load resets loading/rendering flags and drops stale completions.
        store.openDocument(docAID, userInitiated: true)
        store.clearActiveDocument()
        XCTAssertFalse(store.isLoadingDocument)
        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertNil(store.currentDocumentID)
        await flushDocumentWork(store)
        XCTAssertNil(store.loadedDocument)
        XCTAssertNil(store.renderedDocument)
        XCTAssertFalse(store.isLoadingDocument)
        XCTAssertFalse(store.isRenderingDocument)
    }

    // MARK: - Relative URLs

    func testRelativeAssetAndLinkResolutionHandlesNonCanonicalPathsAndQueries() throws {
        let workspace = try makeTempDirectory(prefix: "RelativeURLs")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let docURL = try writeUTF8("# Guide\n", to: "docs/guide.md", in: libRoot)
        let imgURL = try writeTinyPNG(to: "docs/assets/pic.png", in: libRoot)
        _ = try writeUTF8("# Target\n\n## Details\n", to: "docs/target.md", in: libRoot)

        // Construct a non-canonical /var/... documentURL when temp dir lives under /private/var/...
        let nonCanonicalDocURL: URL
        if docURL.path.hasPrefix("/private/var/") {
            nonCanonicalDocURL = URL(fileURLWithPath: String(docURL.path.dropFirst("/private".count)))
        } else {
            nonCanonicalDocURL = docURL
        }

        let resolvedImg = LibraryFileSystem.resolveLocalAssetURL(
            source: "assets/pic.png?v=1#top",
            relativeTo: nonCanonicalDocURL,
            in: libRoot
        )
        XCTAssertEqual(
            resolvedImg?.resolvingSymlinksInPath().path,
            imgURL.resolvingSymlinksInPath().path
        )

        let library = LibraryRecord(displayName: "Lib", rootPath: libRoot.path)
        let guideID = DocumentID(libraryID: library.id, relativePath: "docs/guide.md")
        let targetID = DocumentID(libraryID: library.id, relativePath: "docs/target.md")

        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "./target.md?ref=nav#details", from: guideID, in: library),
            .libraryDocument(targetID, fragment: "details")
        )
    }

    // MARK: - Source Position Preservation

    func testSourcePositionReportedPersistedRemappedOnExternalEditAndPreservedAcrossToggle() async throws {
        let workspace = try makeTempDirectory(prefix: "SourcePosition")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let targetPassage = "Unique checkpoint verification sentence anchored inside source mode."
        let docV1 = """
        # Runbook

        Opening summary paragraph.

        ## Phase Two

        \(targetPassage)

        Closing notes.
        """
        _ = try writeUTF8(docV1, to: "runbook.md", in: libRoot)

        let library = LibraryRecord(displayName: "Ops", rootPath: libRoot.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "runbook.md")

        let (store, _, _) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        store.openDocument(docID, userInitiated: true)
        await flushDocumentWork(store)

        // Enter source mode and report a scroll position at `targetPassage`.
        XCTAssertTrue(store.toggleSourceView())
        XCTAssertTrue(store.showSourceView)

        let v1NS = docV1 as NSString
        let v1Range = v1NS.range(of: targetPassage)
        XCTAssertNotEqual(v1Range.location, NSNotFound)

        store.reportReadingPosition(characterOffset: v1Range.location, scrollFraction: 0.65)
        XCTAssertTrue(
            store.currentLiveAnchor.snippet.contains("Unique checkpoint verification"),
            "reportReadingPosition must capture source anchor while in source view."
        )
        XCTAssertEqual(
            store.libraries.first?.readingPositions[docID.relativePath],
            store.currentLiveAnchor,
            "Source reading position must persist in library readingPositions."
        )

        // Insert a large section ABOVE `targetPassage` externally while STILL in source mode!
        let insertedPrefix = """
        # Runbook

        ## Newly Inserted Emergency Banner

        \(String(repeating: "Additional operational context inserted above the reader position.\n\n", count: 8))
        """
        let docV2 = insertedPrefix + """
        Opening summary paragraph.

        ## Phase Two

        \(targetPassage)

        Closing notes.
        """
        _ = try writeUTF8(docV2, to: "runbook.md", in: libRoot)

        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)
        await flushDocumentWork(store)

        XCTAssertTrue(store.showSourceView, "External edit must preserve source view mode.")
        let v2NS = docV2 as NSString
        let expectedV2Range = v2NS.range(of: targetPassage)
        XCTAssertGreaterThan(expectedV2Range.location, v1Range.location + 200)

        guard case .characterOffset(let remappedSourceOffset) = store.pendingScrollTarget else {
            return XCTFail("Expected .characterOffset pendingScrollTarget after source reload, got \(String(describing: store.pendingScrollTarget))")
        }
        XCTAssertEqual(
            remappedSourceOffset,
            expectedV2Range.location,
            "Reloading while in source mode must remap onto the updated SOURCE UTF-16 offset (not rendered offset or 0)."
        )

        // Toggling back from source view -> rendered Markdown preserves the passage offset!
        XCTAssertTrue(store.toggleSourceView())
        XCTAssertFalse(store.showSourceView)
        let renderedText = try XCTUnwrap(store.renderedDocument?.attributedString.string) as NSString
        let expectedRenderedRange = renderedText.range(of: targetPassage)
        XCTAssertNotEqual(expectedRenderedRange.location, NSNotFound)
        guard case .characterOffset(let remappedRenderedOffset) = store.pendingScrollTarget else {
            return XCTFail("Expected .characterOffset after toggling back to rendered view.")
        }
        XCTAssertEqual(remappedRenderedOffset, expectedRenderedRange.location)
    }

    // MARK: - HTML Gating (AppStore + Controller Failure/Stale Guards)

    func testHTMLReadReceiptStrictlyGatedOnMatchingDidFinishAndDeferredReplay() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLGatingAppStore")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        let htmlV1 = "<!doctype html><html><body><h1>Report</h1><p>V1</p></body></html>"
        let htmlV2 = "<!doctype html><html><body><h1>Report</h1><p>V2</p></body></html>"
        let reportURL = try writeUTF8(htmlV1, to: "report.html", in: libRoot)
        let otherURL = try writeUTF8("<!doctype html><html><body>Other</body></html>", to: "other.html", in: libRoot)

        let library = LibraryRecord(displayName: "Reports", rootPath: libRoot.path)
        let reportID = DocumentID(libraryID: library.id, relativePath: "report.html")
        let otherID = DocumentID(libraryID: library.id, relativePath: "other.html")

        let (store, _, reviewStore) = try makeStore(appSupportDir: appSupport, libraries: [library])
        defer { store.shutdownMonitoring() }

        let snap1 = try await scanSnapshot(for: library)
        await store.applySuccessfulSnapshot(snap1, reconciliation: nil, isInitialBaseline: true)

        // Update report.html to V2 and reconcile so it's .unread in inbox.
        _ = try writeUTF8(htmlV2, to: "report.html", in: libRoot)
        let rev2 = DocumentRevisionHasher.sha256Hex(data: Data(htmlV2.utf8))
        let snap2 = try await scanSnapshot(for: library)
        let rec12 = LibraryReconciler.reconcile(previous: snap1, current: snap2)
        await store.applySuccessfulSnapshot(snap2, reconciliation: rec12, isInitialBaseline: false)

        // Open report.html -> must NOT mark read until exact didFinish!
        store.openDocument(reportID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.presentationMode, .isolatedHTML)
        XCTAssertTrue(store.hasPendingViewReceipt)
        let beforeFinish = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(beforeFinish?.status, .unread, "HTML report must stay unread before WKNavigation didFinish.")

        // Reject mismatched callbacks: wrong revision, nil revision, wrong file URL, non-file https URL, wrong docID.
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: "stale-rev", for: reportID)
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: nil, for: reportID)
        store.handleIsolatedHTMLNavigationDidFinish(url: otherURL, contentRevision: rev2, for: reportID)
        let spoofedHTTPS = try XCTUnwrap(URL(string: "https://evil.example" + reportURL.resolvingSymlinksInPath().path))
        store.handleIsolatedHTMLNavigationDidFinish(url: spoofedHTTPS, contentRevision: rev2, for: reportID)
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: rev2, for: otherID)
        await flushDocumentWork(store)

        let afterRejected = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(afterRejected?.status, .unread, "Mismatched or spoofed HTML callbacks must never mark read.")
        XCTAssertTrue(store.hasPendingViewReceipt)

        // Matching canonical file URL + revision + docID completes the read receipt!
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: rev2, for: reportID)
        await flushDocumentWork(store)

        XCTAssertFalse(store.hasPendingViewReceipt)
        let afterValidFinish = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(afterValidFinish?.status, .readPendingReview)
        XCTAssertEqual(afterValidFinish?.isCurrentRevisionRead, true)
        XCTAssertEqual(afterValidFinish?.isCurrentRevisionReviewed, false)
        let retainedHTML = await reviewStore.retainedLastReadSource(for: reportID)
        XCTAssertEqual(retainedHTML?.text, htmlV2)

        // Deferred HTML exact-revision replay: edit to V3, open + didFinish BEFORE watcher reconciles V3!
        let htmlV3 = "<!doctype html><html><body><h1>Report</h1><p>V3</p></body></html>"
        _ = try writeUTF8(htmlV3, to: "report.html", in: libRoot)
        let rev3 = DocumentRevisionHasher.sha256Hex(data: Data(htmlV3.utf8))
        store.openDocument(reportID, userInitiated: true)
        await flushDocumentWork(store)
        store.handleIsolatedHTMLNavigationDidFinish(url: reportURL, contentRevision: rev3, for: reportID)
        await flushDocumentWork(store)
        XCTAssertTrue(store.hasDeferredReadReceipt, "HTML didFinish before reconciliation must stash deferred read receipt.")

        let snap3 = try await scanSnapshot(for: library)
        let rec23 = LibraryReconciler.reconcile(previous: snap2, current: snap3)
        await store.applySuccessfulSnapshot(snap3, reconciliation: rec23, isInitialBaseline: false)

        XCTAssertFalse(store.hasDeferredReadReceipt)
        let stateV3 = await reviewStore.documentState(for: reportID)
        XCTAssertEqual(stateV3?.status, .readPendingReview)
        let retainedV3 = await reviewStore.retainedLastReadSource(for: reportID)
        XCTAssertEqual(retainedV3?.text, htmlV3)

        // Oversized HTML (> 2 MiB) locks in forced source view and refuses toggling into WebKit.
        let oversizedHTML = "<!doctype html><html><body>" + String(repeating: "a", count: 2 * 1024 * 1024 + 32) + "</body></html>"
        _ = try writeUTF8(oversizedHTML, to: "huge.html", in: libRoot)
        let hugeID = DocumentID(libraryID: library.id, relativePath: "huge.html")
        store.openDocument(hugeID, userInitiated: true)
        await flushDocumentWork(store)

        XCTAssertEqual(store.presentationMode, .source(isForcedFallback: true))
        XCTAssertFalse(store.canToggleSourceView)
        XCTAssertFalse(store.toggleSourceView())
        XCTAssertFalse(store.setShowSourceView(false))
        XCTAssertEqual(store.presentationMode, .source(isForcedFallback: true))
    }

    func testIsolatedHTMLControllerIgnoresDidFinishAfterNavigationFailureAndDuplicateDidFinish() async throws {
        let workspace = try makeTempDirectory(prefix: "HTMLControllerPostFailure")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("Rules", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let reportURL = try writeUTF8("<!doctype html><html><body><p>OK</p></body></html>", to: "report.html", in: libRoot)
        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 300),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let controller = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-app-test-post-fail",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )

        var receipts: [(URL, String?)] = []
        let firstFinish = expectation(description: "First valid navigation finishes")
        controller.onDocumentNavigationDidFinish = { url, rev in
            receipts.append((url, rev))
            if receipts.count == 1 {
                firstFinish.fulfill()
            }
        }

        controller.attach(webView: webView)
        controller.load(documentURL: reportURL, libraryRootURL: libRoot, contentRevision: "rev-a")
        await fulfillment(of: [firstFinish], timeout: 5.0)
        XCTAssertEqual(receipts.count, 1)

        // Spurious duplicate didFinish after navigation already completed must be ignored!
        controller.webView(webView, didFinish: nil)
        XCTAssertEqual(receipts.count, 1, "Duplicate didFinish must not re-fire onDocumentNavigationDidFinish.")

        // Start a reload, simulate navigation failure, then deliver a stale/spurious didFinish -> must NOT fire!
        controller.load(documentURL: reportURL, libraryRootURL: libRoot, contentRevision: "rev-b")
        controller.webView(webView, didFailProvisionalNavigation: nil, withError: URLError(.cancelled))
        controller.webView(webView, didFinish: nil)
        XCTAssertEqual(receipts.count, 1, "didFinish after navigation failure must never fire onDocumentNavigationDidFinish.")
    }
}
