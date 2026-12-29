import Foundation
import NeonInkCore
import Observation

extension AppStore {
    /// Run the reader's history, selection and monitor barriers without opening
    /// a window or treating agent repairs as read by the user.
    func coordinateAgentMove(_ move: MCPDocumentMovePlan) async throws -> LinkImpact.MoveResult? {
        let plan = move.impact.plan
        let library = plan.library
        let id = DocumentID(libraryID: library.id, relativePath: plan.source)
        guard let inbox = reviewInboxStore, pendingMove == nil, !organizingItem,
              !hasUnsettledMove(in: library.id), await inbox.pendingRenames(for: library.id).isEmpty else {
            throw ItemOperationError.changed
        }
        let context = AgentMoveContext(library: library, paths: move.paths, drafts: looseDrafts)
        do {
            try await checkHistory(plan, agent: move.paths)
            try await Task.detached(priority: .userInitiated) { try context.checkStandaloneDrafts() }.value
        } catch is ItemHistoryConflict {
            // A retained private record is indistinguishable from an occupied path.
            throw ItemOperationError.occupied
        }
        guard await inbox.pendingRenames(for: library.id).isEmpty else { throw ItemOperationError.changed }
        try Task.checkCancellation()
        try checkReady(library)
        guard pendingMove == nil, !organizingItem, !hasUnsettledMove(in: library.id),
              let snapshot = latestSnapshotsByLibrary[library.id], plan.matchesSnapshot(snapshot),
              let source = snapshot.documents[id], source.revision == move.request.expectedRevision,
              isReadyForAgentMove(context) else { throw ItemOperationError.changed }
        if move.request.preview { return nil }

        organizingItem = true
        let permit = LibraryCreationPermit(library)
        defer {
            permit.revoke()
            organizingItem = false
        }
        let result = try await withTaskCancellationHandler {
            try await commitReviewedWrites(in: library.id, moving: plan) { _ in
                self.observeAgentMove(context, permit: permit)
                guard !permit.isRevoked else { throw ItemOperationError.changed }
                return try await Task.detached(priority: .userInitiated) {
                    try move.commit(source: source, checkStandaloneDrafts: context.checkStandaloneDrafts) {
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

    private func hasUnsettledMove(in library: UUID) -> Bool {
        offlineLibraryIDs.contains(library) || recoveringMoves.contains(library) || workspaceMoves[library]?.hasHandoff == true
    }

    /// Read-only navigation may update the inspector. Recheck on the next
    /// main-actor turn, after the observed property has actually changed.
    private func observeAgentMove(_ context: AgentMoveContext, permit: LibraryCreationPermit) {
        let ready = withObservationTracking {
            isReadyForAgentMove(context)
        } onChange: { [weak self, weak context, weak permit] in
            Task { @MainActor in
                guard let permit, !permit.isRevoked, let context else { return }
                self?.observeAgentMove(context, permit: permit)
            }
        }
        if !ready { permit.revoke() }
    }

    private func isReadyForAgentMove(_ context: AgentMoveContext) -> Bool {
        let paths = context.paths
        let libraryID = paths.libraryID
        guard !hasUnsettledMove(in: libraryID), creation == nil, newNoteTitle == nil, newNotePermit == nil,
              collectDraft?.location?.library.id != libraryID,
              sourceEditor.fileOperationBlocker(for: libraryID, naming: nil) == nil,
              !sourceEditor.isOpening,
              !(documentReview.state.operations.hasInFlightOperations && currentDocumentID?.libraryID == libraryID),
              !pendingEditorSaves.keys.contains(where: { $0.libraryID == libraryID }),
              standaloneWindows?.windows.keys.contains(where: context.contains) != true else { return false }
        if sourceEditor.isEditing, let id = sourceEditor.session.documentID,
           id.libraryID == libraryID, paths.contains(id.relativePath) { return false }
        for (key, bucket) in reviewDraftSession.draftStore.buckets where !bucket.isEmpty {
            if context.reviewKeys.contains(paths.caseSensitive ? key : key.lowercased()) { return false }
        }
        for draft in noteDrafts.items {
            guard let location = draft.buffer.location, location.library.id == libraryID else { continue }
            let path = (location.directory as NSString).appendingPathComponent(draft.filename)
            if paths.contains(path) { return false }
        }
        return true
    }
}

/// Keep just the path lookups needed by live workspace checks. A file
/// opened in Finder before its library was added still uses a URL-based ID.
private final class AgentMoveContext: Sendable {
    let paths: NoteMovePaths
    let reviewKeys: Set<String>
    let urls: [URL]
    let drafts: EditorDraftStore

    @MainActor init(library: LibraryRecord, paths: NoteMovePaths, drafts: EditorDraftStore) {
        self.paths = paths
        reviewKeys = Set(paths.affected.map {
            let key = DocumentReviewFormatting.documentKey(for: DocumentID(libraryID: paths.libraryID, relativePath: $0))
            return paths.caseSensitive ? key : key.lowercased()
        })
        urls = paths.affected.map { library.rootURL.appendingPathComponent($0) }
        self.drafts = drafts
    }

    func contains(_ url: URL) -> Bool {
        urls.contains { paths.caseSensitive ? $0.path == url.path : $0.path.lowercased() == url.path.lowercased() }
    }

    func checkStandaloneDrafts() throws {
        let ids = urls.map(MarkdownTarget.standaloneID)
        try drafts.requireNoMoveDrafts(for: ids, in: nil) { candidate in
            if ids.contains(candidate) { return true }
            guard !paths.caseSensitive else { return false }
            return urls.contains { url in
                guard url.lastPathComponent.lowercased() == candidate.relativePath.lowercased() else { return false }
                let original = url.deletingLastPathComponent().appendingPathComponent(candidate.relativePath)
                return MarkdownTarget.standaloneID(for: original) == candidate
            }
        }
    }
}
