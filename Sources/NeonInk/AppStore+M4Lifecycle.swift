import Foundation
import NeonInkCore
import NeonInkKit

@MainActor
extension AppStore {
    private func discardEditorSave(_ saved: EditorSaveReceipt, for id: DocumentID) {
        guard pendingEditorSaves[id] === saved else { return }
        pendingEditorSaves.removeValue(forKey: id)
    }

    /// Match the exact saved bytes against the monitor and the durable review
    /// store. An earlier scan can land between two saves, even after navigation.
    @discardableResult
    func acknowledgeEditorSaves(in snapshot: LibrarySnapshot, matching ids: Set<DocumentID>? = nil) async -> Bool {
        guard let reviewInboxStore else { return false }
        var didApply = false
        for (id, saved) in pendingEditorSaves where id.libraryID == snapshot.libraryID && ids?.contains(id) != false {
            guard pendingEditorSaves[id] === saved else { continue }
            do {
                guard try await saved.acknowledge(id, snapshot: snapshot, in: reviewInboxStore) else { continue }
                didApply = true
                guard pendingEditorSaves[id] === saved else { continue }
                discardEditorSave(saved, for: id)
                if currentDocumentID == id, currentDocumentRevision == saved.revision {
                    currentDocumentComparison = nil
                }
            } catch {
                discardEditorSave(saved, for: id)
                CrashReporting.record(error, operation: "review_store.mark_read")
                showBanner("Could not mark “\(id.fileName)” read: \(error.localizedDescription)", kind: .warning)
            }
        }
        return didApply
    }

    /// Only a scan started after a write can disprove its receipt. A refresh
    /// superseding an editor scan inherits its dirty paths and takes over here.
    func finishEditorSaveScan(
        _ result: Result<LibraryScanOutcome, LibraryScanError>,
        requested: [DocumentID: EditorSaveReceipt]
    ) async {
        guard !requested.isEmpty else { return }
        if case .failure(.cancelled) = result { return }
        guard case .success(let outcome) = result, reviewInboxStore != nil else {
            for (id, saved) in requested { discardEditorSave(saved, for: id) }
            return
        }
        for (id, saved) in requested where !saved.matches(outcome.snapshot.documents[id]) {
            discardEditorSave(saved, for: id)
        }
        // An unchanged rescan emits no event when the watcher won the race.
        let ids = Set(requested.compactMap { pendingEditorSaves[$0.key] === $0.value ? $0.key : nil })
        if !ids.isEmpty, outcome.reconciliation?.hasChanges == false,
           await acknowledgeEditorSaves(in: outcome.snapshot, matching: ids) {
            await refreshReviewInboxFromStore(affected: ids)
        }
    }

    /// Reloads the active reader (preserving reading position) and triggers a background library
    /// rescan after a human Markdown save without creating or reopening an Inbox entry.
    public func reloadAfterHumanSave(_ documentID: DocumentID) {
        reloadAfterHumanSave(documentID, saved: nil)
    }

    func reloadAfterHumanSave(_ documentID: DocumentID, saved: EditorSaveReceipt?) {
        let libraryID = documentID.libraryID
        guard library(for: libraryID) != nil else { return }

        if let saved { pendingEditorSaves[documentID] = saved }
        if currentDocumentID == documentID {
            reloadCurrentDocumentPreservingAnchor(for: documentID)
        }

        humanSavePendingDirtyPaths[libraryID, default: []].insert(documentID.relativePath)

        if let existingTask = humanSaveRescanTasks[libraryID], !existingTask.isCancelled {
            return
        }

        let generation = monitoringGeneration
        let monitoringReady = ensureMonitoringEventLoopStarted()
        let savedBaseline = libraryBaselines[libraryID]
        let priorCancelledTask = humanSaveRescanTasks[libraryID]
        humanSaveRescanTasks[libraryID] = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.monitoringGeneration == generation, !Task.isCancelled {
                    self.humanSaveRescanTasks.removeValue(forKey: libraryID)
                }
            }
            if let priorCancelledTask {
                await priorCancelledTask.value
            }
            await monitoringReady.value

