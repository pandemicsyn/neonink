import Foundation
import NeonInkCore

/// Prepare scan-derived values together. Root authorization and the current
/// exclusion rules are only known once the main actor is ready to publish.
struct LibrarySnapshotProjection: Sendable {
    struct Replacements: Sendable {
        let ids: Set<DocumentID>
        let previousRevisions: [DocumentID: String]
        let previousItems: [DocumentID: DocumentItem]
        let reviewChanges: ReviewLibrarySnapshot?
    }

    let items: [DocumentItem]
    let baseline: LibraryBaseline
    let replacementTree: [FolderNode]?
    let review: ReviewSnapshotAdapter.Prepared?
    let replacements: Replacements?
    let reconciliation: LibraryReconciliation?

    /// Nil means discovery or recovery. An empty verified set is still a patch.
    var replacementIDs: Set<DocumentID>? { replacements?.ids }

    @concurrent
    static func prepare(
        _ snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        includeReview: Bool,
        previousItems: [DocumentItem]?,
        previousFolders: Set<String>?,
        previousSnapshot: LibrarySnapshot? = nil,
        previousBaseline: LibraryBaseline? = nil
    ) async -> Self {
        let ids = previousSnapshot.flatMap { reconciliation?.verifiedReplacementIDs(from: $0, to: snapshot) }
        if let previousSnapshot, let previousBaseline, let previousItems, let reconciliation, let ids,
           let updated = replacing(ids, in: previousItems, baseline: previousBaseline, previous: previousSnapshot,
                                   snapshot: snapshot, reconciliation: reconciliation, includeReview: includeReview) {
            return updated
        }

        // A watcher patch is relative to its own predecessor. If publication
        // missed that scan, recover the reader, annotations and index from the
        // actual catalog, or request a complete sync when no catalog remains.
        let changes = reconciliation?.isReplacement == true && ids == nil
            ? previousSnapshot.map { LibraryReconciler.reconcile(previous: $0, current: snapshot) }
            : reconciliation
        let items = snapshot.sortedItems
        // Reconciliation omits empty folders and can omit availability changes.
        // Compare the actual inputs to the tree, including implicit directories.
        let reuseTree = previousFolders == snapshot.folders && previousItems?.elementsEqual(items) {
            $0.directoryPath == $1.directoryPath
        } == true
        return Self(
            items: items,
            baseline: snapshot.baseline,
            replacementTree: reuseTree ? nil : LibraryFileSystem.buildFolderTree(
                for: snapshot.libraryID, from: items, folders: snapshot.folders
            ),
            review: includeReview ? ReviewSnapshotAdapter.Prepared(
                snapshot, sortedItems: items, reconciliation: changes
            ) : nil,
            replacements: nil, reconciliation: changes
        )
    }

    private static func replacing(
        _ ids: Set<DocumentID>, in previousItems: [DocumentItem], baseline previousBaseline: LibraryBaseline,
        previous: LibrarySnapshot, snapshot: LibrarySnapshot, reconciliation: LibraryReconciliation, includeReview: Bool
    ) -> Self? {
        guard previousBaseline.libraryID == snapshot.libraryID,
              previousBaseline.documents.count == previous.documents.count,
              previousItems.count == previous.documents.count else { return nil }

        // Update each copy-on-write buffer at most once per batch and off the main actor.
        // The scanner established that all directories, paths and availability survived.
        var items = previousItems
        var revisions: [DocumentID: String] = [:]
        var old: [DocumentID: DocumentItem] = [:]
        for id in ids {
            guard let prior = previous.documents[id], let current = snapshot.documents[id],
                  previousBaseline.documents[id] == prior.metadata,
                  let index = catalogIndex(of: id, in: previousItems), previousItems[index] == prior.item else { return nil }
            revisions[id] = prior.revision
            if prior.item != current.item {
                old[id] = prior.item
                items[index] = current.item
            }
        }
        var baseline = previousBaseline
        baseline.applyReplacements(from: snapshot, ids: ids)
        return Self(
            items: items, baseline: baseline, replacementTree: nil, review: nil,
            replacements: Replacements(ids: ids, previousRevisions: revisions, previousItems: old,
                                       reviewChanges: includeReview ? ReviewSnapshotAdapter.replacements(in: snapshot, ids: ids) : nil),
            reconciliation: reconciliation
        )
    }

    private static func catalogIndex(of id: DocumentID, in items: [DocumentItem]) -> Int? {
        var lower = items.startIndex
        var upper = items.endIndex
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            let item = items[middle]
            if item.id == id { return middle }
            if LibrarySnapshot.pathPrecedes(item.relativePath, id.relativePath) {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return nil
    }

    /// An independently reset or disconnected Inbox needs the complete catalog.
    /// Reuse the prepared path order even when a patch is rejected at commit.
    @concurrent
    func completeReview(for snapshot: LibrarySnapshot, reconciliation: LibraryReconciliation?) async -> ReviewSnapshotAdapter.Prepared {
        review ?? ReviewSnapshotAdapter.Prepared(snapshot, sortedItems: items, reconciliation: reconciliation)
    }
}
