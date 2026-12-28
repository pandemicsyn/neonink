import AppKit
import Foundation
import NeonInkCore
@testable import NeonInkRendering
import Synchronization
import WebKit
import XCTest

final class M2AcceptanceTests: XCTestCase {
    // MARK: - 1. Index Loss / Rebuild Preserving Files, Reading Anchors, and Review History

    func testIndexDeletionAndRebuildPreservesLibraryFilesReadingHistoryAndReviewState() async throws {
        let workspace = try makeTempDirectory(prefix: "M2IndexRebuild")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let alphaRoot = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let betaRoot = workspace.appendingPathComponent("Beta", isDirectory: true)
        let appSupport = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: alphaRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaRoot, withIntermediateDirectories: true)

        _ = try writeUTF8(
            """
            # Alpha Index

            ## Architecture

            See the [Rollout Guide](plans/rollout.md) for deployment invariants.
            """,
            to: "Index.md",
            in: alphaRoot
        )
        let rolloutV1 = """
        # Rollout Guide

        ## Rollback Strategy

        Verify database checkpoints before flipping primary traffic.
        """
        _ = try writeUTF8(rolloutV1, to: "plans/rollout.md", in: alphaRoot)
        _ = try writeUTF8(
            """
            # Beta Notes

            ## Telemetry

            Checkpoints and latency metrics live in the benchmark report.
            """,
            to: "Notes.md",
            in: betaRoot
        )

        let alphaDigestBefore = try snapshotDirectoryInventory(at: alphaRoot)
        let betaDigestBefore = try snapshotDirectoryInventory(at: betaRoot)

        let anchor = ReadingAnchor(
            headingPath: ["Rollout Guide", "Rollback Strategy"],
            snippet: "Verify database checkpoints",
            characterOffset: 54,
            scrollFraction: 0.45
        )
        let alphaLib = LibraryRecord(
            displayName: "Alpha",
            rootPath: alphaRoot.path,
            lastDocumentPath: "plans/rollout.md"
        )
        let betaLib = LibraryRecord(displayName: "Beta", rootPath: betaRoot.path)
        let rolloutID = DocumentID(libraryID: alphaLib.id, relativePath: "plans/rollout.md")

        let persistence = PersistenceStore(fileURL: appSupport.appendingPathComponent("state.json"))
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let coordinator = SearchIndexCoordinator(databaseURL: persistence.searchDatabaseURL)
        let monitor = LibraryChangeMonitor()
        defer { Task { await monitor.shutdown() } }

        // Initial scan + index + durable review baseline + read/review history
        let alphaBase = try await monitor.startMonitoring(alphaLib, baseline: nil).get()
        let betaBase = try await monitor.startMonitoring(betaLib, baseline: nil).get()