            while true {
                guard !Task.isCancelled,
                      self.monitoringGeneration == generation,
                      self.library(for: libraryID) != nil else {
                    return
                }
                guard let pending = self.humanSavePendingDirtyPaths[libraryID], !pending.isEmpty else {
                    return
                }
                let isMonitored = await self.changeMonitor.isMonitoring(libraryID: libraryID)
                guard !Task.isCancelled,
                      self.monitoringGeneration == generation,
                      let currentLib = self.library(for: libraryID) else {
                    return
                }
                guard let dirtyPaths = self.humanSavePendingDirtyPaths.removeValue(forKey: libraryID),
                      !dirtyPaths.isEmpty else {
                    return
                }

                let requested = self.pendingEditorSaves.filter {
                    $0.key.libraryID == libraryID && dirtyPaths.contains($0.key.relativePath)
                }
                let result: Result<LibraryScanOutcome, LibraryScanError>
                if isMonitored {
                    result = await self.changeMonitor.reconcileEditorSave(
                        libraryID: currentLib.id,
                        dirtyRelativePaths: dirtyPaths
                    )
                } else {
                    result = await self.changeMonitor.startOrRefresh(
                        currentLib,
                        baseline: self.libraryBaselines[currentLib.id] ?? savedBaseline
                    )
                }

                if self.monitoringGeneration != generation || self.library(for: libraryID) == nil {
                    await self.changeMonitor.stopMonitoring(libraryID: libraryID)
                    return
                }
                guard !Task.isCancelled else { return }
                self.trackNewNoteScan(result)
                await self.finishEditorSaveScan(result, requested: requested)
            }
        }
    }
}

@MainActor
extension AppStore {
    private struct M4SnapshotDelta {
        var renames: [DocumentID: DocumentID]
        var deleted: Set<DocumentID>
        var changed: Set<DocumentID>
        var added: Set<DocumentID>

        var isEmpty: Bool {
            renames.isEmpty && deleted.isEmpty && changed.isEmpty && added.isEmpty
        }
    }

    private struct AnnotationReconciliationPlan {
        var tombstones: [DocumentID: String]
        var restores: [DocumentID: String]
        var recreated: Set<DocumentID>
        var renames: [DocumentID: DocumentID]

        var isEmpty: Bool {
            tombstones.isEmpty
                && restores.isEmpty
                && recreated.isEmpty
                && renames.isEmpty
        }
    }

