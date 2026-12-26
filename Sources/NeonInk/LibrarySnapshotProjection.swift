import Foundation
import NeonInkCore

/// Prepare scan-derived values together. Root authorization and the current
/// exclusion rules are only known once the main actor is ready to publish.
struct LibrarySnapshotProjection: Sendable {
    let items: [DocumentItem]
    let baseline: LibraryBaseline
    let replacementTree: [FolderNode]?
    let review: ReviewSnapshotAdapter.Prepared?

    @concurrent
    static func prepare(
        _ snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        includeReview: Bool,
        previousItems: [DocumentItem]?,
        previousFolders: Set<String>?
    ) async -> Self {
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
                snapshot, sortedItems: items, reconciliation: reconciliation
            ) : nil
        )
    }
}
