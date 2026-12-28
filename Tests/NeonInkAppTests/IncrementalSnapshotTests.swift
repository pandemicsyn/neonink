import Foundation
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkKit
import XCTest

@MainActor
final class IncrementalSnapshotTests: XCTestCase, AppStoreFactoryTestSupport {
    private func makeLibrary(at url: URL, notes: [String: String]) throws -> LibraryRecord {
        for (path, body) in notes { try writeUTF8(body, to: path, in: url) }
        return LibraryRecord(displayName: url.lastPathComponent, rootPath: url.path, rootIdentity: LibraryRootIdentity.capture(at: url))
    }

    /// A refused approval doesn't throw, so prove there is one to invalidate.
    private func approve(_ state: ReviewDocumentState, in approvals: RevisionReviewStore, line: UInt = #line) async throws {
        let authority = DocumentRevisionAuthority(reviewState: state)
        let result = try await approvals.approveByHuman(for: state, expected: authority)
        guard case .approved(let record) = result else {
            XCTFail("The approval was refused: \(result)", line: line)
            throw CancellationError()
        }
        XCTAssertEqual(record.authority, authority, line: line)
        let approved = await approvals.isRevisionApproved(for: state)
        XCTAssertTrue(approved, line: line)
    }

    @discardableResult
    private func replace(
        _ paths: Set<String>, in library: LibraryRecord, after previous: LibrarySnapshot, applyingTo store: AppStore? = nil
    ) async throws -> (LibrarySnapshot, LibraryReconciliation) {
        let next = try await LibrarySnapshotScanner().scanSnapshot(for: library, reusing: .replacement(previous, paths: paths)).get()
        let changes = LibraryReconciler.reconcile(previous: previous, current: next)
        let expected = Set(paths.map { DocumentID(libraryID: library.id, relativePath: $0) })
        XCTAssertEqual(changes.verifiedReplacementIDs(from: previous, to: next), expected)
        if let store {
            await store.applySuccessfulSnapshot(next, reconciliation: changes, isInitialBaseline: false)
            await store.lastSearchSyncTask?.value
        }
        return (next, changes)
    }

