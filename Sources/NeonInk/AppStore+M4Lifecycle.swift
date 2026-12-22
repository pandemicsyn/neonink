import Foundation
import NeonInkCore

@MainActor
extension AppStore {
    @MainActor
    final class EditorSaveReceipt {
        let revision: String
        let data: Data
        let identity: FilesystemIdentity?
        /// The reader may finish reloading before or after the monitor confirms
        /// this exact write. Share the result with that load even after removal.
        fileprivate(set) var acknowledgedState: ReviewDocumentState?

        init(revision: String, data: Data, identity: FilesystemIdentity? = nil) {
            self.revision = revision
            self.data = data
            self.identity = identity
        }

        func matches(_ document: DocumentSnapshot?) -> Bool {
            document?.revision == revision && (identity == nil || identity == document?.filesystemIdentity)
        }
    }

    private func discardEditorSave(_ saved: EditorSaveReceipt, for id: DocumentID) {
        guard pendingEditorSaves[id] === saved else { return }
        pendingEditorSaves.removeValue(forKey: id)
    }

    /// Match the exact saved bytes against the monitor and the durable review
    /// store. An earlier scan can land between two saves, even after navigation.
    @discardableResult
    func acknowledgeEditorSaves(in snapshot: LibrarySnapshot) async -> Bool {
        guard let reviewInboxStore else { return false }
        var didApply = false
        for (id, saved) in pendingEditorSaves where id.libraryID == snapshot.libraryID {
            guard saved.matches(snapshot.documents[id]),
                  pendingEditorSaves[id] === saved else { continue }
            do {
                let result = try await reviewInboxStore.markRead(
                    documentID: id,
                    expectedRevision: saved.revision,
                    sourceText: String(data: saved.data, encoding: .utf8)
                )
                guard case .applied(let state) = result else { continue }
                saved.acknowledgedState = state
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
        if outcome.reconciliation?.hasChanges == false,
           await acknowledgeEditorSaves(in: outcome.snapshot) {
            await refreshReviewInboxFromStore()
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
            reloadCurrentDocumentPreservingAnchor(for: documentID, expectedRevision: nil)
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
                    result = await self.changeMonitor.rescan(
                        libraryID: currentLib.id,
                        forceFullHash: false,
                        dirtyRelativePaths: dirtyPaths
                    )
                } else {
                    result = await self.changeMonitor.startMonitoring(
                        currentLib,
                        baseline: self.libraryBaselines[currentLib.id] ?? savedBaseline
                    )
                }

                if self.monitoringGeneration != generation || self.library(for: libraryID) == nil {
                    await self.changeMonitor.stopMonitoring(libraryID: libraryID)
                    return
                }
                guard !Task.isCancelled else { return }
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

    func handleAgentFeedbackChange(for documentID: DocumentID) async {
        guard currentDocumentID == documentID else { return }
        await documentReview.refresh()
    }

    /// Reconciles delta changes from a successful library snapshot across `RevisionReviewStore`,
    /// `PrivateNoteStore`, `SharedCommentStore`, and `EditorDraftStore` without scanning all files
    /// or persisting records for untouched documents.
    @discardableResult
    func reconcileM4Stores(
        for snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation?,
        reviewSummary: ReviewReconcileSummary?,
        isInitialBaseline: Bool,
        activeExclusions: [String],
        generation: UInt64
    ) async -> Bool {
        let libraryID = snapshot.libraryID
        // The monitor and Inbox baselines can be lost independently. Ignore only
        // each authority's own initial inventory, keeping the other's real changes.
        let delta = Self.buildM4SnapshotDelta(
            libraryID: libraryID,
            reconciliation: isInitialBaseline ? nil : reconciliation,
            reviewSummary: reviewSummary?.wasInitialBaseline == true ? nil : reviewSummary,
            activeExclusions: activeExclusions
        )
        guard !delta.isEmpty else {
            return false
        }
        guard monitoringGeneration == generation, library(for: libraryID) != nil else {
            return false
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
            snapshot: snapshot
        )
        guard monitoringGeneration == generation, library(for: libraryID) != nil else {
            return didMutate
        }

        // 1. RevisionReviewStore (atomic batch renames/swaps + tracked deletions/recreations/changes).
        if let revisionReviewStore {
            let mutatedRevisionStore = await reconcileRevisionReviewStore(
                revisionReviewStore,
                delta: delta,
                renameDestinations: renameDestinations,
                snapshot: snapshot,
                libraryID: libraryID,
                generation: generation
            )
            didMutate = didMutate || mutatedRevisionStore
        }
        guard monitoringGeneration == generation, library(for: libraryID) != nil else {
            return didMutate
        }

        // 2. PrivateNoteStore & 3. SharedCommentStore (single locked read, in-memory batch remap,
        //    scoped temporary-deletion tombstoning / exact-revision restoration, and one atomic
        //    write per store; skip completely on content-only changes).
        if !annotationPlan.isEmpty {
            let mutatedNotes = await reconcileAnnotationStore(
                plan: annotationPlan,
                operation: "private_note_store.reconcile",
                errorPrefix: "Could not update private notes after library changes"
            ) { [privateNoteStore] plan in
                try await privateNoteStore.applyReconciliation(
                    tombstones: plan.tombstones,
                    restores: plan.restores,
                    recreated: plan.recreated,
                    renames: plan.renames
                )
            }
            didMutate = didMutate || mutatedNotes
            guard monitoringGeneration == generation, library(for: libraryID) != nil else {
                return didMutate
            }

            let mutatedThreads = await reconcileAnnotationStore(
                plan: annotationPlan,
                operation: "shared_comment_store.reconcile",
                errorPrefix: "Could not update shared comments after library changes"
            ) { [sharedCommentStore] plan in
                // A file returning is not consent to republish a hidden thread to MCP.
                try await sharedCommentStore.applyReconciliation(
                    tombstones: plan.tombstones,
                    recreated: plan.recreated,
                    renames: plan.renames
                )
            }
            didMutate = didMutate || mutatedThreads
            guard monitoringGeneration == generation, library(for: libraryID) != nil else {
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
                draftRenames,
                forLibraryID: libraryID
            )
            guard monitoringGeneration == generation, library(for: libraryID) != nil else {
                return didMutate
            }
            if relocatedDrafts {
                didMutate = true
            }
        }

        return didMutate
    }

    /// Purges all M4 durable store records belonging to a removed library without touching
    /// any user library folders on disk.
    func purgeM4Stores(forLibraryID libraryID: UUID) async {
        do {
            _ = try await privateNoteStore.purgeLibrary(libraryID)
        } catch {
            CrashReporting.record(error, operation: "private_note_store.remove_library")
            showBanner(
                "Could not clear private notes for removed library: \(error.localizedDescription)",
                kind: .warning
            )
        }

        do {
            _ = try await sharedCommentStore.purgeLibrary(libraryID)
        } catch {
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
                CrashReporting.record(error, operation: "revision_review_store.remove_library")
                let message = "Could not clear revision review state for removed library: \(error.localizedDescription)"
                revisionReviewStoreErrorMessage = message
                showBanner(message, kind: .warning)
            }
        }

        do {
            _ = try await editorDraftStore.purgeLibrary(libraryID)
        } catch is CancellationError {
            return
        } catch {
            CrashReporting.record(error, operation: "editor_draft_store.remove_library")
            showBanner(
                "Could not clear editor drafts for removed library: \(error.localizedDescription)",
                kind: .warning
            )
        }
    }

    /// Prunes orphaned removed-library records across all M4 stores during launch ONLY when
    /// `state.json` was authoritatively loaded and `keepIDs` includes every registered library.
    func pruneM4Stores(keeping keepIDs: Set<UUID>, generation: UInt64) async {
        guard !Task.isCancelled, monitoringGeneration == generation else { return }

        if let revisionReviewStore {
            do {
                _ = try await revisionReviewStore.pruneLibraries(keeping: keepIDs)
            } catch {
                guard !Task.isCancelled, monitoringGeneration == generation else { return }
                CrashReporting.record(error, operation: "revision_review_store.prune_libraries")
                let message = "Some review records for removed libraries may still be on this Mac. \(error.localizedDescription)"
                revisionReviewStoreErrorMessage = message
                showBanner(message, kind: .warning)
            }
        }
        guard !Task.isCancelled, monitoringGeneration == generation else { return }

        do {
            _ = try await privateNoteStore.pruneLibraries(keeping: keepIDs)
        } catch {
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            CrashReporting.record(error, operation: "private_note_store.prune_libraries")
            showBanner(
                "Some private notes for removed libraries may still be on this Mac. \(error.localizedDescription)",
                kind: .warning
            )
        }
        guard !Task.isCancelled, monitoringGeneration == generation else { return }

        do {
            _ = try await sharedCommentStore.pruneLibraries(keeping: keepIDs)
        } catch {
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            CrashReporting.record(error, operation: "shared_comment_store.prune_libraries")
            showBanner(
                "Some shared comments for removed libraries may still be on this Mac. \(error.localizedDescription)",
                kind: .warning
            )
        }
        guard !Task.isCancelled, monitoringGeneration == generation else { return }

        do {
            _ = try await editorDraftStore.pruneLibraries(keeping: keepIDs)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            CrashReporting.record(error, operation: "editor_draft_store.prune_libraries")
            showBanner(
                "Some drafts for removed libraries may still be on this Mac. \(error.localizedDescription)",
                kind: .warning
            )
        }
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
            docID.libraryID == libraryID && !isRelativePathExcluded(docID.relativePath, exclusions: activeExclusions)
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

    private static func isRelativePathExcluded(_ relativePath: String, exclusions: [String]) -> Bool {
        guard !exclusions.isEmpty else { return false }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var ancestor = ""
        for component in components.dropLast() {
            ancestor = ancestor.isEmpty ? component : "\(ancestor)/\(component)"
            if LibraryFileSystem.isPathExcluded(relativePath: ancestor, exclusions: exclusions, isDirectory: true) {
                return true
            }
        }
        return LibraryFileSystem.isPathExcluded(relativePath: relativePath, exclusions: exclusions, isDirectory: false)
    }

    private func buildAnnotationReconciliationPlan(
        delta: M4SnapshotDelta,
        renameSources: Set<DocumentID>,
        renameDestinations: Set<DocumentID>,
        snapshot: LibrarySnapshot
    ) async -> AnnotationReconciliationPlan {
        var recreated = await resolveRecreatedAnnotationDocumentIDs(
            added: delta.added,
            renameSources: renameSources,
            snapshot: snapshot
        )

        var tombstones: [DocumentID: String] = [:]
        var restores: [DocumentID: String] = [:]

        for docID in Self.sortedDocumentIDs(delta.deleted.subtracting(renameSources)) {
            guard AnnotationLimits.isSupportedRelativePath(docID.relativePath) else {
                continue
            }
            if let formerRevision = await resolveDeletedDocumentFormerRevision(for: docID) {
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
            if !delta.changed.contains(destination),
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
                  let incomingRevision = snapshot.documents[docID]?.revision,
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

    private func resolveDeletedDocumentFormerRevision(for documentID: DocumentID) async -> String? {
        if let reviewInboxStore,
           let state = await reviewInboxStore.documentState(for: documentID) {
            let trimmed = state.currentRevision.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, trimmed == state.currentRevision {
                return state.currentRevision
            }
        }

        if let revisionReviewStore {
            let probeRevision = "__neonink_former_revision_probe__"
            let probe = await revisionReviewStore.currentApprovalStatus(
                for: documentID,
                current: DocumentRevisionAuthority(revision: probeRevision, revisionGeneration: 0)
            )
            let candidate: String?
            switch probe {
            case .staleAuthority(_, let lastObserved):
                candidate = lastObserved.revision
            case .approved(let record), .invalidatedByChange(let record, _):
                candidate = record.authority.revision
            case .notApproved, .documentUnavailable:
                candidate = await revisionReviewStore.baseline(for: documentID)?.authority.revision
            }
            if let candidate {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, trimmed == candidate, candidate != probeRevision {
                    return candidate
                }
            }
        }

        return nil
    }

    private func resolveRecreatedAnnotationDocumentIDs(
        added: Set<DocumentID>,
        renameSources: Set<DocumentID>,
        snapshot: LibrarySnapshot
    ) async -> Set<DocumentID> {
        let candidates = added.subtracting(renameSources)
        guard !candidates.isEmpty else { return [] }

        var recreated = Set<DocumentID>()
        for docID in Self.sortedDocumentIDs(candidates) {
            guard AnnotationLimits.isSupportedRelativePath(docID.relativePath) else {
                continue
            }
            if let reviewInboxStore,
               let state = await reviewInboxStore.documentState(for: docID),
               state.revisionGeneration > 0 {
                recreated.insert(docID)
                continue
            }
            if let revisionReviewStore,
               let probeRev = snapshot.documents[docID]?.revision {
                let status = await revisionReviewStore.currentApprovalStatus(
                    for: docID,
                    current: DocumentRevisionAuthority(revision: probeRev, revisionGeneration: UInt64.max)
                )
                if case .documentUnavailable(.deleted) = status {
                    recreated.insert(docID)
                    continue
                }
            }
        }
        return recreated
    }

    private func reconcileRevisionReviewStore(
        _ revisionReviewStore: RevisionReviewStore,
        delta: M4SnapshotDelta,
        renameDestinations: Set<DocumentID>,
        snapshot: LibrarySnapshot,
        libraryID: UUID,
        generation: UInt64
    ) async -> Bool {
        var didMutate = false

        do {
            if !delta.renames.isEmpty {
                var updatedAuthorities: [DocumentID: DocumentRevisionAuthority] = [:]
                for (oldID, newID) in delta.renames where delta.changed.contains(newID) {
                    guard monitoringGeneration == generation, library(for: libraryID) != nil else {
                        return didMutate
                    }
                    if let authority = await resolveRevisionAuthority(
                        for: newID,
                        fallbackRecordDocumentID: oldID,
                        snapshot: snapshot,
                        revisionReviewStore: revisionReviewStore
                    ) {
                        updatedAuthorities[newID] = authority
                    }
                }
                guard monitoringGeneration == generation, library(for: libraryID) != nil else {
                    return didMutate
                }
                try await revisionReviewStore.applyRenames(
                    delta.renames,
                    updatedAuthorities: updatedAuthorities
                )
                didMutate = true
            }

            for docID in Self.sortedDocumentIDs(delta.deleted) {
                guard monitoringGeneration == generation, library(for: libraryID) != nil else {
                    return didMutate
                }
                try await revisionReviewStore.handleDocumentDeleted(docID)
                didMutate = true
            }

            for docID in Self.sortedDocumentIDs(delta.added) {
                guard monitoringGeneration == generation, library(for: libraryID) != nil else {
                    return didMutate
                }
                guard let newRevision = snapshot.documents[docID]?.revision else { continue }
                let existingSnap = await revisionReviewStore.reviewSnapshot(
                    for: docID,
                    current: DocumentRevisionAuthority(revision: newRevision, revisionGeneration: UInt64.max)
                )
                guard existingSnap.baseline != nil || existingSnap.approvalStatus != .notApproved else {
                    continue
                }
                guard let authority = await resolveRevisionAuthority(
                    for: docID,
                    fallbackRecordDocumentID: docID,
                    snapshot: snapshot,
                    revisionReviewStore: revisionReviewStore
                ) else {
                    continue
                }
                _ = try await revisionReviewStore.handleDocumentRecreated(
                    docID,
                    authority: authority,
                    format: docID.format
                )
                didMutate = true
            }

            let changedNonRename = delta.changed.subtracting(renameDestinations)
            for docID in Self.sortedDocumentIDs(changedNonRename) {
                guard monitoringGeneration == generation, library(for: libraryID) != nil else {
                    return didMutate
                }
                guard let newRevision = snapshot.documents[docID]?.revision else { continue }
                let existingSnap = await revisionReviewStore.reviewSnapshot(
                    for: docID,
                    current: DocumentRevisionAuthority(revision: newRevision, revisionGeneration: UInt64.max)
                )
                guard existingSnap.baseline != nil || existingSnap.approvalStatus != .notApproved else {
                    continue
                }
                guard let authority = await resolveRevisionAuthority(
                    for: docID,
                    fallbackRecordDocumentID: docID,
                    snapshot: snapshot,
                    revisionReviewStore: revisionReviewStore
                ) else {
                    continue
                }
                if case .documentUnavailable(.deleted) = existingSnap.approvalStatus {
                    _ = try await revisionReviewStore.handleDocumentRecreated(
                        docID,
                        authority: authority,
                        format: docID.format
                    )
                } else {
                    _ = try await revisionReviewStore.observeRevision(
                        documentID: docID,
                        current: authority,
                        format: docID.format
                    )
                }
                didMutate = true
            }
        } catch {
            CrashReporting.record(error, operation: "revision_review_store.reconcile")
            let message = "Could not update revision review state: \(error.localizedDescription)"
            revisionReviewStoreErrorMessage = message
            showBanner(message, kind: .warning)
        }

        return didMutate
    }

    private func resolveRevisionAuthority(
        for documentID: DocumentID,
        fallbackRecordDocumentID: DocumentID,
        snapshot: LibrarySnapshot,
        revisionReviewStore: RevisionReviewStore
    ) async -> DocumentRevisionAuthority? {
        if let reviewInboxStore,
           let state = await reviewInboxStore.documentState(for: documentID) {
            return DocumentRevisionAuthority(reviewState: state)
        }
        guard let revision = snapshot.documents[documentID]?.revision else {
            return nil
        }
        let nextGeneration = await fallbackNextRevisionGeneration(
            for: fallbackRecordDocumentID,
            newRevision: revision,
            in: revisionReviewStore
        )
        return DocumentRevisionAuthority(revision: revision, revisionGeneration: nextGeneration)
    }

    private func fallbackNextRevisionGeneration(
        for documentID: DocumentID,
        newRevision: String,
        in revisionReviewStore: RevisionReviewStore
    ) async -> UInt64 {
        var maxObserved: UInt64 = 0
        if let baseline = await revisionReviewStore.baseline(for: documentID) {
            maxObserved = max(maxObserved, baseline.authority.revisionGeneration)
        }
        let zeroProbe = await revisionReviewStore.currentApprovalStatus(
            for: documentID,
            current: DocumentRevisionAuthority(revision: newRevision, revisionGeneration: 0)
        )
        switch zeroProbe {
        case .staleAuthority(_, let lastObserved):
            maxObserved = max(maxObserved, lastObserved.revisionGeneration)
        case .approved(let record), .invalidatedByChange(let record, _):
            maxObserved = max(maxObserved, record.authority.revisionGeneration)
        case .notApproved, .documentUnavailable:
            break
        }
        return maxObserved == UInt64.max ? UInt64.max : maxObserved + 1
    }

    /// Applies batch deletions, temporary-deletion tombstones, exact-revision restorations,
    /// destination overwrite protection, acyclic rename chains, and disjoint rename cycles/swaps
    /// (`A <-> B`) to `PrivateNoteStore` or `SharedCommentStore` atomically without temporary
    /// staging paths or intermediate on-disk states.
    private func reconcileAnnotationStore(
        plan: AnnotationReconciliationPlan,
        operation: String,
        errorPrefix: String,
        apply: (AnnotationReconciliationPlan) async throws -> AnnotationReconciliationResult
    ) async -> Bool {
        do {
            let result = try await apply(plan)
            return result.didMutate
        } catch {
            CrashReporting.record(error, operation: operation)
            showBanner("\(errorPrefix): \(error.localizedDescription)", kind: .warning)
            return false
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
