import CryptoKit
import Foundation
import NeonInkCore
import XCTest

final class ReviewInboxStoreTests: XCTestCase {
    // MARK: - Synthetic Fixture Helpers

    private struct DirectoryEntrySnapshot: Equatable {
        let isDirectory: Bool
        let size: Int64
        let sha256Hex: String?
    }

    private func makeTempDirectory(prefix: String = "ReviewInboxTests") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeUTF8(_ content: String, to relativePath: String, in root: URL) throws -> URL {
        let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: fileURL, options: .atomic)
        return fileURL
    }

    private func fileIdentity(of url: URL) -> FilesystemIdentity? {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: canonical.path),
              let sysNum = (attrs[.systemNumber] as? NSNumber)?.uint64Value,
              let fileNum = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value else {
            return nil
        }
        return FilesystemIdentity(systemNumber: sysNum, fileNumber: fileNum)
    }

    private func sha256Revision(of url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Scans a synthetic library folder into a `ReviewLibrarySnapshot` using SHA-256 content revisions
    /// and real filesystem device/inode identities.
    private func scanSyntheticSnapshot(
        for library: LibraryRecord,
        renames: [DocumentID: DocumentID] = [:],
        excludedDocumentIDs: Set<DocumentID> = [],
        capturedAt: Date = Date()
    ) throws -> ReviewLibrarySnapshot {
        let items = try LibraryFileSystem.scanLibrary(library).get()
        let rootURL = library.rootURL
        let docs: [ReviewSnapshotDocument] = try items.map { item in
            let fileURL = try XCTUnwrap(
                LibraryFileSystem.resolveDocumentURL(relativePath: item.relativePath, in: rootURL)
            )
            let revision = try sha256Revision(of: fileURL)
            let identity = fileIdentity(of: fileURL)
            return ReviewSnapshotDocument(
                id: item.id,
                title: item.title,
                format: item.format,
                contentRevision: revision,
                fileSize: item.fileSize,
                modifiedAt: item.modifiedAt,
                filesystemIdentity: identity
            )
        }
        return ReviewLibrarySnapshot(
            libraryID: library.id,
            documents: docs,
            renames: renames,
            excludedDocumentIDs: excludedDocumentIDs,
            activeExclusions: library.exclusions,
            capturedAt: capturedAt
        )
    }

    private func snapshotDirectoryInventory(at root: URL) throws -> [String: DirectoryEntrySnapshot] {
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: root)
        let rootCount = canonicalRoot.pathComponents.count
        var inventory: [String: DirectoryEntrySnapshot] = [:]

        guard let enumerator = FileManager.default.enumerator(
            at: canonicalRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: []
        ) else {
            XCTFail("Failed to enumerate \(canonicalRoot.path)")
            return [:]
        }

        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            let relPath = url.standardizedFileURL.pathComponents.dropFirst(rootCount).joined(separator: "/")
            guard !relPath.isEmpty else { continue }

            if values.isDirectory == true {
                inventory[relPath] = DirectoryEntrySnapshot(isDirectory: true, size: 0, sha256Hex: nil)
            } else {
                let data = try Data(contentsOf: url)
                let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                inventory[relPath] = DirectoryEntrySnapshot(
                    isDirectory: false,
                    size: Int64(data.count),
                    sha256Hex: digest
                )
            }
        }
        return inventory
    }

    private func makeDoc(
        libraryID: UUID,
        path: String,
        title: String? = nil,
        revision: String,
        size: Int64 = 128,
        identity: FilesystemIdentity? = nil
    ) -> ReviewSnapshotDocument {
        let id = DocumentID(libraryID: libraryID, relativePath: path)
        let stem = (id.fileName as NSString).deletingPathExtension
        return ReviewSnapshotDocument(
            id: id,
            title: title ?? stem,
            format: id.format,
            contentRevision: revision,
            fileSize: size,
            modifiedAt: nil,
            filesystemIdentity: identity
        )
    }

    private func snapshotFileCount(in store: ReviewInboxStore) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: store.snapshotsDirectoryURL.path)) ?? []
        return files.count
    }

    // MARK: - 1. Initial Silent Baseline (Markdown & HTML + Empty Library)

    func testInitialScanEstablishesSilentBaselineForMarkdownAndHTML() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewBaseline")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let emptyLibID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let mdDoc = makeDoc(libraryID: libID, path: "notes/Plan.md", revision: "rev-md-1")
        let htmlDoc = makeDoc(libraryID: libID, path: "reports/Bench.html", revision: "rev-html-1")

        let baselineSummary = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [mdDoc, htmlDoc], capturedAt: t0)
        )

        XCTAssertTrue(baselineSummary.wasInitialBaseline)
        XCTAssertFalse(baselineSummary.reconnectedFromDisconnected)
        XCTAssertEqual(baselineSummary.baselinedDocuments, [mdDoc.id, htmlDoc.id])
        XCTAssertTrue(baselineSummary.addedDocuments.isEmpty)
        XCTAssertTrue(baselineSummary.changedDocuments.isEmpty)

        // Existing notes & HTML reports must never flood the inbox on first scan.
        let pending = await store.documents(in: libID, filter: .pending)
        XCTAssertTrue(pending.isEmpty)

        let counts = await store.counts(in: libID)
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(counts.unread, 0)
        XCTAssertEqual(counts.readPendingReview, 0)
        XCTAssertEqual(counts.reviewed, 0)
        XCTAssertEqual(counts.totalPresent, 2)

        let mdState = try await XCTUnwrapAsync(store.documentState(for: mdDoc.id))
        let htmlState = try await XCTUnwrapAsync(store.documentState(for: htmlDoc.id))
        XCTAssertEqual(mdState.origin, .baseline)
        XCTAssertEqual(mdState.status, .baseline)
        XCTAssertFalse(mdState.isPendingInInbox)
        XCTAssertEqual(mdState.format, .markdown)
        XCTAssertEqual(htmlState.origin, .baseline)
        XCTAssertEqual(htmlState.status, .baseline)
        XCTAssertEqual(htmlState.format, .html)

        // Subsequent unchanged scan keeps inbox empty.
        let secondSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [mdDoc, htmlDoc],
                capturedAt: t0.addingTimeInterval(30)
            )
        )
        XCTAssertFalse(secondSummary.wasInitialBaseline)
        XCTAssertEqual(secondSummary.unchangedCount, 2)
        let pendingAfterSecond = await store.documents(in: libID, filter: .pending)
        XCTAssertTrue(pendingAfterSecond.isEmpty)

        // Empty library baseline still marks the library baselined so subsequent files enter inbox.
        let emptyBaseline = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: emptyLibID, documents: [], capturedAt: t0)
        )
        XCTAssertTrue(emptyBaseline.wasInitialBaseline)
        XCTAssertTrue(emptyBaseline.baselinedDocuments.isEmpty)

        let newFile = makeDoc(libraryID: emptyLibID, path: "First.md", revision: "rev-1")
        let afterAdd = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: emptyLibID,
                documents: [newFile],
                capturedAt: t0.addingTimeInterval(60)
            )
        )
        XCTAssertFalse(afterAdd.wasInitialBaseline)
        XCTAssertEqual(afterAdd.addedDocuments, [newFile.id])
        let emptyLibPending = await store.documents(in: emptyLibID, filter: .pending)
        XCTAssertEqual(emptyLibPending.map(\.id), [newFile.id])
        XCTAssertEqual(emptyLibPending.first?.status, .unread)
    }

    // MARK: - 2. Unread vs Reviewed Per Revision & Later Changes (Markdown & HTML)

    func testNewChangedUnreadReviewedAndLaterChangesLifecycleForMarkdownAndHTML() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewLifecycle")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_001_000)

        let baselineDoc = makeDoc(libraryID: libID, path: "Existing.md", revision: "base-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [baselineDoc], capturedAt: t0)
        )

        // Add new Markdown plan + standalone HTML report after baseline.
        let planV1 = makeDoc(libraryID: libID, path: "MigrationPlan.md", revision: "plan-v1")
        let reportV1 = makeDoc(libraryID: libID, path: "Benchmark.html", revision: "html-v1")
        let addSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineDoc, planV1, reportV1],
                capturedAt: t0.addingTimeInterval(10)
            )
        )
        XCTAssertEqual(Set(addSummary.addedDocuments), [planV1.id, reportV1.id])

        let initialCounts = await store.counts(in: libID)
        XCTAssertEqual(initialCounts.pending, 2)
        XCTAssertEqual(initialCounts.unread, 2)
        XCTAssertEqual(initialCounts.readPendingReview, 0)

        // Reading planV1 marks it read, NOT reviewed — still pending in inbox.
        let readPlan = try await store.markRead(
            documentID: planV1.id,
            expectedRevision: "plan-v1",
            sourceText: "# Migration Plan v1\n",
            at: t0.addingTimeInterval(20)
        )
        XCTAssertTrue(readPlan.isApplied)
        XCTAssertEqual(readPlan.documentState?.status, .readPendingReview)
        XCTAssertEqual(readPlan.documentState?.isCurrentRevisionRead, true)
        XCTAssertEqual(readPlan.documentState?.isCurrentRevisionReviewed, false)
        XCTAssertEqual(readPlan.documentState?.isPendingInInbox, true)

        let afterReadCounts = await store.counts(in: libID)
        XCTAssertEqual(afterReadCounts.pending, 2)
        XCTAssertEqual(afterReadCounts.unread, 1)
        XCTAssertEqual(afterReadCounts.readPendingReview, 1)

        // Mark planV1 reviewed -> leaves pending inbox.
        let reviewedPlan = try await store.markReviewed(
            documentID: planV1.id,
            expectedRevision: "plan-v1",
            at: t0.addingTimeInterval(30)
        )
        XCTAssertEqual(reviewedPlan.documentState?.status, .reviewed)
        XCTAssertEqual(reviewedPlan.documentState?.isCurrentRevisionRead, true)
        XCTAssertEqual(reviewedPlan.documentState?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(reviewedPlan.documentState?.isPendingInInbox, false)

        // Mark reportV1 reviewed WITHOUT reading first -> reviewed is tracked independently of read!
        let reviewedReport = try await store.markReviewed(
            documentID: reportV1.id,
            expectedRevision: "html-v1",
            at: t0.addingTimeInterval(35)
        )
        XCTAssertEqual(reviewedReport.documentState?.status, .reviewed)
        XCTAssertEqual(reviewedReport.documentState?.isCurrentRevisionRead, false)
        XCTAssertEqual(reviewedReport.documentState?.isCurrentRevisionReviewed, true)
        XCTAssertEqual(reviewedReport.documentState?.isPendingInInbox, false)

        let allReviewedCounts = await store.counts(in: libID)
        XCTAssertEqual(allReviewedCounts.pending, 0)
        XCTAssertEqual(allReviewedCounts.reviewed, 2)

        // Reopen reportV1 for review -> returns to unread because it was never read.
        let unreviewedReport = try await store.markUnreviewed(
            documentID: reportV1.id,
            expectedRevision: "html-v1",
            at: t0.addingTimeInterval(40)
        )
        XCTAssertEqual(unreviewedReport.documentState?.status, .unread)
        XCTAssertEqual(unreviewedReport.documentState?.isPendingInInbox, true)

        // Toggle read -> unread on planV1 after reopening.
        _ = try await store.markUnreviewed(documentID: planV1.id, expectedRevision: "plan-v1", at: t0.addingTimeInterval(41))
        let planReopened = try await XCTUnwrapAsync(store.documentState(for: planV1.id))
        XCTAssertEqual(planReopened.status, .readPendingReview)
        let unreadPlan = try await store.markUnread(documentID: planV1.id, expectedRevision: "plan-v1", at: t0.addingTimeInterval(42))
        XCTAssertEqual(unreadPlan.documentState?.status, .unread)
        XCTAssertEqual(unreadPlan.documentState?.isCurrentRevisionRead, false)

        // Re-read & re-review both before testing later changes.
        _ = try await store.markRead(documentID: planV1.id, expectedRevision: "plan-v1", sourceText: "# v1", at: t0.addingTimeInterval(45))
        _ = try await store.markReviewed(documentID: planV1.id, expectedRevision: "plan-v1", at: t0.addingTimeInterval(46))
        _ = try await store.markRead(documentID: reportV1.id, expectedRevision: "html-v1", sourceText: "<h1>v1</h1>", at: t0.addingTimeInterval(47))
        _ = try await store.markReviewed(documentID: reportV1.id, expectedRevision: "html-v1", at: t0.addingTimeInterval(48))

        // Later changes to both Markdown and HTML put both back in inbox as unread & unreviewed!
        let planV2 = makeDoc(libraryID: libID, path: "MigrationPlan.md", revision: "plan-v2")
        let reportV2 = makeDoc(libraryID: libID, path: "Benchmark.html", revision: "html-v2")
        let changeSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineDoc, planV2, reportV2],
                capturedAt: t0.addingTimeInterval(60)
            )
        )
        XCTAssertEqual(Set(changeSummary.changedDocuments), [planV2.id, reportV2.id])

        let planV2State = try await XCTUnwrapAsync(store.documentState(for: planV2.id))
        let reportV2State = try await XCTUnwrapAsync(store.documentState(for: reportV2.id))
        XCTAssertEqual(planV2State.status, .unread)
        XCTAssertEqual(planV2State.inboxReason, .changed)
        XCTAssertEqual(planV2State.previousRevision, "plan-v1")
        XCTAssertEqual(planV2State.lastReadRevision, "plan-v1")
        XCTAssertEqual(planV2State.lastReviewedRevision, "plan-v1")
        XCTAssertFalse(planV2State.isCurrentRevisionRead)
        XCTAssertFalse(planV2State.isCurrentRevisionReviewed)
        XCTAssertTrue(planV2State.canDiffSinceLastRead)

        XCTAssertEqual(reportV2State.status, .unread)
        XCTAssertEqual(reportV2State.inboxReason, .changed)
        XCTAssertTrue(reportV2State.canDiffSinceLastRead)

        // Reverting plan back to "plan-v1" bytes after intervening "plan-v2" does NOT silently inherit prior review.
        let revertSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineDoc, planV1, reportV2],
                capturedAt: t0.addingTimeInterval(90)
            )
        )
        XCTAssertEqual(revertSummary.changedDocuments, [planV1.id])
        let revertedState = try await XCTUnwrapAsync(store.documentState(for: planV1.id))
        XCTAssertEqual(revertedState.status, .unread)
        XCTAssertFalse(revertedState.isCurrentRevisionReviewed)
        XCTAssertTrue(revertedState.isPendingInInbox)

        // Format filter works cleanly.
        let htmlOnly = await store.documents(in: libID, filter: .pending, format: .html)
        let mdOnly = await store.documents(in: libID, filter: .pending, format: .markdown)
        XCTAssertEqual(htmlOnly.map(\.id), [reportV2.id])
        XCTAssertEqual(mdOnly.map(\.id), [planV1.id])
    }

    // MARK: - 3. Stale Actions Rejected Safely

    func testStaleActionsRejectedForChangedRenamedDeletedExcludedDisconnectedAndUnknownDocuments() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewStale")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_002_000)

        let docA = makeDoc(libraryID: libID, path: "A.md", revision: "rev-1")
        let docB = makeDoc(libraryID: libID, path: "B.md", revision: "rev-b1")
        let docC = makeDoc(libraryID: libID, path: "archive/C.md", revision: "rev-c1")
        let docD = makeDoc(libraryID: libID, path: "D.html", revision: "rev-d1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [docA, docB, docC, docD], capturedAt: t0)
        )

        // Change A -> rev-2, rename B -> B-renamed.md, exclude archive/C.md, delete D.html.
        let docAv2 = makeDoc(libraryID: libID, path: "A.md", revision: "rev-2")
        let docBRenamed = makeDoc(libraryID: libID, path: "B-renamed.md", revision: "rev-b1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [docAv2, docBRenamed],
                renames: [docB.id: docBRenamed.id],
                activeExclusions: ["archive"],
                capturedAt: t0.addingTimeInterval(10)
            )
        )

        // Stale markRead / markReviewed / markUnread / markUnreviewed / retainLastReadSource on A with rev-1.
        let staleRead = try await store.markRead(documentID: docA.id, expectedRevision: "rev-1", sourceText: "old")
        XCTAssertEqual(staleRead, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        let staleReview = try await store.markReviewed(documentID: docA.id, expectedRevision: "rev-1")
        XCTAssertEqual(staleReview, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        let staleUnread = try await store.markUnread(documentID: docA.id, expectedRevision: "rev-1")
        XCTAssertEqual(staleUnread, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        let staleUnreview = try await store.markUnreviewed(documentID: docA.id, expectedRevision: "rev-1")
        XCTAssertEqual(staleUnreview, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        let staleRetain = try await store.retainLastReadSource("old", for: docA.id, revision: "rev-1")
        XCTAssertEqual(staleRetain, .rejected(.staleRevision(documentID: docA.id, expectedRevision: "rev-1", currentRevision: "rev-2")))

        // A remains unread and has no retained source from the rejected stale write.
        let aState = try await XCTUnwrapAsync(store.documentState(for: docA.id))
        XCTAssertEqual(aState.status, .unread)
        let aRetained = await store.retainedLastReadSource(for: docA.id)
        XCTAssertNil(aRetained)

        // Old DocumentID after rename returns unknownDocument.
        let staleRenamedAction = try await store.markReviewed(documentID: docB.id, expectedRevision: "rev-b1")
        XCTAssertEqual(staleRenamedAction, .rejected(.unknownDocument(docB.id)))

        // Excluded & deleted documents reject actions as unavailable.
        let excludedAction = try await store.markRead(documentID: docC.id, expectedRevision: "rev-c1")
        XCTAssertEqual(excludedAction, .rejected(.documentUnavailable(documentID: docC.id, presence: .excluded)))

        let deletedAction = try await store.markReviewed(documentID: docD.id, expectedRevision: "rev-d1")
        XCTAssertEqual(deletedAction, .rejected(.documentUnavailable(documentID: docD.id, presence: .deleted)))

        // Unknown document returns unknownDocument.
        let unknownID = DocumentID(libraryID: libID, relativePath: "NeverExisted.md")
        let unknownAction = try await store.markRead(documentID: unknownID, expectedRevision: "rev-1")
        XCTAssertEqual(unknownAction, .rejected(.unknownDocument(unknownID)))

        // Disconnected library rejects actions as unavailable(.disconnected).
        try await store.markLibraryDisconnected(libraryID: libID, reason: "Volume ejected", at: t0.addingTimeInterval(20))
        let disconnectedAction = try await store.markRead(documentID: docAv2.id, expectedRevision: "rev-2")
        XCTAssertEqual(disconnectedAction, .rejected(.documentUnavailable(documentID: docAv2.id, presence: .disconnected)))
    }

    // MARK: - 4. Explicit Renames, Swaps, Chains & Rename-With-Edit

    func testExplicitRenamesSwapsChainsAndRenameWithContentChange() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewExplicitRenames")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_003_000)

        let baselineSeed = makeDoc(libraryID: libID, path: "Seed.md", revision: "seed-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [baselineSeed], capturedAt: t0)
        )

        let docA = makeDoc(libraryID: libID, path: "A.md", revision: "a-1")
        let docB = makeDoc(libraryID: libID, path: "B.md", revision: "b-1")
        let htmlDoc = makeDoc(libraryID: libID, path: "Report.html", revision: "h-1")
        let chainStart = makeDoc(libraryID: libID, path: "Chain0.md", revision: "c-1")

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineSeed, docA, docB, htmlDoc, chainStart],
                capturedAt: t0.addingTimeInterval(10)
            )
        )

        // Read & review A and htmlDoc; read B only; leave chainStart unread.
        _ = try await store.markRead(documentID: docA.id, expectedRevision: "a-1", sourceText: "Alpha v1", at: t0.addingTimeInterval(11))
        _ = try await store.markReviewed(documentID: docA.id, expectedRevision: "a-1", at: t0.addingTimeInterval(12))

        _ = try await store.markRead(documentID: docB.id, expectedRevision: "b-1", sourceText: "Beta v1", at: t0.addingTimeInterval(13))

        _ = try await store.markRead(documentID: htmlDoc.id, expectedRevision: "h-1", sourceText: "<h1>Report v1</h1>", at: t0.addingTimeInterval(14))
        _ = try await store.markReviewed(documentID: htmlDoc.id, expectedRevision: "h-1", at: t0.addingTimeInterval(15))

        // Swap A <-> B (unchanged content), rename+edit Report.html -> Q2Report.html (h-2),
        // and transitive chain Chain0.md -> Chain1.md -> Chain2.md.
        let swappedA = makeDoc(libraryID: libID, path: "A.md", revision: "b-1")
        let swappedB = makeDoc(libraryID: libID, path: "B.md", revision: "a-1")
        let renamedHTML = makeDoc(libraryID: libID, path: "Q2Report.html", revision: "h-2")
        let chainMidID = DocumentID(libraryID: libID, relativePath: "Chain1.md")
        let chainEnd = makeDoc(libraryID: libID, path: "Chain2.md", revision: "c-1")

        let summary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baselineSeed, swappedA, swappedB, renamedHTML, chainEnd],
                renames: [
                    docA.id: swappedB.id,
                    docB.id: swappedA.id,
                    htmlDoc.id: renamedHTML.id,
                    chainStart.id: chainMidID,
                    chainMidID: chainEnd.id
                ],
                capturedAt: t0.addingTimeInterval(30)
            )
        )

        XCTAssertEqual(summary.renamedDocuments.count, 4)
        XCTAssertTrue(summary.deletedDocuments.isEmpty)
        XCTAssertEqual(summary.changedDocuments, [renamedHTML.id])

        // Former A (now at B.md) stays reviewed with "Alpha v1" retained source.
        let bState = try await XCTUnwrapAsync(store.documentState(for: swappedB.id))
        XCTAssertEqual(bState.status, .reviewed)
        XCTAssertEqual(bState.renamedFrom, docA.id)
        let bSource = await store.retainedLastReadSource(for: swappedB.id)
        XCTAssertEqual(bSource?.text, "Alpha v1")
        XCTAssertEqual(bSource?.matchesCurrentRevision, true)

        // Former B (now at A.md) stays readPendingReview with "Beta v1" retained source.
        let aState = try await XCTUnwrapAsync(store.documentState(for: swappedA.id))
        XCTAssertEqual(aState.status, .readPendingReview)
        XCTAssertEqual(aState.renamedFrom, docB.id)
        let aSource = await store.retainedLastReadSource(for: swappedA.id)
        XCTAssertEqual(aSource?.text, "Beta v1")

        // Former Report.html (now Q2Report.html at h-2) re-enters inbox as unread while keeping "<h1>Report v1</h1>" for diff!
        let htmlState = try await XCTUnwrapAsync(store.documentState(for: renamedHTML.id))
        XCTAssertEqual(htmlState.status, .unread)
        XCTAssertEqual(htmlState.renamedFrom, htmlDoc.id)
        XCTAssertEqual(htmlState.inboxReason, .changed)
        XCTAssertTrue(htmlState.canDiffSinceLastRead)
        let htmlSource = await store.retainedLastReadSource(for: renamedHTML.id)
        XCTAssertEqual(htmlSource?.revision, "h-1")
        XCTAssertEqual(htmlSource?.text, "<h1>Report v1</h1>")
        XCTAssertEqual(htmlSource?.matchesCurrentRevision, false)

        // Transitive chain preserved unread status without creating a delete+add.
        let chainState = try await XCTUnwrapAsync(store.documentState(for: chainEnd.id))
        XCTAssertEqual(chainState.status, .unread)
        XCTAssertEqual(chainState.renamedFrom, chainStart.id)
        let oldChainState = await store.documentState(for: chainStart.id)
        XCTAssertNil(oldChainState)

        // Rename + brand-new file created at vacated path.
        let movedSeed = makeDoc(libraryID: libID, path: "SeedArchive.md", revision: "seed-1")
        let brandNewSeed = makeDoc(libraryID: libID, path: "Seed.md", revision: "seed-new-1")
        let moveAndReplace = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [movedSeed, brandNewSeed, swappedA, swappedB, renamedHTML, chainEnd],
                renames: [baselineSeed.id: movedSeed.id],
                capturedAt: t0.addingTimeInterval(60)
            )
        )
        XCTAssertEqual(moveAndReplace.addedDocuments, [brandNewSeed.id])
        XCTAssertEqual(moveAndReplace.renamedDocuments.map(\.to), [movedSeed.id])
        let movedSeedState = try await XCTUnwrapAsync(store.documentState(for: movedSeed.id))
        let newSeedState = try await XCTUnwrapAsync(store.documentState(for: brandNewSeed.id))
        XCTAssertEqual(movedSeedState.status, .baseline)
        XCTAssertEqual(newSeedState.status, .unread)
        XCTAssertEqual(newSeedState.origin, .addedAfterBaseline)
    }

    // MARK: - 5. Offline Renames via FilesystemIdentity, Hard-Link Safety & Atomic Saves

    func testOfflineRenamesViaFilesystemIdentityAndHardLinkSafetyAndAtomicSaves() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewOfflineRenames")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_004_000)

        let idGuide = FilesystemIdentity(systemNumber: 1, fileNumber: 101)
        let idReport = FilesystemIdentity(systemNumber: 1, fileNumber: 102)
        let idAtomic = FilesystemIdentity(systemNumber: 1, fileNumber: 103)
        let idAtomicNewInode = FilesystemIdentity(systemNumber: 1, fileNumber: 203)
        let idHardLinkShared = FilesystemIdentity(systemNumber: 1, fileNumber: 104)
        let idReplacedOld = FilesystemIdentity(systemNumber: 1, fileNumber: 105)
        let idReplacementNew = FilesystemIdentity(systemNumber: 1, fileNumber: 205)

        do {
            let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
            let seed = makeDoc(libraryID: libID, path: "Seed.md", revision: "s1")
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libID, documents: [seed], capturedAt: t0))

            let guide = makeDoc(libraryID: libID, path: "Guide.md", revision: "g-1", identity: idGuide)
            let report = makeDoc(libraryID: libID, path: "Report.html", revision: "r-1", identity: idReport)
            let atomic = makeDoc(libraryID: libID, path: "Atomic.md", revision: "at-1", identity: idAtomic)
            let link1 = makeDoc(libraryID: libID, path: "HardLink1.md", revision: "hl-1", identity: idHardLinkShared)
            let link2 = makeDoc(libraryID: libID, path: "HardLink2.md", revision: "hl-1", identity: idHardLinkShared)
            let replaced = makeDoc(libraryID: libID, path: "Slot.md", revision: "slot-1", identity: idReplacedOld)

            _ = try await store.reconcile(
                ReviewLibrarySnapshot(
                    libraryID: libID,
                    documents: [seed, guide, report, atomic, link1, link2, replaced],
                    capturedAt: t0.addingTimeInterval(10)
                )
            )

            _ = try await store.markRead(documentID: guide.id, expectedRevision: "g-1", sourceText: "Guide v1", at: t0.addingTimeInterval(11))
            _ = try await store.markReviewed(documentID: guide.id, expectedRevision: "g-1", at: t0.addingTimeInterval(12))

            _ = try await store.markRead(documentID: report.id, expectedRevision: "r-1", sourceText: "<html>v1</html>", at: t0.addingTimeInterval(13))
            _ = try await store.markReviewed(documentID: report.id, expectedRevision: "r-1", at: t0.addingTimeInterval(14))

            _ = try await store.markRead(documentID: atomic.id, expectedRevision: "at-1", sourceText: "Atomic v1", at: t0.addingTimeInterval(15))
            _ = try await store.markReviewed(documentID: atomic.id, expectedRevision: "at-1", at: t0.addingTimeInterval(16))

            _ = try await store.markRead(documentID: replaced.id, expectedRevision: "slot-1", sourceText: "Slot original", at: t0.addingTimeInterval(17))
            _ = try await store.markReviewed(documentID: replaced.id, expectedRevision: "slot-1", at: t0.addingTimeInterval(18))
        }

        // Simulate app restart — fresh ReviewInboxStore loads durable state from disk.
        let restarted = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let seed = makeDoc(libraryID: libID, path: "Seed.md", revision: "s1")

        // Offline operations (renames dict is EMPTY):
        // 1. Pure offline rename: Guide.md -> docs/Guide.md (same inode, same revision)
        let movedGuide = makeDoc(libraryID: libID, path: "docs/Guide.md", revision: "g-1", identity: idGuide)
        // 2. Offline rename + edit: Report.html -> reports/Q3.html (same inode, rev r-2)
        let movedEditedReport = makeDoc(libraryID: libID, path: "reports/Q3.html", revision: "r-2", identity: idReport)
        // 3. Atomic save on Atomic.md: inode changes 103 -> 203, rev at-2 (NOT a rename!)
        let atomicSaved = makeDoc(libraryID: libID, path: "Atomic.md", revision: "at-2", identity: idAtomicNewInode)
        // 4. Hard-link ambiguity: both HardLink1.md and HardLink2.md disappear, one new path HardLink3.md appears with shared inode -> must NOT guess!
        let hardLink3 = makeDoc(libraryID: libID, path: "HardLink3.md", revision: "hl-1", identity: idHardLinkShared)
        // 5. Move Slot.md -> OldSlot.md (inode 105) AND create brand-new Slot.md (inode 205)
        let movedSlot = makeDoc(libraryID: libID, path: "OldSlot.md", revision: "slot-1", identity: idReplacedOld)
        let newSlot = makeDoc(libraryID: libID, path: "Slot.md", revision: "slot-brand-new", identity: idReplacementNew)

        let summary = try await restarted.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [seed, movedGuide, movedEditedReport, atomicSaved, hardLink3, movedSlot, newSlot],
                renames: [:],
                capturedAt: t0.addingTimeInterval(100)
            )
        )

        // Verify offline renames matched uniquely by FilesystemIdentity.
        let renameByTarget = Dictionary(uniqueKeysWithValues: summary.renamedDocuments.map { ($0.to, $0) })
        XCTAssertEqual(renameByTarget.count, 3)
        XCTAssertEqual(
            renameByTarget[movedGuide.id],
            ReviewRenamedDocument(
                from: DocumentID(libraryID: libID, relativePath: "Guide.md"),
                to: movedGuide.id,
                matchedByFilesystemIdentity: true,
                contentChanged: false
            )
        )
        XCTAssertEqual(
            renameByTarget[movedEditedReport.id],
            ReviewRenamedDocument(
                from: DocumentID(libraryID: libID, relativePath: "Report.html"),
                to: movedEditedReport.id,
                matchedByFilesystemIdentity: true,
                contentChanged: true
            )
        )
        XCTAssertEqual(
            renameByTarget[movedSlot.id],
            ReviewRenamedDocument(
                from: DocumentID(libraryID: libID, relativePath: "Slot.md"),
                to: movedSlot.id,
                matchedByFilesystemIdentity: true,
                contentChanged: false
            )
        )

        // Pure offline rename kept reviewed status & retained source.
        let guideState = try await XCTUnwrapAsync(restarted.documentState(for: movedGuide.id))
        XCTAssertEqual(guideState.status, .reviewed)
        let movedGuideSource = await restarted.retainedLastReadSource(for: movedGuide.id)
        XCTAssertEqual(movedGuideSource?.text, "Guide v1")

        // Offline rename + edit entered inbox as unread and retained pre-rename last-read source for diff!
        let reportState = try await XCTUnwrapAsync(restarted.documentState(for: movedEditedReport.id))
        XCTAssertEqual(reportState.status, .unread)
        XCTAssertTrue(reportState.canDiffSinceLastRead)
        let reportRetained = await restarted.retainedLastReadSource(for: movedEditedReport.id)
        XCTAssertEqual(reportRetained?.text, "<html>v1</html>")
        XCTAssertEqual(reportRetained?.revision, "r-1")

        // Atomic save was handled in-place (not renamed), updated inode, entered inbox, kept last-read source.
        XCTAssertTrue(summary.changedDocuments.contains(atomicSaved.id))
        let atomicState = try await XCTUnwrapAsync(restarted.documentState(for: atomicSaved.id))
        XCTAssertNil(atomicState.renamedFrom)
        XCTAssertEqual(atomicState.filesystemIdentity, idAtomicNewInode)
        XCTAssertEqual(atomicState.status, .unread)
        let atomicRetained = await restarted.retainedLastReadSource(for: atomicSaved.id)
        XCTAssertEqual(atomicRetained?.text, "Atomic v1")

        // Hard-link ambiguity did NOT merge; both old paths became deleted and HardLink3.md was added fresh.
        XCTAssertTrue(summary.addedDocuments.contains(hardLink3.id))
        XCTAssertEqual(
            Set(summary.deletedDocuments),
            [
                DocumentID(libraryID: libID, relativePath: "HardLink1.md"),
                DocumentID(libraryID: libID, relativePath: "HardLink2.md")
            ]
        )

        // Moved Slot.md preserved reviewed state while brand-new Slot.md entered inbox as unread!
        let movedSlotState = try await XCTUnwrapAsync(restarted.documentState(for: movedSlot.id))
        let newSlotState = try await XCTUnwrapAsync(restarted.documentState(for: newSlot.id))
        XCTAssertEqual(movedSlotState.status, .reviewed)
        XCTAssertEqual(newSlotState.status, .unread)
        XCTAssertEqual(newSlotState.origin, .addedAfterBaseline)
        XCTAssertEqual(newSlotState.filesystemIdentity, idReplacementNew)
    }

    // MARK: - 6. Deleted, Recreated, Excluded & Un-excluded Documents

    func testDeletedExcludedAndRestoredDocuments() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewDeleteExclude")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_005_000)

        let keep = makeDoc(libraryID: libID, path: "Keep.md", revision: "k-1")
        let toDelete = makeDoc(libraryID: libID, path: "Temp.md", revision: "d-1")
        let archivedBase = makeDoc(libraryID: libID, path: "archive/OldNote.md", revision: "a-1")
        let generatedDoc = makeDoc(libraryID: libID, path: "docs/generated/Report.html", revision: "g-1")
        let draftDoc = makeDoc(libraryID: libID, path: "notes/Idea.draft.md", revision: "dr-1")
        let explicitExcluded = makeDoc(libraryID: libID, path: "Secret.md", revision: "s-1")

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep, toDelete, archivedBase, generatedDoc, draftDoc, explicitExcluded],
                capturedAt: t0
            )
        )

        // Read & review Temp.md and generatedDoc (after an edit) so we can check retained source behavior.
        let toDeleteV2 = makeDoc(libraryID: libID, path: "Temp.md", revision: "d-2")
        let generatedV2 = makeDoc(libraryID: libID, path: "docs/generated/Report.html", revision: "g-2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep, toDeleteV2, archivedBase, generatedV2, draftDoc, explicitExcluded],
                capturedAt: t0.addingTimeInterval(10)
            )
        )
        _ = try await store.markRead(documentID: toDeleteV2.id, expectedRevision: "d-2", sourceText: "Temp v2", at: t0.addingTimeInterval(11))
        _ = try await store.markReviewed(documentID: toDeleteV2.id, expectedRevision: "d-2", at: t0.addingTimeInterval(12))
        _ = try await store.markRead(documentID: generatedV2.id, expectedRevision: "g-2", sourceText: "<p>Gen v2</p>", at: t0.addingTimeInterval(13))
        _ = try await store.markReviewed(documentID: generatedV2.id, expectedRevision: "g-2", at: t0.addingTimeInterval(14))

        // Delete Temp.md and exclude the 4 excluded docs via both activeExclusions and excludedDocumentIDs.
        let dropSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep],
                excludedDocumentIDs: [explicitExcluded.id],
                activeExclusions: ["archive", "docs/generated", "*.draft.md"],
                capturedAt: t0.addingTimeInterval(20)
            )
        )

        XCTAssertEqual(dropSummary.deletedDocuments, [toDeleteV2.id])
        XCTAssertEqual(
            Set(dropSummary.excludedDocuments),
            [archivedBase.id, generatedV2.id, draftDoc.id, explicitExcluded.id]
        )

        let deletedState = try await XCTUnwrapAsync(store.documentState(for: toDeleteV2.id))
        XCTAssertEqual(deletedState.presence, .deleted)
        XCTAssertFalse(deletedState.isPendingInInbox)
        XCTAssertNil(deletedState.retainedReadSource)
        XCTAssertEqual(deletedState.retainedSourceUnavailableReason, .documentUnavailable(.deleted))

        let excludedGenState = try await XCTUnwrapAsync(store.documentState(for: generatedV2.id))
        XCTAssertEqual(excludedGenState.presence, .excluded)
        XCTAssertFalse(excludedGenState.isPendingInInbox)

        // Recreate Temp.md with the EXACT same revision "d-2" -> must enter inbox as unread (.recreated)!
        // Un-exclude archive/OldNote.md unchanged -> stays .baseline (no inbox flood!).
        // Un-exclude docs/generated/Report.html with new revision "g-3" -> enters inbox as .unread with "g-2" retained source intact!
        let generatedV3 = makeDoc(libraryID: libID, path: "docs/generated/Report.html", revision: "g-3")
        let restoreSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [keep, toDeleteV2, archivedBase, generatedV3],
                excludedDocumentIDs: [explicitExcluded.id],
                activeExclusions: ["*.draft.md"],
                capturedAt: t0.addingTimeInterval(40)
            )
        )

        XCTAssertEqual(restoreSummary.addedDocuments, [toDeleteV2.id])
        XCTAssertEqual(Set(restoreSummary.restoredDocuments), [archivedBase.id, generatedV3.id])
        XCTAssertEqual(restoreSummary.changedDocuments, [generatedV3.id])

        let recreatedState = try await XCTUnwrapAsync(store.documentState(for: toDeleteV2.id))
        XCTAssertEqual(recreatedState.presence, .present)
        XCTAssertEqual(recreatedState.status, .unread)
        XCTAssertEqual(recreatedState.inboxReason, .recreated)
        XCTAssertFalse(recreatedState.isCurrentRevisionReviewed)

        let unexcludedBaseline = try await XCTUnwrapAsync(store.documentState(for: archivedBase.id))
        XCTAssertEqual(unexcludedBaseline.presence, .present)
        XCTAssertEqual(unexcludedBaseline.status, .baseline)
        XCTAssertFalse(unexcludedBaseline.isPendingInInbox)

        let unexcludedChanged = try await XCTUnwrapAsync(store.documentState(for: generatedV3.id))
        XCTAssertEqual(unexcludedChanged.presence, .present)
        XCTAssertEqual(unexcludedChanged.status, .unread)
        XCTAssertTrue(unexcludedChanged.canDiffSinceLastRead)
        let unexcludedSource = await store.retainedLastReadSource(for: generatedV3.id)
        XCTAssertEqual(unexcludedSource?.text, "<p>Gen v2</p>")
    }

    // MARK: - 7. Disconnected Library & Reconnect

    func testDisconnectedLibraryPreservesStateAndReconnectDetectsChangesWithoutFlooding() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewDisconnect")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libID = UUID()
        let unbaselinedLibID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_006_000)

        let idRenamed = FilesystemIdentity(systemNumber: 2, fileNumber: 500)
        let baseUnchanged = makeDoc(libraryID: libID, path: "Base.md", revision: "b-1")
        let baseModified = makeDoc(libraryID: libID, path: "EditedWhileOffline.md", revision: "e-1")
        let baseDeleted = makeDoc(libraryID: libID, path: "GoneWhileOffline.md", revision: "del-1")
        let baseRenamed = makeDoc(libraryID: libID, path: "MoveMe.md", revision: "m-1", identity: idRenamed)

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baseUnchanged, baseModified, baseDeleted, baseRenamed],
                capturedAt: t0
            )
        )

        // Read baseModified before disconnect so we have a last-read source for diff on reconnect.
        _ = try await store.markRead(
            documentID: baseModified.id,
            expectedRevision: "e-1",
            sourceText: "Before disconnect",
            at: t0.addingTimeInterval(5)
        )

        // Add one unread post-baseline doc before disconnect.
        let pendingBeforeDisconnect = makeDoc(libraryID: libID, path: "Pending.html", revision: "p-1")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baseUnchanged, baseModified, baseDeleted, baseRenamed, pendingBeforeDisconnect],
                capturedAt: t0.addingTimeInterval(10)
            )
        )
        let preDisconnectCounts = await store.counts(in: libID)
        XCTAssertEqual(preDisconnectCounts.pending, 1)

        // Disconnect the library (folder unavailable).
        try await store.markLibraryDisconnected(
            libraryID: libID,
            reason: "External drive not mounted",
            at: t0.addingTimeInterval(20)
        )

        let disconnectedLibState = try await XCTUnwrapAsync(store.libraryState(for: libID))
        XCTAssertFalse(disconnectedLibState.connectionState.isConnected)
        XCTAssertEqual(disconnectedLibState.presentDocumentCount, 0)
        XCTAssertEqual(disconnectedLibState.pendingInboxCount, 0)
        XCTAssertEqual(disconnectedLibState.retainedSourceCount, 1)

        let disconnectedCounts = await store.counts(in: libID)
        XCTAssertEqual(disconnectedCounts.pending, 0)
        XCTAssertEqual(disconnectedCounts.disconnected, 5)

        // Reconnect with full scan:
        // - baseUnchanged unchanged -> stays baseline
        // - pendingBeforeDisconnect unchanged -> returns as unread
        // - baseModified changed -> enters inbox with retained "Before disconnect" source
        // - baseRenamed moved offline -> matched by FilesystemIdentity, stays baseline
        // - baseDeleted missing -> transitions to .deleted
        // - newWhileOffline added -> enters inbox as unread
        let editedV2 = makeDoc(libraryID: libID, path: "EditedWhileOffline.md", revision: "e-2")
        let movedTarget = makeDoc(libraryID: libID, path: "Moved.md", revision: "m-1", identity: idRenamed)
        let newWhileOffline = makeDoc(libraryID: libID, path: "AddedOffline.html", revision: "new-1")

        let reconnectSummary = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [baseUnchanged, editedV2, movedTarget, pendingBeforeDisconnect, newWhileOffline],
                capturedAt: t0.addingTimeInterval(60)
            )
        )

        XCTAssertTrue(reconnectSummary.reconnectedFromDisconnected)
        XCTAssertFalse(reconnectSummary.wasInitialBaseline)
        XCTAssertEqual(reconnectSummary.addedDocuments, [newWhileOffline.id])
        XCTAssertEqual(reconnectSummary.changedDocuments, [editedV2.id])
        XCTAssertEqual(reconnectSummary.deletedDocuments, [baseDeleted.id])
        XCTAssertEqual(reconnectSummary.renamedDocuments.map(\.to), [movedTarget.id])
        XCTAssertEqual(reconnectSummary.unchangedCount, 2)

        let pendingAfterReconnect = await store.documents(in: libID, filter: .pending)
        XCTAssertEqual(
            Set(pendingAfterReconnect.map(\.id)),
            [pendingBeforeDisconnect.id, editedV2.id, newWhileOffline.id]
        )
        let editedRetained = await store.retainedLastReadSource(for: editedV2.id)
        XCTAssertEqual(editedRetained?.text, "Before disconnect")
        let baseUnchangedState = await store.documentState(for: baseUnchanged.id)
        XCTAssertEqual(baseUnchangedState?.status, .baseline)
        let movedTargetState = await store.documentState(for: movedTarget.id)
        XCTAssertEqual(movedTargetState?.status, .baseline)

        // Disconnecting an unbaselined library still establishes a silent baseline when first scanned.
        try await store.markLibraryDisconnected(libraryID: unbaselinedLibID, reason: "Missing on launch", at: t0)
        let unbaselinedDoc = makeDoc(libraryID: unbaselinedLibID, path: "ExistingNote.md", revision: "u-1")
        let firstConnectSummary = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: unbaselinedLibID, documents: [unbaselinedDoc], capturedAt: t0.addingTimeInterval(5))
        )
        XCTAssertTrue(firstConnectSummary.wasInitialBaseline)
        XCTAssertTrue(firstConnectSummary.reconnectedFromDisconnected)
        let unbaselinedCounts = await store.counts(in: unbaselinedLibID)
        XCTAssertEqual(unbaselinedCounts.pending, 0)
    }

    // MARK: - 8. Bounded Last-Read Source Retention, Eviction & Clearing

    func testBoundedLastReadSourceRetentionSeparateFromLatestRevisionAndEvictionAndClearing() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewRetention")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let policy = ReviewRetentionPolicy(
            maxBytesPerDocument: 50,
            maxTotalBytes: 80,
            maxSnapshotCount: 2,
            maxHistoryEvents: 100,
            maxSnapshotAge: 3_600
        )
        let store = try ReviewInboxStore(storageDirectoryURL: storageDir, retentionPolicy: policy)
        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_007_000)

        let doc1 = makeDoc(libraryID: libID, path: "Doc1.md", revision: "1-v1")
        let doc2 = makeDoc(libraryID: libID, path: "Doc2.md", revision: "2-v1")
        let doc3 = makeDoc(libraryID: libID, path: "Doc3.md", revision: "3-v1")
        let bigDoc = makeDoc(libraryID: libID, path: "Big.md", revision: "big-v1")

        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1, doc2, doc3, bigDoc], capturedAt: t0)
        )

        // Read doc1 at v1 -> retain 30-byte source.
        let v1Text = String(repeating: "a", count: 30)
        _ = try await store.markRead(documentID: doc1.id, expectedRevision: "1-v1", sourceText: v1Text, at: t0.addingTimeInterval(1))

        // Reconcile doc1 to v2, then v3 WITHOUT re-reading -> retained source MUST stay pinned to v1!
        let doc1v2 = makeDoc(libraryID: libID, path: "Doc1.md", revision: "1-v2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1v2, doc2, doc3, bigDoc], capturedAt: t0.addingTimeInterval(2))
        )
        let doc1v3 = makeDoc(libraryID: libID, path: "Doc1.md", revision: "1-v3")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1v3, doc2, doc3, bigDoc], capturedAt: t0.addingTimeInterval(3))
        )

        let retainedV1 = try await XCTUnwrapAsync(store.retainedLastReadSource(for: doc1.id))
        XCTAssertEqual(retainedV1.revision, "1-v1")
        XCTAssertEqual(retainedV1.text, v1Text)
        XCTAssertFalse(retainedV1.matchesCurrentRevision)

        // Reading doc1 at v3 replaces the v1 file on disk and deletes the old snapshot file.
        let v3Text = String(repeating: "b", count: 35)
        _ = try await store.markRead(documentID: doc1.id, expectedRevision: "1-v3", sourceText: v3Text, at: t0.addingTimeInterval(4))
        let retainedV3 = try await XCTUnwrapAsync(store.retainedLastReadSource(for: doc1.id))
        XCTAssertEqual(retainedV3.revision, "1-v3")
        XCTAssertEqual(retainedV3.text, v3Text)
        XCTAssertTrue(retainedV3.matchesCurrentRevision)
        XCTAssertEqual(snapshotFileCount(in: store), 1)

        // Oversized document (> 50 bytes) still marks read, records .exceedsPerDocumentLimit, and does NOT evict doc1.
        let oversizedText = String(repeating: "x", count: 60)
        let bigRead = try await store.markRead(documentID: bigDoc.id, expectedRevision: "big-v1", sourceText: oversizedText, at: t0.addingTimeInterval(5))
        XCTAssertTrue(bigRead.isApplied)
        XCTAssertEqual(bigRead.documentState?.isCurrentRevisionRead, true)
        XCTAssertNil(bigRead.documentState?.retainedReadSource)
        XCTAssertEqual(
            bigRead.documentState?.retainedSourceUnavailableReason,
            .exceedsPerDocumentLimit(actualBytes: 60, limitBytes: 50)
        )
        let doc1AfterBig = await store.retainedLastReadSource(for: doc1.id)
        XCTAssertNotNil(doc1AfterBig)

        // Read doc2 (35 bytes) -> total 70 <= 80, count 2 <= 2.
        let doc2Text = String(repeating: "c", count: 35)
        _ = try await store.markRead(documentID: doc2.id, expectedRevision: "2-v1", sourceText: doc2Text, at: t0.addingTimeInterval(6))
        let usageAfterDoc2 = await store.retentionUsage()
        XCTAssertEqual(usageAfterDoc2.snapshotCount, 2)
        XCTAssertEqual(usageAfterDoc2.totalBytes, 70)
        XCTAssertEqual(snapshotFileCount(in: store), 2)

        // Read doc3 (30 bytes) -> exceeds both count (3 > 2) and totalBytes (100 > 80) -> evicts oldest (doc1)!
        let doc3Text = String(repeating: "d", count: 30)
        _ = try await store.markRead(documentID: doc3.id, expectedRevision: "3-v1", sourceText: doc3Text, at: t0.addingTimeInterval(7))

        let usageAfterDoc3 = await store.retentionUsage()
        XCTAssertEqual(usageAfterDoc3.snapshotCount, 2)
        XCTAssertEqual(usageAfterDoc3.totalBytes, 65)
        XCTAssertEqual(snapshotFileCount(in: store), 2)

        let doc1EvictedSource = await store.retainedLastReadSource(for: doc1.id)
        XCTAssertNil(doc1EvictedSource)
        let doc1AfterEviction = try await XCTUnwrapAsync(store.documentState(for: doc1.id))
        XCTAssertEqual(doc1AfterEviction.retainedSourceUnavailableReason, .evictedForBudget)
        XCTAssertEqual(doc1AfterEviction.lastReadRevision, "1-v3") // Read state preserved!
        let doc2StillPresent = await store.retainedLastReadSource(for: doc2.id)
        let doc3StillPresent = await store.retainedLastReadSource(for: doc3.id)
        XCTAssertNotNil(doc2StillPresent)
        XCTAssertNotNil(doc3StillPresent)

        // Reading doc2 at a newer revision WITHOUT sourceText clears older revision's snapshot so it is never misattributed.
        let doc2v2 = makeDoc(libraryID: libID, path: "Doc2.md", revision: "2-v2")
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(libraryID: libID, documents: [doc1v3, doc2v2, doc3, bigDoc], capturedAt: t0.addingTimeInterval(8))
        )
        _ = try await store.markRead(documentID: doc2v2.id, expectedRevision: "2-v2", sourceText: nil, at: t0.addingTimeInterval(9))
        let doc2ClearedSource = await store.retainedLastReadSource(for: doc2v2.id)
        XCTAssertNil(doc2ClearedSource)
        XCTAssertEqual(snapshotFileCount(in: store), 1)

        // Attach source asynchronously via retainLastReadSource when revision matches lastReadRevision.
        let asyncAttach = try await store.retainLastReadSource("doc2 v2 body", for: doc2v2.id, revision: "2-v2", at: t0.addingTimeInterval(10))
        XCTAssertTrue(asyncAttach.isApplied)
        let doc2Attached = await store.retainedLastReadSource(for: doc2v2.id)
        XCTAssertEqual(doc2Attached?.text, "doc2 v2 body")

        // Explicit clearRetainedSources clears snapshot files while keeping read/review status intact.
        try await store.clearRetainedSources(forLibraryID: libID)
        let usageAfterClear = await store.retentionUsage()
        XCTAssertEqual(usageAfterClear.snapshotCount, 0)
        XCTAssertEqual(snapshotFileCount(in: store), 0)
        let doc2AfterClear = await store.documentState(for: doc2v2.id)
        XCTAssertEqual(doc2AfterClear?.lastReadRevision, "2-v2")
        XCTAssertEqual(doc2AfterClear?.retainedSourceUnavailableReason, .clearedByUser)

        // Age expiry test (> 3600 seconds later).
        _ = try await store.retainLastReadSource("fresh", for: doc2v2.id, revision: "2-v2", at: t0.addingTimeInterval(100))
        let usageBeforeExpiry = await store.retentionUsage()
        XCTAssertEqual(usageBeforeExpiry.snapshotCount, 1)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libID,
                documents: [doc1v3, doc2v2, doc3, bigDoc],
                capturedAt: t0.addingTimeInterval(4_000)
            )
        )
        let usageAfterExpiry = await store.retentionUsage()
        XCTAssertEqual(usageAfterExpiry.snapshotCount, 0)
        let doc2AfterExpiry = await store.documentState(for: doc2v2.id)
        XCTAssertEqual(doc2AfterExpiry?.retainedSourceUnavailableReason, .expired)
    }

    // MARK: - 9. Persistence Across Restart, Changed While Closed, Search Index Loss & Zero Library Writes

    func testPersistenceRestartChangedWhileClosedIndexLossAndZeroUserLibraryWrites() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewPersistenceE2E")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let userLibraryRoot = workspace.appendingPathComponent("UserNotes", isDirectory: true)
        let appSupportRoot = workspace.appendingPathComponent("AppSupport", isDirectory: true)
        let reviewStorageDir = appSupportRoot.appendingPathComponent("NeonInk/Review", isDirectory: true)
        let rebuildableSearchIndexURL = appSupportRoot.appendingPathComponent("NeonInk/search-index.sqlite", isDirectory: false)

        try FileManager.default.createDirectory(at: userLibraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rebuildableSearchIndexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mock-sqlite-search-index-bytes".utf8).write(to: rebuildableSearchIndexURL, options: .atomic)

        // Populate synthetic user library with Markdown & HTML.
        _ = try writeUTF8("# Handbook\n\nOriginal baseline content.\n", to: "Handbook.md", in: userLibraryRoot)
        _ = try writeUTF8("# Rename Me\n\nStable notes.\n", to: "Draft.md", in: userLibraryRoot)
        _ = try writeUTF8("# Delete Me\n\nTemporary note.\n", to: "Scratch.md", in: userLibraryRoot)
        _ = try writeUTF8("<html><body><h1>Q1</h1></body></html>", to: "reports/Q1.html", in: userLibraryRoot)

        let library = LibraryRecord(displayName: "UserNotes", rootPath: userLibraryRoot.path)
        let inventoryBeforeSession1 = try snapshotDirectoryInventory(at: userLibraryRoot)

        let t0 = Date(timeIntervalSince1970: 1_700_008_000)

        // Session 1: Baseline, read Handbook.md & Draft.md, review Draft.md, verify zero writes to userLibraryRoot.
        do {
            let store1 = try ReviewInboxStore(storageDirectoryURL: reviewStorageDir)
            XCTAssertFalse(LibraryFileSystem.pathComponentsContain(root: userLibraryRoot, candidate: store1.storageDirectoryURL))

            let initialSnapshot = try scanSyntheticSnapshot(for: library, capturedAt: t0)
            let baselineSummary = try await store1.reconcile(initialSnapshot)
            XCTAssertTrue(baselineSummary.wasInitialBaseline)
            let session1Counts = await store1.counts(in: library.id)
            XCTAssertEqual(session1Counts.pending, 0)

            let handbookID = DocumentID(libraryID: library.id, relativePath: "Handbook.md")
            let handbookRev = try XCTUnwrap(initialSnapshot.documents.first { $0.id == handbookID }?.contentRevision)
            _ = try await store1.markRead(
                documentID: handbookID,
                expectedRevision: handbookRev,
                sourceText: "# Handbook\n\nOriginal baseline content.\n",
                at: t0.addingTimeInterval(5)
            )

            let draftID = DocumentID(libraryID: library.id, relativePath: "Draft.md")
            let draftRev = try XCTUnwrap(initialSnapshot.documents.first { $0.id == draftID }?.contentRevision)
            _ = try await store1.markRead(
                documentID: draftID,
                expectedRevision: draftRev,
                sourceText: "# Rename Me\n\nStable notes.\n",
                at: t0.addingTimeInterval(6)
            )
            _ = try await store1.markReviewed(
                documentID: draftID,
                expectedRevision: draftRev,
                at: t0.addingTimeInterval(7)
            )

            // Confirm zero writes inside userLibraryRoot during Session 1.
            XCTAssertEqual(inventoryBeforeSession1, try snapshotDirectoryInventory(at: userLibraryRoot))
        }

        // While app is closed:
        // 1. Delete the rebuildable search SQLite index completely (index loss!).
        try FileManager.default.removeItem(at: rebuildableSearchIndexURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rebuildableSearchIndexURL.path))

        // 2. Drop an orphan file into snapshots/ to verify orphan cleanup on restart.
        let orphanFile = reviewStorageDir.appendingPathComponent("snapshots/orphan-crash.utf8")
        try Data("orphan".utf8).write(to: orphanFile)

        // 3. Perform external edits while closed:
        //    - Modify Handbook.md
        //    - Rename Draft.md -> Published.md (real filesystem move preserving inode)
        //    - Delete Scratch.md
        //    - Create a new standalone HTML report reports/Q2.html
        _ = try writeUTF8("# Handbook\n\nUpdated while Neon Ink was closed.\n", to: "Handbook.md", in: userLibraryRoot)
        try FileManager.default.moveItem(
            at: userLibraryRoot.appendingPathComponent("Draft.md"),
            to: userLibraryRoot.appendingPathComponent("Published.md")
        )
        try FileManager.default.removeItem(at: userLibraryRoot.appendingPathComponent("Scratch.md"))
        _ = try writeUTF8("<html><body><h1>Q2 Benchmark</h1></body></html>", to: "reports/Q2.html", in: userLibraryRoot)

        let inventoryBeforeSession2 = try snapshotDirectoryInventory(at: userLibraryRoot)

        // Session 2: Reopen ReviewInboxStore after restart and index loss.
        let store2 = try ReviewInboxStore(storageDirectoryURL: reviewStorageDir)

        // Orphan snapshot was cleaned up on load.
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanFile.path))

        // Pre-restart durable state survived search index deletion.
        let handbookID = DocumentID(libraryID: library.id, relativePath: "Handbook.md")
        let handbookPreReconcileSource = await store2.retainedLastReadSource(for: handbookID)
        XCTAssertEqual(
            handbookPreReconcileSource?.text,
            "# Handbook\n\nOriginal baseline content.\n"
        )

        // Reconcile fresh scan from disk.
        let postRestartSnapshot = try scanSyntheticSnapshot(for: library, capturedAt: t0.addingTimeInterval(300))
        let reconcileSummary = try await store2.reconcile(postRestartSnapshot)

        let q2ID = DocumentID(libraryID: library.id, relativePath: "reports/Q2.html")
        let publishedID = DocumentID(libraryID: library.id, relativePath: "Published.md")
        let scratchID = DocumentID(libraryID: library.id, relativePath: "Scratch.md")
        let q1ID = DocumentID(libraryID: library.id, relativePath: "reports/Q1.html")

        XCTAssertFalse(reconcileSummary.wasInitialBaseline)
        XCTAssertEqual(reconcileSummary.addedDocuments, [q2ID])
        XCTAssertEqual(reconcileSummary.changedDocuments, [handbookID])
        XCTAssertEqual(reconcileSummary.deletedDocuments, [scratchID])
        XCTAssertEqual(reconcileSummary.renamedDocuments.count, 1)
        XCTAssertEqual(reconcileSummary.renamedDocuments.first?.to, publishedID)
        XCTAssertEqual(reconcileSummary.renamedDocuments.first?.matchedByFilesystemIdentity, true)
        XCTAssertEqual(reconcileSummary.renamedDocuments.first?.contentChanged, false)

        // Inbox shows Handbook.md (changed while closed) and reports/Q2.html (new), NOT Q1.html or Published.md!
        let pendingIDs = await Set(store2.documents(in: library.id, filter: .pending).map(\.id))
        XCTAssertEqual(pendingIDs, [handbookID, q2ID])

        // Handbook.md still has its pre-restart last-read source ready for diffing!
        let handbookDiffSource = try await XCTUnwrapAsync(store2.retainedLastReadSource(for: handbookID))
        XCTAssertEqual(handbookDiffSource.text, "# Handbook\n\nOriginal baseline content.\n")
        XCTAssertFalse(handbookDiffSource.matchesCurrentRevision)

        // Published.md preserved its baseline/read/reviewed state and retained source across the offline move.
        let publishedState = try await XCTUnwrapAsync(store2.documentState(for: publishedID))
        XCTAssertEqual(publishedState.status, .baseline)
        XCTAssertTrue(publishedState.isCurrentRevisionReviewed)
        let publishedRetained = await store2.retainedLastReadSource(for: publishedID)
        XCTAssertEqual(publishedRetained?.text, "# Rename Me\n\nStable notes.\n")

        // Unchanged Q1.html stayed out of inbox.
        let q1State = await store2.documentState(for: q1ID)
        XCTAssertEqual(q1State?.status, .baseline)

        // History persisted across restart.
        let historyEvents = await store2.history(forLibraryID: library.id)
        XCTAssertTrue(historyEvents.contains { if case .libraryBaselined = $0.kind { return true }; return false })
        XCTAssertTrue(historyEvents.contains { if case .documentChanged = $0.kind { return true }; return false })
        XCTAssertTrue(historyEvents.contains { if case .documentAdded = $0.kind { return true }; return false })

        // User library folder remained completely unmodified by ReviewInboxStore.
        XCTAssertEqual(inventoryBeforeSession2, try snapshotDirectoryInventory(at: userLibraryRoot))

        // Corrupt state file and unsupported future schema version throw typed errors.
        let corruptDir = try makeTempDirectory(prefix: "ReviewCorrupt")
        defer { try? FileManager.default.removeItem(at: corruptDir) }
        try Data("{ not-valid-json".utf8).write(to: corruptDir.appendingPathComponent("state.json"))
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: corruptDir)) { error in
            guard case ReviewStoreError.corruptedStateFile = error else {
                XCTFail("Expected corruptedStateFile, got \(error)")
                return
            }
        }

        let futureSchemaDir = try makeTempDirectory(prefix: "ReviewFutureSchema")
        defer { try? FileManager.default.removeItem(at: futureSchemaDir) }
        try Data("{\"schemaVersion\": 999, \"libraries\": {}, \"history\": []}".utf8)
            .write(to: futureSchemaDir.appendingPathComponent("state.json"))
        XCTAssertThrowsError(try ReviewInboxStore(storageDirectoryURL: futureSchemaDir)) { error in
            XCTAssertEqual(error as? ReviewStoreError, .unsupportedSchemaVersion(found: 999, supported: 1))
        }
    }

    // MARK: - 10. Library Removal Clears All Data & Snapshots Cleanly

    func testRemoveLibraryClearsAllStateHistoryAndSnapshotFilesWithoutTouchingOtherLibrariesOrDisk() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewRemoveLibrary")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let alphaRoot = workspace.appendingPathComponent("Alpha", isDirectory: true)
        let betaRoot = workspace.appendingPathComponent("Beta", isDirectory: true)
        let storageDir = workspace.appendingPathComponent("ReviewStore", isDirectory: true)
        try FileManager.default.createDirectory(at: alphaRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: betaRoot, withIntermediateDirectories: true)

        _ = try writeUTF8("# Alpha Doc\n", to: "Alpha.md", in: alphaRoot)
        _ = try writeUTF8("# Beta Doc\n", to: "Beta.md", in: betaRoot)
        let alphaInventoryBefore = try snapshotDirectoryInventory(at: alphaRoot)

        let alphaLib = LibraryRecord(displayName: "Alpha", rootPath: alphaRoot.path)
        let betaLib = LibraryRecord(displayName: "Beta", rootPath: betaRoot.path)

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let t0 = Date(timeIntervalSince1970: 1_700_009_000)

        let alphaSnap = try scanSyntheticSnapshot(for: alphaLib, capturedAt: t0)
        let betaSnap = try scanSyntheticSnapshot(for: betaLib, capturedAt: t0)
        _ = try await store.reconcile(alphaSnap)
        _ = try await store.reconcile(betaSnap)

        let alphaDocID = DocumentID(libraryID: alphaLib.id, relativePath: "Alpha.md")
        let betaDocID = DocumentID(libraryID: betaLib.id, relativePath: "Beta.md")
        let alphaRev = try XCTUnwrap(alphaSnap.documents.first?.contentRevision)
        let betaRev = try XCTUnwrap(betaSnap.documents.first?.contentRevision)

        _ = try await store.markRead(documentID: alphaDocID, expectedRevision: alphaRev, sourceText: "# Alpha Doc\n", at: t0.addingTimeInterval(5))
        _ = try await store.markRead(documentID: betaDocID, expectedRevision: betaRev, sourceText: "# Beta Doc\n", at: t0.addingTimeInterval(6))
        XCTAssertEqual(snapshotFileCount(in: store), 2)

        // Remove Alpha from the review store.
        try await store.removeLibrary(alphaLib.id)

        let alphaLibAfterRemove = await store.libraryState(for: alphaLib.id)
        let alphaDocAfterRemove = await store.documentState(for: alphaDocID)
        let alphaSourceAfterRemove = await store.retainedLastReadSource(for: alphaDocID)
        let alphaHistoryAfterRemove = await store.history(forLibraryID: alphaLib.id)
        XCTAssertNil(alphaLibAfterRemove)
        XCTAssertNil(alphaDocAfterRemove)
        XCTAssertNil(alphaSourceAfterRemove)
        XCTAssertTrue(alphaHistoryAfterRemove.isEmpty)
        XCTAssertEqual(snapshotFileCount(in: store), 1)

        // Beta remains untouched, including across restart.
        let reloaded = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let reloadedAlphaLib = await reloaded.libraryState(for: alphaLib.id)
        let reloadedBetaLib = await reloaded.libraryState(for: betaLib.id)
        let reloadedBetaSource = await reloaded.retainedLastReadSource(for: betaDocID)
        let reloadedBetaHistory = await reloaded.history(forLibraryID: betaLib.id)
        XCTAssertNil(reloadedAlphaLib)
        XCTAssertNotNil(reloadedBetaLib)
        XCTAssertEqual(reloadedBetaSource?.text, "# Beta Doc\n")
        XCTAssertFalse(reloadedBetaHistory.isEmpty)

        // Alpha user directory on disk is completely untouched.
        XCTAssertEqual(alphaInventoryBefore, try snapshotDirectoryInventory(at: alphaRoot))

        // Re-adding Alpha later starts a fresh silent baseline.
        let reAddedSummary = try await reloaded.reconcile(alphaSnap)
        XCTAssertTrue(reAddedSummary.wasInitialBaseline)
        let reAddedCounts = await reloaded.counts(in: alphaLib.id)
        XCTAssertEqual(reAddedCounts.pending, 0)
    }

    // MARK: - 11. Snapshot Validation

    func testSnapshotValidationRejectsMismatchedLibraryIDsAndDuplicates() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewValidation")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let libA = UUID()
        let libB = UUID()

        let wrongDoc = makeDoc(libraryID: libB, path: "Wrong.md", revision: "w-1")
        do {
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libA, documents: [wrongDoc]))
            XCTFail("Expected invalidSnapshotLibraryMismatch")
        } catch let error as ReviewStoreError {
            XCTAssertEqual(
                error,
                .invalidSnapshotLibraryMismatch(expected: libA, actual: libB, documentID: wrongDoc.id)
            )
        }

        let dupDoc1 = makeDoc(libraryID: libA, path: "Dup.md", revision: "r-1")
        let dupDoc2 = makeDoc(libraryID: libA, path: "Dup.md", revision: "r-2")
        do {
            _ = try await store.reconcile(ReviewLibrarySnapshot(libraryID: libA, documents: [dupDoc1, dupDoc2]))
            XCTFail("Expected duplicateDocumentInSnapshot")
        } catch let error as ReviewStoreError {
            XCTAssertEqual(error, .duplicateDocumentInSnapshot(dupDoc1.id))
        }

        let crossRenameSnapshot = ReviewLibrarySnapshot(
            libraryID: libA,
            documents: [dupDoc1],
            renames: [wrongDoc.id: dupDoc1.id]
        )
        do {
            _ = try await store.reconcile(crossRenameSnapshot)
            XCTFail("Expected invalidSnapshotLibraryMismatch for cross-library rename")
        } catch let error as ReviewStoreError {
            XCTAssertEqual(
                error,
                .invalidSnapshotLibraryMismatch(expected: libA, actual: libB, documentID: wrongDoc.id)
            )
        }

        // Failed reconciles must not have created a baselined library.
        let libAState = await store.libraryState(for: libA)
        XCTAssertNil(libAState)
    }

    // MARK: - 12. History Bounding, Filtering, Missing Snapshot Recovery & Total-Budget Guard

    func testHistoryBoundingFilteringMissingSnapshotRecoveryAndTotalBudgetGuard() async throws {
        let storageDir = try makeTempDirectory(prefix: "ReviewHistoryAndRecovery")
        defer { try? FileManager.default.removeItem(at: storageDir) }

        let policy = ReviewRetentionPolicy(
            maxBytesPerDocument: 100,
            maxTotalBytes: 60,
            maxSnapshotCount: 5,
            maxHistoryEvents: 5,
            maxSnapshotAge: nil
        )

        let libID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_700_010_000)
        let docA = makeDoc(libraryID: libID, path: "A.md", revision: "a-1")
        let docB = makeDoc(libraryID: libID, path: "B.md", revision: "b-1")
        let docARenamed = makeDoc(libraryID: libID, path: "A-moved.md", revision: "a-1")

        do {
            let store = try ReviewInboxStore(storageDirectoryURL: storageDir, retentionPolicy: policy)
            _ = try await store.reconcile(
                ReviewLibrarySnapshot(libraryID: libID, documents: [docA, docB], capturedAt: t0)
            )

            // Retain 40-byte source for docA.
            _ = try await store.markRead(
                documentID: docA.id,
                expectedRevision: "a-1",
                sourceText: String(repeating: "a", count: 40),
                at: t0.addingTimeInterval(1)
            )

            // docB source (75 bytes) fits per-doc limit (100) but exceeds total budget (60) ->
            // must record .exceedsTotalBudget and NOT evict docA!
            let bRead = try await store.markRead(
                documentID: docB.id,
                expectedRevision: "b-1",
                sourceText: String(repeating: "b", count: 75),
                at: t0.addingTimeInterval(2)
            )
            XCTAssertEqual(
                bRead.documentState?.retainedSourceUnavailableReason,
                .exceedsTotalBudget(actualBytes: 75, budgetBytes: 60)
            )
            let aStillRetained = await store.retainedLastReadSource(for: docA.id)
            XCTAssertNotNil(aStillRetained)

            // Rename docA -> docARenamed, then trigger several changes so history exceeds maxHistoryEvents (5).
            _ = try await store.reconcile(
                ReviewLibrarySnapshot(
                    libraryID: libID,
                    documents: [docARenamed, docB],
                    renames: [docA.id: docARenamed.id],
                    capturedAt: t0.addingTimeInterval(3)
                )
            )
            for step in 2...6 {
                let updatedB = makeDoc(libraryID: libID, path: "B.md", revision: "b-\(step)")
                _ = try await store.reconcile(
                    ReviewLibrarySnapshot(
                        libraryID: libID,
                        documents: [docARenamed, updatedB],
                        capturedAt: t0.addingTimeInterval(Double(step + 3))
                    )
                )
            }

            let allHistory = await store.history(forLibraryID: libID)
            XCTAssertEqual(allHistory.count, 5)
            // Most recent first.
            XCTAssertTrue(allHistory[0].timestamp >= allHistory[4].timestamp)
            let limitedHistory = await store.history(forLibraryID: libID, limit: 2)
            XCTAssertEqual(limitedHistory.count, 2)

            // Retain a second small snapshot for B (15 bytes -> 40 + 15 = 55 <= 60), then clear only B.
            _ = try await store.markRead(
                documentID: docB.id,
                expectedRevision: "b-6",
                sourceText: String(repeating: "z", count: 15),
                at: t0.addingTimeInterval(20)
            )
            XCTAssertEqual(snapshotFileCount(in: store), 2)
            try await store.clearRetainedSource(for: docB.id)
            XCTAssertEqual(snapshotFileCount(in: store), 1)
            let aAfterClearingB = await store.retainedLastReadSource(for: docARenamed.id)
            XCTAssertNotNil(aAfterClearingB)
        }

        // Delete docARenamed's backing snapshot file externally while closed to test graceful recovery.
        let snapshotsDir = storageDir.appendingPathComponent("snapshots", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: snapshotsDir, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        try FileManager.default.removeItem(at: files[0])

        let recovered = try ReviewInboxStore(storageDirectoryURL: storageDir, retentionPolicy: policy)
        let recoveredAState = try await XCTUnwrapAsync(recovered.documentState(for: docARenamed.id))
        XCTAssertNil(recoveredAState.retainedReadSource)
        XCTAssertEqual(recoveredAState.retainedSourceUnavailableReason, .missingFromStorage)
        let recoveredSource = await recovered.retainedLastReadSource(for: docARenamed.id)
        XCTAssertNil(recoveredSource)
        let recoveredUsage = await recovered.retentionUsage()
        XCTAssertEqual(recoveredUsage.snapshotCount, 0)
        XCTAssertEqual(recoveredUsage.totalBytes, 0)
    }

    func testPruneLibrariesRemovesOrphanedStateHistoryAndSnapshotsWhilePreservingAllowedAndDisconnected() async throws {
        let workspace = try makeTempDirectory(prefix: "ReviewPruneLibraries")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let storageDir = workspace.appendingPathComponent("ReviewStorage", isDirectory: true)
        let libA = UUID()
        let libRemoved = UUID()
        let libOffline = UUID()
        let docA = DocumentID(libraryID: libA, relativePath: "a.md")
        let docRemoved = DocumentID(libraryID: libRemoved, relativePath: "removed.md")
        let docOffline = DocumentID(libraryID: libOffline, relativePath: "offline.md")
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let store = try ReviewInboxStore(storageDirectoryURL: storageDir)
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libA,
                documents: [ReviewSnapshotDocument(id: docA, title: "A", contentRevision: "rev-a")],
                capturedAt: t0
            )
        )
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libRemoved,
                documents: [ReviewSnapshotDocument(id: docRemoved, title: "Removed", contentRevision: "rev-r")],
                capturedAt: t0
            )
        )
        _ = try await store.reconcile(
            ReviewLibrarySnapshot(
                libraryID: libOffline,
                documents: [ReviewSnapshotDocument(id: docOffline, title: "Offline", contentRevision: "rev-o")],
                capturedAt: t0
            )
        )

        _ = try await store.markRead(documentID: docA, expectedRevision: "rev-a", sourceText: "# A\n", at: t0)
        _ = try await store.markRead(documentID: docRemoved, expectedRevision: "rev-r", sourceText: "# Removed\n", at: t0)
        _ = try await store.markRead(documentID: docOffline, expectedRevision: "rev-o", sourceText: "# Offline\n", at: t0)
        try await store.markLibraryDisconnected(libraryID: libOffline, reason: "Unmounted", at: t0.addingTimeInterval(5))
        XCTAssertEqual(snapshotFileCount(in: store), 3)

        let pruned = try await store.pruneLibraries(keeping: [libA, libOffline])
        XCTAssertEqual(pruned, [libRemoved])

        let removedState = await store.libraryState(for: libRemoved)
        let removedHistory = await store.history(forLibraryID: libRemoved)
        let aState = await store.libraryState(for: libA)
        let offlineState = await store.libraryState(for: libOffline)
        let offlineSource = await store.retainedLastReadSource(for: docOffline)
        XCTAssertNil(removedState)
        XCTAssertTrue(removedHistory.isEmpty)
        XCTAssertNotNil(aState)
        XCTAssertNotNil(offlineState)
        XCTAssertEqual(offlineSource?.text, "# Offline\n")
        XCTAssertEqual(snapshotFileCount(in: store), 2)

        // Persisted state after reload matches pruned state.
        let reloaded = try ReviewInboxStore(storageDirectoryURL: storageDir)
        let reloadedRemoved = await reloaded.libraryState(for: libRemoved)
        let reloadedOffline = await reloaded.libraryState(for: libOffline)
        XCTAssertNil(reloadedRemoved)
        XCTAssertNotNil(reloadedOffline)
    }

    // MARK: - Async Unwrap Helper

    private func XCTUnwrapAsync<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        try XCTUnwrap(value, file: file, line: line)
    }
}