    func testBatchMatchesFullProjectionIncludingDateOnlyEditAndUsesTrustedPredecessor() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root, notes: ["Notes/2.md": "two", "Notes/10.md": "ten", "Notes/1.md": "one", "Other.md": "unchanged"])
        let first = try await scanSnapshot(for: library)
        try writeUTF8("second revision", to: "Notes/2.md", in: root)
        try writeUTF8("new ten", to: "Notes/10.md", in: root)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 10)], ofItemAtPath: root.appending(path: "Notes/1.md").path)
        let (next, changes) = try await replace(["Notes/2.md", "Notes/10.md", "Notes/1.md"], in: library, after: first)
        XCTAssertEqual(changes.modified.count, 2)
        func project(_ prior: LibrarySnapshot?, _ items: [DocumentItem]?, _ baseline: LibraryBaseline?) async -> LibrarySnapshotProjection {
            await LibrarySnapshotProjection.prepare(next, reconciliation: changes, includeReview: true,
                                                    previousItems: items, previousFolders: first.folders,
                                                    previousSnapshot: prior, previousBaseline: baseline)
        }
        let patch = await project(first, first.sortedItems, first.baseline)
        let ids = try XCTUnwrap(patch.replacementIDs)
        XCTAssertEqual(ids.count, 3)
        XCTAssertNil(patch.review)
        XCTAssertNil(patch.replacementTree)
        XCTAssertEqual(patch.items, next.sortedItems)
        XCTAssertEqual(patch.baseline, next.baseline)
        let rows = try XCTUnwrap(patch.replacements?.reviewChanges?.documents)
        XCTAssertEqual(Set(rows.map(\.id)), ids)
        let complete = await patch.completeReview(for: next, reconciliation: changes)
        XCTAssertEqual(complete.snapshot(cleanReplacement: false, activeExclusions: []),
                       ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: next, reconciliation: changes, activeExclusions: []))
        for fallback in await [
            project(nil, first.sortedItems, first.baseline),
            project(first, first.sortedItems, nil),
            project(first, next.sortedItems, first.baseline),
            project(next, first.sortedItems, first.baseline),
            project(first, first.sortedItems, next.baseline)
        ] {
            XCTAssertNil(fallback.replacementIDs)
            XCTAssertEqual(fallback.items, next.sortedItems)
            XCTAssertEqual(fallback.baseline, next.baseline)
            XCTAssertNotNil(fallback.review)
        }
    }

    func testContentTagsLinksAndAliasesInvalidateOnlyTheirConsumers() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["Source.md": "old #start", "Target.md": "target"])
        let other = try makeLibrary(at: root.appending(path: "Elsewhere"), notes: ["Other.md": "unrelated"])
        let (store, _, _) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library, other])
        defer { store.shutdownMonitoring() }
        _ = try await reconcileLibrary(other, into: store)
        await store.lastSearchSyncTask?.value
        let original = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        let index = await store.searchCoordinator.currentIndex()
        let search = try XCTUnwrap(index)
        let source = DocumentID(libraryID: library.id, relativePath: "Source.md")
        let otherID = DocumentID(libraryID: other.id, relativePath: "Other.md")
        let firstCompletion = store.completionSource(for: source)
        let otherCompletion = store.completionSource(for: otherID)
        let tagVersion = store.tagInventoryRevision
        let inventory = store.documentInventoryRevision
        store.wikiIndexes[library.id] = Task { WikiIndex(paths: ["Target.md", "Source.md"]) }
        store.wikiIndexes[other.id] = Task { WikiIndex(paths: ["Other.md"]) }
        let wiki = store.wikiIndexes
        let refreshes = store.inbox.completeRefreshCount
        let otherTags = store.tagRevision(in: other.id)
        let collection = SavedSearch(name: "Start", query: "tag:start", scope: .library(library.id))
        try store.saveCollection(collection)
        store.selectSidebar(.collection(collection.id))
        await store.collectionResults.task?.value
        XCTAssertEqual(store.collectionIDs, [source])
        let request = store.collectionResults.token
        let evaluations = store.collectionResults.evaluations
        let countVersion = store.collectionIndexRevision(for: collection)
        let starred = DocumentID(libraryID: library.id, relativePath: "Target.md")
        store.toggleFavorite(starred)
        XCTAssertTrue(store.isFavorite(starred))
        let favoriteVersion = store.favoriteSnapshotRevision
        let quickOpen = QuickOpenCache()
        func targets() -> [DocumentID] {
            quickOpen.matches(query: "Source", scope: .all, catalog: store.quickOpenCatalog).rows.map(\.id)
        }
        XCTAssertEqual(targets(), [source])
        try writeUTF8("changed [[Target]] #start", to: source.relativePath, in: library.rootURL)
        let (second, _) = try await replace([source.relativePath], in: library, after: original, applyingTo: store)
        XCTAssertEqual(store.inbox.lastRefreshIDs, [source])
        XCTAssertEqual(store.inbox.completeRefreshCount, refreshes)
        XCTAssertEqual(store.tagInventoryRevision, tagVersion)
        XCTAssertEqual(store.collectionResults.token, request)
        XCTAssertEqual(store.collectionIDs, [source])
        XCTAssertEqual(store.collectionResults.evaluations, evaluations)
        XCTAssertEqual(store.collectionIndexRevision(for: collection), countVersion)
        XCTAssertEqual(store.favoriteSnapshotRevision, favoriteVersion)
        XCTAssertTrue(store.isFavorite(starred))
        XCTAssertEqual(store.completionSource(for: source).metadataRevision, firstCompletion.metadataRevision)
        XCTAssertEqual(store.documentsByLibrary[library.id], second.sortedItems)
        XCTAssertEqual(store.libraryBaselines[library.id], second.baseline)
        let backlinks = try await search.backlinks(libraryID: library.id, relativePath: "Target.md", allowedLibraryIDs: [library.id])
        XCTAssertEqual(backlinks.map(\.documentID), [source])

        try writeUTF8("changed #next", to: source.relativePath, in: library.rootURL)
        let (third, _) = try await replace([source.relativePath], in: library, after: second, applyingTo: store)
        let tags = try await search.tagCounts(in: [library])
        await store.collectionResults.task?.value
        XCTAssertTrue(store.collectionIDs.isEmpty)
        XCTAssertNotEqual(store.collectionIndexRevision(for: collection), countVersion)
        XCTAssertEqual(tags, ["next": 1])
        XCTAssertEqual(store.tagInventoryRevision, tagVersion + 1)
        let tagged = store.completionSource(for: source)
        XCTAssertNotEqual(tagged.metadataRevision, firstCompletion.metadataRevision)
        XCTAssertEqual(tagged.aliasRevision, firstCompletion.aliasRevision)
        let cleared = try await search.backlinks(libraryID: library.id, relativePath: "Target.md", allowedLibraryIDs: [library.id])
        XCTAssertTrue(cleared.isEmpty)

        try writeUTF8("---\naliases: [Beacon]\n---\nchanged #next", to: source.relativePath, in: library.rootURL)
        try await replace([source.relativePath], in: library, after: third, applyingTo: store)
        XCTAssertNotEqual(store.completionSource(for: source).aliasRevision, tagged.aliasRevision)
        XCTAssertEqual(store.completionSource(for: source).metadataRevision, tagged.metadataRevision)
        XCTAssertEqual(store.tagInventoryRevision, tagVersion + 1)
        XCTAssertEqual(store.tagRevision(in: other.id), otherTags)
        XCTAssertEqual(store.completionSource(for: otherID), otherCompletion)
        XCTAssertEqual(store.wikiIndexes, wiki)
        XCTAssertEqual(store.documentInventoryRevision, inventory)
        XCTAssertEqual(targets(), [source])
        XCTAssertEqual(quickOpen.computationCount, 1)

        try FileManager.default.moveItem(at: library.rootURL.appending(path: source.relativePath),
                                         to: library.rootURL.appending(path: "Moved.md"))
        let current = try XCTUnwrap(store.latestSnapshotsByLibrary[library.id])
        _ = try await reconcileLibrary(library, into: store, previousSnapshot: current)
        await store.lastSearchSyncTask?.value
        XCTAssertTrue(targets().isEmpty)
        XCTAssertEqual(quickOpen.computationCount, 2)
        XCTAssertNil(store.wikiIndexes[library.id])
        XCTAssertEqual(store.wikiIndexes[other.id], wiki[other.id])
    }

    func testEqualSizeEditWithRestoredDateRefreshesReaderAndHeadingCompletion() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["Plan.md": "## Tokyo", "Link.md": "links"])
        let plan = DocumentID(libraryID: library.id, relativePath: "Plan.md")
        let link = DocumentID(libraryID: library.id, relativePath: "Link.md")
        let path = library.rootURL.appending(path: plan.relativePath).path
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
        let (store, _, _) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        await openAndLoad(plan, in: store)
        let provider = EditorCompletionProvider(store.completionSource(for: link))
        let text = "[[Plan#"
        let token = try XCTUnwrap(MarkdownCompletion.token(in: text as NSString, caret: text.utf16.count))
        let before = await provider.results(token, text: text)
        XCTAssertEqual(before.map(\.target), ["Tokyo"])
        try writeUTF8("## Osaka", to: plan.relativePath, in: library.rootURL)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
        let (next, _) = try await replace([plan.relativePath], in: library, after: first, applyingTo: store)
        await flushDocumentWork(store)
        XCTAssertEqual(first.documents[plan]?.item, next.documents[plan]?.item)
        XCTAssertEqual(store.currentDocumentRevision, sha256("## Osaka"))
        XCTAssertEqual(store.libraryBaselines[library.id], next.baseline)
        let after = await provider.results(token, text: text, snapshot: store.completionSource(for: link))
        XCTAssertEqual(after.map(\.target), ["Osaka"])
    }

    func testActiveRevisionReloadApprovalAndDeferredReadStayScopedToEditedFile() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["Note.md": "original", "Other.md": "other"])
        let (store, _, inbox) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        let id = DocumentID(libraryID: library.id, relativePath: "Note.md")
        await openAndLoad(id, in: store)
        let before = await inbox.documentState(for: id)
        let state = try XCTUnwrap(before)
        let approvals = try XCTUnwrap(store.revisionReviewStore)
        try await approve(state, in: approvals)
        let fullRefreshes = store.inbox.completeRefreshCount
        try writeUTF8("external", to: id.relativePath, in: library.rootURL)
        let (second, _) = try await replace([id.relativePath], in: library, after: first, applyingTo: store)
        await flushDocumentWork(store)
        XCTAssertEqual(store.currentDocumentRevision, sha256("external"))
        XCTAssertEqual(store.currentDocumentComparison?.priorText, "original")
        XCTAssertTrue(store.inbox.changedSinceReading.contains(id))
        XCTAssertEqual(store.inbox.comparableRevisions[id], sha256("external"))
        XCTAssertFalse(store.inbox.readDocuments.contains(id))

        try writeUTF8("original", to: id.relativePath, in: library.rootURL)
        await openAndLoad(id, in: store)
        XCTAssertTrue(store.hasDeferredReadReceipt)
        try writeUTF8("another", to: "Other.md", in: library.rootURL)
        let (other, _) = try await replace(["Other.md"], in: library, after: second, applyingTo: store)
        XCTAssertTrue(store.hasDeferredReadReceipt)
        XCTAssertEqual(store.currentDocumentRevision, sha256("original"))
        try await replace([id.relativePath], in: library, after: other, applyingTo: store)
        await flushDocumentWork(store)
        XCTAssertFalse(store.hasDeferredReadReceipt)
        let after = await inbox.documentState(for: id)
        let returned = try XCTUnwrap(after)
        XCTAssertTrue(returned.isCurrentRevisionRead)
        XCTAssertGreaterThan(returned.revisionGeneration, state.revisionGeneration)
        let approved = await approvals.isRevisionApproved(for: returned)
        XCTAssertFalse(approved)
        XCTAssertTrue(store.inbox.readDocuments.contains(id))
        XCTAssertFalse(store.inbox.changedSinceReading.contains(id))
        XCTAssertNil(store.inbox.comparableRevisions[id])
        XCTAssertEqual(store.inbox.completeRefreshCount, fullRefreshes)
    }
}