    /// Reconciles delta changes from a successful library snapshot across `RevisionReviewStore`,
    /// `PrivateNoteStore`, `SharedCommentStore`, and `EditorDraftStore` without scanning all files
    /// or persisting records for untouched documents.
    @discardableResult
    func reconcileM4Stores(
        for snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        reviewSummary: ReviewReconcileSummary?,
        previous: LibraryBaseline? = nil,
        isInitialBaseline: Bool,
        activeExclusions: [String],
        recovering: Bool = false,
        isCurrent: @MainActor () -> Bool
    ) async -> Bool {
        let libraryID = snapshot.libraryID
        // The monitor and Inbox baselines can be lost independently. Ignore only
        // each authority's own initial inventory, keeping the other's real changes.
        var delta = Self.buildM4SnapshotDelta(
            libraryID: libraryID,
            reconciliation: isInitialBaseline ? nil : reconciliation,
            reviewSummary: reviewSummary?.wasInitialBaseline == true && reviewSummary?.renameOperationID == nil ? nil : reviewSummary,
            activeExclusions: activeExclusions
        )
        if reviewSummary == nil {
            // Leave annotations and drafts in place until the move handoff
            // commits. A reused source can be deleted again in the meantime.
            let pending = await reviewInboxStore?.pendingRenames(for: libraryID) ?? []
            let receipt = workspaceMoves[libraryID]
            var held = Set((receipt?.pendingReviewPaths ?? []).map { DocumentID(libraryID: libraryID, relativePath: $0) })
            for batch in pending { held.formUnion(batch.pendingReviewDocuments) }
            // Standalone deletions and returns can still be applied immediately
            // offline. Once a move blocks the queue, later changes must wait
            // for the original owner of each path to be reconciled first.
            var blocked = !held.isEmpty || !pending.isEmpty
            for batch in receipt?.deferred ?? [] {
                blocked = blocked || !batch.renamedDocuments.isEmpty
                if blocked { held.formUnion(batch.pendingReviewDocuments) }
            }
            held.formUnion(delta.renames.keys)
            held.formUnion(delta.renames.values)
            delta.renames.removeAll()
            delta.changed.subtract(held)
            delta.deleted.subtract(held)
            delta.added.subtract(held)
        }
        guard isCurrent() else {
            return false
        }

        let operationID = reviewSummary?.renameOperationID
        // Position receipts are independently idempotent. A failed annotation
        // or draft at the head must not strand positions for later moves.
        var positionsCommitted = true
        if let reviewSummary, operationID != nil {
            do {
                try await readingPositions.recoverIfNeeded(in: libraryID, inbox: reviewInboxStore,
                                                           reconciling: reviewSummary, recovering: recovering)
            } catch {
                positionsCommitted = false
                guard isCurrent() else { return false }
                CrashReporting.record(error, operation: "reading_positions.move")
                showBanner("Neon Ink couldn’t move your reading positions. Refresh the library to try again.", kind: .warning)
            }
            guard isCurrent() else { return false }
        }
        // An imported addition can turn out to be an unchanged note that
        // returned to scope. Its receipt still needs an acknowledgment.
        guard !delta.isEmpty || operationID != nil else { return false }
        if let operationID {
            guard await reviewInboxStore?.pendingRename(for: libraryID)?.renameOperationID == operationID,
                  isCurrent() else { return false }
        }
        let renameSources = Set(delta.renames.keys)
        let renameDestinations = Set(delta.renames.values)
        var didMutate = false

        // Build the annotation reconciliation plan BEFORE mutating `RevisionReviewStore` so
        // pre-existing revision metadata and deleted tombstones remain observable.
        let annotationPlan = await buildAnnotationReconciliationPlan(
            delta: delta,
            renameSources: renameSources,
            renameDestinations: renameDestinations,
            staged: reviewSummary, snapshot: snapshot, previous: previous
        )
        guard isCurrent() else {
            return didMutate
        }

        // 1. RevisionReviewStore (atomic batch renames/swaps + tracked deletions/recreations/changes).
        // Other participants can still commit when one is unavailable. In particular
        // the editor must follow a live move even if an annotation write failed.
        var allCommitted = (revisionReviewStore != nil || delta.isEmpty) && positionsCommitted
        if let revisionReviewStore {
            let mutatedRevisionStore = await reconcileRevisionReviewStore(
                revisionReviewStore,
                delta: delta,
                staged: reviewSummary,
                renameDestinations: renameDestinations,
                snapshot: snapshot,
                isCurrent: isCurrent
            )
            if mutatedRevisionStore == nil { allCommitted = false }
            didMutate = didMutate || mutatedRevisionStore == true
        }
        guard isCurrent() else {
            return didMutate
        }

        // 2. PrivateNoteStore & 3. SharedCommentStore (single locked read, in-memory batch remap,
        //    scoped temporary-deletion tombstoning / exact-revision restoration, and one atomic
        //    write per store; skip completely on content-only changes).
        if !annotationPlan.isEmpty {
            let mutatedNotes = await reconcileAnnotationStore(
                plan: annotationPlan,
                isCurrent: isCurrent,
                operation: "private_note_store.reconcile",
                errorPrefix: "Could not update private notes after library changes"
            ) { [privateNoteStore] plan in
                try await privateNoteStore.applyReconciliation(
                    tombstones: plan.tombstones,
                    restores: plan.restores,
                    recreated: plan.recreated,
                    operationID: operationID, stagedAt: reviewSummary?.renameStagedAt,
                    renames: plan.renames
                )
            }
            if mutatedNotes == nil { allCommitted = false }
            didMutate = didMutate || mutatedNotes == true
            guard isCurrent() else {
                return didMutate
            }

            let mutatedThreads = await reconcileAnnotationStore(
                plan: annotationPlan,
                isCurrent: isCurrent,
                operation: "shared_comment_store.reconcile",
                errorPrefix: "Could not update shared comments after library changes"
            ) { [sharedCommentStore] plan in
                // A file returning is not consent to republish a hidden thread to MCP.
                try await sharedCommentStore.applyReconciliation(
                    tombstones: plan.tombstones,
                    recreated: plan.recreated,
                    operationID: operationID, stagedAt: reviewSummary?.renameStagedAt,
                    renames: plan.renames
                )
            }
            if mutatedThreads == nil { allCommitted = false }
            didMutate = didMutate || mutatedThreads == true
            guard isCurrent() else {
                return didMutate
            }
        }

        // 4. EditorDraftStore (relocate renamed drafts including chains/swaps; NEVER delete drafts
        //    on file deletion, recreation, exclusion, or external modification). Route one full batch
        //    through `sourceEditor` so active sessions flush/serialize and relocate once, while passive
        //    moves run directly through `EditorDraftStore.applyRenames` without decoding all drafts.
        // Draft paths cannot contain backslashes. Leave such drafts at their original
        // location so an unsupported move cannot block independent relocations.
        let draftRenames = delta.renames.filter { source, destination in
            !source.relativePath.unicodeScalars.contains("\\") && !destination.relativePath.unicodeScalars.contains("\\")
        }
        if !draftRenames.isEmpty {
            let relocatedDrafts = await sourceEditor.reconcileExternalRenames(
                draftRenames, operationID: operationID, recoveringSince: recovering ? reviewSummary?.renameStagedAt : nil,
                forLibraryID: libraryID
            )
            guard isCurrent() else {
                return didMutate
            }
            if operationID != nil, !relocatedDrafts { return didMutate }
            if relocatedDrafts {
                didMutate = true
            }
        }

        if let operationID, allCommitted, isCurrent() {
            do {
                try await reviewInboxStore?.finishRename(operationID, for: libraryID)
            } catch {
                CrashReporting.record(error, operation: "review_store.finish_rename")
                showBanner("Neon Ink will check this move again on the next scan.", kind: .warning)
            }
        }
        return didMutate
    }

