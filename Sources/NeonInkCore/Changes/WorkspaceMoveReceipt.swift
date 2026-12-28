import Foundation

/// A path change can reach the registry before its scan checkpoint. Keep the
/// exact, simultaneous moves with the navigation state until both commits land.
/// No note contents or file inventory are serialized in the registry.
package struct WorkspaceMoveReceipt: Equatable, Codable, Sendable {
    package let generation: UUID?
    package let root: LibraryRootIdentity?
    package private(set) var deferred: [ReviewReconcileSummary] = []
    // The Inbox may have committed a move while a private store is still
    // blocked. Even an offline restart must not apply changes to those paths.
    package private(set) var pendingReviewPaths: Set<String> = []
    package var hasHandoff: Bool { !deferred.isEmpty || !pendingReviewPaths.isEmpty }
    private var moves: [[String: String]] = []
    private var editRevisions: [DocumentID: Set<String>] = [:]

    private enum CodingKeys: CodingKey { case generation, root, deferred, moves, pendingReviewPaths }

    package init(generation: UUID?, root: LibraryRootIdentity? = nil) {
        self.generation = generation
        self.root = root
    }

    package func belongs(to library: LibraryRecord) -> Bool {
        guard let root, library.pendingReviewReset == nil else { return false }
        return library.rootIdentity?.matches(root) == true
    }

    package init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        generation = try values.decodeIfPresent(UUID.self, forKey: .generation)
        root = try values.decodeIfPresent(LibraryRootIdentity.self, forKey: .root)
        deferred = try values.decode([ReviewReconcileSummary].self, forKey: .deferred)
        moves = try values.decode([[String: String]].self, forKey: .moves)
        pendingReviewPaths = try values.decodeIfPresent(Set<String>.self, forKey: .pendingReviewPaths) ?? []
        for entry in deferred.reversed() {
            guard entry.renamedDocuments.isEmpty, entry.addedDocuments.isEmpty, entry.deletedDocuments.isEmpty else { break }
            for id in entry.changedDocuments {
                if let revision = entry.stagedAuthorities?[id.relativePath]?.revision {
                    editRevisions[id, default: []].insert(revision)
                }
            }
        }
    }

    package mutating func record(_ renamed: [DocumentID: DocumentID]) {
        var batch: [String: String] = [:]
        for (source, target) in renamed where source.libraryID == target.libraryID {
            batch[source.relativePath] = target.relativePath
        }
        if !batch.isEmpty { moves.append(batch) }
    }

    /// Once published, a path can be reused even while the Inbox is offline.
    /// Preserve each lifecycle boundary and its cutoff for new private records.
    package mutating func deferChanges(
        _ delta: LibraryReconciliation, in snapshot: LibrarySnapshot, previous: LibraryBaseline? = nil,
        activeExclusions: [String] = [], operation: UUID?, at date: Date
    ) {
        let libraryID = snapshot.libraryID
        guard delta.libraryID == libraryID else { return }
        if let operation, deferred.last?.renameOperationID == operation { return }
        let rules = LibraryFileSystem.ExclusionRules(activeExclusions)
        func eligible(_ id: DocumentID) -> Bool {
            id.libraryID == libraryID && !rules.excludes(id.relativePath)
        }
        func priorRevision(_ id: DocumentID) -> String? {
            previous?.lastRevision(of: id)
        }

        var byTarget: [DocumentID: DocumentID] = [:]
        var ambiguous: Set<DocumentID> = []
        for (source, target) in delta.renamed where source != target {
            guard eligible(source), eligible(target), snapshot.documents[target] != nil || snapshot.isAwaitingContent(target) else { continue }
            if byTarget.updateValue(source, forKey: target) != nil { ambiguous.insert(target) }
        }
        for target in ambiguous { byTarget[target] = nil }
        let added = delta.added.filter { eligible($0) && snapshot.documents[$0] != nil && byTarget[$0] == nil }
        let deleted = delta.removed.filter {
            eligible($0) && snapshot.documents[$0] == nil && !snapshot.isAwaitingContent($0) &&
                !snapshot.isInsideUnlistedFolder($0) && delta.renamed[$0] == nil
        }
        let editsOnly = byTarget.isEmpty && added.isEmpty && deleted.isEmpty
        // The checkpoint can lag the Inbox, so the first revision may already
        // be approved. Keep two distinct revisions per stable path without
        // rewriting any potentially committed receipt. The next move, deletion
        // or complete scan supplies the final revision after further autosaves.
        let modified = delta.modified.filter { id in
            guard eligible(id), let revision = snapshot.documents[id]?.revision else { return false }
            guard editsOnly, let seen = editRevisions[id] else { return true }
            return seen.count < 2 && !seen.contains(revision)
        }
        let published = operation == nil ? [:] : delta.renamed.filter { $0.key.libraryID == libraryID && $0.value.libraryID == libraryID }
        guard !editsOnly || !modified.isEmpty || !published.isEmpty else { return }
        if !editsOnly { editRevisions.removeAll() }

        let changed = Set(modified)
        let pairs = byTarget.map { target, source in
            ReviewRenamedDocument(from: source, to: target, matchedByFilesystemIdentity: delta.identityRenameTargets.contains(target),
                                  contentChanged: changed.contains(target))
        }.sorted { $0.to.relativePath < $1.to.relativePath }
        var observed: [String: DocumentRevisionAuthority] = [:]
        var former: [String: String] = [:]
        for id in added + modified + byTarget.keys {
            let source = byTarget[id] ?? id
            if let revision = snapshot.documents[id]?.revision ?? priorRevision(source) ?? snapshot.pendingPaths[id.relativePath]?.lastRevision {
                observed[id.relativePath] = .init(revision: revision, revisionGeneration: changed.contains(id) ? 1 : 0)
                if editsOnly { editRevisions[id, default: []].insert(revision) }
            }
            if changed.contains(id) { former[id.relativePath] = priorRevision(source) }
        }
        for id in deleted {
            if let revision = priorRevision(id) {
                observed[id.relativePath] = .init(revision: revision, revisionGeneration: 0)
            }
        }
        var summary = ReviewReconcileSummary(
            libraryID: libraryID, wasInitialBaseline: false, reconnectedFromDisconnected: false,
            baselinedDocuments: [], addedDocuments: added, changedDocuments: modified, renamedDocuments: pairs,
            deletedDocuments: deleted, excludedDocuments: [], restoredDocuments: [], unchangedCount: 0, reconciledAt: date
        )
        summary.renameOperationID = operation ?? UUID()
        summary.stagedAuthorities = observed
        summary.stagedPreviousRevisions = former
        // An excluded or uncertain path can participate in navigation without
        // being eligible for a private record move. Its scrolls still need an ack.
        if !published.isEmpty, published.count != pairs.count {
            summary.publishedPositionPaths = published
        }
        summary.importedFromWorkspace = true
        summary.renameStagedAt = date
        deferred.append(summary)
    }

    /// The last entry may be the live publication awaiting its own Inbox
    /// transaction. Only earlier entries are eligible for recovery.
    package func earlierChanges(before operation: UUID?) -> [ReviewReconcileSummary] {
        if let operation, deferred.last?.renameOperationID == operation { return Array(deferred.dropLast()) }
        return deferred
    }

    package mutating func didStageDeferredMoves(except operation: UUID? = nil) {
        protectReviewPaths(in: earlierChanges(before: operation))
        if let operation, let last = deferred.last, last.renameOperationID == operation {
            deferred = [last]
        } else {
            deferred.removeAll()
        }
        editRevisions.removeAll()
    }

    package mutating func protectReviewPaths(in pending: [ReviewReconcileSummary]) {
        for summary in pending {
            pendingReviewPaths.formUnion(summary.pendingReviewDocuments.map(\.relativePath))
        }
    }

    package mutating func refreshReviewPaths(_ pending: [ReviewReconcileSummary]) {
        pendingReviewPaths.removeAll()
        protectReviewPaths(in: pending)
    }

    /// The navigation paths are already reflected in this checkpoint. Keep
    /// only handoffs that have not made it through all of the private stores.
    package func afterCheckpoint(_ generation: UUID?) -> Self? {
        guard hasHandoff else { return nil }
        var receipt = Self(generation: generation, root: root)
        receipt.pendingReviewPaths = pendingReviewPaths
        receipt.deferred = deferred
        receipt.editRevisions = editRevisions
        return receipt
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

package extension ReviewReconcileSummary {
    /// A later deletion must not tombstone records belonging to a previous
    /// occupant of the path. Edits alone never change that identity.
    var pendingReviewDocuments: Set<DocumentID> {
        var documents = Set(addedDocuments)
        documents.formUnion(deletedDocuments)
        for move in renamedDocuments {
            documents.insert(move.from)
            documents.insert(move.to)
        }
        return documents
    }
}