extension IncrementalSnapshotTests {
    func testDateOnlyUpdateChangesOrderAndBaselineWithoutInvalidatingApproval() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["A.md": "first", "B.md": "second"])
        for (name, time) in [("A.md", 2_000_000.0), ("B.md", 1_000_000)] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)],
                                                  ofItemAtPath: library.rootURL.appending(path: name).path)
        }
        let (store, _, inbox) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        store.recentChanges.activity = nil
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        store.selectRecentlyChanged()
        XCTAssertEqual(store.recentChanges.items.map(\.relativePath), ["A.md", "B.md"])
        let rebuilds = store.recentChanges.rebuildCount
        let tags = store.tagInventoryRevision
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let before = await inbox.documentState(for: id)
        let state = try XCTUnwrap(before)
        let approvals = try XCTUnwrap(store.revisionReviewStore)
        _ = try await approvals.approveByHuman(for: state, expected: DocumentRevisionAuthority(reviewState: state))
        let url = library.rootURL.appending(path: id.relativePath)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 20)], ofItemAtPath: url.path)
        let (next, changes) = try await replace([id.relativePath], in: library, after: first, applyingTo: store)
        XCTAssertTrue(changes.modified.isEmpty)
        XCTAssertEqual(store.libraryBaselines[library.id], next.baseline)
        XCTAssertEqual(store.inbox.lastRefreshIDs, [id])
        XCTAssertEqual(store.tagInventoryRevision, tags)
        XCTAssertEqual(store.recentChanges.rebuildCount, rebuilds)
        XCTAssertEqual(store.recentChanges.items.map(\.relativePath), ["B.md", "A.md"])
        XCTAssertEqual(store.recentChanges.items, RecentlyChangedPresentation.buildSnapshot(
            libraries: [library], documentsByLibrary: [library.id: next.sortedItems], offlineLibraryIDs: []
        ).allItems)
        let after = await inbox.documentState(for: id)
        let updated = try XCTUnwrap(after)
        XCTAssertEqual(updated.modifiedAt, next.documents[id]?.item.modifiedAt)
        XCTAssertEqual(updated.revisionGeneration, state.revisionGeneration)
        let approved = await approvals.isRevisionApproved(for: updated)
        XCTAssertTrue(approved)
    }

    func testSkippedPredecessorRecoversBothEditsAndDisconnectedInbox() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["A.md": "initial", "B.md": "other"])
        let (store, _, inbox) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        await openAndLoad(id, in: store)
        try writeUTF8("missedrevision", to: id.relativePath, in: library.rootURL)
        let (skipped, _) = try await replace([id.relativePath], in: library, after: first)
        try writeUTF8("updated", to: "B.md", in: library.rootURL)
        let (third, _) = try await replace(["B.md"], in: library, after: skipped, applyingTo: store)
        await flushDocumentWork(store)
        XCTAssertNil(store.inbox.lastRefreshIDs)
        XCTAssertEqual(store.currentDocumentRevision, sha256("missedrevision"))
        let index = await store.searchCoordinator.currentIndex()
        let matches = try await index?.search("missedrevision", allowedLibraryIDs: [library.id])
        XCTAssertEqual(matches?.map(\.documentID), [id])
        XCTAssertEqual(store.libraryBaselines[library.id], third.baseline)

        // A valid monitor batch cannot restore an independently disconnected Inbox.
        try await inbox.markLibraryDisconnected(libraryID: library.id)
        try writeUTF8("once more", to: "B.md", in: library.rootURL)
        try await replace(["B.md"], in: library, after: third, applyingTo: store)
        let restored = await inbox.documents(in: library.id, filter: .allPresent)
        XCTAssertEqual(Set(restored.map(\.currentRevision)), [sha256("missedrevision"), sha256("once more")])
        XCTAssertNil(store.inbox.lastRefreshIDs)
        XCTAssertNil(store.reviewStoreErrorMessage)
    }

    func testFailedReviewWriteThenReversionCannotRestoreApproval() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["A.md": "approved"])
        let (store, persistence, inbox) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let before = await inbox.documentState(for: id)
        let state = try XCTUnwrap(before)
        let approvals = try XCTUnwrap(store.revisionReviewStore)
        try await approve(state, in: approvals)

        let path = persistence.reviewStorageDirectoryURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
        try writeUTF8("intermediate", to: id.relativePath, in: library.rootURL)
        let (failed, _) = try await replace([id.relativePath], in: library, after: first, applyingTo: store)
        XCTAssertNotNil(store.reviewStoreErrorMessage)
        let unchanged = await inbox.documentState(for: id)
        XCTAssertEqual(unchanged?.revisionGeneration, state.revisionGeneration)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        try writeUTF8("approved", to: id.relativePath, in: library.rootURL)
        try await replace([id.relativePath], in: library, after: failed, applyingTo: store)
        XCTAssertNil(store.reviewStoreErrorMessage)
        XCTAssertNil(store.inbox.lastRefreshIDs)
        let after = await inbox.documentState(for: id)
        let returned = try XCTUnwrap(after)
        XCTAssertEqual(returned.currentRevision, state.currentRevision)
        XCTAssertGreaterThan(returned.revisionGeneration, state.revisionGeneration)
        let approved = await approvals.isRevisionApproved(for: returned)
        XCTAssertFalse(approved)
    }

    func testPartialInboxRefreshFollowsComparisonEvictionsAcrossLibraries() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let inbox = try ReviewInboxStore(storageDirectoryURL: root, retentionPolicy: .init(maxSnapshotCount: 1))
        let controller = ReviewInboxController(store: inbox) { .init() }
        let first = LibraryRecord(displayName: "First", rootPath: "/First")
        let second = LibraryRecord(displayName: "Second", rootPath: "/Second")
        let a = DocumentID(libraryID: first.id, relativePath: "A.md")
        let b = DocumentID(libraryID: second.id, relativePath: "B.md")
        for id in [a, b] {
            try await inbox.reconcile(.init(libraryID: id.libraryID, documents: [
                .init(id: id, title: id.fileName, contentRevision: "old")
            ]))
        }
        _ = try await inbox.markRead(documentID: a, expectedRevision: "old", sourceText: "first")
        try await inbox.reconcile(.init(libraryID: a.libraryID, documents: [
            .init(id: a, title: a.fileName, contentRevision: "new")
        ]))
        _ = await controller.refresh(libraries: { [first, second] }, offlineIDs: { [] })
        XCTAssertEqual(controller.comparableRevisions, [a: "new"])
        _ = try await inbox.markRead(documentID: b, expectedRevision: "old", sourceText: "second")
        _ = await controller.refresh(libraries: { [first, second] }, offlineIDs: { [] }, affected: [b])
        XCTAssertEqual(controller.completeRefreshCount, 1)
        XCTAssertEqual(controller.lastRefreshIDs, [a, b])
        XCTAssertTrue(controller.comparableRevisions.isEmpty)
        XCTAssertEqual(controller.changedSinceReading, [a])
        XCTAssertEqual(controller.readDocuments, [b])
    }

    func testFailedMoveDoesNotApplyEditsAtReusedPathToTheOriginalNote() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["A.md": "approved"])
        let (store, persistence, inbox) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        let a = DocumentID(libraryID: library.id, relativePath: "A.md")
        let b = DocumentID(libraryID: library.id, relativePath: "B.md")
        let original = await inbox.documentState(for: a)
        let state = try XCTUnwrap(original)
        let approvals = try XCTUnwrap(store.revisionReviewStore)
        _ = try await approvals.approveByHuman(for: state, expected: DocumentRevisionAuthority(reviewState: state))
        let path = persistence.reviewStorageDirectoryURL.path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path) }
        try FileManager.default.moveItem(at: library.rootURL.appending(path: a.relativePath),
                                         to: library.rootURL.appending(path: b.relativePath))
        try writeUTF8("unrelated", to: a.relativePath, in: library.rootURL)
        let moved = try await reconcileLibrary(library, into: store, previousSnapshot: first)
        await store.lastSearchSyncTask?.value
        XCTAssertNotNil(store.reviewStoreErrorMessage)
        try writeUTF8("different note", to: a.relativePath, in: library.rootURL)
        let (next, _) = try await replace([a.relativePath], in: library, after: moved, applyingTo: store)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        await store.applySuccessfulSnapshot(next, reconciliation: nil, isInitialBaseline: false)
        await store.lastSearchSyncTask?.value
        XCTAssertNil(store.reviewStoreErrorMessage)
        let current = await inbox.documentState(for: b)
        let approved = try await approvals.isRevisionApproved(for: XCTUnwrap(current))
        XCTAssertTrue(approved)
        let replacement = await inbox.documentState(for: a)
        let unrelatedApproved = try await approvals.isRevisionApproved(for: XCTUnwrap(replacement))
        XCTAssertFalse(unrelatedApproved)
    }
}

