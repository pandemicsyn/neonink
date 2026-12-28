import Foundation
@testable import NeonInk
@testable import NeonInkCore
import XCTest

@MainActor
final class LibrarySnapshotProjectionTests: XCTestCase {
    private let id = UUID()

    private func document(_ path: String, size: Int64 = 1) -> DocumentSnapshot {
        let key = DocumentID(libraryID: id, relativePath: path)
        let item = DocumentItem(
            id: key, title: "Title \(size)", fileName: key.fileName, relativePath: path,
            directoryPath: key.directoryPath, format: key.format, fileSize: size,
            modifiedAt: Date(timeIntervalSince1970: Double(size))
        )
        return DocumentSnapshot(item: item, revision: "revision-\(size)", filesystemIdentity: nil)
    }

    func testContentAndCloudChangesReuseTreeButRefreshCatalogAndReview() async throws {
        let edited = document("Notes/2.md", size: 42)
        let local = document("Notes/10.md")
        let remote = document("Notes/3.md")
        let unavailable = document("Notes/4.md")
        var scan = LibrarySnapshot(libraryID: id, rootPath: "/Notes", documents: [local.id: local, edited.id: edited])
        scan.cloudDocuments[remote.id] = remote.item.cloudListing
        scan.unavailableDocuments[unavailable.id] = unavailable.item
        scan.pendingPaths = [remote.id.relativePath: .init(), unavailable.id.relativePath: .init(), "Hidden/5.md": .init()]
        let old = document("Notes/1.md")
        var changes = LibraryReconciliation(libraryID: id, renamed: [old.id: edited.id])
        changes.availabilityChanged = [remote.id, local.id]
        let projection = await LibrarySnapshotProjection.prepare(
            scan, reconciliation: changes, includeReview: true,
            previousItems: [old.item, remote.item, unavailable.item, local.item.cloudListing], previousFolders: []
        )
        XCTAssertNil(projection.replacementTree)
        XCTAssertEqual(projection.items, [edited.item, remote.item.cloudListing, unavailable.item, local.item])
        XCTAssertEqual(projection.baseline, scan.baseline)
        let review = try XCTUnwrap(projection.review?.snapshot(cleanReplacement: false, activeExclusions: ["Private"]))
        XCTAssertEqual(review.documents.map(\.id), [edited.id, local.id])
        XCTAssertEqual(review.downloadedDocumentIDs, [local.id])
        let pending = Set(["Notes/3.md", "Notes/4.md", "Hidden/5.md"].map { DocumentID(libraryID: id, relativePath: $0) })
        XCTAssertEqual(review.pendingDocumentIDs, pending)
        XCTAssertEqual(review.renames, [old.id: edited.id])
        XCTAssertEqual(review.documents.map(\.contentRevision), ["revision-42", "revision-1"])
        XCTAssertEqual(review.activeExclusions, ["Private"])
        let clean = try XCTUnwrap(projection.review?.snapshot(cleanReplacement: true, activeExclusions: []))
        XCTAssertEqual(clean, ReviewSnapshotAdapter.makeReviewLibrarySnapshot(from: scan, activeExclusions: []))
        XCTAssertEqual(clean.pendingDocumentIDs, pending)
        XCTAssertTrue(clean.renames.isEmpty)
        XCTAssertTrue(clean.downloadedDocumentIDs.isEmpty)
    }

    func testTreeTracksEmptyFoldersAndImplicitParentCounts() async {
        let note = document("New/Note.md")
        var scan = LibrarySnapshot(libraryID: id, rootPath: "/Notes", documents: [note.id: note])
        scan.folders = ["Empty"]
        for (items, folders) in [([note.item], Set<String>()), ([document("Old/Note.md").item], ["Empty"]), ([], ["Empty"])] {
            let projection = await LibrarySnapshotProjection.prepare(
                scan, reconciliation: .empty(libraryID: id), includeReview: false,
                previousItems: items, previousFolders: folders
            )
            XCTAssertEqual(projection.replacementTree?.map(\.relativePath), ["Empty", "New"])
            XCTAssertEqual(projection.replacementTree?.map(\.documentCount), [0, 1])
            XCTAssertNil(projection.review?.snapshot(cleanReplacement: false, activeExclusions: []))
        }
    }