    /// Purges all M4 durable store records belonging to a removed library without touching
    /// any user library folders on disk.
    func purgeM4Stores(forLibraryID libraryID: UUID) async -> Bool {
        var succeeded = revisionReviewStore != nil
        do {
            try await readingPositions.removeLibrary(libraryID)
        } catch {
            succeeded = false
            CrashReporting.record(error, operation: "reading_positions.remove_library")
            showBanner("Neon Ink couldn’t clear this library’s reading positions. Reopen Neon Ink to try again.", kind: .warning)
        }
        do {
            _ = try await privateNoteStore.purgeLibrary(libraryID)
        } catch {
            succeeded = false
            CrashReporting.record(error, operation: "private_note_store.remove_library")
            showBanner(
                "Could not clear private notes for removed library: \(error.localizedDescription)",
                kind: .warning
            )
        }

        do {
            _ = try await sharedCommentStore.purgeLibrary(libraryID)
        } catch {
            succeeded = false
            CrashReporting.record(error, operation: "shared_comment_store.remove_library")
            showBanner(
                "Could not clear shared comments for removed library: \(error.localizedDescription)",
                kind: .warning
            )
        }

        if let revisionReviewStore {
            do {
                try await revisionReviewStore.removeLibrary(libraryID)
            } catch {
                succeeded = false
                CrashReporting.record(error, operation: "revision_review_store.remove_library")
                let message = "Could not clear revision review state for removed library: \(error.localizedDescription)"
                revisionReviewStoreErrorMessage = message
                showBanner(message, kind: .warning)
            }
        }

        do {
            _ = try await editorDraftStore.purgeLibrary(libraryID)
        } catch is CancellationError {
            return false
        } catch {
            succeeded = false
            CrashReporting.record(error, operation: "editor_draft_store.remove_library")
            showBanner(
                "Could not clear recovery copies for removed library: \(error.localizedDescription)",
                kind: .warning
            )
        }
        return succeeded
    }

    // MARK: - Private M4 Reconciliation Helpers

