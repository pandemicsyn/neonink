import Foundation

/// A path change can reach the registry before its scan checkpoint. Keep the
/// exact, simultaneous moves with the navigation state until both commits land.
/// No note contents or file inventory are serialized in the registry.
package struct WorkspaceMoveReceipt: Equatable, Codable, Sendable {
    package let generation: UUID
    private var moves: [[String: String]] = []

    package init(generation: UUID) {
        self.generation = generation
    }

    package mutating func record(_ renamed: [DocumentID: DocumentID]) {
        var batch: [String: String] = [:]
        for (source, target) in renamed where source.libraryID == target.libraryID {
            batch[source.relativePath] = target.relativePath
        }
        if !batch.isEmpty { moves.append(batch) }
    }

    /// Only navigation has already applied these moves. The Inbox, search and
    /// annotations must still reconcile from their respective durable versions.
    @concurrent
    package func remainingMoves(from baseline: LibraryBaseline, to snapshot: LibrarySnapshot) async -> [DocumentID: DocumentID] {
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
        return LibraryReconciler.reconcile(baseline: adjusted, current: snapshot).renamed
    }
}