        _ = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: alphaBase.snapshot, activeExclusions: alphaLib.exclusions)
        )
        _ = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: betaBase.snapshot, activeExclusions: betaLib.exclusions)
        )

        let baselineCounts = await reviewStore.counts(in: alphaLib.id)
        XCTAssertEqual(baselineCounts.pending, 0)
        let baselinePending = await reviewStore.documents(in: alphaLib.id, filter: .pending)
        XCTAssertTrue(baselinePending.isEmpty)

        let rolloutRev = try XCTUnwrap(alphaBase.snapshot.documents[rolloutID]?.revision)
        let readResult = try await reviewStore.markRead(
            documentID: rolloutID,
            expectedRevision: rolloutRev,
            sourceText: rolloutV1
        )
        XCTAssertTrue(readResult.isApplied)
        XCTAssertEqual(readResult.documentState?.isCurrentRevisionRead, true)
        XCTAssertEqual(readResult.documentState?.isPendingInInbox, false)
        XCTAssertEqual(readResult.documentState?.hasChangesSinceLastRead, false)

        // Explicitly submit the baseline document for Inbox review before marking it reviewed.
        let reviewRequestOutcome = try await reviewStore.applyReviewRequest(
            documentID: rolloutID,
            expectedRevision: rolloutRev
        )
        guard case .requested(let requestedState) = reviewRequestOutcome else {
            return XCTFail("Expected explicit review request on baseline document to enter Inbox, got \(reviewRequestOutcome)")
        }
        XCTAssertTrue(requestedState.isPendingInInbox)
        XCTAssertTrue(requestedState.isCurrentRevisionRead)
        XCTAssertFalse(requestedState.isCurrentRevisionReviewed)
        XCTAssertFalse(requestedState.isModifiedSinceSubmission)

        let reviewedResult = try await reviewStore.markReviewed(
            documentID: rolloutID,
            expectedRevision: rolloutRev
        )
        XCTAssertTrue(reviewedResult.isApplied)
        XCTAssertEqual(reviewedResult.documentState?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(reviewedResult.documentState?.isPendingInInbox, false)

        try persistence.save(
            AppStateSnapshot(
                libraries: [alphaLib, betaLib],
                selectedSidebar: .library(alphaLib.id),
                currentDocument: rolloutID,
                appearance: .default
            )
        )

        let checkpoints = LibraryCheckpointStore(persistence: persistence)
        try await checkpoints.save(alphaBase.snapshot.baseline, for: alphaLib)
        try await checkpoints.save(betaBase.snapshot.baseline, for: betaLib)

        try await ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL).save([rolloutID: anchor])
        try await coordinator.enqueueSync(for: alphaLib, reconciliation: nil, forceFullSync: true)
        try await coordinator.enqueueSync(for: betaLib, reconciliation: nil, forceFullSync: true)

        // Confirm search (with snippets + matched heading) and backlinks work before deletion
        let preHits = try await coordinator.searchWithSnippets("checkpoints", in: [alphaLib, betaLib])
        XCTAssertEqual(Set(preHits.map(\.result.documentID)), [
            rolloutID,
            DocumentID(libraryID: betaLib.id, relativePath: "Notes.md")
        ])
        let preRolloutHit = try XCTUnwrap(preHits.first { $0.result.documentID == rolloutID })
        XCTAssertFalse(preRolloutHit.highlights.isEmpty)

        let preBacklinks = try await coordinator.backlinks(
            libraryID: alphaLib.id,
            relativePath: "plans/rollout.md",
            in: [alphaLib, betaLib]
        )
        XCTAssertEqual(preBacklinks.map(\.relativePath), ["Index.md"])

        // Delete the SQLite search database completely on disk!
        try SearchIndex.deleteDatabase(at: persistence.searchDatabaseURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: persistence.searchDatabaseURL.path))

        // Rebuild via coordinator recovers search & backlinks completely
        let rebuildSummary = try await coordinator.rebuild(libraries: [alphaLib, betaLib])
        XCTAssertEqual(rebuildSummary.totalIndexedDocuments, 3)

        let postHits = try await coordinator.searchWithSnippets("checkpoints", in: [alphaLib, betaLib])
        XCTAssertEqual(Set(postHits.map(\.result.documentID)), [
            rolloutID,
            DocumentID(libraryID: betaLib.id, relativePath: "Notes.md")
        ])

        let postBacklinks = try await coordinator.backlinks(
            libraryID: alphaLib.id,
            relativePath: "plans/rollout.md",
            in: [alphaLib, betaLib]
        )
        XCTAssertEqual(postBacklinks.map(\.relativePath), ["Index.md"])

        // Source files, reading positions, AND durable review history remain 100% untouched!
        XCTAssertEqual(try snapshotDirectoryInventory(at: alphaRoot), alphaDigestBefore)
        XCTAssertEqual(try snapshotDirectoryInventory(at: betaRoot), betaDigestBefore)

        let reopenedCheckpoints = LibraryCheckpointStore(persistence: persistence)
        let alphaRestored = try await reopenedCheckpoints.load(for: alphaLib)
        XCTAssertEqual(alphaRestored?.baseline, alphaBase.snapshot.baseline)
        let betaRestored = try await reopenedCheckpoints.load(for: betaLib)
        XCTAssertEqual(betaRestored?.baseline, betaBase.snapshot.baseline)

        let reloadedState = persistence.load()
        XCTAssertEqual(reloadedState.libraries.first(where: { $0.id == alphaLib.id })?.lastDocumentID, rolloutID)
        let restored = try await ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL).anchor(for: rolloutID)
        XCTAssertEqual(restored, anchor)

        // The open store answers from memory. A second one has to read the saved history.
        let reopenedReviews = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let reviewStateAfter = await reopenedReviews.documentState(for: rolloutID)
        XCTAssertEqual(reviewStateAfter?.currentRevision, rolloutRev)
        XCTAssertEqual(reviewStateAfter?.isCurrentRevisionRead, true)
        XCTAssertEqual(reviewStateAfter?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(reviewStateAfter?.isPendingInInbox, false)
        XCTAssertEqual(reviewStateAfter?.hasChangesSinceLastRead, false)
        let retainedAfter = await reopenedReviews.retainedLastReadSource(for: rolloutID)
        XCTAssertEqual(retainedAfter?.revision, rolloutRev)
        XCTAssertEqual(retainedAfter?.text, rolloutV1)
        XCTAssertEqual(retainedAfter?.matchesCurrentRevision, true)
    }

    // MARK: - 2. Incremental Backlinks, Changes During Rebuild, and Non-Unlinking Transactional Rebuild

    func testCoordinatorPreservesChangesDuringRebuildAvoidsUnlinkingLiveDBAndConvergesBacklinks() async throws {
        let workspace = try makeTempDirectory(prefix: "M2CoordinatorConcurrency")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite")
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)

        _ = try writeUTF8(
            "# Hub\n\nLinks to [Future Target](docs/target.md) once created.\n",
            to: "Hub.md",
            in: libRoot
        )
        _ = try writeUTF8("# Alpha\n\nBaseline searchable alpha token.\n", to: "Alpha.md", in: libRoot)

        let library = LibraryRecord(displayName: "ConcurrentLib", rootPath: libRoot.path)
        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)

        // Initial index
        try await coordinator.enqueueSync(for: library, reconciliation: nil, forceFullSync: true)
        let dbInodeBefore = try XCTUnwrap(LibraryFileSystem.fileIdentity(of: dbURL))

        // No backlinks yet because docs/target.md does not exist
        let initialBacklinks = try await coordinator.backlinks(
            libraryID: library.id,
            relativePath: "docs/target.md",
            in: [library]
        )
        XCTAssertTrue(initialBacklinks.isEmpty)

        // An incremental sync queued as a rebuild starts must not deadlock or be dropped.
        let earlyDocID = DocumentID(libraryID: library.id, relativePath: "early-arrival.md")
        let targetID = DocumentID(libraryID: library.id, relativePath: "docs/target.md")
        let lateDocID = DocumentID(libraryID: library.id, relativePath: "late-arrival.md")
        let didInjectMidRebuild = Mutex(false)

        await coordinator.setHooks(onRebuildDidStart: {
            let shouldInject = didInjectMidRebuild.withLock { injected in
                guard !injected else { return false }
                injected = true
                return true
            }
            guard shouldInject else { return }
            // Schedule an incremental sync while rebuild is in progress; coordinator must queue and drain it!
            let rec = LibraryReconciliation(
                libraryID: library.id,
                added: [earlyDocID]
            )
            try? Data("# Early Arrival\n\nUnique prescanmarker phrase.\n".utf8).write(
                to: libRoot.appendingPathComponent("early-arrival.md"),
                options: .atomic
            )
            try? await coordinator.enqueueSync(for: library, reconciliation: rec, forceFullSync: false)
        })
        try FileManager.default.createDirectory(
            at: libRoot.appendingPathComponent("docs", isDirectory: true),
            withIntermediateDirectories: true
        )

        // Trigger overlapping rebuilds concurrently -> must coalesce cleanly without unlinking live DB!
        async let rebuild1 = coordinator.rebuild(libraries: [library])
        async let rebuild2 = coordinator.rebuild(libraries: [library])
        _ = try await (rebuild1, rebuild2)

        // Files that land after the last disk scan can only reach the index through the queued sync.
        let sawPendingSync = Mutex(false)
        await coordinator.setHooks(onRebuildDidScanDisk: {
            try? Data("# Target\n\nTarget arrival during rebuild.\n".utf8).write(
                to: libRoot.appendingPathComponent("docs/target.md"),
                options: .atomic
            )
            try? Data("# Late Arrival\n\nUnique midrebuildmarker phrase.\n".utf8).write(
                to: libRoot.appendingPathComponent("late-arrival.md"),
                options: .atomic
            )
            let rec = LibraryReconciliation(libraryID: library.id, added: [targetID, lateDocID])
            try? await coordinator.enqueueSync(for: library, reconciliation: rec, forceFullSync: false)
            let pending = await coordinator.hasPendingWork(for: library.id)
            sawPendingSync.withLock { $0 = pending }
        })
        _ = try await coordinator.rebuild(libraries: [library])
        await coordinator.setHooks()
        XCTAssertTrue(sawPendingSync.withLock { $0 }, "The late sync must queue behind the rebuild.")

        // Live SQLite file inode must stay identical (transactional rebuild, NOT unlinked!)
        let dbInodeAfter = try XCTUnwrap(LibraryFileSystem.fileIdentity(of: dbURL))
        XCTAssertEqual(dbInodeBefore, dbInodeAfter, "Normal rebuild must update transactionally without unlinking live SQLite DB.")

        // Neither arrival was dropped, and both are immediately searchable!
        let earlyHits = try await coordinator.searchWithSnippets("prescanmarker", in: [library])
        XCTAssertEqual(earlyHits.map(\.result.documentID), [earlyDocID])
        let midRebuildHits = try await coordinator.searchWithSnippets("midrebuildmarker", in: [library])
        XCTAssertEqual(midRebuildHits.map(\.result.documentID), [lateDocID])

        // Incremental backlink converged from Hub.md -> docs/target.md without editing Hub.md!
        let convergedBacklinks = try await coordinator.backlinks(
            libraryID: library.id,
            relativePath: "docs/target.md",
            in: [library]
        )
        XCTAssertEqual(convergedBacklinks.map(\.relativePath), ["Hub.md"])

        let backlinkRows = SearchPresentationAdapter.makeBacklinkRowItems(
            from: convergedBacklinks,
            libraryNamesByID: [library.id: library.displayName],
            targetLibraryID: library.id
        )
        XCTAssertEqual(backlinkRows.map(\.sourceRelativePath), ["Hub.md"])
    }

    // MARK: - 3. Shared LibraryFileSystem.isPathExcluded Consistency & No Offline/Excluded Leakage

    func testSharedExclusionParityAndNoExcludedOrDisconnectedLeakage() async throws {
        let workspace = try makeTempDirectory(prefix: "M2ExclusionsParity")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let exclusions = LibraryRecord.defaultExclusions + ["drafts", "archive/**", "*.generated.html", "docs/tmp"]
        let draft = LibraryExclusionsDraft(patterns: exclusions)

        let cases: [(path: String, expectedExcluded: Bool)] = [
            ("guide.md", false),
            ("docs/overview.md", false),
            ("drafts/wip.md", true),
            ("archive/2025/old.md", true),
            ("reports/out.generated.html", true),
            ("docs/tmp/scratch.md", true),
            (".secret/hidden.md", true),
            ("node_modules/pkg/README.md", true)
        ]

        for (path, expected) in cases {
            XCTAssertEqual(LibraryFileSystem.isPathExcluded(relativePath: path, exclusions: exclusions), expected, "LibraryFileSystem mismatch for \(path)")
            XCTAssertEqual(LibraryFileSystem.isPathExcluded(relativePath: path, exclusions: draft.patterns), expected, "LibraryExclusionsDraft mismatch for \(path)")
        }

        // Verify neither excluded documents nor disconnected libraries leak in search or backlinks
        let onlineRoot = workspace.appendingPathComponent("Online", isDirectory: true)
        let offlineRoot = workspace.appendingPathComponent("Offline", isDirectory: true)
        let parkedOffline = workspace.appendingPathComponent("OfflineParked", isDirectory: true)
        let dbURL = workspace.appendingPathComponent("AppSupport/search.sqlite")
        try FileManager.default.createDirectory(at: onlineRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: offlineRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Public\n\nShared quarantineword token.\n", to: "public.md", in: onlineRoot)
        _ = try writeUTF8("# Draft\n\nShared quarantineword token in [Public](../public.md).\n", to: "drafts/secret.md", in: onlineRoot)
        _ = try writeUTF8("# Offline Doc\n\nShared quarantineword token.\n", to: "offline.md", in: offlineRoot)
        _ = try writeUTF8("# Source\n\nSee [Offline](offline.md).\n", to: "source.md", in: offlineRoot)

        var onlineLib = LibraryRecord(displayName: "Online", rootPath: onlineRoot.path, exclusions: LibraryRecord.defaultExclusions)
        let offlineLib = LibraryRecord(displayName: "Offline", rootPath: offlineRoot.path, exclusions: LibraryRecord.defaultExclusions)

        let coordinator = SearchIndexCoordinator(databaseURL: dbURL)
        try await coordinator.enqueueSync(for: onlineLib, reconciliation: nil, forceFullSync: true)
        try await coordinator.enqueueSync(for: offlineLib, reconciliation: nil, forceFullSync: true)

        // Exclude "drafts" in onlineLib and take offlineLib offline on disk
        onlineLib.exclusions.append("drafts")
        try await coordinator.enqueueSync(for: onlineLib, reconciliation: nil, forceFullSync: true)
        let connectedBacklinks = try await coordinator.backlinks(
            libraryID: offlineLib.id,
            relativePath: "offline.md",
            in: [onlineLib, offlineLib]
        )
        XCTAssertEqual(connectedBacklinks.map(\.relativePath), ["source.md"])
        try FileManager.default.moveItem(at: offlineRoot, to: parkedOffline)

        let hits = try await coordinator.searchWithSnippets("quarantineword", in: [onlineLib, offlineLib])
        XCTAssertEqual(hits.map(\.result.documentID), [DocumentID(libraryID: onlineLib.id, relativePath: "public.md")])

        let backlinks = try await coordinator.backlinks(
            libraryID: onlineLib.id,
            relativePath: "public.md",
            in: [onlineLib, offlineLib]
        )
        XCTAssertTrue(backlinks.isEmpty, "Excluded draft linking to public.md must not leak as a backlink.")

        let offlineBacklinks = try await coordinator.backlinks(
            libraryID: offlineLib.id,
            relativePath: "offline.md",
            in: [onlineLib, offlineLib]
        )
        XCTAssertTrue(offlineBacklinks.isEmpty, "Disconnected library must not return backlinks.")
    }

    // MARK: - 4. FD-Bound DocumentLoader Revision & Gated HTML Navigation / Same-URL Refresh

    func testDocumentLoaderBindsContentRevisionToReadBytesAcrossSizes() throws {
        let workspace = try makeTempDirectory(prefix: "M2FDBoundRevision")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let root = workspace.appendingPathComponent("Lib", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let mdText = "# Revision Bound\n\nExact bytes.\n"
        let htmlText = "<!doctype html><html><body><p>Report v1</p></body></html>"
        _ = try writeUTF8(mdText, to: "note.md", in: root)
        _ = try writeUTF8(htmlText, to: "report.html", in: root)

        let lib = LibraryRecord(displayName: "Lib", rootPath: root.path)
        let loadedMD = try DocumentLoader.load(documentID: DocumentID(libraryID: lib.id, relativePath: "note.md"), in: lib)
        let loadedHTML = try DocumentLoader.load(documentID: DocumentID(libraryID: lib.id, relativePath: "report.html"), in: lib)

        XCTAssertEqual(loadedMD.contentRevision, DocumentRevisionHasher.sha256Hex(data: Data(mdText.utf8)))
        XCTAssertEqual(loadedHTML.contentRevision, DocumentRevisionHasher.sha256Hex(data: Data(htmlText.utf8)))

        // Oversized file (> custom small maxRenderBytes) still hashes the full open file descriptor accurately!
        let oversizedText = String(repeating: "Line of bounded fallback text.\n", count: 200)
        _ = try writeUTF8(oversizedText, to: "large.md", in: root)
        let loadedLarge = try DocumentLoader.load(
            documentID: DocumentID(libraryID: lib.id, relativePath: "large.md"),
            in: lib,
            maxRenderBytes: 1024
        )
        XCTAssertTrue(loadedLarge.isTruncatedExcerpt)
        XCTAssertEqual(loadedLarge.contentRevision, DocumentRevisionHasher.sha256Hex(data: Data(oversizedText.utf8)))
    }

    @MainActor
    func testIsolatedHTMLControllerGatesReadReceiptOnDidFinishAndRefreshesSameURLOnRevisionChange() async throws {
        let workspace = try makeTempDirectory(prefix: "M2HTMLNavigationGate")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libRoot = workspace.appendingPathComponent("Lib", isDirectory: true)
        let ruleStoreDir = workspace.appendingPathComponent("Rules", isDirectory: true)
        try FileManager.default.createDirectory(at: libRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: ruleStoreDir, withIntermediateDirectories: true)

        let htmlV1 = """
        <!doctype html>
        <html>
        <body>
          <p id="ver">Version One</p>
          <p id="script-status">Script inactive</p>
          <script>document.getElementById('script-status').textContent = 'Script ran';</script>
        </body>
        </html>
        """
        let htmlV2 = """
        <!doctype html>
        <html>
        <body>
          <p id="ver">Version Two</p>
          <p id="script-status">Script inactive</p>
          <script>document.getElementById('script-status').textContent = 'Script ran';</script>
        </body>
        </html>
        """

        let reportURL = try writeUTF8(htmlV1, to: "report.html", in: libRoot)
        let rev1 = DocumentRevisionHasher.sha256Hex(data: Data(htmlV1.utf8))
        let rev2 = DocumentRevisionHasher.sha256Hex(data: Data(htmlV2.utf8))

        let ruleStore = try XCTUnwrap(WKContentRuleListStore(url: ruleStoreDir))
        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 480),
            configuration: HTMLIsolation.makeIsolatedWebViewConfiguration()
        )
        let controller = IsolatedHTMLPreviewController(
            ruleListIdentifier: "neonink-m2-test-block-remote",
            ruleCompiler: HTMLIsolation.makeContentRuleCompiler(storeProvider: { ruleStore })
        )

        var finishedReceipts: [(URL, String?)] = []
        var v1LoadedExpectation: XCTestExpectation? = expectation(description: "HTML v1 navigation finished")
        var v2LoadedExpectation: XCTestExpectation?

        controller.onDocumentNavigationDidFinish = { url, revision in
            finishedReceipts.append((url, revision))
            if revision == rev1 {
                v1LoadedExpectation?.fulfill()
                v1LoadedExpectation = nil
            } else if revision == rev2 {
                v2LoadedExpectation?.fulfill()
                v2LoadedExpectation = nil
            }
        }

        controller.attach(webView: webView)
        controller.load(documentURL: reportURL, libraryRootURL: libRoot, contentRevision: rev1)

        // Synchronously before WKNavigation finishes, no read receipt may have fired!
        XCTAssertTrue(finishedReceipts.isEmpty, "Read receipt must not fire before actual WKNavigation didFinish.")

        await fulfillment(of: [v1LoadedExpectation!], timeout: 5.0)
        XCTAssertEqual(finishedReceipts.count, 1)
        XCTAssertEqual(finishedReceipts[0].1, rev1)

        let v1Text = try await webView.evaluateJavaScript(
            "document.getElementById('ver').textContent + '|' + document.getElementById('script-status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(v1Text, "Version One|Script inactive")

        // Overwrite the EXACT SAME file URL with v2 and pass the new contentRevision -> must reload!
        _ = try writeUTF8(htmlV2, to: "report.html", in: libRoot)
        let expV2 = expectation(description: "HTML v2 same-URL reload finished")
        v2LoadedExpectation = expV2

        controller.load(documentURL: reportURL, libraryRootURL: libRoot, contentRevision: rev2)
        await fulfillment(of: [expV2], timeout: 5.0)

        XCTAssertEqual(finishedReceipts.count, 2)
        XCTAssertEqual(finishedReceipts[1].1, rev2)

        let v2Text = try await webView.evaluateJavaScript(
            "document.getElementById('ver').textContent + '|' + document.getElementById('script-status').textContent",
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        XCTAssertEqual(v2Text, "Version Two|Script inactive", "Same-URL HTML refresh must display updated content with scripts disabled.")
    }
}