    private static func buildM4SnapshotDelta(
        libraryID: UUID,
        reconciliation: LibraryReconciliation?,
        reviewSummary: ReviewReconcileSummary?,
        activeExclusions: [String]
    ) -> M4SnapshotDelta {
        if let reviewSummary {
            var renames: [DocumentID: DocumentID] = [:]
            var seenDestinations = Set<DocumentID>()
            for renamed in reviewSummary.renamedDocuments {
                guard renamed.from.libraryID == libraryID,
                      renamed.to.libraryID == libraryID,
                      renamed.from != renamed.to,
                      seenDestinations.insert(renamed.to).inserted else {
                    continue
                }
                renames[renamed.from] = renamed.to
            }
            let renameDestinations = Set(renames.values)
            let deleted = Set(reviewSummary.deletedDocuments.filter { $0.libraryID == libraryID })
            let changed = Set(reviewSummary.changedDocuments.filter { $0.libraryID == libraryID })
            let added = Set(reviewSummary.addedDocuments.filter {
                $0.libraryID == libraryID && !renameDestinations.contains($0)
            })
            return M4SnapshotDelta(
                renames: renames,
                deleted: deleted,
                changed: changed,
                added: added
            )
        }

        guard let reconciliation, reconciliation.hasChanges else {
            return M4SnapshotDelta(renames: [:], deleted: [], changed: [], added: [])
        }

        var renames: [DocumentID: DocumentID] = [:]
        var seenDestinations = Set<DocumentID>()
        for (oldID, newID) in reconciliation.renamed {
            guard oldID.libraryID == libraryID,
                  newID.libraryID == libraryID,
                  oldID != newID,
                  seenDestinations.insert(newID).inserted else {
                continue
            }
            renames[oldID] = newID
        }
        let renameDestinations = Set(renames.values)
        let deleted = Set(reconciliation.removed.filter { docID in
            docID.libraryID == libraryID && (
                activeExclusions.isEmpty
                    || !LibraryFileSystem.isPathExcluded(
                        relativePath: docID.relativePath,
                        exclusions: activeExclusions,
                        isDirectory: false
                    )
            )
        })
        let changed = Set(reconciliation.modified.filter { $0.libraryID == libraryID })
        let added = Set(reconciliation.added.filter {
            $0.libraryID == libraryID && !renameDestinations.contains($0)
        })
        return M4SnapshotDelta(
            renames: renames,
            deleted: deleted,
            changed: changed,
            added: added
        )
    }

