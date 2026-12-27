import Foundation

/// A path change can reach the registry before its scan checkpoint. Keep the
/// exact, simultaneous moves with the navigation state until both commits land.
/// No note contents or file inventory are serialized in the registry.
package struct WorkspaceMoveReceipt: Equatable, Codable, Sendable {
    package let generation: UUID?
    package let root: LibraryRootIdentity?
    package private(set) var deferred: [ReviewReconcileSummary] = []
    private var moves: [[String: String]] = []

    package init(generation: UUID?, root: LibraryRootIdentity? = nil) {
        self.generation = generation
        self.root = root
    }

    package func belongs(to library: LibraryRecord) -> Bool {
        guard let root, library.pendingReviewReset == nil else { return false }
        return library.rootIdentity?.matches(root) == true
    }

    package mutating func record(_ renamed: [DocumentID: DocumentID]) {
        var batch: [String: String] = [:]
        for (source, target) in renamed where source.libraryID == target.libraryID {
            batch[source.relativePath] = target.relativePath
        }
        if !batch.isEmpty { moves.append(batch) }
    }

    /// When the Inbox is offline, preserve the time of each published move.
    /// New annotations and drafts already belong to the paths shown at that time.
    package mutating func deferChanges(_ delta: LibraryReconciliation, in snapshot: LibrarySnapshot, operation: UUID?, at date: Date) {
        let libraryID = snapshot.libraryID
        let moves = delta.renamed
        let modified = Set(delta.modified)
        let pairs = moves.compactMap { old, new -> ReviewRenamedDocument? in
            guard old.libraryID == libraryID, new.libraryID == libraryID, old != new else { return nil }
            return .init(from: old, to: new, matchedByFilesystemIdentity: true, contentChanged: modified.contains(new))
        }
        var observed: [String: DocumentRevisionAuthority] = [:]
        for id in modified where id.libraryID == libraryID {
            if let revision = snapshot.documents[id]?.revision {
                observed[id.relativePath] = .init(revision: revision, revisionGeneration: 1)
            }
        }
        guard !pairs.isEmpty || !observed.isEmpty else { return }
        // Only the first intermediate revision matters to edit/revert detection.
        // A path permutation starts a new interval of stable names.
        if pairs.isEmpty, let last = deferred.last, last.renamedDocuments.isEmpty,
           let existing = last.stagedAuthorities {
            observed = observed.filter { existing[$0.key] == nil }
            guard !observed.isEmpty else { return }
        }
        var summary = ReviewReconcileSummary(
            libraryID: libraryID, wasInitialBaseline: false, reconnectedFromDisconnected: false,
            baselinedDocuments: [], addedDocuments: [], changedDocuments: modified.filter { observed[$0.relativePath] != nil }, renamedDocuments: pairs,
            deletedDocuments: [], excludedDocuments: [], restoredDocuments: [], unchangedCount: 0, reconciledAt: date
        )
        summary.renameOperationID = operation ?? UUID()
        summary.stagedAuthorities = observed
        summary.importedFromWorkspace = true
        summary.renameStagedAt = date
        deferred.append(summary)
    }

    package mutating func didStageDeferredMoves() {
        deferred.removeAll()
    }

    /// Only navigation has already applied these moves. The Inbox, search and
    /// annotations must still reconcile from their respective durable versions.
    @concurrent
    package func remainingChanges(from baseline: LibraryBaseline, to snapshot: LibrarySnapshot) async -> (changes: LibraryReconciliation, prior: LibraryBaseline) {
        let id = baseline.libraryID
        var records = baseline.documents
        var pending = baseline.pendingPaths
        for batch in moves {
            var moved: [DocumentID: DocumentRevisionMetadata] = [:]
            var placeholders: [String: LibraryBaseline.PendingEntry] = [:]
            for (old, new) in batch {
                let source = DocumentID(libraryID: id, relativePath: old)
                let target = DocumentID(libraryID: id, relativePath: new)
                if let file = records.removeValue(forKey: source) {
                    var record = DocumentRevisionMetadata(documentID: target, revision: file.revision, filesystemIdentity: file.filesystemIdentity,
                                                          fileSize: file.fileSize, modifiedAt: file.modifiedAt)
                    record.fileVersion = file.fileVersion
                    moved[target] = record
                }
                placeholders[new] = pending.removeValue(forKey: old)
            }
            for target in batch.values {
                let destination = DocumentID(libraryID: id, relativePath: target)
                records[destination] = moved[destination]
                pending[target] = placeholders[target]
            }
        }
        var availability = LibraryBaseline.Availability(baseline)
        availability.pendingPaths = pending
        let adjusted = LibraryBaseline(libraryID: id, documents: records, availability: availability)
        return (LibraryReconciler.reconcile(baseline: adjusted, current: snapshot), adjusted)
    }
}