extension IncrementalSnapshotTests {
    func testSupersededUnchangedSaveCannotAcknowledgeANewerReceipt() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["A.md": "same"])
        let (store, _, _) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let previous = EditorSaveReceipt(revision: sha256("same"), data: Data("same".utf8))
        let pending = EditorSaveReceipt(revision: sha256("same"), data: Data("same".utf8))
        store.pendingEditorSaves[id] = pending
        let outcome = LibraryScanOutcome(snapshot: first, reconciliation: .empty(libraryID: library.id))
        await store.finishEditorSaveScan(.success(outcome), requested: [id: previous])
        XCTAssertTrue(store.pendingEditorSaves[id] === pending)
        XCTAssertNil(pending.acknowledgedState)
        await store.finishEditorSaveScan(.success(outcome), requested: [id: pending])
        XCTAssertNil(store.pendingEditorSaves[id])
        XCTAssertTrue(pending.acknowledgedState?.isCurrentRevisionRead == true)
        XCTAssertEqual(store.inbox.lastRefreshIDs, [id])
    }

    func testSubmissionReceiptSurvivesAnUnrelatedEditButNotAnEditToItsFile() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["A.md": "review", "B.md": "other"])
        let (store, _, inbox) = try makeStore(appSupportDir: root.appending(path: "Support"), libraries: [library])
        defer { store.shutdownMonitoring() }
        let first = try await reconcileLibrary(library, into: store)
        await store.lastSearchSyncTask?.value
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        _ = try await inbox.applyReviewRequest(documentID: id, expectedRevision: sha256("review"))
        store.middlePane = .reviewInbox
        await store.refreshReviewInboxFromStore()
        let target = try XCTUnwrap(store.reviewInboxEntries.first).target
        let result = try await inbox.markReviewed(documentID: id, expected: target)
        await store.refreshReviewInboxFromStore(affected: [id])
        store.recordInboxDecision(result)
        let receipt = try XCTUnwrap(store.inboxReviewReceipt)
        let refreshes = store.inbox.completeRefreshCount
        try writeUTF8("unrelated", to: "B.md", in: library.rootURL)
        let (second, _) = try await replace(["B.md"], in: library, after: first, applyingTo: store)
        XCTAssertEqual(store.inboxReviewReceipt, receipt)
        try writeUTF8("manual change", to: "A.md", in: library.rootURL)
        try await replace(["A.md"], in: library, after: second, applyingTo: store)
        XCTAssertNil(store.inboxReviewReceipt)
        XCTAssertNotEqual(store.reviewInboxEntries.first?.target, target)
        XCTAssertTrue(store.reviewInboxEntries.first?.isReviewed == true)
        XCTAssertEqual(store.inbox.completeRefreshCount, refreshes)
        let rows = store.reviewInboxEntries
        await store.refreshReviewInboxFromStore()
        XCTAssertEqual(rows, store.reviewInboxEntries)
    }

    func testIncrementalChangesListMatchesFullBuildForGroupedEditsAndDuplicateNames() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let one = try makeLibrary(at: root.appending(path: "First"), notes: ["A.md": "original", "B.md": "more"])
        let two = try makeLibrary(at: root.appending(path: "Second"), notes: ["A.md": "other"])
        let libraries = [one, two]
        let before = try await scanSnapshot(for: one)
        let other = try await scanSnapshot(for: two)
        let a = DocumentID(libraryID: one.id, relativePath: "A.md")
        let b = DocumentID(libraryID: one.id, relativePath: "B.md")
        let edits = try [a, b].enumerated().map { ordinal, id in
            AgentEdit(id: UUID(), libraryID: id.libraryID, path: id.relativePath, operation: .update,
                      previousRevision: nil, resultingRevision: try XCTUnwrap(before.documents[id]).revision,
                      timestamp: Date(timeIntervalSince1970: TimeInterval(ordinal + 1)),
                      metadata: .init(agent: "Agent", session: .init(provider: "example", id: "one")))
        }
        func catalog(_ snapshot: LibrarySnapshot) -> RecentlyChangedStore.Catalog {
            .init(snapshots: [one.id: snapshot, two.id: other], libraries: libraries,
                  documentsByLibrary: [one.id: snapshot.sortedItems, two.id: other.sortedItems])
        }
        func build(_ input: RecentlyChangedStore.Catalog) -> RecentlyChangedSnapshot {
            let inputs = RecentlyChangedPresentation.connectedLibraryInputs(
                libraries: libraries, documentsByLibrary: input.documentsByLibrary, offlineLibraryIDs: []
            )
            return RecentlyChangedPresentation.buildSnapshot(from: inputs, agentRows: input.agentRows(edits))
        }
        let initial = build(catalog(before))
        try writeUTF8("later", to: a.relativePath, in: one.rootURL)
        let (changed, _) = try await replace([a.relativePath], in: one, after: before)
        let patched = try XCTUnwrap(initial.replacing([a], in: catalog(changed), records: edits))
        XCTAssertEqual(patched, build(catalog(changed)))
        XCTAssertEqual(patched.duplicateFileNamesByLibraryID[one.id], ["a.md"])
        try writeUTF8("original", to: a.relativePath, in: one.rootURL)
        let (returned, _) = try await replace([a.relativePath], in: one, after: changed)
        XCTAssertEqual(patched.replacing([a], in: catalog(returned), records: edits), build(catalog(returned)))
    }
}

