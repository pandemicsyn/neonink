import CryptoKit
import Foundation
import NeonInkCore
import XCTest

final class M2IntegrationTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDirectory(prefix: String = "NeonInkM2Integration") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeUTF8(_ content: String, to relativePath: String, in root: URL) throws -> URL {
        let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: fileURL, options: .atomic)
        return fileURL
    }

    private func directoryInventoryDigests(at root: URL) throws -> [String: String] {
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: root)
        let rootCount = canonical.pathComponents.count
        var result: [String: String] = [:]
        guard let enumerator = FileManager.default.enumerator(
            at: canonical,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: []
        ) else {
            return [:]
        }
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            let relPath = url.standardizedFileURL.pathComponents.dropFirst(rootCount).joined(separator: "/")
            guard !relPath.isEmpty else { continue }
            if values.isDirectory == true {
                result[relPath] = "dir"
            } else if values.isRegularFile == true {
                let data = try Data(contentsOf: url)
                result[relPath] = DocumentRevisionHasher.sha256Hex(data: data)
            }
        }
        return result
    }

    // MARK: - End-to-End Watcher + Baseline Persistence + ReviewInboxStore + Adapter

    func testColdStartPersistenceAdapterLifecycleAndPreAdvanceDiffCapture() async throws {
        let workspace = try makeTempDirectory(prefix: "M2ColdStart")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Notes", isDirectory: true)
        let appSupportDir = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)

        let planV1 = """
        # Migration Plan

        ## Overview

        Initial rollout draft for storage migration.

        ## Rollback

        Keep backups ready before switching traffic.
        """
        let reportV1 = "<html><body><h1>Benchmark v1</h1><p>Latency: 12ms</p></body></html>"

        _ = try writeUTF8(planV1, to: "plans/migration.md", in: libraryRoot)
        _ = try writeUTF8(reportV1, to: "reports/bench.html", in: libraryRoot)

        let inventoryAfterInitialWrite = try directoryInventoryDigests(at: libraryRoot)

        let stateURL = appSupportDir.appendingPathComponent("state.json")
        let persistence = PersistenceStore(fileURL: stateURL)
        let reviewStore1 = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let monitor1 = LibraryChangeMonitor()
        defer { Task { await monitor1.shutdown() } }

        let library = LibraryRecord(displayName: "Project Notes", rootPath: libraryRoot.path)
        let planID = DocumentID(libraryID: library.id, relativePath: "plans/migration.md")
        let reportID = DocumentID(libraryID: library.id, relativePath: "reports/bench.html")

        // 1. Initial scan establishes silent baseline: zero inbox flood for existing Markdown & HTML.
        let initialOutcome = try await monitor1.startMonitoring(library, baseline: nil).get()
        XCTAssertTrue(initialOutcome.isBaseline)

        let initialReviewSnapshot = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: initialOutcome.snapshot,
            reconciliation: initialOutcome.reconciliation,
            activeExclusions: library.exclusions
        )
        let initialSummary = try await reviewStore1.reconcile(initialReviewSnapshot)
        XCTAssertTrue(initialSummary.wasInitialBaseline)

        let initialPresent = await reviewStore1.documents(in: nil, filter: .allPresent)
        let initialRows = ReviewInboxPresentationAdapter.makeRowItems(
            from: initialPresent,
            libraryNamesByID: [library.id: library.displayName]
        )
        XCTAssertTrue(initialRows.isEmpty, "Initial baseline scan must not flood the inbox.")

        // Persist baseline + mark planV1 as read with retained source (simulating user viewing planV1).
        let planV1Rev = try XCTUnwrap(initialOutcome.snapshot.documents[planID]?.revision)
        let readV1Result = try await reviewStore1.markRead(
            documentID: planID,
            expectedRevision: planV1Rev,
            sourceText: planV1
        )
        XCTAssertTrue(readV1Result.isApplied)

        let savedSnapshot = AppStateSnapshot(
            libraries: [library],
            selectedSidebar: .library(library.id),
            currentDocument: planID,
            appearance: .default,
            libraryBaselines: [library.id: initialOutcome.snapshot.baseline]
        )
        try persistence.save(savedSnapshot)
        await monitor1.shutdown()

        // Verify zero writes inside user library directory during baseline + persistence.
        XCTAssertEqual(try directoryInventoryDigests(at: libraryRoot), inventoryAfterInitialWrite)

        // 2. While app is closed: edit plan.md, add a new HTML report, and rename bench.html -> bench-v1.html.
        let planV2 = """
        # Migration Plan

        ## Prerequisites

        Verify disk headroom before starting.

        ## Overview

        Initial rollout draft for storage migration.

        ## Rollback

        Keep backups ready before switching traffic and validate checksums.
        """
        let newReportV1 = "<html><body><h1>New Report</h1></body></html>"
        _ = try writeUTF8(planV2, to: "plans/migration.md", in: libraryRoot)
        _ = try writeUTF8(newReportV1, to: "reports/new-report.html", in: libraryRoot)
        try FileManager.default.moveItem(
            at: libraryRoot.appendingPathComponent("reports/bench.html"),
            to: libraryRoot.appendingPathComponent("reports/bench-v1.html")
        )

        // 3. Cold-start relaunch with persisted LibraryBaseline and reopened durable ReviewInboxStore.
        let reloadedAppState = persistence.load()
        XCTAssertEqual(reloadedAppState.libraryBaselines[library.id], initialOutcome.snapshot.baseline)

        let reviewStore2 = try ReviewInboxStore(storageDirectoryURL: persistence.reviewStorageDirectoryURL)
        let monitor2 = LibraryChangeMonitor()
        defer { Task { await monitor2.shutdown() } }

        let coldStartOutcome = try await monitor2.startMonitoring(
            library,
            baseline: reloadedAppState.libraryBaselines[library.id]
        ).get()
        XCTAssertFalse(coldStartOutcome.isBaseline)
        let newReportID = DocumentID(libraryID: library.id, relativePath: "reports/new-report.html")
        let renamedReportID = DocumentID(libraryID: library.id, relativePath: "reports/bench-v1.html")
        let reconciliation = try XCTUnwrap(coldStartOutcome.reconciliation)
        XCTAssertEqual(reconciliation.modified, [planID])
        XCTAssertEqual(reconciliation.added, [newReportID])
        XCTAssertEqual(reconciliation.renamed[reportID], renamedReportID)

        let coldReviewSnapshot = ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
            from: coldStartOutcome.snapshot,
            reconciliation: reconciliation,
            activeExclusions: library.exclusions
        )
        _ = try await reviewStore2.reconcile(coldReviewSnapshot)

        let planV2Rev = try XCTUnwrap(coldStartOutcome.snapshot.documents[planID]?.revision)
        let newReportV1Rev = try XCTUnwrap(coldStartOutcome.snapshot.documents[newReportID]?.revision)

        // Ordinary offline filesystem changes must stay out of Inbox while still updating latest,
        // retained, changed-since-read, and rename state.
        let passiveColdDocs = await reviewStore2.documents(in: nil, filter: .allPresent)
        let passiveColdRows = ReviewInboxPresentationAdapter.makeRowItems(
            from: passiveColdDocs,
            libraryNamesByID: [library.id: library.displayName]
        )
        XCTAssertTrue(passiveColdRows.isEmpty, "Offline filesystem changes must never create or open Inbox items.")
        let passiveColdCounts = await reviewStore2.counts(in: library.id)
        XCTAssertEqual(passiveColdCounts.pending, 0)
        let passivePendingDocs = await reviewStore2.documents(in: library.id, filter: .pending)
        XCTAssertTrue(passivePendingDocs.isEmpty)

        let passivePlanStateRaw = await reviewStore2.documentState(for: planID)
        let passivePlanState = try XCTUnwrap(passivePlanStateRaw)
        XCTAssertEqual(passivePlanState.currentRevision, planV2Rev)
        XCTAssertEqual(passivePlanState.previousRevision, planV1Rev)
        XCTAssertFalse(passivePlanState.isCurrentRevisionRead)
        XCTAssertTrue(passivePlanState.hasChangesSinceLastRead)
        XCTAssertTrue(passivePlanState.canDiffSinceLastRead)
        XCTAssertFalse(passivePlanState.isPendingInInbox)

        let passiveNewReportStateRaw = await reviewStore2.documentState(for: newReportID)
        let passiveNewReportState = try XCTUnwrap(passiveNewReportStateRaw)
        XCTAssertEqual(passiveNewReportState.currentRevision, newReportV1Rev)
        XCTAssertFalse(passiveNewReportState.isPendingInInbox)

        let renamedReportStateRaw = await reviewStore2.documentState(for: renamedReportID)
        let renamedReportState = try XCTUnwrap(renamedReportStateRaw)
        XCTAssertEqual(renamedReportState.renamedFrom, reportID)
        XCTAssertFalse(renamedReportState.isPendingInInbox)
        let oldReportState = await reviewStore2.documentState(for: reportID)
        XCTAssertNil(oldReportState)

        // Intentionally submit planV2 and new-report.html for Inbox review; untouched renamed report stays out.
        let planRequestOutcome = try await reviewStore2.applyReviewRequest(
            documentID: planID,
            expectedRevision: planV2Rev
        )
        guard case .requested(let planSubmittedState) = planRequestOutcome else {
            return XCTFail("Expected explicit review request for planV2 to enter Inbox, got \(planRequestOutcome)")
        }
        XCTAssertTrue(planSubmittedState.isPendingInInbox)
        XCTAssertFalse(planSubmittedState.isCurrentRevisionRead)
        XCTAssertFalse(planSubmittedState.isCurrentRevisionReviewed)
        XCTAssertFalse(planSubmittedState.isModifiedSinceSubmission)

        let newReportRequestOutcome = try await reviewStore2.applyReviewRequest(
            documentID: newReportID,
            expectedRevision: newReportV1Rev
        )
        guard case .requested(let newReportSubmittedState) = newReportRequestOutcome else {
            return XCTFail("Expected explicit review request for new-report.html to enter Inbox, got \(newReportRequestOutcome)")
        }
        XCTAssertTrue(newReportSubmittedState.isPendingInInbox)
        XCTAssertFalse(newReportSubmittedState.isCurrentRevisionRead)
        XCTAssertFalse(newReportSubmittedState.isModifiedSinceSubmission)

        // Presentation adapter surfaces submitted planV2 (unread + diff available) and new-report.html (unread).
        let afterColdDocs = await reviewStore2.documents(in: nil, filter: .allPresent)
        let afterColdRows = ReviewInboxPresentationAdapter.makeRowItems(
            from: afterColdDocs,
            libraryNamesByID: [library.id: library.displayName]
        )
        XCTAssertEqual(Set(afterColdRows.map(\.documentID)), [planID, newReportID])
        let planRowUnread = try XCTUnwrap(afterColdRows.first { $0.documentID == planID })
        XCTAssertTrue(planRowUnread.isUnread)
        XCTAssertTrue(planRowUnread.needsReview)
        XCTAssertTrue(planRowUnread.isReviewRequested)
        XCTAssertFalse(planRowUnread.isModifiedSinceSubmission)

        // 4. Capture previous last-read source BEFORE advancing it via markRead, so diff remains viewable!
        let preAdvanceStateRaw = await reviewStore2.documentState(for: planID)
        let preAdvanceState = try XCTUnwrap(preAdvanceStateRaw)
        let preAdvanceRetainedRaw = await reviewStore2.retainedLastReadSource(for: planID)
        let preAdvanceRetained = try XCTUnwrap(preAdvanceRetainedRaw)
        XCTAssertEqual(preAdvanceRetained.revision, planV1Rev)
        XCTAssertEqual(preAdvanceRetained.text, planV1)
        XCTAssertFalse(preAdvanceRetained.matchesCurrentRevision)
        XCTAssertTrue(preAdvanceState.hasChangesSinceLastRead)
        XCTAssertTrue(preAdvanceState.canDiffSinceLastRead)

        let comparison = DocumentChangeComparisonContext(
            documentID: planID,
            title: preAdvanceState.title,
            relativePath: planID.relativePath,
            format: .markdown,
            priorRevision: try XCTUnwrap(preAdvanceState.lastReadRevision),
            currentRevision: planV2Rev,
            priorText: preAdvanceRetained.text,
            currentText: planV2,
            priorCapturedAt: preAdvanceRetained.capturedAt,
            unavailableReason: preAdvanceState.retainedSourceUnavailableReason,
            detectedWhileOpen: false
        )
        XCTAssertTrue(comparison.canDisplayDiff)

        // Now mark planV2 read after successful user viewing -> moves from Unread to Read · Pending!
        let readV2Result = try await reviewStore2.markRead(
            documentID: planID,
            expectedRevision: planV2Rev,
            sourceText: planV2
        )
        XCTAssertTrue(readV2Result.isApplied)

        let postReadPlanStateRaw = await reviewStore2.documentState(for: planID)
        let postReadPlanState = try XCTUnwrap(postReadPlanStateRaw)
        XCTAssertEqual(postReadPlanState.currentRevision, planV2Rev)
        XCTAssertTrue(postReadPlanState.isCurrentRevisionRead)
        XCTAssertFalse(postReadPlanState.hasChangesSinceLastRead)
        let postReadRetainedRaw = await reviewStore2.retainedLastReadSource(for: planID)
        let postReadRetained = try XCTUnwrap(postReadRetainedRaw)
        XCTAssertEqual(postReadRetained.revision, planV2Rev)
        XCTAssertEqual(postReadRetained.text, planV2)
        XCTAssertTrue(postReadRetained.matchesCurrentRevision)

        // Captured diff still computes cleanly between planV1 and planV2 after advancing last-read!
        let diff = DocumentDiffEngine.diff(
            prior: try XCTUnwrap(comparison.priorText),
            current: comparison.currentText,
            format: .markdown
        )
        XCTAssertTrue(diff.summary.hasChanges)
        XCTAssertGreaterThan(diff.summary.addedLines, 0)

        let rowsAfterRead = await ReviewInboxPresentationAdapter.makeRowItems(
            from: reviewStore2.documents(in: nil, filter: .allPresent),
            libraryNamesByID: [library.id: library.displayName]
        )
        let planRowReadPending = try XCTUnwrap(rowsAfterRead.first { $0.documentID == planID })
        XCTAssertFalse(planRowReadPending.isUnread)
        XCTAssertTrue(planRowReadPending.isReadPendingReview)
        XCTAssertTrue(planRowReadPending.needsReview)

        let countsAfterRead = ReviewInboxPresentation.counts(for: rowsAfterRead)
        XCTAssertEqual(countsAfterRead.needsReview, 2)
        XCTAssertEqual(countsAfterRead.unreadNeedsReview, 1) // new-report.html only
        XCTAssertEqual(countsAfterRead.readNeedsReview, 1) // planV2 only

        // 5. Explicitly mark planV2 reviewed, then reopen review -> reading history MUST NOT be erased!
        let reviewedResult = try await reviewStore2.markReviewed(
            documentID: planID,
            expectedRevision: planV2Rev
        )
        XCTAssertTrue(reviewedResult.isApplied)
        XCTAssertEqual(reviewedResult.documentState?.isPendingInInbox, false)

        let reopenedResult = try await reviewStore2.markUnreviewed(
            documentID: planID,
            expectedRevision: planV2Rev
        )
        XCTAssertTrue(reopenedResult.isApplied)

        let rowsAfterReopen = await ReviewInboxPresentationAdapter.makeRowItems(
            from: reviewStore2.documents(in: nil, filter: .allPresent),
            libraryNamesByID: [library.id: library.displayName]
        )
        let planRowReopened = try XCTUnwrap(rowsAfterReopen.first { $0.documentID == planID })
        XCTAssertEqual(planRowReopened.readState, .read, "Reopening review must preserve reading history.")
        XCTAssertEqual(planRowReopened.reviewState, .needsReview)

        // 6. Later personal edit (planV3) while planID is pending in Inbox: reconcile WITHOUT calling markRead!
        //    The pending submission stays pending with isModifiedSinceSubmission true, becomes unread,
        //    and retained source stays anchored to planV2 for diffing.
        let planV3 = planV2 + "\n## Post-Migration Checks\n\nConfirm metrics stay green.\n"
        _ = try writeUTF8(planV3, to: "plans/migration.md", in: libraryRoot)

        let externalOutcome = try await monitor2.rescan(libraryID: library.id, forceFullHash: true).get()
        _ = try await reviewStore2.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                from: externalOutcome.snapshot,
                reconciliation: externalOutcome.reconciliation,
                activeExclusions: library.exclusions
            )
        )

        let planV3Rev = try XCTUnwrap(externalOutcome.snapshot.documents[planID]?.revision)
        let planStateV3Raw = await reviewStore2.documentState(for: planID)
        let planStateV3 = try XCTUnwrap(planStateV3Raw)
        XCTAssertEqual(planStateV3.currentRevision, planV3Rev)
        XCTAssertEqual(planStateV3.previousRevision, planV2Rev)
        XCTAssertFalse(planStateV3.isCurrentRevisionRead)
        XCTAssertTrue(planStateV3.hasChangesSinceLastRead)
        XCTAssertTrue(planStateV3.canDiffSinceLastRead)
        XCTAssertTrue(planStateV3.isPendingInInbox, "Pending submission must remain pending across later personal edits.")
        XCTAssertTrue(planStateV3.isModifiedSinceSubmission, "Personal edit after submission must mark the pending item modified since submission.")

        let retainedAfterExternalEditRaw = await reviewStore2.retainedLastReadSource(for: planID)
        let retainedAfterExternalEdit = try XCTUnwrap(retainedAfterExternalEditRaw)
        XCTAssertEqual(retainedAfterExternalEdit.revision, planV2Rev)
        XCTAssertEqual(retainedAfterExternalEdit.text, planV2)
        XCTAssertFalse(retainedAfterExternalEdit.matchesCurrentRevision)

        let rowsAfterExternalEdit = await ReviewInboxPresentationAdapter.makeRowItems(
            from: reviewStore2.documents(in: nil, filter: .allPresent),
            libraryNamesByID: [library.id: library.displayName]
        )
        let planRowV3 = try XCTUnwrap(rowsAfterExternalEdit.first { $0.documentID == planID })
        XCTAssertTrue(planRowV3.isUnread, "External reload must never silently mark the new revision read.")
        XCTAssertTrue(planRowV3.needsReview)
        XCTAssertTrue(planRowV3.isModifiedSinceSubmission)

        // 7. Ordinary edit to an already-reviewed document never reopens Inbox, while still updating
        //    latest, retained, and changed-since-read states; a fresh submission then enters Inbox
        //    and stays pending with isModifiedSinceSubmission true across a subsequent personal edit.
        let readNewReportResult = try await reviewStore2.markRead(
            documentID: newReportID,
            expectedRevision: newReportV1Rev,
            sourceText: newReportV1
        )
        XCTAssertTrue(readNewReportResult.isApplied)
        let reviewNewReportResult = try await reviewStore2.markReviewed(
            documentID: newReportID,
            expectedRevision: newReportV1Rev
        )
        XCTAssertTrue(reviewNewReportResult.isApplied)
        XCTAssertEqual(reviewNewReportResult.documentState?.isPendingInInbox, false)

        let newReportV2 = "<html><body><h1>New Report v2</h1><p>Updated metrics</p></body></html>"
        _ = try writeUTF8(newReportV2, to: "reports/new-report.html", in: libraryRoot)

        let passiveReviewedEditOutcome = try await monitor2.rescan(libraryID: library.id, forceFullHash: true).get()
        _ = try await reviewStore2.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                from: passiveReviewedEditOutcome.snapshot,
                reconciliation: passiveReviewedEditOutcome.reconciliation,
                activeExclusions: library.exclusions
            )
        )

        let newReportV2Rev = try XCTUnwrap(passiveReviewedEditOutcome.snapshot.documents[newReportID]?.revision)
        let reviewedThenEditedRaw = await reviewStore2.documentState(for: newReportID)
        let reviewedThenEdited = try XCTUnwrap(reviewedThenEditedRaw)
        XCTAssertEqual(reviewedThenEdited.currentRevision, newReportV2Rev)
        XCTAssertEqual(reviewedThenEdited.previousRevision, newReportV1Rev)
        XCTAssertFalse(reviewedThenEdited.isCurrentRevisionRead)
        XCTAssertTrue(reviewedThenEdited.hasChangesSinceLastRead)
        XCTAssertTrue(reviewedThenEdited.canDiffSinceLastRead)
        XCTAssertFalse(
            reviewedThenEdited.isPendingInInbox,
            "Ordinary filesystem changes must never reopen Inbox for an already-reviewed document."
        )

        let retainedNewReportRaw = await reviewStore2.retainedLastReadSource(for: newReportID)
        let retainedNewReport = try XCTUnwrap(retainedNewReportRaw)
        XCTAssertEqual(retainedNewReport.revision, newReportV1Rev)
        XCTAssertEqual(retainedNewReport.text, newReportV1)
        XCTAssertFalse(retainedNewReport.matchesCurrentRevision)

        let pendingAfterReviewedEdit = await reviewStore2.documents(in: library.id, filter: .pending)
        XCTAssertEqual(pendingAfterReviewedEdit.map(\.id), [planID])

        // Re-submit newReportV2 explicitly, then perform a personal edit to newReportV3 -> stays pending & modified.
        let resubmitOutcome = try await reviewStore2.applyReviewRequest(
            documentID: newReportID,
            expectedRevision: newReportV2Rev
        )
        guard case .requested(let resubmittedState) = resubmitOutcome else {
            return XCTFail("Expected explicit review request for newReportV2 to enter Inbox, got \(resubmitOutcome)")
        }
        XCTAssertTrue(resubmittedState.isPendingInInbox)
        XCTAssertFalse(resubmittedState.isModifiedSinceSubmission)

        let newReportV3 = "<html><body><h1>New Report v3</h1><p>Personal annotation</p></body></html>"
        _ = try writeUTF8(newReportV3, to: "reports/new-report.html", in: libraryRoot)

        let personalEditAfterSubmitOutcome = try await monitor2.rescan(libraryID: library.id, forceFullHash: true).get()
        _ = try await reviewStore2.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                from: personalEditAfterSubmitOutcome.snapshot,
                reconciliation: personalEditAfterSubmitOutcome.reconciliation,
                activeExclusions: library.exclusions
            )
        )

        let newReportV3Rev = try XCTUnwrap(personalEditAfterSubmitOutcome.snapshot.documents[newReportID]?.revision)
        let personalEditedPendingRaw = await reviewStore2.documentState(for: newReportID)
        let personalEditedPending = try XCTUnwrap(personalEditedPendingRaw)
        XCTAssertEqual(personalEditedPending.currentRevision, newReportV3Rev)
        XCTAssertEqual(personalEditedPending.previousRevision, newReportV2Rev)
        XCTAssertFalse(personalEditedPending.isCurrentRevisionRead)
        XCTAssertTrue(personalEditedPending.hasChangesSinceLastRead)
        XCTAssertTrue(personalEditedPending.canDiffSinceLastRead)
        XCTAssertTrue(personalEditedPending.isPendingInInbox)
        XCTAssertTrue(personalEditedPending.isModifiedSinceSubmission)
    }

    // MARK: - Unavailable Library Preservation, Reconnect, and Exclusion Updates

    func testUnavailableLibraryNeverTreatedAsEmptyAndExclusionsClassifyCleanly() async throws {
        let workspace = try makeTempDirectory(prefix: "M2OfflineAndExclusions")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Docs", isDirectory: true)
        let parkedRoot = workspace.appendingPathComponent("DocsParked", isDirectory: true)
        let reviewDir = workspace.appendingPathComponent("Review", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Guide\n\nMain guide.\n", to: "guide.md", in: libraryRoot)
        _ = try writeUTF8("# Scratch\n\nDraft note.\n", to: "drafts/scratch.md", in: libraryRoot)

        var library = LibraryRecord(displayName: "Docs", rootPath: libraryRoot.path)
        let reviewStore = try ReviewInboxStore(storageDirectoryURL: reviewDir)
        let monitor = LibraryChangeMonitor()
        defer { Task { await monitor.shutdown() } }

        let baseOutcome = try await monitor.startMonitoring(library, baseline: nil).get()
        _ = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                from: baseOutcome.snapshot,
                activeExclusions: library.exclusions
            )
        )

        // 1. Move library folder away so it becomes unavailable -> never treated as empty!
        try FileManager.default.moveItem(at: libraryRoot, to: parkedRoot)
        let offlineResult = await monitor.rescan(libraryID: library.id, forceFullHash: true)
        guard case .failure = offlineResult else {
            return XCTFail("Expected unavailable library rescan to fail, not return an empty snapshot.")
        }
        let preservedBaseline = await monitor.baseline(for: library.id)
        XCTAssertEqual(preservedBaseline?.documents.count, 2, "Preserved baseline must not be cleared while offline.")

        try await reviewStore.markLibraryDisconnected(libraryID: library.id, reason: "Folder unavailable")
        let disconnectedState = await reviewStore.libraryState(for: library.id)
        XCTAssertEqual(disconnectedState?.connectionState.isConnected, false)

        // 2. Reconnect library to parkedRoot -> unchanged docs stay silent, zero false deletions!
        library.rootPath = parkedRoot.path
        let reconnectOutcome = try await monitor.reconnectLibrary(library, baseline: preservedBaseline).get()
        XCTAssertEqual(reconnectOutcome.reconciliation?.hasChanges, false)

        let reconnectSummary = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                from: reconnectOutcome.snapshot,
                reconciliation: reconnectOutcome.reconciliation,
                activeExclusions: library.exclusions
            )
        )
        XCTAssertTrue(reconnectSummary.reconnectedFromDisconnected)
        XCTAssertTrue(reconnectSummary.deletedDocuments.isEmpty)
        let reconnectCounts = await reviewStore.counts(in: library.id)
        XCTAssertEqual(reconnectCounts.pending, 0)

        // 3. Add "drafts" exclusion -> scratch.md becomes .excluded (NOT .deleted)
        library.exclusions.append("drafts")
        let excludedOutcome = try await monitor.updateLibrary(library).get()
        XCTAssertEqual(excludedOutcome.snapshot.sortedItems.map(\.relativePath), ["guide.md"])

        let excludedSummary = try await reviewStore.reconcile(
            ReviewSnapshotAdapter.makeReviewLibrarySnapshot(
                from: excludedOutcome.snapshot,
                reconciliation: excludedOutcome.reconciliation,
                activeExclusions: library.exclusions
            )
        )
        let scratchID = DocumentID(libraryID: library.id, relativePath: "drafts/scratch.md")
        XCTAssertEqual(excludedSummary.excludedDocuments, [scratchID])
        XCTAssertTrue(excludedSummary.deletedDocuments.isEmpty)
        let scratchState = await reviewStore.documentState(for: scratchID)
        XCTAssertEqual(scratchState?.presence, .excluded)
    }

    // MARK: - Rename Anchor Carryover, Anchor Remap on Reload, and Legacy State Decoding

    func testRenameAnchorCarryoverSwapAndReloadAnchorPreservation() throws {
        let libID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "alpha.md")
        let docB = DocumentID(libraryID: libID, relativePath: "beta.md")
        let anchorA = ReadingAnchor(headingPath: ["Alpha"], snippet: "Alpha paragraph", characterOffset: 40, scrollFraction: 0.3)
        let anchorB = ReadingAnchor(headingPath: ["Beta"], snippet: "Beta paragraph", characterOffset: 90, scrollFraction: 0.7)

        // Two-file swap preserves both anchors without clobbering
        let swapResult = LibraryRenameAnchorCarryover.carryOver(
            readingPositions: ["alpha.md": anchorA, "beta.md": anchorB],
            lastDocumentPath: "alpha.md",
            renamed: [docA: docB, docB: docA],
            libraryID: libID
        )
        XCTAssertTrue(swapResult.changed)
        XCTAssertEqual(swapResult.readingPositions["beta.md"], anchorA)
        XCTAssertEqual(swapResult.readingPositions["alpha.md"], anchorB)
        XCTAssertEqual(swapResult.lastDocumentPath, "beta.md")

        // Reload anchor preservation when an external editor inserts a section above the current paragraph
        let targetParagraph = "Target rollback paragraph that must remain anchored after reload."
        let priorMarkdown = """
        # Rollout Guide

        ## Execution

        \(targetParagraph)
        """
        let revisedMarkdown = """
        # Rollout Guide

        ## New Pre-Flight Checklist

        Added by an external editor above the paragraph the user is currently reading.

        - Verify snapshot retention
        - Confirm rollback drills

        ## Execution

        \(targetParagraph)
        """

        let priorSnapshot = AnchorDocumentSnapshot.source(text: priorMarkdown, format: .markdown)
        let targetRange = (priorMarkdown as NSString).range(of: targetParagraph)
        XCTAssertNotEqual(targetRange.location, NSNotFound)

        let priorContext = ReadingAnchorRemapper.captureContext(
            atUTF16Offset: targetRange.location,
            scrollFraction: 0.5,
            in: priorSnapshot
        )
        let revisedSnapshot = AnchorDocumentSnapshot.source(text: revisedMarkdown, format: .markdown)
        let remapped = ReadingAnchorRemapper.remap(
            context: priorContext,
            from: priorSnapshot,
            to: revisedSnapshot
        )

        let expectedRevisedRange = (revisedMarkdown as NSString).range(of: targetParagraph)
        XCTAssertEqual(remapped.utf16Offset, expectedRevisedRange.location)
        XCTAssertFalse(remapped.wasPassageRemoved)

        // Legacy M1 state.json (without libraryBaselines key) decodes cleanly
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "libraries": [],
          "selectedSidebar": { "allLibraries": {} },
          "appearance": {
            "mode": "system",
            "selectedLightThemeID": "paper",
            "selectedDarkThemeID": "midnight",
            "useExtendedLightPalette": false,
            "useExtendedDarkPalette": false,
            "customThemes": [],
            "typography": {
              "typeface": "systemSans",
              "fontSize": 16,
              "lineSpacingMultiple": 1.5,
              "columnWidth": 720
            }
          }
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AppStateSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.schemaVersion, 1)
        XCTAssertTrue(decodedLegacy.libraryBaselines.isEmpty)
    }
}
