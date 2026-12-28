import Foundation
import NeonInkCore
import XCTest

final class RevisionReviewStoreTests: XCTestCase {
    // MARK: - Helpers

    private func makeReviewState(
        documentID: DocumentID,
        revision: String,
        generation: UInt64,
        presence: ReviewDocumentPresence = .present,
        inboxReason: ReviewInboxReason = .changed
    ) -> ReviewDocumentState {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        return ReviewDocumentState(
            id: documentID,
            title: documentID.fileName,
            format: documentID.format,
            fileSize: 128,
            modifiedAt: date,
            filesystemIdentity: nil,
            presence: presence,
            origin: .addedAfterBaseline,
            inboxReason: inboxReason,
            currentRevision: revision,
            previousRevision: nil,
            baselineRevision: nil,
            revisionGeneration: generation,
            lastReadRevision: nil,
            lastReadAt: nil,
            lastReviewedRevision: nil,
            lastReviewedAt: nil,
            firstSeenAt: date,
            lastSeenAt: date,
            lastChangedAt: date,
            renamedFrom: nil,
            lastRenamedAt: nil,
            deletedAt: presence == .deleted ? date : nil,
            excludedAt: nil,
            retainedReadSource: nil,
            retainedSourceUnavailableReason: nil,
            isCurrentRevisionRead: false,
            isCurrentRevisionReviewed: false,
            status: .unread
        )
    }

