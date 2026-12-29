import Foundation
import NeonInkCore
import Observation

extension AppStore {
    /// Run the same history, selection and monitor barriers as a reader move,
    /// without activating a window or treating agent repairs as read by the user.
    func coordinateAgentMove(_ move: MCPDocumentMovePlan) async throws -> LinkImpact.MoveResult? {
        let plan = move.impact.plan
        let library = plan.library
        let id = DocumentID(libraryID: library.id, relativePath: plan.source)
        guard pendingMove == nil, !organizingItem, !offlineLibraryIDs.contains(library.id),
              let inbox = reviewInboxStore, await inbox.pendingRenames(for: library.id).isEmpty else {
            throw ItemOperationError.changed
        }
        do {
            try await checkHistory(plan, agent: true)
        } catch is ItemHistoryConflict {
            // A retained private record is indistinguishable from an occupied path.
            throw ItemOperationError.occupied
        }
        try Task.checkCancellation()
        try checkReady(library)
        guard pendingMove == nil, !organizingItem, !offlineLibraryIDs.contains(library.id),
              let snapshot = latestSnapshotsByLibrary[library.id], plan.matchesSnapshot(snapshot),
              let source = snapshot.documents[id], source.revision == move.request.expectedRevision,
              isReadyForAgentMove(move) else { throw ItemOperationError.changed }
        if move.request.preview { return nil }

        organizingItem = true
        defer { organizingItem = false }
        let permit = LibraryCreationPermit(library)
        let result = try await withTaskCancellationHandler {
            try await commitReviewedWrites(in: library.id, moving: plan) { _ in
                // Native moves shield the reader with a sheet. Keep the reader
                // usable here and revoke the worker's permit if editing starts.
                let ready = withObservationTracking {
                    self.isReadyForAgentMove(move)
                } onChange: {
                    permit.revoke()
                }
                guard ready else { throw ItemOperationError.changed }
                return try await Task.detached(priority: .userInitiated) {
                    try move.commit(source: source) {
                        guard !permit.isRevoked else { throw ItemOperationError.changed }
                    }
                }.value
            }
        } onCancel: {
            permit.revoke()
        }
        await reconcileItemChange(library.id)
        await settleNewNoteChanges(id)
        return result
    }

    private func isReadyForAgentMove(_ move: MCPDocumentMovePlan) -> Bool {
        let libraryID = move.request.libraryID
        guard creation == nil, newNoteTitle == nil, newNotePermit == nil,
              collectDraft?.location?.library.id != libraryID,
              sourceEditor.fileOperationBlocker(for: libraryID, naming: nil) == nil,
              !sourceEditor.isOpening,
              !(currentDocumentID?.libraryID == libraryID && documentReview.state.operations.hasInFlightOperations),
              !pendingEditorSaves.keys.contains(where: { $0.libraryID == libraryID }) else { return false }
        if sourceEditor.isEditing, let id = sourceEditor.session.documentID,
           id.libraryID == libraryID, move.paths.contains(id.relativePath) { return false }
        for path in move.paths {
            let id = DocumentID(libraryID: libraryID, relativePath: path)
            let key = DocumentReviewFormatting.documentKey(for: id)
            if !reviewDraftSession.draftStore.bucket(for: key).isEmpty { return false }
        }
        for draft in noteDrafts.items {
            guard let location = draft.buffer.location, location.library.id == libraryID else { continue }
            let path = (location.directory as NSString).appendingPathComponent(draft.filename)
            if path.lowercased() == move.request.destinationPath.lowercased() { return false }
        }
        return true
    }
}