extension IncrementalSnapshotTests {
    func testRestartAfterAnIncrementalEditRetainsTheDraftAndReadComparison() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try makeLibrary(at: root.appending(path: "Notes"), notes: ["A.md": "original", "B.md": "other"])
        let id = DocumentID(libraryID: library.id, relativePath: "A.md")
        let support = root.appending(path: "Support")
        do {
            let (store, _, inbox) = try makeStore(appSupportDir: support, libraries: [library])
            defer { store.shutdownMonitoring() }
            let first = try await reconcileLibrary(library, into: store)
            await store.lastSearchSyncTask?.value
            _ = try await inbox.markRead(documentID: id, expectedRevision: sha256("original"), sourceText: "original")
            await store.refreshReviewInboxFromStore(affected: [id])
            _ = try await store.editorDraftStore.save(EditorDraft(documentID: id, baseRawData: Data("original".utf8),
                                                                  editedText: "my private draft", version: 1))
            try writeUTF8("new revision #later", to: id.relativePath, in: library.rootURL)
            try await replace([id.relativePath], in: library, after: first, applyingTo: store)
            XCTAssertTrue(store.inbox.changedSinceReading.contains(id))
            store.saveImmediately()
        }
        let (reopened, _, inbox) = try makeStore(appSupportDir: support)
        defer { reopened.shutdownMonitoring() }
        let full = try await reconcileLibrary(library, into: reopened)
        await reopened.lastSearchSyncTask?.value
        let draft = await reopened.editorDraftStore.loadDraft(for: id)
        let retained = await inbox.retainedLastReadSource(for: id)
        XCTAssertEqual(draft?.editedText, "my private draft")
        XCTAssertEqual(retained?.text, "original")
        XCTAssertEqual(reopened.inbox.comparableRevisions[id], sha256("new revision #later"))
        XCTAssertTrue(reopened.inbox.changedSinceReading.contains(id))
        XCTAssertTrue(reopened.reviewInboxEntries.isEmpty)
        XCTAssertEqual(reopened.documentsByLibrary[library.id], full.sortedItems)
        let index = await reopened.searchCoordinator.currentIndex()
        let counts = try await index?.tagCounts(in: [library])
        XCTAssertEqual(counts, ["later": 1])
        try assertNoMetadataLeaked(inside: [library.rootURL])
    }
}