    func testIndependentReaderRefreshesApprovalsAndBaselinesWithoutCleanup() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let writer = try RevisionReviewStore(stateURL: url)
        let reader = try RevisionReviewStore(stateURL: url)
        let id = DocumentID(libraryID: UUID(), relativePath: "Plan.md")
        let current = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        try await writer.captureBaselineIfNeeded(documentID: id, expected: current, current: current, sourceText: "A", trigger: .reviewStarted)
        let usage = await reader.retentionUsage()
        XCTAssertEqual(usage.snapshotCount, 1)
        try await writer.approveByHuman(documentID: id, expected: current, current: current)
        let orphan = reader.snapshotsDirectoryURL.appendingPathComponent("\(UUID().uuidString).utf8")
        try Data("keep until reopen".utf8).write(to: orphan)
        let approved = await reader.reviewSnapshot(for: id, current: current)
        XCTAssertTrue(approved.approvalStatus.isApproved)
        XCTAssertEqual(approved.baseline?.authority, current)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))

        try await writer.revokeApprovalByHuman(documentID: id, expected: current, current: current)
        let revoked = await reader.isRevisionApproved(documentID: id, current: current)
        XCTAssertFalse(revoked)
        try await writer.clearBaseline(for: id)
        let baseline = await reader.baseline(for: id)
        XCTAssertNil(baseline)
        try await writer.handleDocumentDeleted(id)
        let metadata = await reader.reconciliationMetadata(for: id)
        XCTAssertEqual(metadata?.isDeleted, true)
        try await writer.removeDocument(id)
        let tracked = await reader.hasTrackedRecord(for: id)
        XCTAssertFalse(tracked)
    }

    func testUnreadableReplacementHidesCachedApprovalAndRecoversAfterRepair() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RevisionReviewStore(stateURL: root.appendingPathComponent("state.json"))
        let id = DocumentID(libraryID: UUID(), relativePath: "Plan.md")
        let current = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        try await store.approveByHuman(documentID: id, expected: current, current: current)
        let valid = try Data(contentsOf: store.storeFileURL)
        try Data("broken".utf8).write(to: store.storeFileURL, options: .atomic)
        let stale = await store.isRevisionApproved(documentID: id, current: current)
        XCTAssertFalse(stale)
        try valid.write(to: store.storeFileURL, options: .atomic)
        let recovered = await store.isRevisionApproved(documentID: id, current: current)
        XCTAssertTrue(recovered)
    }

    func testUnchangedFirstMutationSkipsReconciliationWithAndWithoutIndex() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let empty = try RevisionReviewStore(stateURL: url)
        let id = DocumentID(libraryID: UUID(), relativePath: "Plan.md")
        try FileManager.default.createDirectory(at: empty.snapshotsDirectoryURL, withIntermediateDirectories: true)
        let orphan = empty.snapshotsDirectoryURL.appendingPathComponent("\(UUID().uuidString).utf8")
        try Data().write(to: orphan)
        try await empty.clearBaseline(for: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        let current = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        try await empty.approveByHuman(documentID: id, expected: current, current: current)
        let reopened = try RevisionReviewStore(stateURL: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        try Data().write(to: orphan)
        try await reopened.observeRevision(documentID: id, current: current)
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testInterleavedStoresPreserveDecisionsAndRejectDuplicateRenameBeforeReplay() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let first = try RevisionReviewStore(stateURL: url)
        let second = try RevisionReviewStore(stateURL: url)
        let a = DocumentID(libraryID: UUID(), relativePath: "A.md")
        let b = DocumentID(libraryID: a.libraryID, relativePath: "B.md")
        let c = DocumentID(libraryID: a.libraryID, relativePath: "C.md")
        let authA = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        let authB = DocumentRevisionAuthority(revision: sha256("B"), revisionGeneration: 2)
        for (store, id, auth, text) in [(first, a, authA, "A"), (second, b, authB, "B")] {
            try await store.captureBaselineIfNeeded(documentID: id, expected: auth, current: auth, sourceText: text, trigger: .reviewStarted)
            try await store.approveByHuman(documentID: id, expected: auth, current: auth)
        }

        let reopened = try RevisionReviewStore(stateURL: url)
        let operation = UUID()
        let original = try Data(contentsOf: reopened.storeFileURL)
        do {
            try await reopened.applyRenames([a: c, b: c], operationID: operation)
            XCTFail("Two reviews cannot move to one destination")
        } catch let error as RevisionReviewStoreError {
            XCTAssertEqual(error, .duplicateRenameDestination)
        }
        XCTAssertEqual(try Data(contentsOf: reopened.storeFileURL), original)
        for (id, auth, text) in [(a, authA, "A"), (b, authB, "B")] {
            let approved = await reopened.isRevisionApproved(documentID: id, current: auth)
            let snapshot = await reopened.baselineSnapshot(for: id)
            XCTAssertTrue(approved)
            XCTAssertEqual(snapshot?.text, text)
        }

        try await first.applyRenames([a: b, b: c], operationID: operation)
        try await second.applyRenames([a: b, b: c], operationID: operation)
        let replayed = try RevisionReviewStore(stateURL: url)
        let movedA = await replayed.baselineSnapshot(for: b)
        let movedB = await replayed.baselineSnapshot(for: c)
        XCTAssertEqual(movedA?.text, "A")
        XCTAssertEqual(movedB?.text, "B")
        try await first.clearBaseline(for: b)
        try await second.revokeApprovalByHuman(documentID: c, expected: authB, current: authB)
        let final = try RevisionReviewStore(stateURL: url)
        let cleared = await final.baseline(for: b)
        let revoked = await final.isRevisionApproved(documentID: c, current: authB)
        let retained = await final.baselineSnapshot(for: c)
        XCTAssertNil(cleared)
        XCTAssertFalse(revoked)
        XCTAssertEqual(retained?.text, "B")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: final.snapshotsDirectoryURL.path).count, 1)
    }

    func testDeletionAdvancesNewAndExistingTombstonesPastDelayedPresentObservations() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: url)
        let id = DocumentID(libraryID: UUID(), relativePath: "Plan.md")
        let original = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 3)
        try await store.approveByHuman(documentID: id, expected: original, current: original)
        let revision = sha256("B")

        for generation: UInt64 in [4, 5] {
            let deleted = makeReviewState(documentID: id, revision: revision, generation: generation, presence: .deleted)
            let result = try await store.observeDocumentState(deleted)
            XCTAssertEqual(result, .markedDeleted(id))

            let reopened = try RevisionReviewStore(stateURL: url)
            let authority = DocumentRevisionAuthority(reviewState: deleted)
            let metadata = await reopened.reconciliationMetadata(for: id)
            XCTAssertEqual(metadata?.isDeleted, true)
            XCTAssertEqual(metadata?.latestAuthority, authority)
            for reason in [ReviewInboxReason.changed, .recreated] {
                for delayedGeneration in [generation - 1, generation] {
                    let delayed = makeReviewState(documentID: id, revision: revision, generation: delayedGeneration, inboxReason: reason)
                    let replay = try await reopened.observeDocumentState(delayed)
                    XCTAssertEqual(replay, .rejected(.staleAuthority(
                        documentID: id, provided: DocumentRevisionAuthority(reviewState: delayed), lastObserved: authority
                    )))
                }
            }
            let approval = try await reopened.approveByHuman(documentID: id, expected: authority, current: authority)
            XCTAssertEqual(approval, .rejected(.documentUnavailable(documentID: id, presence: .deleted)))
        }

        let recreated = makeReviewState(documentID: id, revision: revision, generation: 6)
        let current = DocumentRevisionAuthority(reviewState: recreated)
        let result = try await store.observeDocumentState(recreated)
        XCTAssertEqual(result, .observed(current))
        let status = await store.currentApprovalStatus(for: recreated)
        XCTAssertEqual(status, .notApproved)
        let approved = try await store.approveByHuman(for: recreated, expected: current)
        XCTAssertNil(approved.rejection)

        try await store.handleDocumentDeleted(id)
        let legacy = makeReviewState(documentID: id, revision: revision, generation: 7, inboxReason: .recreated)
        let later = try await store.observeDocumentState(legacy)
        XCTAssertEqual(later, .observed(DocumentRevisionAuthority(reviewState: legacy)))
    }

    func testDelayedDeletionCannotClearRecreatedReviewAndOnlyLaterGenerationIsRevert() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: url)
        let id = DocumentID(libraryID: UUID(), relativePath: "A.md")
        let revision = sha256("A")
        let current = DocumentRevisionAuthority(revision: revision, revisionGeneration: 5)
        let older = DocumentRevisionAuthority(revision: revision, revisionGeneration: 3)
        try await store.observeRevision(documentID: id, current: older)
        try await store.handleDocumentDeleted(id)
        let delayed = try RevisionReviewStore(stateURL: url)
        try await store.handleDocumentRecreated(id, authority: current)
        try await store.captureBaselineIfNeeded(documentID: id, expected: current, current: current, sourceText: "A", trigger: .reviewStarted)
        try await store.approveByHuman(documentID: id, expected: current, current: current)
        let result = try await delayed.observeDocumentState(makeReviewState(documentID: id, revision: revision, generation: 3, presence: .deleted))
        XCTAssertEqual(result, .rejected(.staleAuthority(documentID: id, provided: older, lastObserved: current)))
        let mismatch = DocumentRevisionAuthority(revision: sha256("B"), revisionGeneration: 5)
        let conflicting = try await delayed.observeDocumentState(makeReviewState(documentID: id, revision: mismatch.revision, generation: 5, presence: .deleted))
        XCTAssertEqual(conflicting, .rejected(.staleAuthority(documentID: id, provided: mismatch, lastObserved: current)))
        let invalid = try await delayed.observeDocumentState(makeReviewState(documentID: id, revision: " ", generation: 6, presence: .deleted))
        XCTAssertEqual(invalid, .rejected(.invalidRevision(" ")))
        let reopened = try RevisionReviewStore(stateURL: url)
        let approved = await reopened.isRevisionApproved(documentID: id, current: current)
        let retained = await reopened.baselineSnapshot(for: id)
        XCTAssertTrue(approved)
        XCTAssertEqual(retained?.text, "A")
        for candidate in [older, current, DocumentRevisionAuthority(revision: revision, revisionGeneration: 7)] {
            let comparison = await reopened.compareAgainstBaseline(documentID: id, current: candidate, currentSourceText: "A")
            let snapshot = await reopened.reviewSnapshot(for: id, current: candidate)
            XCTAssertEqual(comparison.revertedToBaselineContent, candidate.revisionGeneration == 7)
            XCTAssertEqual(snapshot.hasRevertedToBaselineContent, candidate.revisionGeneration == 7)
        }
        let deleted = try await reopened.observeDocumentState(makeReviewState(documentID: id, revision: revision, generation: 5, presence: .deleted))
        XCTAssertEqual(deleted, .markedDeleted(id))
        let after = try RevisionReviewStore(stateURL: url)
        let snapshot = await after.reviewSnapshot(for: id, current: current)
        XCTAssertNil(snapshot.baseline)
        XCTAssertEqual(snapshot.approvalStatus, .documentUnavailable(.deleted))
    }

    // MARK: - 1. Storage Isolation & Library Read-Only Guarantee

    func testStorageLivesOutsideLibrariesAndBesideStateURL() async throws {
        let appDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewAppDir")
        let libraryDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewUserLib")

        let planURL = libraryDir.appendingPathComponent("migration-plan.md")
        let planText = "# Migration Plan\n\nInitial draft.\n"
        try Data(planText.utf8).write(to: planURL, options: .atomic)
        let libraryBefore = try snapshotDirectoryInventory(at: libraryDir)

        let stateURL = appDir.appendingPathComponent("state.json", isDirectory: false)
        let store = try RevisionReviewStore(stateURL: stateURL)

        XCTAssertEqual(store.stateURL, stateURL.standardizedFileURL)
        XCTAssertEqual(
            store.storageDirectoryURL,
            appDir.appendingPathComponent("RevisionReview", isDirectory: true).standardizedFileURL
        )
        XCTAssertEqual(
            store.storeFileURL,
            appDir.appendingPathComponent("RevisionReview/state.json", isDirectory: false).standardizedFileURL
        )
        XCTAssertEqual(
            store.snapshotsDirectoryURL,
            appDir.appendingPathComponent("RevisionReview/snapshots", isDirectory: true).standardizedFileURL
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "migration-plan.md")
        let auth = DocumentRevisionAuthority(revision: sha256(planText), revisionGeneration: 0)

        let capture = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: auth,
            current: auth,
            sourceText: planText,
            trigger: .reviewStarted
        )
        guard case .captured = capture else {
            return XCTFail("Expected .captured, got \(capture)")
        }

        let approve = try await store.approveByHuman(documentID: docID, expected: auth, current: auth)
        guard case .approved = approve else {
            return XCTFail("Expected .approved, got \(approve)")
        }

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stateURL.path),
            "RevisionReviewStore must not write to app state.json itself"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.storeFileURL.path))
        let snapshotFiles = try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)
        XCTAssertEqual(snapshotFiles.count, 1)

        let libraryAfter = try snapshotDirectoryInventory(at: libraryDir)
        XCTAssertEqual(libraryBefore, libraryAfter, "User library directory must remain strictly untouched")
    }

    // MARK: - 2. Pinning Original Baseline, Multi-Revision Comparison & Explicit Advance

    func testPinOriginalBaselineAcrossMultipleRevisionsAndExplicitAdvanceOnly() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: stateURL)

        let docID = DocumentID(libraryID: UUID(), relativePath: "plans/migration.md")
        let v1 = """
        # Migration Plan

        ## Rollout
        Run database schema upgrade in place.
        """
        let v2 = """
        # Migration Plan

        ## Rollout
        Run database schema upgrade in place.

        ## Rollback
        Restore snapshot before switching traffic.
        """
        let v3 = """
        # Migration Plan

        ## Rollout
        Run database schema upgrade with blue-green cutover.

        ## Rollback
        Restore snapshot before switching traffic and verify checksums.
        """

        let auth1 = DocumentRevisionAuthority(revision: sha256(v1), revisionGeneration: 0)
        let auth2 = DocumentRevisionAuthority(revision: sha256(v2), revisionGeneration: 1)
        let auth3 = DocumentRevisionAuthority(revision: sha256(v3), revisionGeneration: 2)
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)
        let t4 = Date(timeIntervalSince1970: 1_700_000_400)

        // Starting review pins v1 as the original version under review.
        let firstCapture = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: auth1,
            current: auth1,
            sourceText: v1,
            trigger: .reviewStarted,
            at: t1
        )
        guard case .captured(let meta1) = firstCapture else {
            return XCTFail("Expected .captured, got \(firstCapture)")
        }
        XCTAssertEqual(meta1.authority, auth1)
        XCTAssertEqual(meta1.trigger, .reviewStarted)
        XCTAssertEqual(meta1.capturedAt, t1)

        // Leaving a comment on v1 preserves the original baseline untouched.
        let commentOnV1 = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: auth1,
            current: auth1,
            sourceText: v1,
            trigger: .commentCreated,
            at: t2
        )
        guard case .keptExisting(let kept1) = commentOnV1 else {
            return XCTFail("Expected .keptExisting, got \(commentOnV1)")
        }
        XCTAssertEqual(kept1, meta1)

        // Agent revises to v2; leaving another comment on v2 STILL keeps v1 as the review baseline.
        let commentOnV2 = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: auth2,
            current: auth2,
            sourceText: v2,
            trigger: .commentCreated,
            at: t3
        )
        guard case .keptExisting(let kept2) = commentOnV2 else {
            return XCTFail("Expected .keptExisting, got \(commentOnV2)")
        }
        XCTAssertEqual(kept2.authority, auth1)

        // Agent revises again to v3; comparing v3 compares against original v1 (two revisions back).
        let comparison = await store.compareAgainstBaseline(
            documentID: docID,
            current: auth3,
            currentSourceText: v3
        )
        XCTAssertTrue(comparison.canDisplayDiff)
        XCTAssertTrue(comparison.hasChangesSinceBaseline)
        XCTAssertFalse(comparison.matchesBaselineAuthority)
        XCTAssertFalse(comparison.revertedToBaselineContent)
        XCTAssertEqual(comparison.baseline?.authority, auth1)
        XCTAssertEqual(comparison.baselineText, v1)
        let diff = try XCTUnwrap(comparison.diff)
        XCTAssertEqual(diff.format, .markdown)
        XCTAssertTrue(diff.summary.hasChanges)
        XCTAssertGreaterThan(diff.summary.addedLines, 0)
        XCTAssertFalse(diff.hunks.isEmpty)

        // Combined snapshot reflects pinned baseline + changes since baseline + not yet approved.
        let reviewSummary = await store.reviewSnapshot(for: docID, current: auth3)
        XCTAssertTrue(reviewSummary.hasChangesSinceBaseline)
        XCTAssertFalse(reviewSummary.hasRevertedToBaselineContent)
        XCTAssertEqual(reviewSummary.baseline?.authority, auth1)
        XCTAssertEqual(reviewSummary.approvalStatus, .notApproved)

        // Explicit advance moves the baseline to v3 and removes the old v1 snapshot file.
        let beforeSnapshots = try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)
        XCTAssertEqual(beforeSnapshots.count, 1)

        let advance = try await store.advanceBaseline(
            documentID: docID,
            expected: auth3,
            current: auth3,
            sourceText: v3,
            at: t4
        )
        guard case .advanced(let advancedMeta) = advance else {
            return XCTFail("Expected .advanced, got \(advance)")
        }
        XCTAssertEqual(advancedMeta.authority, auth3)
        XCTAssertEqual(advancedMeta.trigger, .explicitAdvance)

        let afterSnapshots = try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)
        XCTAssertEqual(afterSnapshots.count, 1)
        XCTAssertNotEqual(beforeSnapshots, afterSnapshots)

        let postAdvanceCompare = await store.compareAgainstBaseline(
            documentID: docID,
            current: auth3,
            currentSourceText: v3
        )
        XCTAssertTrue(postAdvanceCompare.canDisplayDiff)
        XCTAssertTrue(postAdvanceCompare.matchesBaselineAuthority)
        XCTAssertFalse(postAdvanceCompare.hasChangesSinceBaseline)
        XCTAssertEqual(postAdvanceCompare.diff?.summary.hasChanges, false)
    }

    // MARK: - 3. HTML Report Baseline, DocumentDiffLimits & Bounded Retention Policy

    func testBaselineResultsKeepTheCallersUnicodePathSpelling() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try RevisionReviewStore(stateURL: root.appendingPathComponent("state.json"))
        let composed = DocumentID(libraryID: UUID(), relativePath: "caf\u{E9}.md")
        let decomposed = DocumentID(libraryID: composed.libraryID, relativePath: "cafe\u{301}.md")
        let current = DocumentRevisionAuthority(revision: sha256("A"), revisionGeneration: 1)
        try await store.observeRevision(documentID: composed, current: current)

        // Swift treats both spellings as equal, so compare their bytes.
        let capture = try await store.captureBaselineIfNeeded(
            documentID: decomposed, expected: current, current: current, sourceText: "A", trigger: .reviewStarted
        )
        guard case .captured(let captured) = capture else { return XCTFail("Expected .captured, got \(capture)") }
        XCTAssertEqual(Array(captured.documentID.relativePath.utf8), Array("cafe\u{301}.md".utf8))
        let advance = try await store.advanceBaseline(documentID: decomposed, expected: current, current: current, sourceText: "A")
        guard case .advanced(let advanced) = advance else { return XCTFail("Expected .advanced, got \(advance)") }
        XCTAssertEqual(Array(advanced.documentID.relativePath.utf8), Array("cafe\u{301}.md".utf8))
    }

    func testHTMLReportComparisonAndBoundedRetention() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")

        let htmlV1 = """
        <!doctype html>
        <html>
        <body>
        <h1>Benchmark Report</h1>
        <p>Throughput: 1200 ops/sec</p>
        </body>
        </html>
        """
        let htmlV2 = """
        <!doctype html>
        <html>
        <body>
        <h1>Benchmark Report</h1>
        <p>Throughput: 2450 ops/sec</p>
        <h2>Latency</h2>
        <p>p99: 4.2ms</p>
        </body>
        </html>
        """

        let store = try RevisionReviewStore(stateURL: stateURL)
        let libID = UUID()
        let reportID = DocumentID(libraryID: libID, relativePath: "reports/benchmark.html")
        let auth1 = DocumentRevisionAuthority(revision: sha256(htmlV1), revisionGeneration: 0)
        let auth2 = DocumentRevisionAuthority(revision: sha256(htmlV2), revisionGeneration: 1)

        _ = try await store.captureBaselineIfNeeded(
            documentID: reportID,
            expected: auth1,
            current: auth1,
            sourceText: htmlV1,
            trigger: .commentCreated
        )

        let comparison = await store.compareAgainstBaseline(
            documentID: reportID,
            current: auth2,
            currentSourceText: htmlV2
        )
        XCTAssertTrue(comparison.canDisplayDiff)
        XCTAssertEqual(comparison.format, .html)
        let diff = try XCTUnwrap(comparison.diff)
        XCTAssertEqual(diff.format, .html)
        XCTAssertTrue(diff.summary.hasChanges)
        XCTAssertFalse(diff.hunks.isEmpty)

        // DocumentDiffLimits passthrough triggers bounded fallback when exceeded.
        let largeHTMLV2 = String(repeating: "<p>row</p>\n", count: 200)
        let boundedCompare = await store.compareAgainstBaseline(
            documentID: reportID,
            current: DocumentRevisionAuthority(revision: sha256(largeHTMLV2), revisionGeneration: 2),
            currentSourceText: largeHTMLV2,
            limits: DocumentDiffLimits(maxInputBytes: 1_024)
        )
        XCTAssertTrue(boundedCompare.canDisplayDiff)
        XCTAssertEqual(boundedCompare.diff?.isBoundedFallback, true)

        // Test nil sourceText pins authority with .notCaptured.
        let binaryFallbackDoc = DocumentID(libraryID: libID, relativePath: "huge.md")
        let binaryAuth = DocumentRevisionAuthority(revision: sha256("huge"), revisionGeneration: 0)
        let nilCapture = try await store.captureBaselineIfNeeded(
            documentID: binaryFallbackDoc,
            expected: binaryAuth,
            current: binaryAuth,
            sourceText: nil,
            trigger: .reviewStarted
        )
        guard case .captured(let nilMeta) = nilCapture else {
            return XCTFail("Expected .captured for nil sourceText")
        }
        XCTAssertFalse(nilMeta.hasRetainedSnapshot)
        XCTAssertEqual(nilMeta.snapshotUnavailableReason, .notCaptured)
        XCTAssertEqual(nilMeta.authority, binaryAuth)
        let reopenedStore = try RevisionReviewStore(stateURL: stateURL)
        let reopenedNilMeta = await reopenedStore.baseline(for: binaryFallbackDoc)
        XCTAssertEqual(reopenedNilMeta?.authority, binaryAuth)
        XCTAssertEqual(reopenedNilMeta?.hasRetainedSnapshot, false)
        XCTAssertEqual(reopenedNilMeta?.snapshotUnavailableReason, .notCaptured)

        // Test tight bounded retention policy (per-document limit, snapshot count limit, oldest-captured-first
        // eviction & age expiry). All three captures fit the byte budget, so only the count limit can evict one.
        let boundedDir = try makeTempDirectory(prefix: "RevisionReviewBounded")
        defer { try? FileManager.default.removeItem(at: boundedDir) }
        let boundedStateURL = boundedDir.appendingPathComponent("state.json")
        let policy = RevisionReviewRetentionPolicy(
            maxBytesPerDocument: 100,
            maxTotalBytes: 200,
            maxSnapshotCount: 2,
            maxSnapshotAge: 60
        )
        let boundedStore = try RevisionReviewStore(stateURL: boundedStateURL, retentionPolicy: policy)

        let docA = DocumentID(libraryID: libID, relativePath: "a.md")
        let docB = DocumentID(libraryID: libID, relativePath: "b.md")
        let docC = DocumentID(libraryID: libID, relativePath: "c.md")
        let docOversized = DocumentID(libraryID: libID, relativePath: "oversized.html")

        let text60 = String(repeating: "a", count: 60)
        let text65 = String(repeating: "b", count: 65)
        let text70 = String(repeating: "c", count: 70)
        let text120 = String(repeating: "x", count: 120)

        let t0 = Date(timeIntervalSince1970: 1_700_001_000)

        // Store A (60B) and B (65B) -> total 125B <= 200B, count 2 <= 2.
        let authA = DocumentRevisionAuthority(revision: sha256(text60), revisionGeneration: 0)
        let authB = DocumentRevisionAuthority(revision: sha256(text65), revisionGeneration: 0)
        let authC = DocumentRevisionAuthority(revision: sha256(text70), revisionGeneration: 0)

        _ = try await boundedStore.captureBaselineIfNeeded(
            documentID: docA,
            expected: authA,
            current: authA,
            sourceText: text60,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(1)
        )
        _ = try await boundedStore.approveByHuman(
            documentID: docA,
            expected: authA,
            current: authA,
            at: t0.addingTimeInterval(1)
        )
        _ = try await boundedStore.captureBaselineIfNeeded(
            documentID: docB,
            expected: authB,
            current: authB,
            sourceText: text65,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(2)
        )

        // Comparing A after capturing B must not change their eviction order.
        let recentComparison = await boundedStore.compareAgainstBaseline(
            documentID: docA, current: authA, currentSourceText: text60
        )
        XCTAssertEqual(recentComparison.baselineText, text60)

        // Oversized doc records metadata + unavailable reason without evicting the snapshots already retained.
        let oversizedAuth = DocumentRevisionAuthority(revision: sha256(text120), revisionGeneration: 0)
        let oversizedResult = try await boundedStore.captureBaselineIfNeeded(
            documentID: docOversized,
            expected: oversizedAuth,
            current: oversizedAuth,
            sourceText: text120,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(2.5)
        )
        guard case .captured(let overMeta) = oversizedResult else {
            return XCTFail("Expected .captured metadata for oversized document")
        }
        XCTAssertFalse(overMeta.hasRetainedSnapshot)
        XCTAssertEqual(
            overMeta.snapshotUnavailableReason,
            .exceedsPerDocumentLimit(actualBytes: 120, limitBytes: 100)
        )
        let usageAfterOversized = await boundedStore.retentionUsage()
        XCTAssertEqual(usageAfterOversized.snapshotCount, 2)
        XCTAssertEqual(usageAfterOversized.totalBytes, 125)
        let retainedA = await boundedStore.baselineSnapshot(for: docA)
        let retainedB = await boundedStore.baselineSnapshot(for: docB)
        XCTAssertEqual(retainedA?.text, text60)
        XCTAssertEqual(retainedB?.text, text65)

        // Store C (70B) -> 195B fits the byte budget, but three snapshots exceed maxSnapshotCount (2), so A is evicted.
        _ = try await boundedStore.captureBaselineIfNeeded(
            documentID: docC,
            expected: authC,
            current: authC,
            sourceText: text70,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(3)
        )

        let usage = await boundedStore.retentionUsage()
        XCTAssertEqual(usage.snapshotCount, 2)
        XCTAssertEqual(usage.totalBytes, 135)

        let metaA = await boundedStore.baseline(for: docA)
        XCTAssertEqual(metaA?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(metaA?.authority.revision, sha256(text60))
        // Evicting A's baseline snapshot must NEVER invalidate A's human approval!
        let approvalA = await boundedStore.currentApprovalStatus(for: docA, current: authA)
        XCTAssertTrue(approvalA.isApproved)

        // Age expiry check: capturing a new baseline after >60s expires B & C snapshots.
        let docD = DocumentID(libraryID: libID, relativePath: "d.md")
        let authD = DocumentRevisionAuthority(revision: sha256("small"), revisionGeneration: 0)
        _ = try await boundedStore.captureBaselineIfNeeded(
            documentID: docD,
            expected: authD,
            current: authD,
            sourceText: "small",
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(120)
        )
        let metaB = await boundedStore.baseline(for: docB)
        XCTAssertEqual(metaB?.snapshotUnavailableReason, .expired)
        let finalUsage = await boundedStore.retentionUsage()
        XCTAssertEqual(finalUsage.snapshotCount, 1)
    }

    func testSameAndMultiLibraryRetentionDeterministicEvictionsFileDeletionReopenAndPostExpiry() async throws {
        let appDir = try makeTempDirectory(prefix: "RevisionReviewRetention")
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")

        let policy = RevisionReviewRetentionPolicy(
            maxBytesPerDocument: 100,
            maxTotalBytes: 150,
            maxSnapshotCount: 4,
            maxSnapshotAge: 60
        )
        let store = try RevisionReviewStore(stateURL: stateURL, retentionPolicy: policy)

        let lib1 = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let lib2 = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let t0 = Date(timeIntervalSince1970: 1_700_002_000)

        let doc1A = DocumentID(libraryID: lib1, relativePath: "a.md")
        let doc1B = DocumentID(libraryID: lib1, relativePath: "b.md")
        let doc1C = DocumentID(libraryID: lib1, relativePath: "c.md")
        let doc1D = DocumentID(libraryID: lib1, relativePath: "d.md")
        let doc1E = DocumentID(libraryID: lib1, relativePath: "e.md")
        let doc2A = DocumentID(libraryID: lib2, relativePath: "a.md")
        let doc2B = DocumentID(libraryID: lib2, relativePath: "b.md")
        let doc2C = DocumentID(libraryID: lib2, relativePath: "c.md")

        let text1A = String(repeating: "1", count: 40)
        let text1B = String(repeating: "2", count: 45)
        let text2A = String(repeating: "3", count: 50)
        let text1C = String(repeating: "4", count: 95)
        let text2AV2 = String(repeating: "5", count: 60)
        let text2B = String(repeating: "6", count: 50)
        let text2BV2 = String(repeating: "7", count: 95)
        let text1D = String(repeating: "8", count: 40)
        let text1DV2 = String(repeating: "9", count: 30)
        let text1E = String(repeating: "e", count: 80)
        let text2C = String(repeating: "f", count: 70)

        let auth1A = DocumentRevisionAuthority(revision: sha256(text1A), revisionGeneration: 0)
        let auth1B = DocumentRevisionAuthority(revision: sha256(text1B), revisionGeneration: 0)
        let auth2A = DocumentRevisionAuthority(revision: sha256(text2A), revisionGeneration: 0)
        let auth1C = DocumentRevisionAuthority(revision: sha256(text1C), revisionGeneration: 0)
        let auth2AV2 = DocumentRevisionAuthority(revision: sha256(text2AV2), revisionGeneration: 1)
        let auth2B = DocumentRevisionAuthority(revision: sha256(text2B), revisionGeneration: 0)
        let auth2BV2 = DocumentRevisionAuthority(revision: sha256(text2BV2), revisionGeneration: 1)
        let auth1D = DocumentRevisionAuthority(revision: sha256(text1D), revisionGeneration: 0)
        let auth1DV2 = DocumentRevisionAuthority(revision: sha256(text1DV2), revisionGeneration: 1)
        let auth1E = DocumentRevisionAuthority(revision: sha256(text1E), revisionGeneration: 0)
        let auth2C = DocumentRevisionAuthority(revision: sha256(text2C), revisionGeneration: 0)

        func snapshotFilesOnDisk() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path))
        }

        // 1. Capture three snapshots at the identical timestamp t0 across two libraries (40 + 45 + 50 = 135B).
        _ = try await store.captureBaselineIfNeeded(
            documentID: doc1A, expected: auth1A, current: auth1A, sourceText: text1A, trigger: .reviewStarted, at: t0
        )
        _ = try await store.approveByHuman(documentID: doc1A, expected: auth1A, current: auth1A, at: t0)
        let filesAfter1A = try snapshotFilesOnDisk()
        let file1A = try XCTUnwrap(filesAfter1A.first)

        _ = try await store.captureBaselineIfNeeded(
            documentID: doc1B, expected: auth1B, current: auth1B, sourceText: text1B, trigger: .commentCreated, at: t0
        )
        _ = try await store.approveByHuman(documentID: doc1B, expected: auth1B, current: auth1B, at: t0)
        let filesAfter1B = try snapshotFilesOnDisk()
        let file1B = try XCTUnwrap(filesAfter1B.subtracting([file1A]).first)

        _ = try await store.captureBaselineIfNeeded(
            documentID: doc2A, expected: auth2A, current: auth2A, sourceText: text2A, trigger: .reviewStarted, at: t0
        )
        _ = try await store.approveByHuman(documentID: doc2A, expected: auth2A, current: auth2A, at: t0)
        let filesAfter2A = try snapshotFilesOnDisk()
        let file2A = try XCTUnwrap(filesAfter2A.subtracting([file1A, file1B]).first)

        // 2. Simultaneous deterministic eviction: 95B in lib1 forces evicting lib1/a.md and lib1/b.md
        //    (same timestamp, ordered by libKey then relativePath), keeping lib2/a.md (50B) + lib1/c.md (95B) = 145B.
        _ = try await store.captureBaselineIfNeeded(
            documentID: doc1C,
            expected: auth1C,
            current: auth1C,
            sourceText: text1C,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(1)
        )

        let usageAfterSimultaneous = await store.retentionUsage()
        XCTAssertEqual(usageAfterSimultaneous.snapshotCount, 2)
        XCTAssertEqual(usageAfterSimultaneous.totalBytes, 145)

        let meta1A = await store.baseline(for: doc1A)
        let meta1B = await store.baseline(for: doc1B)
        XCTAssertEqual(meta1A?.authority, auth1A)
        XCTAssertEqual(meta1A?.trigger, .reviewStarted)
        XCTAssertEqual(meta1A?.capturedAt, t0)
        XCTAssertNil(meta1A?.snapshotByteCount)
        XCTAssertEqual(meta1A?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(meta1B?.authority, auth1B)
        XCTAssertEqual(meta1B?.trigger, .commentCreated)
        XCTAssertEqual(meta1B?.capturedAt, t0)
        XCTAssertNil(meta1B?.snapshotByteCount)
        XCTAssertEqual(meta1B?.snapshotUnavailableReason, .evictedForBudget)

        let compare1A = await store.compareAgainstBaseline(documentID: doc1A, current: auth1A, currentSourceText: text1A)
        XCTAssertFalse(compare1A.canDisplayDiff)
        XCTAssertEqual(compare1A.unavailableReason, .evictedForBudget)
        let snap1A = await store.baselineSnapshot(for: doc1A)
        let snap1B = await store.baselineSnapshot(for: doc1B)
        let snap2A = await store.baselineSnapshot(for: doc2A)
        let snap1C = await store.baselineSnapshot(for: doc1C)
        XCTAssertNil(snap1A)
        XCTAssertNil(snap1B)
        XCTAssertEqual(snap2A?.text, text2A)
        XCTAssertEqual(snap1C?.text, text1C)

        let approved1A = await store.isRevisionApproved(documentID: doc1A, current: auth1A)
        let approved1B = await store.isRevisionApproved(documentID: doc1B, current: auth1B)
        let approved2A = await store.isRevisionApproved(documentID: doc2A, current: auth2A)
        XCTAssertTrue(approved1A)
        XCTAssertTrue(approved1B)
        XCTAssertTrue(approved2A)

        let filesAfterSimultaneous = try snapshotFilesOnDisk()
        XCTAssertEqual(filesAfterSimultaneous.count, 2)
        XCTAssertFalse(filesAfterSimultaneous.contains(file1A))
        XCTAssertFalse(filesAfterSimultaneous.contains(file1B))
        XCTAssertTrue(filesAfterSimultaneous.contains(file2A))
        let file1C = try XCTUnwrap(filesAfterSimultaneous.subtracting([file2A]).first)

        // 3. Multi-library & same-library eviction via advanceBaseline deletes replaced and evicted files.
        _ = try await store.advanceBaseline(
            documentID: doc2A,
            expected: auth2AV2,
            current: auth2AV2,
            sourceText: text2AV2,
            at: t0.addingTimeInterval(2)
        )
        _ = try await store.approveByHuman(
            documentID: doc2A, expected: auth2AV2, current: auth2AV2, at: t0.addingTimeInterval(2)
        )
        let filesAfterCrossLibAdvance = try snapshotFilesOnDisk()
        XCTAssertEqual(filesAfterCrossLibAdvance.count, 1)
        XCTAssertFalse(filesAfterCrossLibAdvance.contains(file2A))
        XCTAssertFalse(filesAfterCrossLibAdvance.contains(file1C))
        let file2AV2 = try XCTUnwrap(filesAfterCrossLibAdvance.first)
        let meta1C = await store.baseline(for: doc1C)
        XCTAssertEqual(meta1C?.snapshotUnavailableReason, .evictedForBudget)

        _ = try await store.captureBaselineIfNeeded(
            documentID: doc2B,
            expected: auth2B,
            current: auth2B,
            sourceText: text2B,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(3)
        )
        let filesAfter2B = try snapshotFilesOnDisk()
        let file2B = try XCTUnwrap(filesAfter2B.subtracting([file2AV2]).first)

        // Same-library advanceBaseline on lib2/b.md (95B) evicts lib2/a.md (60B) and deletes both old files.
        _ = try await store.advanceBaseline(
            documentID: doc2B,
            expected: auth2BV2,
            current: auth2BV2,
            sourceText: text2BV2,
            at: t0.addingTimeInterval(4)
        )
        _ = try await store.approveByHuman(
            documentID: doc2B, expected: auth2BV2, current: auth2BV2, at: t0.addingTimeInterval(4)
        )
        let filesAfterSameLibAdvance = try snapshotFilesOnDisk()
        XCTAssertEqual(filesAfterSameLibAdvance.count, 1)
        XCTAssertFalse(filesAfterSameLibAdvance.contains(file2B))
        XCTAssertFalse(filesAfterSameLibAdvance.contains(file2AV2))
        let file2BV2 = try XCTUnwrap(filesAfterSameLibAdvance.first)

        // 4. Re-open preserves persisted evictions, metadata, approvals, and disk usage cleanly.
        let reopenedAfterEviction = try RevisionReviewStore(stateURL: stateURL, retentionPolicy: policy)
        let usageReopenedEviction = await reopenedAfterEviction.retentionUsage()
        XCTAssertEqual(usageReopenedEviction.snapshotCount, 1)
        XCTAssertEqual(usageReopenedEviction.totalBytes, 95)

        let reopenedMeta1A = await reopenedAfterEviction.baseline(for: doc1A)
        let reopenedMeta1B = await reopenedAfterEviction.baseline(for: doc1B)
        let reopenedMeta1C = await reopenedAfterEviction.baseline(for: doc1C)
        let reopenedMeta2A = await reopenedAfterEviction.baseline(for: doc2A)
        XCTAssertEqual(reopenedMeta1A?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(reopenedMeta1B?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(reopenedMeta1C?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(reopenedMeta2A?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(reopenedMeta2A?.authority, auth2AV2)

        let reopenedApproved1A = await reopenedAfterEviction.isRevisionApproved(documentID: doc1A, current: auth1A)
        let reopenedApproved2A = await reopenedAfterEviction.isRevisionApproved(documentID: doc2A, current: auth2AV2)
        let reopenedSnap2B = await reopenedAfterEviction.baselineSnapshot(for: doc2B)
        XCTAssertTrue(reopenedApproved1A)
        XCTAssertTrue(reopenedApproved2A)
        XCTAssertEqual(reopenedSnap2B?.text, text2BV2)

        // 5. Expiry across same-library and multi-library snapshots, file deletion, and retention once expired.
        _ = try await reopenedAfterEviction.captureBaselineIfNeeded(
            documentID: doc1D,
            expected: auth1D,
            current: auth1D,
            sourceText: text1D,
            trigger: .commentCreated,
            at: t0.addingTimeInterval(5)
        )
        _ = try await reopenedAfterEviction.approveByHuman(
            documentID: doc1D, expected: auth1D, current: auth1D, at: t0.addingTimeInterval(5)
        )
        let filesAfter1D = try snapshotFilesOnDisk()
        let file1D = try XCTUnwrap(filesAfter1D.subtracting([file2BV2]).first)

        // Capture lib1/e.md (80B) after >60s: expires both same-library lib1/d.md and cross-library lib2/b.md.
        _ = try await reopenedAfterEviction.captureBaselineIfNeeded(
            documentID: doc1E,
            expected: auth1E,
            current: auth1E,
            sourceText: text1E,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(100)
        )

        let usageAfterExpiry = await reopenedAfterEviction.retentionUsage()
        XCTAssertEqual(usageAfterExpiry.snapshotCount, 1)
        XCTAssertEqual(usageAfterExpiry.totalBytes, 80)

        let expiredMeta1D = await reopenedAfterEviction.baseline(for: doc1D)
        let expiredMeta2B = await reopenedAfterEviction.baseline(for: doc2B)
        let stillEvictedMeta1A = await reopenedAfterEviction.baseline(for: doc1A)
        XCTAssertEqual(expiredMeta1D?.snapshotUnavailableReason, .expired)
        XCTAssertEqual(expiredMeta1D?.authority, auth1D)
        XCTAssertEqual(expiredMeta2B?.snapshotUnavailableReason, .expired)
        XCTAssertEqual(expiredMeta2B?.authority, auth2BV2)
        XCTAssertEqual(stillEvictedMeta1A?.snapshotUnavailableReason, .evictedForBudget)

        let compareExpired1D = await reopenedAfterEviction.compareAgainstBaseline(
            documentID: doc1D, current: auth1D, currentSourceText: text1D
        )
        XCTAssertFalse(compareExpired1D.canDisplayDiff)
        XCTAssertEqual(compareExpired1D.unavailableReason, .expired)

        let approved1DAfterExpiry = await reopenedAfterEviction.isRevisionApproved(documentID: doc1D, current: auth1D)
        let approved2BAfterExpiry = await reopenedAfterEviction.isRevisionApproved(documentID: doc2B, current: auth2BV2)
        XCTAssertTrue(approved1DAfterExpiry)
        XCTAssertTrue(approved2BAfterExpiry)

        let filesAfterExpiry = try snapshotFilesOnDisk()
        XCTAssertEqual(filesAfterExpiry.count, 1)
        XCTAssertFalse(filesAfterExpiry.contains(file1D))
        XCTAssertFalse(filesAfterExpiry.contains(file2BV2))
        let file1E = try XCTUnwrap(filesAfterExpiry.first)

        // Once expired, freed budget allows capturing lib2/c.md (70B) alongside lib1/e.md (80B) = 150B without eviction.
        _ = try await reopenedAfterEviction.captureBaselineIfNeeded(
            documentID: doc2C,
            expected: auth2C,
            current: auth2C,
            sourceText: text2C,
            trigger: .reviewStarted,
            at: t0.addingTimeInterval(101)
        )
        let usageAfterReclaim = await reopenedAfterEviction.retentionUsage()
        XCTAssertEqual(usageAfterReclaim.snapshotCount, 2)
        XCTAssertEqual(usageAfterReclaim.totalBytes, 150)

        // Re-open after expiry and verify persisted reasons (not degraded to .missingFromStorage), approvals, and files.
        let reopenedAfterExpiry = try RevisionReviewStore(stateURL: stateURL, retentionPolicy: policy)
        let reopenedExpiryUsage = await reopenedAfterExpiry.retentionUsage()
        XCTAssertEqual(reopenedExpiryUsage.snapshotCount, 2)
        XCTAssertEqual(reopenedExpiryUsage.totalBytes, 150)
        let reopenedExpired1D = await reopenedAfterExpiry.baseline(for: doc1D)
        let reopenedExpired2B = await reopenedAfterExpiry.baseline(for: doc2B)
        let reopenedEvicted1A = await reopenedAfterExpiry.baseline(for: doc1A)
        let reopenedSnap1E = await reopenedAfterExpiry.baselineSnapshot(for: doc1E)
        let reopenedSnap2C = await reopenedAfterExpiry.baselineSnapshot(for: doc2C)
        XCTAssertEqual(reopenedExpired1D?.snapshotUnavailableReason, .expired)
        XCTAssertEqual(reopenedExpired2B?.snapshotUnavailableReason, .expired)
        XCTAssertEqual(reopenedEvicted1A?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(reopenedSnap1E?.text, text1E)
        XCTAssertEqual(reopenedSnap2C?.text, text2C)
        let reopenedApproved1D = await reopenedAfterExpiry.isRevisionApproved(documentID: doc1D, current: auth1D)
        let reopenedApproved2B = await reopenedAfterExpiry.isRevisionApproved(documentID: doc2B, current: auth2BV2)
        XCTAssertTrue(reopenedApproved1D)
        XCTAssertTrue(reopenedApproved2B)

        // Explicitly advancing an expired document cleanly recovers retention and enforces budget on peers.
        let recovered1D = try await reopenedAfterExpiry.advanceBaseline(
            documentID: doc1D,
            expected: auth1DV2,
            current: auth1DV2,
            sourceText: text1DV2,
            at: t0.addingTimeInterval(102)
        )
        guard case .advanced(let recoveredMeta1D) = recovered1D else {
            return XCTFail("Expected .advanced when recovering expired baseline, got \(recovered1D)")
        }
        XCTAssertTrue(recoveredMeta1D.hasRetainedSnapshot)
        XCTAssertNil(recoveredMeta1D.snapshotUnavailableReason)
        let recoveredSnap1D = await reopenedAfterExpiry.baselineSnapshot(for: doc1D)
        let evictedMeta1E = await reopenedAfterExpiry.baseline(for: doc1E)
        XCTAssertEqual(recoveredSnap1D?.text, text1DV2)
        XCTAssertEqual(evictedMeta1E?.snapshotUnavailableReason, .evictedForBudget)
        let finalRecoveredUsage = await reopenedAfterExpiry.retentionUsage()
        XCTAssertEqual(finalRecoveredUsage.snapshotCount, 2)
        XCTAssertEqual(finalRecoveredUsage.totalBytes, 100)
        let finalFiles = try snapshotFilesOnDisk()
        XCTAssertEqual(finalFiles.count, 2)
        XCTAssertFalse(finalFiles.contains(file1E))
    }

    func testRetentionTieInOneLibraryEvictsTheFirstPathOnly() async throws {
        let appDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewTie")
        let store = try RevisionReviewStore(
            stateURL: appDir.appendingPathComponent("state.json"),
            retentionPolicy: RevisionReviewRetentionPolicy(maxBytesPerDocument: 100, maxTotalBytes: 150, maxSnapshotCount: 4)
        )
        let libraryID = UUID()
        let start = Date(timeIntervalSince1970: 1_700_003_000)

        func capture(_ path: String, byteCount: Int, at date: Date) async throws -> DocumentID {
            let id = DocumentID(libraryID: libraryID, relativePath: path)
            let text = String(repeating: "x", count: byteCount)
            let authority = DocumentRevisionAuthority(revision: sha256(text), revisionGeneration: 0)
            let result = try await store.captureBaselineIfNeeded(
                documentID: id, expected: authority, current: authority, sourceText: text, trigger: .reviewStarted, at: date
            )
            guard case .captured = result else {
                XCTFail("Expected .captured for \(path), got \(result)")
                return id
            }
            return id
        }
        func snapshotFiles() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path))
        }

        // Capture b first so insertion order disagrees with path order. Evicting either one is enough.
        let docB = try await capture("b.md", byteCount: 45, at: start)
        let filesWithB = try snapshotFiles()
        let docA = try await capture("a.md", byteCount: 40, at: start)
        XCTAssertEqual(try snapshotFiles().count, 2)
        let docC = try await capture("c.md", byteCount: 95, at: start.addingTimeInterval(1))

        let evicted = await store.baseline(for: docA)
        let retained = await store.baselineSnapshot(for: docB)
        let newest = await store.baselineSnapshot(for: docC)
        XCTAssertEqual(evicted?.snapshotUnavailableReason, .evictedForBudget)
        XCTAssertEqual(retained?.byteCount, 45)
        XCTAssertEqual(newest?.byteCount, 95)
        let finalFiles = try snapshotFiles()
        XCTAssertEqual(finalFiles.count, 2)
        XCTAssertTrue(finalFiles.isSuperset(of: filesWithB))
    }

    // MARK: - 4. Human-Only Approval, A -> B -> A Invalidation, Revocation & Relaunch

    func testApprovalInvalidatedByABARevertPreservedOnRelaunchAndRevocable() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")

        let docID = DocumentID(libraryID: UUID(), relativePath: "specs/rollout.md")
        let textA = "# Rollout\nVersion A\n"
        let textB = "# Rollout\nVersion B\n"

        let authA0 = DocumentRevisionAuthority(revision: sha256(textA), revisionGeneration: 0)
        let authB1 = DocumentRevisionAuthority(revision: sha256(textB), revisionGeneration: 1)
        let authA2 = DocumentRevisionAuthority(revision: sha256(textA), revisionGeneration: 2)

        let store = try RevisionReviewStore(stateURL: stateURL)

        // Pin baseline at A (gen 0) and approve A (gen 0).
        _ = try await store.captureBaselineIfNeeded(
            documentID: docID,
            expected: authA0,
            current: authA0,
            sourceText: textA,
            trigger: .reviewStarted
        )
        let approvalTime = Date(timeIntervalSince1970: 1_700_005_000)
        let approveResult = try await store.approveByHuman(
            documentID: docID,
            expected: authA0,
            current: authA0,
            at: approvalTime
        )
        guard case .approved(let approvalRecord) = approveResult else {
            return XCTFail("Expected .approved, got \(approveResult)")
        }
        XCTAssertEqual(approvalRecord.approvedBy, .human)
        XCTAssertEqual(approvalRecord.authority, authA0)
        XCTAssertEqual(approvalRecord.approvedAt, approvalTime)

        // Relaunch preserves both approval and baseline.
        let reopened = try RevisionReviewStore(stateURL: stateURL)
        let statusAfterRelaunch = await reopened.currentApprovalStatus(for: docID, current: authA0)
        XCTAssertEqual(statusAfterRelaunch, .approved(approvalRecord))
        XCTAssertTrue(statusAfterRelaunch.isApproved)
        let reopenedBaseline = await reopened.baseline(for: docID)
        XCTAssertEqual(reopenedBaseline?.authority, authA0)
        let reopenedSnapshot = await reopened.baselineSnapshot(for: docID)
        XCTAssertEqual(reopenedSnapshot?.text, textA)

        // Content changes A -> B (gen 1): prior approval is invalidated.
        let statusAtB = await reopened.currentApprovalStatus(for: docID, current: authB1)
        XCTAssertEqual(statusAtB, .invalidatedByChange(previousApproval: approvalRecord, current: authB1))
        XCTAssertFalse(statusAtB.isApproved)

        // Content reverts B -> A (gen 2): identical SHA as A0, MUST STILL BE INVALIDATED!
        let statusAtA2 = await reopened.currentApprovalStatus(for: docID, current: authA2)
        XCTAssertEqual(statusAtA2, .invalidatedByChange(previousApproval: approvalRecord, current: authA2))
        XCTAssertFalse(statusAtA2.isApproved)

        // Compare A (gen 2) against baseline A (gen 0): recognizes revert across generations.
        let revertCompare = await reopened.compareAgainstBaseline(
            documentID: docID,
            current: authA2,
            currentSourceText: textA
        )
        XCTAssertTrue(revertCompare.canDisplayDiff)
        XCTAssertFalse(revertCompare.matchesBaselineAuthority)
        XCTAssertTrue(revertCompare.revertedToBaselineContent)
        XCTAssertTrue(revertCompare.hasChangesSinceBaseline)
        XCTAssertEqual(revertCompare.diff?.summary.hasChanges, false)

        // Fresh human approval of A (gen 2) succeeds, then explicit revocation clears it
        // while keeping the pinned review baseline intact.
        let reapprove = try await reopened.approveByHuman(
            documentID: docID,
            expected: authA2,
            current: authA2
        )
        guard case .approved(let recordA2) = reapprove else {
            return XCTFail("Expected .approved on A2")
        }
        let isA2Approved = await reopened.isRevisionApproved(documentID: docID, current: authA2)
        XCTAssertTrue(isA2Approved)

        let revoke = try await reopened.revokeApprovalByHuman(
            documentID: docID,
            expected: authA2,
            current: authA2
        )
        XCTAssertEqual(revoke, .revoked(previousApproval: recordA2))
        let statusAfterRevoke = await reopened.currentApprovalStatus(for: docID, current: authA2)
        XCTAssertEqual(statusAfterRevoke, .notApproved)
        let baselineAfterRevoke = await reopened.baseline(for: docID)
        XCTAssertEqual(baselineAfterRevoke?.authority, authA0)

        // Revocation persists across relaunch, and revoking again is a clean no-op.
        let reopenedAfterRevoke = try RevisionReviewStore(stateURL: stateURL)
        let persistedRevokedStatus = await reopenedAfterRevoke.currentApprovalStatus(for: docID, current: authA2)
        XCTAssertEqual(persistedRevokedStatus, .notApproved)
        let secondRevoke = try await reopenedAfterRevoke.revokeApprovalByHuman(
            documentID: docID,
            expected: authA2,
            current: authA2
        )
        XCTAssertEqual(secondRevoke, .notCurrentlyApproved)
    }

    // MARK: - 5. Stale Authority & Unavailable Document Rejections

    func testOlderQueuedObservationCannotReplaceANewerApprovalAtCommit() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let store = try RevisionReviewStore(stateURL: appDir.appendingPathComponent("state.json"))
        let id = DocumentID(libraryID: UUID(), relativePath: "Note.md")
        let current = DocumentRevisionAuthority(revision: sha256("Approved"), revisionGeneration: 1)
        let rebased = DocumentRevisionAuthority(revision: sha256("Edit"), revisionGeneration: 2)
        let date = Date()
        _ = try await store.approveByHuman(documentID: id, expected: current, current: current, at: date)
        let older = try await store.observeRevision(documentID: id, current: rebased, stagedAt: date.addingTimeInterval(-1))
        XCTAssertEqual(older, .unchanged(current))
        let approved = await store.isRevisionApproved(documentID: id, current: current)
        XCTAssertTrue(approved)
        let later = try await store.observeRevision(documentID: id, current: rebased, stagedAt: date.addingTimeInterval(1))
        XCTAssertEqual(later, .observed(rebased))
        let stale = await store.isRevisionApproved(documentID: id, current: current)
        XCTAssertFalse(stale)
    }

    func testStaleAuthorityRejectedAcrossActionsQueriesAndRelaunch() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")

        let docID = DocumentID(libraryID: UUID(), relativePath: "doc.md")
        let revA = sha256("A")
        let revB = sha256("B")
        let authA0 = DocumentRevisionAuthority(revision: revA, revisionGeneration: 0)
        let authB1 = DocumentRevisionAuthority(revision: revB, revisionGeneration: 1)
        let authConflictingGen1 = DocumentRevisionAuthority(revision: revA, revisionGeneration: 1)

        let store = try RevisionReviewStore(stateURL: stateURL)

        // Approve A0, then durably observe B1.
        _ = try await store.approveByHuman(documentID: docID, expected: authA0, current: authA0)
        let observed = try await store.observeRevision(documentID: docID, current: authB1)
        XCTAssertEqual(observed, .observed(authB1))

        // Expected != current rejected as .staleRevision.
        let mismatchedApprove = try await store.approveByHuman(
            documentID: docID,
            expected: authA0,
            current: authB1
        )
        XCTAssertEqual(
            mismatchedApprove,
            .rejected(.staleRevision(documentID: docID, expected: authA0, current: authB1))
        )

        // Stale caller claiming expected == current == A0 after B1 was observed MUST be rejected!
        let staleApprove = try await store.approveByHuman(
            documentID: docID,
            expected: authA0,
            current: authA0
        )
        XCTAssertEqual(
            staleApprove,
            .rejected(.staleAuthority(documentID: docID, provided: authA0, lastObserved: authB1))
        )

        // Same generation with mismatched SHA also rejected as .staleAuthority.
        let conflictApprove = try await store.approveByHuman(
            documentID: docID,
            expected: authConflictingGen1,
            current: authConflictingGen1
        )
        XCTAssertEqual(
            conflictApprove,
            .rejected(.staleAuthority(documentID: docID, provided: authConflictingGen1, lastObserved: authB1))
        )

        // Stale authority check survives relaunch and blocks queries, baseline capture/advance, and revoke.
        let reopened = try RevisionReviewStore(stateURL: stateURL)
        let staleQueryStatus = await reopened.currentApprovalStatus(for: docID, current: authA0)
        XCTAssertEqual(staleQueryStatus, .staleAuthority(provided: authA0, lastObserved: authB1))
        let staleIsApproved = await reopened.isRevisionApproved(documentID: docID, current: authA0)
        XCTAssertFalse(staleIsApproved)

        let staleCapture = try await reopened.captureBaselineIfNeeded(
            documentID: docID,
            expected: authA0,
            current: authA0,
            sourceText: "A",
            trigger: .reviewStarted
        )
        XCTAssertEqual(
            staleCapture,
            .rejected(.staleAuthority(documentID: docID, provided: authA0, lastObserved: authB1))
        )

        let staleAdvance = try await reopened.advanceBaseline(
            documentID: docID,
            expected: authA0,
            current: authA0,
            sourceText: "A"
        )
        XCTAssertEqual(
            staleAdvance,
            .rejected(.staleAuthority(documentID: docID, provided: authA0, lastObserved: authB1))
        )

        let staleRevoke = try await reopened.revokeApprovalByHuman(
            documentID: docID,
            expected: authA0,
            current: authA0
        )
        XCTAssertEqual(
            staleRevoke,
            .rejected(.staleAuthority(documentID: docID, provided: authA0, lastObserved: authB1))
        )

        let staleCompare = await reopened.compareAgainstBaseline(
            documentID: docID,
            current: authA0,
            currentSourceText: "A"
        )
        XCTAssertFalse(staleCompare.canDisplayDiff)
        XCTAssertEqual(staleCompare.unavailableReason, .staleAuthority(provided: authA0, lastObserved: authB1))

        // Unavailable ReviewDocumentState (.disconnected, .excluded, .deleted) rejected cleanly.
        let disconnectedState = makeReviewState(
            documentID: docID,
            revision: revB,
            generation: 1,
            presence: .disconnected
        )
        let disconnectedApprove = try await reopened.approveByHuman(for: disconnectedState, expected: authB1)
        XCTAssertEqual(
            disconnectedApprove,
            .rejected(.documentUnavailable(documentID: docID, presence: .disconnected))
        )
        let disconnectedStatus = await reopened.currentApprovalStatus(for: disconnectedState)
        XCTAssertEqual(disconnectedStatus, .documentUnavailable(.disconnected))

        // Observing a disconnected state is skipped.
        let observedDisconnected = try await reopened.observeDocumentState(disconnectedState)
        XCTAssertEqual(observedDisconnected, .skippedUnavailable(docID, .disconnected))

        // Blank revision rejected.
        let blankAuth = DocumentRevisionAuthority(revision: "   ", revisionGeneration: 2)
        let blankApprove = try await reopened.approveByHuman(
            documentID: docID,
            expected: blankAuth,
            current: blankAuth
        )
        XCTAssertEqual(blankApprove, .rejected(.invalidRevision("   ")))
    }

    func testObservingUnavailableDocumentsKeepsApprovalAndBaselineAfterReopen() async throws {
        let appDir = try makeAutoCleaningTempDirectory(prefix: "RevisionReviewUnavailable")
        let stateURL = appDir.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: stateURL)
        let libraryID = UUID()
        let text = "# Kept while unavailable\n"
        let authority = DocumentRevisionAuthority(revision: sha256(text), revisionGeneration: 1)
        let approvedAt = Date(timeIntervalSince1970: 1_700_006_000)
        let documents: [(id: DocumentID, presence: ReviewDocumentPresence)] = [
            (DocumentID(libraryID: libraryID, relativePath: "disconnected.md"), .disconnected),
            (DocumentID(libraryID: libraryID, relativePath: "excluded.md"), .excluded)
        ]

        for (id, presence) in documents {
            _ = try await store.captureBaselineIfNeeded(
                documentID: id, expected: authority, current: authority, sourceText: text, trigger: .reviewStarted
            )
            _ = try await store.approveByHuman(documentID: id, expected: authority, current: authority, at: approvedAt)
            let unavailable = makeReviewState(
                documentID: id, revision: authority.revision, generation: authority.revisionGeneration, presence: presence
            )
            let observed = try await store.observeDocumentState(unavailable)
            XCTAssertEqual(observed, .skippedUnavailable(id, presence))
        }

        let reopened = try RevisionReviewStore(stateURL: stateURL)
        for (id, _) in documents {
            let present = makeReviewState(
                documentID: id, revision: authority.revision, generation: authority.revisionGeneration
            )
            let status = await reopened.currentApprovalStatus(for: present)
            let record = RevisionApprovalRecord(
                documentID: id, authority: authority, approvedBy: .human, approvedAt: approvedAt
            )
            XCTAssertEqual(status, .approved(record))
            let snapshot = await reopened.baselineSnapshot(for: id)
            XCTAssertEqual(snapshot?.text, text, id.relativePath)
        }
    }

    // MARK: - 6. History Independence (Distinct From Read, Reviewed, Resolved & Agent Inbox Submission)

    func testIndependenceFromReviewInboxReadReviewedAndAgentSubmissionHistory() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")
        let inboxDir = appDir.appendingPathComponent("Review", isDirectory: true)

        let inboxStore = try ReviewInboxStore(storageDirectoryURL: inboxDir)
        let revisionStore = try RevisionReviewStore(stateURL: stateURL)

        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "architecture.md")
        let v1 = "# Architecture\nDraft 1\n"
        let v2 = "# Architecture\nDraft 2 with rollback plan\n"
        let rev1 = sha256(v1)
        let rev2 = sha256(v2)

        // 1. Establish initial baseline and post-baseline arrival in ReviewInboxStore.
        _ = try await inboxStore.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [])
        )
        _ = try await inboxStore.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [
                    ReviewSnapshotDocument(id: docID, title: "Architecture", contentRevision: rev1)
                ]
            )
        )

        _ = try await inboxStore.markRead(documentID: docID, expectedRevision: rev1, sourceText: v1)
        let maybeReadStateV1 = await inboxStore.documentState(for: docID)
        let readStateV1 = try XCTUnwrap(maybeReadStateV1)
        XCTAssertTrue(readStateV1.isCurrentRevisionRead)
        let approvedWhenRead = await revisionStore.isRevisionApproved(for: readStateV1)
        XCTAssertFalse(approvedWhenRead)

        // Pin review baseline on comment creation at v1.
        let auth1 = DocumentRevisionAuthority(reviewState: readStateV1)
        _ = try await revisionStore.captureBaselineIfNeeded(
            for: readStateV1,
            expected: auth1,
            sourceText: v1,
            trigger: .commentCreated
        )

        // Marking reviewed in inbox does NOT approve in RevisionReviewStore.
        _ = try await inboxStore.markReviewed(documentID: docID, expectedRevision: rev1)
        let maybeReviewedStateV1 = await inboxStore.documentState(for: docID)
        let reviewedStateV1 = try XCTUnwrap(maybeReviewedStateV1)
        XCTAssertTrue(reviewedStateV1.isCurrentRevisionReviewed)
        let statusWhenInboxReviewed = await revisionStore.currentApprovalStatus(for: reviewedStateV1)
        XCTAssertEqual(statusWhenInboxReviewed, .notApproved)

        // Agent submits v2 and requests review; user reads v2 (advancing ReviewInboxStore's last-read source!).
        _ = try await inboxStore.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [
                    ReviewSnapshotDocument(id: docID, title: "Architecture", contentRevision: rev2)
                ]
            )
        )
        _ = try await inboxStore.applyReviewRequest(documentID: docID, expectedRevision: rev2)
        _ = try await inboxStore.markRead(documentID: docID, expectedRevision: rev2, sourceText: v2)

        let maybeStateV2 = await inboxStore.documentState(for: docID)
        let stateV2 = try XCTUnwrap(maybeStateV2)
        XCTAssertTrue(stateV2.isCurrentRevisionRead)
        XCTAssertTrue(stateV2.isCurrentRevisionReviewRequested)
        XCTAssertFalse(stateV2.isCurrentRevisionReviewed)
        let statusAtV2BeforeApprove = await revisionStore.currentApprovalStatus(for: stateV2)
        XCTAssertEqual(statusAtV2BeforeApprove, .notApproved)

        // Even after ReviewInboxStore cleared its own retained read snapshots, RevisionReviewStore
        // STILL holds original v1 as the review baseline and diffs v2 against v1!
        let retainedReadSource = await inboxStore.retainedLastReadSource(for: docID)
        XCTAssertEqual(retainedReadSource?.revision, rev2)
        XCTAssertEqual(retainedReadSource?.text, v2)
        try await inboxStore.clearRetainedSources()
        let clearedReadSource = await inboxStore.retainedLastReadSource(for: docID)
        XCTAssertNil(clearedReadSource)

        let compareV2 = await revisionStore.compareAgainstBaseline(for: stateV2, currentSourceText: v2)
        XCTAssertTrue(compareV2.canDisplayDiff)
        XCTAssertEqual(compareV2.baseline?.authority, auth1)
        XCTAssertEqual(compareV2.baselineText, v1)
        XCTAssertEqual(compareV2.diff?.summary.hasChanges, true)

        // Human approves v2: inbox reviewed/read/request status in ReviewInboxStore is untouched!
        let auth2 = DocumentRevisionAuthority(reviewState: stateV2)
        let approveV2 = try await revisionStore.approveByHuman(for: stateV2, expected: auth2)
        guard case .approved = approveV2 else {
            return XCTFail("Expected human approval of v2 to succeed")
        }
        let isV2Approved = await revisionStore.isRevisionApproved(for: stateV2)
        XCTAssertTrue(isV2Approved)

        let maybeInboxAfterApproval = await inboxStore.documentState(for: docID)
        let inboxAfterApproval = try XCTUnwrap(maybeInboxAfterApproval)
        XCTAssertFalse(inboxAfterApproval.isCurrentRevisionReviewed)
        XCTAssertTrue(inboxAfterApproval.isCurrentRevisionRead)
        XCTAssertTrue(inboxAfterApproval.isCurrentRevisionReviewRequested)

        // Clearing the review baseline leaves human approval intact.
        try await revisionStore.clearBaseline(for: docID)
        let clearedBaseline = await revisionStore.baseline(for: docID)
        XCTAssertNil(clearedBaseline)
        let stillApprovedAfterBaselineClear = await revisionStore.isRevisionApproved(for: stateV2)
        XCTAssertTrue(stillApprovedAfterBaselineClear)
    }

    // MARK: - 7. Corrupt & Missing Baseline / State Regression Tests

    func testMissingAndCorruptedBaselineSnapshotsDegradeSafelyWithoutLosingApprovals() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")

        let libID = UUID()
        let missingDoc = DocumentID(libraryID: libID, relativePath: "missing.md")
        let corruptDoc = DocumentID(libraryID: libID, relativePath: "corrupt.md")
        let symlinkDoc = DocumentID(libraryID: libID, relativePath: "symlink.md")
        let healthyDoc = DocumentID(libraryID: libID, relativePath: "healthy.md")

        let textM = "# Missing Baseline\n"
        let textC = "# Corrupt Baseline\n"
        let textS = "# Symlink Baseline\n"
        let textH = "# Healthy Baseline\n"
        let authM = DocumentRevisionAuthority(revision: sha256(textM), revisionGeneration: 0)
        let authC = DocumentRevisionAuthority(revision: sha256(textC), revisionGeneration: 0)
        let authS = DocumentRevisionAuthority(revision: sha256(textS), revisionGeneration: 0)
        let authH = DocumentRevisionAuthority(revision: sha256(textH), revisionGeneration: 0)

        let store = try RevisionReviewStore(stateURL: stateURL)

        _ = try await store.captureBaselineIfNeeded(
            documentID: missingDoc, expected: authM, current: authM, sourceText: textM, trigger: .reviewStarted
        )
        _ = try await store.approveByHuman(documentID: missingDoc, expected: authM, current: authM)
        let missingFile = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path).first
        )

        _ = try await store.captureBaselineIfNeeded(
            documentID: corruptDoc, expected: authC, current: authC, sourceText: textC, trigger: .reviewStarted
        )
        _ = try await store.approveByHuman(documentID: corruptDoc, expected: authC, current: authC)
        let filesAfterC = Set(try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path))
        let corruptFile = try XCTUnwrap(filesAfterC.subtracting([missingFile]).first)

        _ = try await store.captureBaselineIfNeeded(
            documentID: symlinkDoc, expected: authS, current: authS, sourceText: textS, trigger: .reviewStarted
        )
        let filesAfterS = Set(try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path))
        let symlinkFile = try XCTUnwrap(filesAfterS.subtracting([missingFile, corruptFile]).first)

        _ = try await store.captureBaselineIfNeeded(
            documentID: healthyDoc, expected: authH, current: authH, sourceText: textH, trigger: .reviewStarted
        )

        // Plant an orphan snapshot file to verify cleanup on relaunch.
        let orphanURL = store.snapshotsDirectoryURL.appendingPathComponent("\(UUID().uuidString).utf8")
        try Data("orphan".utf8).write(to: orphanURL)

        // Delete missingDoc's snapshot, tamper corruptDoc's bytes, and replace symlinkDoc's snapshot with a symlink.
        let missingURL = store.snapshotsDirectoryURL.appendingPathComponent(missingFile)
        let corruptURL = store.snapshotsDirectoryURL.appendingPathComponent(corruptFile)
        let symlinkURL = store.snapshotsDirectoryURL.appendingPathComponent(symlinkFile)
        let externalTargetURL = appDir.appendingPathComponent("outside.txt")
        try Data(textS.utf8).write(to: externalTargetURL)
        try FileManager.default.removeItem(at: missingURL)
        try Data("TAMPERED CONTENT".utf8).write(to: corruptURL, options: .atomic)
        try FileManager.default.removeItem(at: symlinkURL)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: externalTargetURL)

        // Runtime checks BEFORE relaunch detect missing, tampered, and symlink snapshots without crashing.
        let missingSnap = await store.baselineSnapshot(for: missingDoc)
        XCTAssertNil(missingSnap)
        let runtimeMissing = await store.compareAgainstBaseline(
            documentID: missingDoc, current: authM, currentSourceText: textM
        )
        XCTAssertFalse(runtimeMissing.canDisplayDiff)
        XCTAssertEqual(runtimeMissing.unavailableReason, .missingFromStorage)

        let corruptSnap = await store.baselineSnapshot(for: corruptDoc)
        XCTAssertNil(corruptSnap)
        let runtimeCorrupt = await store.compareAgainstBaseline(
            documentID: corruptDoc, current: authC, currentSourceText: textC
        )
        XCTAssertFalse(runtimeCorrupt.canDisplayDiff)
        XCTAssertEqual(runtimeCorrupt.unavailableReason, .corruptedSnapshot)

        let symlinkSnap = await store.baselineSnapshot(for: symlinkDoc)
        XCTAssertNil(symlinkSnap)
        let runtimeSymlink = await store.compareAgainstBaseline(
            documentID: symlinkDoc, current: authS, currentSourceText: textS
        )
        XCTAssertFalse(runtimeSymlink.canDisplayDiff)
        XCTAssertEqual(runtimeSymlink.unavailableReason, .corruptedSnapshot)

        // Healthy doc still diffs cleanly, and approvals for missing/corrupt docs stay intact.
        let healthySnap = await store.baselineSnapshot(for: healthyDoc)
        XCTAssertEqual(healthySnap?.text, textH)
        let changedH = "# Healthy Baseline\nEdited.\n"
        let healthyComparison = await store.compareAgainstBaseline(
            documentID: healthyDoc,
            current: DocumentRevisionAuthority(revision: sha256(changedH), revisionGeneration: 1),
            currentSourceText: changedH
        )
        XCTAssertTrue(healthyComparison.canDisplayDiff)
        XCTAssertEqual(healthyComparison.baselineText, textH)
        XCTAssertEqual(healthyComparison.diff?.summary.hasChanges, true)
        let missingApproved = await store.isRevisionApproved(documentID: missingDoc, current: authM)
        let corruptApproved = await store.isRevisionApproved(documentID: corruptDoc, current: authC)
        XCTAssertTrue(missingApproved)
        XCTAssertTrue(corruptApproved)

        // Relaunch detects broken snapshots, prunes orphan, and preserves approvals & healthy snapshots.
        let reopened = try RevisionReviewStore(stateURL: stateURL)
        let reopenedMissingMeta = await reopened.baseline(for: missingDoc)
        let reopenedCorruptMeta = await reopened.baseline(for: corruptDoc)
        let reopenedSymlinkMeta = await reopened.baseline(for: symlinkDoc)
        let reopenedHealthySnap = await reopened.baselineSnapshot(for: healthyDoc)
        XCTAssertEqual(reopenedMissingMeta?.snapshotUnavailableReason, .missingFromStorage)
        XCTAssertEqual(reopenedCorruptMeta?.snapshotUnavailableReason, .corruptedSnapshot)
        XCTAssertEqual(reopenedSymlinkMeta?.snapshotUnavailableReason, .corruptedSnapshot)
        XCTAssertEqual(reopenedHealthySnap?.text, textH)
        let reopenedMissingApproved = await reopened.isRevisionApproved(documentID: missingDoc, current: authM)
        let reopenedCorruptApproved = await reopened.isRevisionApproved(documentID: corruptDoc, current: authC)
        XCTAssertTrue(reopenedMissingApproved)
        XCTAssertTrue(reopenedCorruptApproved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))

        // Explicit advance recovers a corrupted baseline cleanly.
        let recoveredText = "# Recovered Baseline\n"
        let authC1 = DocumentRevisionAuthority(revision: sha256(recoveredText), revisionGeneration: 1)
        let recovered = try await reopened.advanceBaseline(
            documentID: corruptDoc,
            expected: authC1,
            current: authC1,
            sourceText: recoveredText
        )
        guard case .advanced(let recoveredMeta) = recovered else {
            return XCTFail("Expected explicit advance to recover corrupted baseline")
        }
        XCTAssertTrue(recoveredMeta.hasRetainedSnapshot)
        let recoveredSnap = await reopened.baselineSnapshot(for: corruptDoc)
        XCTAssertEqual(recoveredSnap?.text, recoveredText)
    }

    func testCorruptedStateFileAndNonHumanApprovalTamperingFailClosed() throws {
        // 1. Malformed JSON fails closed.
        let dir1 = try makeTempDirectory(prefix: "RevisionReviewCorruptJSON")
        defer { try? FileManager.default.removeItem(at: dir1) }
        let stateURL1 = dir1.appendingPathComponent("state.json")
        let reviewDir1 = dir1.appendingPathComponent("RevisionReview", isDirectory: true)
        try FileManager.default.createDirectory(at: reviewDir1, withIntermediateDirectories: true)
        try Data("{not valid json".utf8).write(to: reviewDir1.appendingPathComponent("state.json"))

        XCTAssertThrowsError(try RevisionReviewStore(stateURL: stateURL1)) { error in
            guard case RevisionReviewStoreError.corruptedStateFile = error else {
                return XCTFail("Expected corruptedStateFile, got \(error)")
            }
        }

        // 2. Unsupported schema version fails closed.
        let dir2 = try makeTempDirectory(prefix: "RevisionReviewFutureSchema")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let stateURL2 = dir2.appendingPathComponent("state.json")
        let reviewDir2 = dir2.appendingPathComponent("RevisionReview", isDirectory: true)
        try FileManager.default.createDirectory(at: reviewDir2, withIntermediateDirectories: true)
        try Data("{\"schemaVersion\":99,\"libraries\":{}}".utf8)
            .write(to: reviewDir2.appendingPathComponent("state.json"))

        XCTAssertThrowsError(try RevisionReviewStore(stateURL: stateURL2)) { error in
            XCTAssertEqual(
                error as? RevisionReviewStoreError,
                .unsupportedSchemaVersion(found: 99, supported: 1)
            )
        }

        // 3. Tampered non-human approval actor ("agent") fails closed on decode!
        let dir3 = try makeTempDirectory(prefix: "RevisionReviewTamperedActor")
        defer { try? FileManager.default.removeItem(at: dir3) }
        let stateURL3 = dir3.appendingPathComponent("state.json")
        let reviewDir3 = dir3.appendingPathComponent("RevisionReview", isDirectory: true)
        try FileManager.default.createDirectory(at: reviewDir3, withIntermediateDirectories: true)
        let libID = UUID()
        let tamperedJSON = """
        {
          "schemaVersion": 1,
          "libraries": {
            "\(libID.uuidString)": {
              "libraryID": "\(libID.uuidString)",
              "documents": {
                "plan.md": {
                  "documentID": { "libraryID": "\(libID.uuidString)", "relativePath": "plan.md" },
                  "format": "markdown",
                  "isDeleted": false,
                  "approval": {
                    "authority": { "revision": "\(sha256("x"))", "revisionGeneration": 0 },
                    "approvedBy": "agent",
                    "approvedAt": 0
                  }
                }
              }
            }
          }
        }
        """
        try Data(tamperedJSON.utf8).write(to: reviewDir3.appendingPathComponent("state.json"))

        XCTAssertThrowsError(try RevisionReviewStore(stateURL: stateURL3)) { error in
            guard case RevisionReviewStoreError.corruptedStateFile = error else {
                return XCTFail("Expected corruptedStateFile for non-human approval, got \(error)")
            }
        }
    }

    // MARK: - 8. Rename, Swap, Delete, Recreate & Removal APIs

    func testRenameSwapDeleteRecreateAndLibraryRemoval() async throws {
        let appDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: appDir) }
        let stateURL = appDir.appendingPathComponent("state.json")
        let store = try RevisionReviewStore(stateURL: stateURL)

        let libID = UUID()
        let otherLibID = UUID()
        let docA = DocumentID(libraryID: libID, relativePath: "a.md")
        let docB = DocumentID(libraryID: libID, relativePath: "b.md")
        let docC = DocumentID(libraryID: libID, relativePath: "c.md")
        let otherDoc = DocumentID(libraryID: otherLibID, relativePath: "other.md")

        let textA = "# Document A\n"
        let textB = "# Document B\n"
        let textOther = "# Other Library\n"
        let authA0 = DocumentRevisionAuthority(revision: sha256(textA), revisionGeneration: 0)
        let authB0 = DocumentRevisionAuthority(revision: sha256(textB), revisionGeneration: 0)
        let authOther0 = DocumentRevisionAuthority(revision: sha256(textOther), revisionGeneration: 0)

        func snapshotFiles() throws -> Set<String> {
            Set(try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path))
        }

        _ = try await store.captureBaselineIfNeeded(
            documentID: docA, expected: authA0, current: authA0, sourceText: textA, trigger: .reviewStarted
        )
        // A's snapshot keeps this file as the document moves to b.md and then c.md.
        let fileA = try XCTUnwrap(snapshotFiles().first)
        let approvedAt = Date(timeIntervalSince1970: 1_700_007_000)
        let approval = try await store.approveByHuman(
            documentID: docA, expected: authA0, current: authA0, at: approvedAt
        )
        XCTAssertEqual(
            approval,
            .approved(RevisionApprovalRecord(documentID: docA, authority: authA0, approvedBy: .human, approvedAt: approvedAt))
        )
        _ = try await store.captureBaselineIfNeeded(
            documentID: docB, expected: authB0, current: authB0, sourceText: textB, trigger: .commentCreated
        )
        _ = try await store.captureBaselineIfNeeded(
            documentID: otherDoc, expected: authOther0, current: authOther0, sourceText: textOther, trigger: .reviewStarted
        )

        let unrelatedFiles = try snapshotFiles().subtracting([fileA])
        XCTAssertEqual(unrelatedFiles.count, 2)

        // Two-file swap A <-> B preserves both baselines, snapshots, and A's approval at its new path B!
        try await store.applyRenames([docA: docB, docB: docA])
        let snapAtB = await store.baselineSnapshot(for: docB)
        let snapAtA = await store.baselineSnapshot(for: docA)
        XCTAssertEqual(snapAtB?.text, textA)
        XCTAssertEqual(snapAtA?.text, textB)
        let bApprovedAfterSwap = await store.isRevisionApproved(documentID: docB, current: authA0)
        let aApprovedAfterSwap = await store.isRevisionApproved(documentID: docA, current: authB0)
        XCTAssertTrue(bApprovedAfterSwap)
        XCTAssertFalse(aApprovedAfterSwap)

        // Rename B -> C WITH content change keeps original baseline (textA) while invalidating approval.
        let textAEdited = "# Document A\nEdited after rename.\n"
        let authA1 = DocumentRevisionAuthority(revision: sha256(textAEdited), revisionGeneration: 1)
        try await store.handleDocumentRenamed(from: docB, to: docC, updatedAuthority: authA1)

        let baselineAtOldB = await store.baseline(for: docB)
        let snapAtC = await store.baselineSnapshot(for: docC)
        XCTAssertNil(baselineAtOldB)
        XCTAssertEqual(snapAtC?.text, textA)

        let statusAtC = await store.currentApprovalStatus(for: docC, current: authA1)
        let priorApprovalAtC = RevisionApprovalRecord(
            documentID: docC, authority: authA0, approvedBy: .human, approvedAt: approvedAt
        )
        XCTAssertEqual(statusAtC, .invalidatedByChange(previousApproval: priorApprovalAtC, current: authA1))
        XCTAssertEqual(statusAtC.lastApproval, priorApprovalAtC)

        let staleStatusAtC = await store.currentApprovalStatus(for: docC, current: authA0)
        XCTAssertEqual(staleStatusAtC, .staleAuthority(provided: authA0, lastObserved: authA1))

        // Cross-library rename throws.
        do {
            try await store.handleDocumentRenamed(from: docC, to: otherDoc)
            XCTFail("Expected crossLibraryRenameNotAllowed")
        } catch let error as RevisionReviewStoreError {
            XCTAssertEqual(error, .crossLibraryRenameNotAllowed(from: docC, to: otherDoc))
        }

        // Delete C via observeDocumentState: clears approval + baseline + snapshot file,
        // and rejects pre-delete approvals.
        _ = try await store.approveByHuman(documentID: docC, expected: authA1, current: authA1)
        let deletedReviewState = makeReviewState(
            documentID: docC,
            revision: authA1.revision,
            generation: authA1.revisionGeneration,
            presence: .deleted
        )
        let usageBeforeDelete = await store.retentionUsage()
        XCTAssertEqual(usageBeforeDelete.snapshotCount, 3)
        XCTAssertEqual(try snapshotFiles(), unrelatedFiles.union([fileA]))
        let observedDelete = try await store.observeDocumentState(deletedReviewState)
        XCTAssertEqual(observedDelete, .markedDeleted(docC))

        // The snapshot is gone as soon as the deletion is observed, before any recreation.
        let usageAfterDelete = await store.retentionUsage()
        XCTAssertEqual(usageAfterDelete.snapshotCount, 2)
        XCTAssertEqual(try snapshotFiles(), unrelatedFiles)
        let snapAtAAfterDelete = await store.baselineSnapshot(for: docA)
        let snapAtOtherAfterDelete = await store.baselineSnapshot(for: otherDoc)
        XCTAssertEqual(snapAtAAfterDelete?.text, textB)
        XCTAssertEqual(snapAtOtherAfterDelete?.text, textOther)

        let baselineAfterDelete = await store.baseline(for: docC)
        let statusAfterDelete = await store.currentApprovalStatus(for: docC, current: authA1)
        let approveWhileDeleted = try await store.approveByHuman(
            documentID: docC,
            expected: authA1,
            current: authA1
        )
        XCTAssertNil(baselineAfterDelete)
        XCTAssertEqual(statusAfterDelete, .documentUnavailable(.deleted))
        XCTAssertEqual(
            approveWhileDeleted,
            .rejected(.documentUnavailable(documentID: docC, presence: .deleted))
        )

        // Recreate C with IDENTICAL content SHA (at generation 2): prior approval stays gone,
        // and fresh baseline capture + human approval succeed cleanly.
        let authCRecreated = DocumentRevisionAuthority(revision: sha256(textAEdited), revisionGeneration: 2)
        let recreateResult = try await store.handleDocumentRecreated(docC, authority: authCRecreated)
        XCTAssertEqual(recreateResult, .observed(authCRecreated))
        let statusAfterRecreate = await store.currentApprovalStatus(for: docC, current: authCRecreated)
        XCTAssertEqual(statusAfterRecreate, .notApproved)

        let freshApprove = try await store.approveByHuman(
            documentID: docC,
            expected: authCRecreated,
            current: authCRecreated
        )
        guard case .approved = freshApprove else {
            return XCTFail("Expected fresh approval after recreate")
        }

        // Remove single document & prune library clean up all persisted snapshots.
        _ = try await store.captureBaselineIfNeeded(
            documentID: docC,
            expected: authCRecreated,
            current: authCRecreated,
            sourceText: textAEdited,
            trigger: .reviewStarted
        )
        let recreatedSnapshot = await store.baselineSnapshot(for: docC)
        XCTAssertEqual(recreatedSnapshot?.text, textAEdited)
        XCTAssertEqual(try snapshotFiles().subtracting(unrelatedFiles).count, 1)
        try await store.removeDocument(docC)
        XCTAssertEqual(try snapshotFiles(), unrelatedFiles)
        let snapAtAAfterRemove = await store.baselineSnapshot(for: docA)
        let snapAtOtherAfterRemove = await store.baselineSnapshot(for: otherDoc)
        XCTAssertEqual(snapAtAAfterRemove?.text, textB)
        XCTAssertEqual(snapAtOtherAfterRemove?.text, textOther)
        let statusAfterRemove = await store.currentApprovalStatus(for: docC, current: authCRecreated)
        XCTAssertEqual(statusAfterRemove, .notApproved)

        let pruned = try await store.pruneLibraries(keeping: [otherLibID])
        XCTAssertEqual(pruned, [libID])
        let baselineAtA = await store.baseline(for: docA)
        let snapAtOther = await store.baselineSnapshot(for: otherDoc)
        XCTAssertNil(baselineAtA)
        XCTAssertEqual(snapAtOther?.text, textOther)

        try await store.removeLibrary(otherLibID)
        let finalUsage = await store.retentionUsage()
        XCTAssertEqual(finalUsage.snapshotCount, 0)
        XCTAssertEqual(finalUsage.totalBytes, 0)
        let remainingFiles = try FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)
        XCTAssertTrue(remainingFiles.isEmpty)
    }
}