    private func makeLibraryFixture() throws -> (base: URL, root: URL, library: LibraryRecord, store: AppStore) {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        let root = base.appending(path: "Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let profile = PersistenceStore(fileURL: base.appending(path: "Profile/state.json"))
        try profile.save(AppStateSnapshot(libraries: [library]))
        let store = AppStore(persistence: profile, autoLaunchRestore: false)
        return (base, root, library, store)
    }

    func testOverlappingApplicationsPublishInOrderAndDropInvalidatedWork() async throws {
        let (base, root, library, store) = try makeLibraryFixture()
        defer { try? FileManager.default.removeItem(at: base) }
        defer { store.shutdownMonitoring() }
        let url = root.appending(path: "Field/Notes/Note.md")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let scanner = LibrarySnapshotScanner()
        try Data("First".utf8).write(to: url)
        let first = try await scanner.scanSnapshot(for: library).get()
        try Data("Second version".utf8).write(to: url)
        let next = try await scanner.scanAndReconcile(library, against: first).get()
        let applying = Task.immediate {
            await store.applySuccessfulSnapshot(first, reconciliation: nil, isInitialBaseline: true)
        }
        await store.applySuccessfulSnapshot(next.snapshot, reconciliation: next.reconciliation, isInitialBaseline: false)
        await applying.value
        XCTAssertEqual(store.documentsByLibrary[library.id], next.snapshot.sortedItems)
        XCTAssertEqual(store.libraryBaselines[library.id], next.snapshot.baseline)
        let tree = try XCTUnwrap(store.folderTreesByLibrary[library.id])
        XCTAssertEqual(tree.first?.children.first?.relativePath, "Field/Notes")
        XCTAssertEqual(tree.first?.documentCount, 1)
        let note = try XCTUnwrap(first.documents.values.first)
        let state = await store.reviewInboxStore?.documentState(for: note.id)
        XCTAssertEqual(state?.revisionGeneration, 1)
        XCTAssertEqual(state?.previousRevision, note.revision)

        let cancelled = Task { @MainActor in
            await store.applySuccessfulSnapshot(first, reconciliation: nil, isInitialBaseline: false)
        }
        cancelled.cancel()
        await cancelled.value
        XCTAssertEqual(store.latestSnapshotsByLibrary[library.id], next.snapshot)

        let redirected = Task.immediate {
            await store.applySuccessfulSnapshot(first, reconciliation: nil, isInitialBaseline: false)
        }
        store.libraries[0].rootPath = base.path
        await redirected.value
        XCTAssertEqual(store.latestSnapshotsByLibrary[library.id], next.snapshot)
        store.libraries[0].rootPath = root.path

        let invalidated = Task.immediate {
            await store.applySuccessfulSnapshot(first, reconciliation: nil, isInitialBaseline: false)
        }
        store.shutdownMonitoring()
        await invalidated.value
        XCTAssertEqual(store.latestSnapshotsByLibrary[library.id], next.snapshot)
    }

    func testUnpinnedSnapshotCannotFollowSamePathReplacementWhileQueued() async throws {
        let (base, root, library, store) = try makeLibraryFixture()
        defer { try? FileManager.default.removeItem(at: base) }
        defer { store.shutdownMonitoring() }
        let first = try await LibrarySnapshotScanner().scanSnapshot(for: library).get()
        let unpinned = LibrarySnapshot(libraryID: library.id, rootPath: root.path, documents: [:])
        let applying = Task.immediate {
            await store.applySuccessfulSnapshot(first, reconciliation: nil, isInitialBaseline: true)
        }
        let queued = Task.immediate {
            await store.applySuccessfulSnapshot(unpinned, reconciliation: nil, isInitialBaseline: true)
        }
        try FileManager.default.moveItem(at: root, to: base.appending(path: "Original"))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        store.libraries[0].rootIdentity = try XCTUnwrap(LibraryRootIdentity.capture(at: root))
        await applying.value
        await queued.value
        XCTAssertNil(store.latestSnapshotsByLibrary[library.id])
        XCTAssertNil(store.libraryBaselines[library.id])
        XCTAssertNil(store.folderTreesByLibrary[library.id])
    }
}