    private func buildAnnotationReconciliationPlan(
        delta: M4SnapshotDelta,
        renameSources: Set<DocumentID>,
        renameDestinations: Set<DocumentID>,
        staged: ReviewReconcileSummary?, snapshot: LibrarySnapshot, previous: LibraryBaseline?
    ) async -> AnnotationReconciliationPlan {
        var recreated = await resolveRecreatedAnnotationDocumentIDs(
            added: delta.added,
            renameSources: renameSources, staged: staged
        )

        var tombstones: [DocumentID: String] = [:]
        var restores: [DocumentID: String] = [:]

        for docID in Self.sortedDocumentIDs(delta.deleted.subtracting(renameSources)) {
            guard AnnotationLimits.isSupportedRelativePath(docID.relativePath) else {
                continue
            }
            if let saved = staged?.stagedAuthorities {
                if let former = saved[docID.relativePath] { tombstones[docID] = former.revision }
                else { recreated.insert(docID) }
            } else if let formerRevision = await resolveDeletedDocumentFormerRevision(for: docID, committed: staged != nil, previous: previous) {
                tombstones[docID] = formerRevision
            } else {
                // Without a last-seen revision, retain each record under its own anchor.
                recreated.insert(docID)
            }
        }

        // Preserve exact former revision for any valid document renamed to an unsupported path
        // so the store can tombstone its annotations safely instead of aborting or losing them.
        for source in Self.sortedDocumentIDs(delta.renames.keys) {
            guard let destination = delta.renames[source],
                  AnnotationLimits.isSupportedRelativePath(source.relativePath),
                  !AnnotationLimits.isSupportedRelativePath(destination.relativePath) else {
                continue
            }
            if let saved = staged?.stagedAuthorities {
                tombstones[source] = delta.changed.contains(destination)
                    ? staged?.stagedPreviousRevisions?[destination.relativePath] : saved[destination.relativePath]?.revision
            } else if !delta.changed.contains(destination),
                      let unchangedRev = snapshot.documents[destination]?.revision,
                      !unchangedRev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tombstones[source] = unchangedRev
            } else if let reviewInboxStore,
                      let state = await reviewInboxStore.documentState(for: destination),
                      let previousRev = state.previousRevision,
                      !previousRev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tombstones[source] = previousRev
            }
        }

        // Moving back from an unsupported filename can be reported as a rename
        // instead of an addition. Only an exact private tombstone can match it.
        var candidates = delta.added.subtracting(renameDestinations)
        for (source, destination) in delta.renames where !AnnotationLimits.isSupportedRelativePath(source.relativePath) {
            candidates.insert(destination)
        }
        for docID in Self.sortedDocumentIDs(candidates) {
            guard AnnotationLimits.isSupportedRelativePath(docID.relativePath),
                  let incomingRevision = staged?.stagedAuthorities?[docID.relativePath]?.revision ?? snapshot.documents[docID]?.revision,
                  !incomingRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  incomingRevision != DocumentRevisionHasher.emptyContentRevision else {
                continue
            }
            restores[docID] = incomingRevision
        }

        return AnnotationReconciliationPlan(
            tombstones: tombstones,
            restores: restores,
            recreated: recreated,
            renames: delta.renames
        )
    }

    private func resolveDeletedDocumentFormerRevision(for documentID: DocumentID, committed: Bool, previous: LibraryBaseline?) async -> String? {
        // After a failed write the readable Inbox row can predate an edit
        // observed immediately before deletion. Anchor to that verified edit.
        if !committed, let revision = previous?.lastRevision(of: documentID) { return revision }
        if committed, let reviewInboxStore,
           let state = await reviewInboxStore.documentState(for: documentID) {
            let trimmed = state.currentRevision.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed == state.currentRevision {
                return state.currentRevision
            }
        }

        return await revisionReviewStore?.reconciliationMetadata(for: documentID)?.latestAuthority?.revision
    }

    private func resolveRecreatedAnnotationDocumentIDs(
        added: Set<DocumentID>,
        renameSources: Set<DocumentID>, staged: ReviewReconcileSummary?
    ) async -> Set<DocumentID> {
        let candidates = added.subtracting(renameSources)
        guard !candidates.isEmpty else { return [] }

        var recreated = Set<DocumentID>()
        for docID in Self.sortedDocumentIDs(candidates) {
            guard AnnotationLimits.isSupportedRelativePath(docID.relativePath) else {
                continue
            }
            if let saved = staged?.stagedAuthorities {
                if let generation = saved[docID.relativePath]?.revisionGeneration, generation > 0 { recreated.insert(docID) }
            } else if staged != nil, let reviewInboxStore,
                      let state = await reviewInboxStore.documentState(for: docID),
                      state.revisionGeneration > 0 {
                recreated.insert(docID)
                continue
            }
            if await revisionReviewStore?.reconciliationMetadata(for: docID)?.isDeleted == true {
                recreated.insert(docID)
            }
        }
        return recreated
    }

    private func reconcileRevisionReviewStore(
        _ revisionReviewStore: RevisionReviewStore,
        delta: M4SnapshotDelta,
        staged: ReviewReconcileSummary?,
        renameDestinations: Set<DocumentID>,
        snapshot: LibrarySnapshot,
        isCurrent: @MainActor () -> Bool
    ) async -> Bool? {
        var didMutate = false
        let operationID = staged?.renameOperationID
        let stagedAt = staged?.renameStagedAt
        // The Inbox keeps this bit until the entire queue drains, including
        // ordinary edits that arrived behind an imported move during repair.
        var repairing = false
        if let staged, operationID != nil, !delta.changed.isEmpty {
            repairing = await reviewInboxStore?.needsAuthorityRecovery(for: staged.libraryID) == true
            guard isCurrent() else { return didMutate }
        }

        do {
            if !delta.renames.isEmpty {
                var updatedAuthorities: [DocumentID: DocumentRevisionAuthority] = [:]
                for (oldID, newID) in delta.renames where delta.changed.contains(newID) {
                    guard isCurrent() else {
                        return didMutate
                    }
                    let metadata = await revisionReviewStore.reconciliationMetadata(for: oldID)
                    if let authority = await resolveRevisionAuthority(for: newID, snapshot: snapshot, staged: staged, metadata: metadata,
                                                                      repairingChange: repairing) {
                        updatedAuthorities[newID] = authority
                    }
                }
                guard isCurrent() else {
                    return didMutate
                }
                try await revisionReviewStore.applyRenames(
                    delta.renames,
                    updatedAuthorities: updatedAuthorities, operationID: operationID, stagedAt: stagedAt
                )
                didMutate = true
            }

            for docID in Self.sortedDocumentIDs(delta.deleted) {
                guard isCurrent() else {
                    return didMutate
                }
                try await revisionReviewStore.handleDocumentDeleted(docID, stagedAt: stagedAt)
                didMutate = true
            }

            // Recreate additions first, including new files at the source of a rename.
            // A changed rename destination was already handled by applyRenames.
            let changed = delta.changed.subtracting(renameDestinations).subtracting(delta.added)
            for docID in Self.sortedDocumentIDs(delta.added) + Self.sortedDocumentIDs(changed) {
                guard isCurrent() else { return didMutate }
                guard staged?.stagedAuthorities?[docID.relativePath] != nil || snapshot.documents[docID]?.revision != nil,
                      let existing = await revisionReviewStore.reconciliationMetadata(for: docID) else { continue }
                guard isCurrent() else { return didMutate }
                if staged == nil, delta.added.contains(docID), !existing.isDeleted,
                   let prior = existing.latestAuthority, prior.revision == snapshot.documents[docID]?.revision { continue }
                guard let authority = await resolveRevisionAuthority(for: docID, snapshot: snapshot, staged: staged, metadata: existing,
                                                                     repairingChange: repairing && changed.contains(docID)) else { continue }

                // Removal or a replacement can invalidate this publication during either lookup.
                guard isCurrent() else { return didMutate }
                // Re-entering the scope can look like a new path. Until the
                // Inbox confirms a recreation, preserve an existing review.
                let confirmedAddition = staged != nil && staged?.importedFromWorkspace != true && delta.added.contains(docID)
                if confirmedAddition || existing.isDeleted {
                    _ = try await revisionReviewStore.handleDocumentRecreated(
                        docID,
                        authority: authority,
                        format: docID.format, stagedAt: stagedAt
                    )
                } else {
                    _ = try await revisionReviewStore.observeRevision(
                        documentID: docID,
                        current: authority,
                        format: docID.format,
                        stagedAt: staged?.stagedAt(for: docID)
                    )
                }
                didMutate = true
            }
        } catch {
            guard isCurrent() else { return didMutate }
            CrashReporting.record(error, operation: "revision_review_store.reconcile")
            let message = "Could not update revision review state: \(error.localizedDescription)"
            revisionReviewStoreErrorMessage = message
            showBanner(message, kind: .warning)
            return nil
        }

        return didMutate
    }

    private func resolveRevisionAuthority(
        for documentID: DocumentID,
        snapshot: LibrarySnapshot,
        staged: ReviewReconcileSummary?, metadata: RevisionReviewStore.ReconciliationMetadata?, repairingChange: Bool
    ) async -> DocumentRevisionAuthority? {
        if let saved = staged?.stagedAuthorities {
            guard let current = saved[documentID.relativePath] else { return nil }
            guard repairingChange || staged?.wasInitialBaseline == true || staged?.importedFromWorkspace == true,
                  let prior = metadata?.latestAuthority else { return current }
            // A fresh Inbox starts counting at zero. A coalesced edit followed
            // by a revert can have the approved bytes again. Advance past that
            // approval once, without invalidating a newer decision on replay.
            let floor = prior.revisionGeneration
            if let approved = metadata?.latestAuthorityApprovedAt, let stagedAt = staged?.stagedAt(for: documentID), approved > stagedAt {
                return nil
            }
            let advance = prior.revision != current.revision || (repairingChange && metadata?.latestAuthorityApprovedAt != nil)
            let next = advance && floor < .max ? floor + 1 : floor
            return .init(revision: current.revision, revisionGeneration: max(next, current.revisionGeneration))
        }
        if staged != nil, let reviewInboxStore, let state = await reviewInboxStore.documentState(for: documentID) {
            return DocumentRevisionAuthority(reviewState: state)
        }
        // A failed Inbox commit can leave a readable but obsolete row. Only
        // the verified snapshot can tell us which revision we observed.
        guard let revision = snapshot.documents[documentID]?.revision else { return nil }
        let floor = metadata?.latestAuthority?.revisionGeneration ?? 0
        return DocumentRevisionAuthority(revision: revision, revisionGeneration: floor == .max ? .max : floor + 1)
    }

    private func reconcileAnnotationStore(
        plan: AnnotationReconciliationPlan,
        isCurrent: @MainActor () -> Bool,
        operation: String,
        errorPrefix: String,
        apply: (AnnotationReconciliationPlan) async throws -> AnnotationReconciliationResult
    ) async -> Bool? {
        do {
            let result = try await apply(plan)
            return result.didMutate
        } catch {
            guard isCurrent() else { return false }
            CrashReporting.record(error, operation: operation)
            showBanner("\(errorPrefix): \(error.localizedDescription)", kind: .warning)
            return nil
        }
    }

    private static func sortedDocumentIDs(_ ids: some Sequence<DocumentID>) -> [DocumentID] {
        Array(Set(ids)).sorted { lhs, rhs in
            if lhs.libraryID != rhs.libraryID {
                return lhs.libraryID.uuidString < rhs.libraryID.uuidString
            }
            return lhs.relativePath < rhs.relativePath
        }
    }
}
