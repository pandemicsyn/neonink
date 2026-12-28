import Foundation

/// Durable, actor-isolated review inbox and revision history store.
///
/// Stores review state and bounded last-read source snapshots outside user library folders
/// and independently of any rebuildable search index database.
public actor ReviewInboxStore {
    public nonisolated let storageDirectoryURL: URL
    public nonisolated let stateFileURL: URL
    public nonisolated let snapshotsDirectoryURL: URL
    public nonisolated let retentionPolicy: ReviewRetentionPolicy

    private let storage: ReviewStorageEngine
    var persistenceWork: ReviewPersistenceWork { storage.lastWork }

    /// The app drains committed changes to retained versions across libraries.
    /// Actor isolation makes the read and reset one operation.
    package func takeEvictedSnapshotIDs() -> Set<DocumentID> {
        storage.takeEvictedSnapshotIDs()
    }

    public static func defaultStorageDirectoryURL() -> URL {
        PersistenceStore().reviewStorageDirectoryURL
    }

    public init(
        storageDirectoryURL: URL? = nil,
        retentionPolicy: ReviewRetentionPolicy = .default
    ) throws {
        let dir = (storageDirectoryURL ?? Self.defaultStorageDirectoryURL()).standardizedFileURL
        let engine = try ReviewStorageEngine(directory: dir, policy: retentionPolicy)
        self.storageDirectoryURL = dir
        self.stateFileURL = engine.stateFileURL
        self.snapshotsDirectoryURL = engine.files.snapshots
        self.retentionPolicy = retentionPolicy
        self.storage = engine
    }

    // MARK: - Reconciliation & Library Lifecycle

    /// Snapshot turns are serialized per library. Keep the handoff in the same
    /// atomic write as the Inbox baseline until every participant has committed.
    public func pendingRename(for libraryID: UUID) -> ReviewReconcileSummary? {
        storage.libraries[libraryID]?.pendingRenames.first
    }

    /// Positions can finish later moves while a different store still needs the head.
    package func pendingRenames(for libraryID: UUID) -> [ReviewReconcileSummary] {
        storage.libraries[libraryID]?.pendingRenames ?? []
    }

    package func pendingMoveID(from source: DocumentID, to destination: DocumentID) -> UUID? {
        let library = storage.libraries[source.libraryID]
        return library?.pendingRenames.last(where: { summary in
            summary.renamedDocuments.contains { $0.from == source && $0.to == destination }
        })?.renameOperationID
    }

    public func finishRename(_ operationID: UUID, for libraryID: UUID) throws {
        try storage.prepare()
        guard pendingRename(for: libraryID)?.renameOperationID == operationID else { return }
        try storage.commit(ReviewChanges(dequeue: (libraryID, operationID)))
    }

    /// Import published changes in order before the complete recovery scan.
    /// Each committed prefix remains identifiable even after participants have
    /// acknowledged it and removed its rows from the pending queue.
    package func stageDeferredChanges(_ receipts: [ReviewReconcileSummary], in libraryID: UUID) throws {
        guard !receipts.isEmpty else { return }
        try storage.prepare()
        let committed = storage.libraries[libraryID]?.record
        var operations: Set<UUID> = []
        var start = 0
        for (index, receipt) in receipts.enumerated() {
            guard receipt.libraryID == libraryID, receipt.importedFromWorkspace == true,
                  let operation = receipt.renameOperationID, operations.insert(operation).inserted else {
                throw ReviewStoreError.requiresFullReconciliation
            }
            if operation == committed?.lastWorkspaceMove || operation == committed?.lastPublishedMove { start = index + 1 }
        }
        for receipt in receipts.dropFirst(start) {
            try storage.commit(deferredChanges(for: receipt))
        }
    }

    private func deferredChanges(for receipt: ReviewReconcileSummary) throws -> ReviewChanges {
        let libraryID = receipt.libraryID
        let moves = receipt.renamedDocuments
        let sources = Set(moves.map(\.from)), targets = Set(moves.map(\.to))
        var added = Set(receipt.addedDocuments), changed = Set(receipt.changedDocuments)
        let deleted = Set(receipt.deletedDocuments)
        let incoming = targets.union(added).union(changed)
        guard let date = receipt.renameStagedAt,
              sources.count == moves.count, targets.count == moves.count,
              receipt.publishedPositionPaths?.allSatisfy({ $0.key.libraryID == libraryID && $0.value.libraryID == libraryID }) != false,
              added.count == receipt.addedDocuments.count, changed.count == receipt.changedDocuments.count, deleted.count == receipt.deletedDocuments.count,
              moves.allSatisfy({ $0.from != $0.to && $0.from.libraryID == libraryID }),
              incoming.allSatisfy({ $0.libraryID == libraryID }), deleted.allSatisfy({ $0.libraryID == libraryID }),
              deleted.isDisjoint(with: incoming), deleted.isDisjoint(with: sources),
              added.isDisjoint(with: targets), added.isDisjoint(with: changed),
              changed.isDisjoint(with: sources.subtracting(targets)),
              receipt.stagedAuthorities?.values.allSatisfy(\.isValidRevision) != false,
              added.union(changed).allSatisfy({ receipt.stagedAuthorities?[$0.relativePath] != nil })
        else { throw ReviewStoreError.requiresFullReconciliation }

        var library = storage.libraries[libraryID]?.record ?? PersistedLibraryRecord(libraryID: libraryID)
        library.lastWorkspaceMove = receipt.renameOperationID
        library.needsAuthorityRecovery = true
        var updates = ReviewChanges(library: library)
        let byTarget = Dictionary(uniqueKeysWithValues: moves.map { ($0.to, $0) })
        var restored: [DocumentID] = []
        // Read all sources from the original projection, including in swaps.
        // A new file at a vacated source must never inherit the moved record.
        for id in incoming.sorted(by: { $0.relativePath < $1.relativePath }) {
            let move = byTarget[id]
            let observed = receipt.stagedAuthorities?[id.relativePath]
            var original = storage.document(move?.from ?? id)
            if let move {
                if original?.presence == .present || original?.presence == .disconnected {
                    updates.removed.insert(move.from)
                } else {
                    original = nil
                }
            } else if sources.contains(id) {
                original = nil
            }

            var record: PersistedDocumentRecord
            let oldRevision = original?.currentRevision
            if var existing = original, existing.presence != .deleted {
                // A previously excluded file returning to scope can appear as an
                // addition to the monitor. Its original review still belongs to it.
                added.remove(id)
                if let observed, existing.observeRevision(observed.revision, at: date) {
                    changed.insert(id)
                }
                existing.lastSeenAt = date
                record = existing
            } else if let observed {
                // A fresh Inbox has no rows to move. Seed just the observed paths
                // without declaring the library baselined or inventing any requests.
                let document = deferredDocument(id, revision: observed.revision)
                if let original {
                    record = recreated(original, with: document, at: date)
                    added.insert(id)
                    changed.remove(id)
                } else {
                    let origin: ReviewDocumentOrigin = added.contains(id) && library.isBaselined ? .addedAfterBaseline : .baseline
                    record = PersistedDocumentRecord(document, origin: origin, at: date)
                    if changed.contains(id) {
                        record.previousRevision = receipt.stagedPreviousRevisions?[id.relativePath]
                        record.revisionGeneration = 1
                        record.lastChangedAt = date
                    }
                }
            } else {
                // An untracked placeholder can overwrite a tracked destination.
                // With no known revision, keep only its downstream move receipt.
                updates.removed.insert(id)
                continue
            }
            record.presence = library.connectionState.isConnected ? .present : .disconnected
            record.excludedAt = nil
            if let move {
                record.id = id
                record.format = id.format
                record.title = (id.fileName as NSString).deletingPathExtension
                record.renamedFrom = move.from
                record.lastRenamedAt = date
                if record.hasSubmission {
                    updates.history.append(.init(
                        libraryID: libraryID, documentID: id, documentFormat: record.format, timestamp: date,
                        kind: .documentRenamed(from: move.from, to: id, matchedByFilesystemIdentity: move.matchedByFilesystemIdentity,
                                               contentChanged: changed.contains(id))
                    ))
                }
            }
            if original?.presence == .excluded {
                restored.append(id)
                if record.hasSubmission {
                    updates.history.append(.init(
                        libraryID: libraryID, documentID: id, documentFormat: record.format, timestamp: date,
                        kind: .documentRestoredFromExcluded(revision: record.currentRevision, contentChanged: oldRevision != record.currentRevision)
                    ))
                }
            } else if record.hasSubmission, let oldRevision, oldRevision != record.currentRevision {
                updates.history.append(.init(
                    libraryID: libraryID, documentID: id, documentFormat: record.format, timestamp: date,
                    kind: .documentChanged(fromRevision: oldRevision, toRevision: record.currentRevision)
                ))
            }
            updates.documents[id] = record
        }
        updates.removed.subtract(updates.documents.keys)

        for id in receipt.deletedDocuments {
            var record = storage.document(id)
            if let prior = receipt.stagedAuthorities?[id.relativePath] {
                if record == nil {
                    record = PersistedDocumentRecord(deferredDocument(id, revision: prior.revision), origin: .baseline, at: date)
                } else if record?.presence != .deleted {
                    _ = record?.observeRevision(prior.revision, at: date)
                }
            }
            if let record { delete(record, at: date, updates: &updates) }
        }

        let renamed = moves.map { move in
            ReviewRenamedDocument(from: move.from, to: move.to, matchedByFilesystemIdentity: move.matchedByFilesystemIdentity,
                                  contentChanged: changed.contains(move.to))
        }
        var queued = ReviewReconcileSummary(
            libraryID: libraryID, wasInitialBaseline: false, reconnectedFromDisconnected: false, baselinedDocuments: [],
            addedDocuments: added.sorted { $0.relativePath < $1.relativePath }, changedDocuments: changed.sorted { $0.relativePath < $1.relativePath },
            renamedDocuments: renamed, deletedDocuments: receipt.deletedDocuments, excludedDocuments: [], restoredDocuments: restored,
            unchangedCount: 0, reconciledAt: receipt.reconciledAt
        )
        queued.importedFromWorkspace = true
        queued.publishedPositionPaths = receipt.publishedPositionPaths
        queued.renameOperationID = receipt.renameOperationID
        queued.renameStagedAt = date
        var authorities: [String: DocumentRevisionAuthority] = [:]
        var former: [String: String] = [:]
        for (id, record) in updates.documents {
            authorities[id.relativePath] = .init(revision: record.currentRevision, revisionGeneration: record.revisionGeneration)
            former[id.relativePath] = receipt.stagedPreviousRevisions?[id.relativePath] ?? record.previousRevision
        }
        queued.stagedAuthorities = authorities
        queued.stagedPreviousRevisions = former
        updates.enqueue = queued
        return updates
    }

    /// The complete scan fills in size, dates and filesystem identity.
    private func deferredDocument(_ id: DocumentID, revision: String) -> ReviewSnapshotDocument {
        ReviewSnapshotDocument(id: id, title: (id.fileName as NSString).deletingPathExtension, contentRevision: revision)
    }

    /// Even identical bytes start a new generation with no submission or read history.
    private func recreated(
        _ prior: PersistedDocumentRecord, with document: ReviewSnapshotDocument, at date: Date
    ) -> PersistedDocumentRecord {
        var record = PersistedDocumentRecord(document, origin: prior.origin, at: date)
        record.baselineRevision = prior.baselineRevision
        record.firstSeenAt = prior.firstSeenAt
        record.revisionGeneration = prior.revisionGeneration &+ 1
        record.lastChangedAt = date
        return record
    }

    private func delete(_ document: PersistedDocumentRecord, at date: Date, updates: inout ReviewChanges) {
        var record = document
        record.presence = .deleted
        record.deletedAt = document.deletedAt ?? date
        record.excludedAt = nil
        record.submission = nil
        if record.retainedSource != nil {
            record.retainedSource = nil
            record.retainedSourceUnavailableReason = .documentUnavailable(.deleted)
        }
        updates.documents[record.id] = record
        if document.hasSubmission {
            updates.history.append(.init(
                libraryID: record.id.libraryID, documentID: record.id, documentFormat: record.format,
                timestamp: date, kind: .documentDeleted(lastRevision: record.currentRevision)
            ))
        }
    }

    package func needsAuthorityRecovery(for libraryID: UUID) -> Bool {
        guard let record = storage.libraries[libraryID]?.record else { return true }
        return !record.isBaselined || record.needsAuthorityRecovery == true
    }

    /// Apply an independently verified batch of replacements at surviving paths.
    /// Omitted paths are untouched. Discovery, moves, exclusions and availability
    /// changes need a complete scan, as does an unfinished move handoff.
    @discardableResult
    public func reconcileChanges(_ snapshot: ReviewLibrarySnapshot) throws -> ReviewReconcileSummary {
        try validateSnapshot(snapshot)
        try storage.prepare()
        guard let library = storage.libraries[snapshot.libraryID],
              library.record.isBaselined, library.record.needsAuthorityRecovery != true,
              library.record.connectionState.isConnected, library.pendingRenames.isEmpty,
              snapshot.renames.isEmpty, snapshot.pendingDocumentIDs.isEmpty, snapshot.unlistedFolders.isEmpty, snapshot.downloadedDocumentIDs.isEmpty,
              snapshot.excludedDocumentIDs.isEmpty, snapshot.activeExclusions?.isEmpty != false else {
            throw ReviewStoreError.requiresFullReconciliation
        }
        return try updateExisting(snapshot, in: library, partial: true)
    }

    private func updateExisting(_ snapshot: ReviewLibrarySnapshot, in library: ReviewLibrary, partial: Bool) throws -> ReviewReconcileSummary {
        var updates = ReviewChanges()
        var changed: [DocumentID] = []
        var identities: Set<FilesystemIdentity> = []
        for incoming in snapshot.documents {
            storage.work.documentsVisited += 1
            guard let original = library.documents[incoming.id.relativePath], original.presence == .present,
                  incoming.format == original.format else { throw ReviewStoreError.requiresFullReconciliation }
            // On either side of a patch, each identity must belong to only one
            // path. A move or a hard link needs full reconciliation and receipts.
            if partial {
                if let old = original.filesystemIdentity, old != incoming.filesystemIdentity,
                   !identities.insert(old).inserted { throw ReviewStoreError.requiresFullReconciliation }
                if let new = incoming.filesystemIdentity, !identities.insert(new).inserted {
                    throw ReviewStoreError.requiresFullReconciliation
                }
            }
            guard !original.matchesObservation(incoming) else { continue }
            var record = original
            if record.observe(incoming, at: snapshot.capturedAt) {
                changed.append(incoming.id)
                if record.hasSubmission {
                    updates.history.append(ReviewHistoryEvent(
                        libraryID: snapshot.libraryID, documentID: incoming.id, documentFormat: incoming.format,
                        timestamp: snapshot.capturedAt,
                        kind: .documentChanged(fromRevision: original.currentRevision, toRevision: incoming.contentRevision)
                    ))
                }
            }
            updates.documents[incoming.id] = record
        }
        if !updates.documents.isEmpty {
            // A full scan records simultaneous changes in path order.
            updates.history.sort { ($0.documentID?.relativePath ?? "") < ($1.documentID?.relativePath ?? "") }
            updates.library = library.record
            updates.library?.lastReconciledAt = snapshot.capturedAt
        }
        try storage.commit(updates, expiringAt: snapshot.capturedAt)
        rememberSeen(snapshot)
        return ReviewReconcileSummary(
            libraryID: snapshot.libraryID, wasInitialBaseline: false, reconnectedFromDisconnected: false,
            baselinedDocuments: [], addedDocuments: [], changedDocuments: changed.sorted { $0.relativePath < $1.relativePath },
            renamedDocuments: [], deletedDocuments: [], excludedDocuments: [], restoredDocuments: [],
            unchangedCount: snapshot.documents.count - changed.count, reconciledAt: snapshot.capturedAt
        )
    }

    /// Scan timestamps alone are session information, never a reason to write a row.
    private func rememberSeen(_ snapshot: ReviewLibrarySnapshot) {
        guard let library = storage.libraries[snapshot.libraryID] else { return }
        library.record.lastReconciledAt = snapshot.capturedAt
        for incoming in snapshot.documents { library.saw(incoming.id.relativePath, at: snapshot.capturedAt) }
    }

    /// Reconciles a complete, successful library scan snapshot against durable review state.
    ///
    /// - The first successful full snapshot for a library establishes a silent baseline.
    /// - Subsequent snapshots track document hashes, renames (via explicit `renames` or optional
    ///   `FilesystemIdentity`), deletions, exclusions, restorations, reading history, and bounded
    ///   last-read diff snapshots without creating or reopening Inbox items.
    /// - Inbox membership is exclusively driven by agent submissions via `applyReviewRequest(...)`.
    /// - Reconciling a previously disconnected library automatically reconnects it without flooding
    ///   the inbox for unchanged documents.
    @discardableResult
    public func reconcile(_ snapshot: ReviewLibrarySnapshot, stageRenames: Bool = false) throws -> ReviewReconcileSummary {
        try reconcile(snapshot, stageRenames: stageRenames, initialChanges: nil, previous: nil)
    }

    /// A surviving monitor checkpoint can supply the rest of the move batch
    /// when the Inbox has no baseline of its own. Later scans use Inbox records.
    /// Initial generations count only changes known to this Inbox. A participant
    /// with older revision history must account for its last observed generation.
    @discardableResult
    package func reconcile(
        _ snapshot: ReviewLibrarySnapshot, stageRenames: Bool,
        initialChanges: LibraryReconciliation?, previous: LibraryBaseline?, operation: UUID? = nil,
        surviving: [DocumentID: RevisionReviewStore.ReconciliationMetadata]? = nil
    ) throws -> ReviewReconcileSummary {
        try validateSnapshot(snapshot)

        try storage.prepare()
        let current = storage.libraries[snapshot.libraryID]
        // A complete, unchanged scan needs neither rename maps nor full path sorts.
        if operation == nil, let current, current.record.isBaselined, current.record.needsAuthorityRecovery != true, surviving == nil,
           current.record.connectionState.isConnected, current.pendingRenames.isEmpty,
           current.present == snapshot.documents.count, snapshot.renames.isEmpty, snapshot.pendingDocumentIDs.isEmpty,
           snapshot.documents.allSatisfy({ incoming in
               guard let record = current.documents[incoming.id.relativePath] else { return false }
               return record.presence == .present && record.format == incoming.format && record.filesystemIdentity == incoming.filesystemIdentity
           }) {
            return try updateExisting(snapshot, in: current, partial: false)
        }
        // Release all borrowed document dictionaries before publishing the patch.
        var (updates, summary) = makeFullChanges(
            snapshot, current: current, stageRenames: stageRenames, initialChanges: initialChanges, previous: previous
        )
        if stageRenames, let operation {
            // A never-downloaded placeholder may have no Inbox row. A replayed
            // publication may already be at the destination. Acknowledge either
            // one in order, releasing its held scrolls without moving rows twice.
            if summary.renameOperationID == nil {
                stage(&summary, pending: [], updates: &updates)
            }
            let published = initialChanges?.renamed ?? snapshot.renames
            if published.count != summary.renamedDocuments.count ||
                summary.renamedDocuments.contains(where: { published[$0.from] != $0.to }) {
                summary.publishedPositionPaths = published
                updates.enqueue?.publishedPositionPaths = published
            }
            summary.renameOperationID = operation
            updates.enqueue?.renameOperationID = operation
            if updates.library == nil { updates.library = current?.record }
            updates.library?.lastPublishedMove = operation
        }
        if let surviving, current?.pendingRenames.isEmpty != false {
            alignAuthorities(surviving, current: current, updates: &updates, summary: &summary)
            if updates.library == nil, !updates.documents.isEmpty || current?.record.needsAuthorityRecovery == true {
                updates.library = current?.record
            }
            updates.library?.needsAuthorityRecovery = nil
        } else if stageRenames, summary.wasInitialBaseline {
            updates.library?.needsAuthorityRecovery = true
        }
        try storage.commit(updates, expiringAt: snapshot.capturedAt)
        rememberSeen(snapshot)
        return summary
    }

    /// The private review store may have observed edits while the Inbox was
    /// unavailable, or survived the loss of the Inbox entirely. Advance the row
    /// and its queued receipt together. A later edit must start above that floor.
    private func alignAuthorities(
        _ surviving: [DocumentID: RevisionReviewStore.ReconciliationMetadata], current: ReviewLibrary?,
        updates: inout ReviewChanges, summary: inout ReviewReconcileSummary
    ) {
        guard !surviving.isEmpty else { return }
        var destinations: [DocumentID: DocumentID] = [:]
        for move in summary.renamedDocuments { destinations[move.from] = move.to }
        let targets = Set(destinations.values)
        for (source, metadata) in surviving where source.libraryID == summary.libraryID {
            // A move onto another tracked path displaces its former occupant.
            guard let prior = metadata.latestAuthority, destinations[source] != nil || !targets.contains(source) else { continue }
            let id = destinations[source] ?? source
            guard !updates.removed.contains(id),
                  var record = updates.documents[id] ?? current?.documents[id.relativePath],
                  record.presence != .deleted else { continue }
            let advance = metadata.isDeleted || prior.revision != record.currentRevision
            let floor = prior.revisionGeneration
            let generation = advance && floor < .max ? floor + 1 : floor
            guard generation > record.revisionGeneration else { continue }
            // Renumber only receipts for this exact revision and generation.
            // A revert or a new lifecycle must not inherit older receipts.
            if !advance {
                if record.isCurrentRevisionRead { record.lastReadGeneration = generation }
                if record.isCurrentRevisionReviewed { record.lastReviewedGeneration = generation }
                if record.isCurrentRevisionSubmitted { record.submission?.generation = generation }
            }
            record.revisionGeneration = generation
            updates.documents[id] = record
            if summary.stagedAuthorities?[id.relativePath] != nil {
                let authority = DocumentRevisionAuthority(revision: record.currentRevision, revisionGeneration: generation)
                summary.stagedAuthorities?[id.relativePath] = authority
                updates.enqueue?.stagedAuthorities?[id.relativePath] = authority
            }
        }
    }

    private func makeFullChanges(
        _ snapshot: ReviewLibrarySnapshot, current: ReviewLibrary?, stageRenames: Bool,
        initialChanges: LibraryReconciliation?, previous: LibraryBaseline?
    ) -> (ReviewChanges, ReviewReconcileSummary) {
        var updates = ReviewChanges()
        var library = current?.record ?? PersistedLibraryRecord(libraryID: snapshot.libraryID)
        storage.work.documentsVisited += snapshot.documents.count
        let reconnectedFromDisconnected = !library.connectionState.isConnected
        let timestamp = snapshot.capturedAt

        if reconnectedFromDisconnected {
            library.connectionState = .connected
            updates.history.append(ReviewHistoryEvent(
                libraryID: snapshot.libraryID,
                documentID: nil,
                documentFormat: nil,
                timestamp: timestamp,
                kind: .libraryReconnected
            ))
        }

        // First successful full scan: establish silent baseline.
        if !library.isBaselined {
            var baselinedDocs: [DocumentID] = []
            updates.documents.reserveCapacity(snapshot.documents.count)

            for doc in snapshot.documents.sorted(by: { $0.id.relativePath < $1.id.relativePath }) {
                updates.documents[doc.id] = PersistedDocumentRecord(doc, origin: .baseline, at: timestamp)
                baselinedDocs.append(doc.id)
            }

            library.isBaselined = true
            library.connectionState = .connected
            library.baselineEstablishedAt = timestamp
            library.lastReconciledAt = timestamp
            updates.library = library

            updates.history.append(ReviewHistoryEvent(
                libraryID: snapshot.libraryID,
                documentID: nil,
                documentFormat: nil,
                timestamp: timestamp,
                kind: .libraryBaselined(documentCount: baselinedDocs.count)
            ))

            let staged = current?.documents ?? [:]
            let delta = !staged.isEmpty || (stageRenames && !snapshot.renames.isEmpty)
                ? baselineDelta(snapshot, staged: staged, changes: initialChanges, previous: previous, updates: &updates)
                : BaselineDelta()
            var summary = ReviewReconcileSummary(
                libraryID: snapshot.libraryID,
                wasInitialBaseline: true,
                reconnectedFromDisconnected: reconnectedFromDisconnected,
                baselinedDocuments: baselinedDocs,
                addedDocuments: delta.added,
                changedDocuments: delta.modified,
                renamedDocuments: delta.moves,
                deletedDocuments: delta.presence.deleted,
                excludedDocuments: delta.presence.excluded,
                restoredDocuments: delta.presence.restored,
                unchangedCount: 0,
                reconciledAt: timestamp
            )
            if stageRenames, !delta.moves.isEmpty || delta.hasChanges {
                stage(&summary, pending: current?.pendingRenames ?? [], updates: &updates, priorAuthorities: delta.priorAuthorities)
            }
            return (updates, summary)
        }

        // Subsequent full snapshot reconciliation.
        var previousDocs = current?.documents ?? [:]
        var renamedDocuments: [ReviewRenamedDocument] = []
        // A stable, single-link placeholder can move without ever yielding a revision.
        for (source, destination) in snapshot.renames where snapshot.pendingDocumentIDs.contains(destination) {
            guard var record = previousDocs[source.relativePath],
                  record.presence == .present || record.presence == .disconnected,
                  previousDocs[destination.relativePath].map({ $0.presence == .deleted || $0.presence == .excluded }) ?? true else { continue }
            updates.removed.insert(source)
            previousDocs[source.relativePath] = nil
            record.id = destination
            record.title = (destination.fileName as NSString).deletingPathExtension
            record.renamedFrom = source
            record.lastRenamedAt = timestamp
            previousDocs[destination.relativePath] = record
            updates.documents[destination] = record
            renamedDocuments.append(ReviewRenamedDocument(
                from: source, to: destination, matchedByFilesystemIdentity: true, contentChanged: false
            ))
            if record.hasSubmission {
                updates.history.append(ReviewHistoryEvent(
                    libraryID: snapshot.libraryID, documentID: destination, documentFormat: record.format, timestamp: timestamp,
                    kind: .documentRenamed(from: source, to: destination, matchedByFilesystemIdentity: true, contentChanged: false)
                ))
            }
        }
        var incomingByPath: [String: ReviewSnapshotDocument] = [:]
        incomingByPath.reserveCapacity(snapshot.documents.count)
        for doc in snapshot.documents {
            incomingByPath[doc.id.relativePath] = doc
        }

        // Phase 1: Resolve explicit renames, then offline renames by unique FilesystemIdentity.
        let renameResolution = resolveRenames(
            previousDocs: previousDocs,
            incomingByPath: incomingByPath,
            explicitRenames: snapshot.renames,
            excludedDocumentIDs: snapshot.excludedDocumentIDs.union(snapshot.pendingDocumentIDs)
        )
        let resolvedRenamesByTarget = renameResolution.byTargetPath
        let consumedSourcePaths = renameResolution.consumedSourcePaths

        for path in consumedSourcePaths where incomingByPath[path] == nil {
            if let id = previousDocs[path]?.id { updates.removed.insert(id) }
        }

        var addedDocuments: [DocumentID] = []
        var changedDocuments: [DocumentID] = []
        var presence = PresenceChanges()
        var unchangedCount = 0

        // Phase 2: Reconcile all incoming present documents.
        let sortedIncoming = snapshot.documents.sorted { $0.id.relativePath < $1.id.relativePath }
        for incoming in sortedIncoming {
            let newPath = incoming.id.relativePath

            let rename = resolvedRenamesByTarget[newPath]
            let sourcePath = rename?.fromPath ?? newPath
            guard rename != nil || !consumedSourcePaths.contains(newPath),
                  var record = previousDocs[sourcePath] else {
                // A new file at a path vacated by a rename also starts with a clean record.
                let downloaded = snapshot.downloadedDocumentIDs.contains(incoming.id)
                updates.documents[incoming.id] = PersistedDocumentRecord(
                    incoming, origin: downloaded ? .baseline : .addedAfterBaseline, at: timestamp
                )
                if !downloaded { addedDocuments.append(incoming.id) }
                continue
            }

            let oldID = record.id
            let oldPresence = record.presence
            let oldRevision = record.currentRevision
            if oldPresence == .deleted {
                addedDocuments.append(incoming.id)
                updates.documents[incoming.id] = recreated(record, with: incoming, at: timestamp)
                continue
            }

            let contentChanged = record.observe(incoming, at: timestamp)
            if contentChanged { changedDocuments.append(incoming.id) }

            if let rename {
                record.renamedFrom = oldID
                record.lastRenamedAt = timestamp
                renamedDocuments.append(ReviewRenamedDocument(
                    from: oldID, to: incoming.id, matchedByFilesystemIdentity: rename.matchedByIdentity, contentChanged: contentChanged
                ))
                if record.hasSubmission {
                    updates.history.append(ReviewHistoryEvent(
                        libraryID: snapshot.libraryID, documentID: incoming.id, documentFormat: incoming.format, timestamp: timestamp,
                        kind: .documentRenamed(
                            from: oldID, to: incoming.id, matchedByFilesystemIdentity: rename.matchedByIdentity, contentChanged: contentChanged
                        )
                    ))
                }
            }

            if oldPresence == .excluded {
                presence.restored.append(incoming.id)
                if record.hasSubmission {
                    updates.history.append(ReviewHistoryEvent(
                        libraryID: snapshot.libraryID, documentID: incoming.id, documentFormat: incoming.format, timestamp: timestamp,
                        kind: .documentRestoredFromExcluded(revision: incoming.contentRevision, contentChanged: contentChanged)
                    ))
                }
            } else if contentChanged {
                if record.hasSubmission {
                    updates.history.append(ReviewHistoryEvent(
                        libraryID: snapshot.libraryID, documentID: incoming.id, documentFormat: incoming.format, timestamp: timestamp,
                        kind: .documentChanged(fromRevision: oldRevision, toRevision: incoming.contentRevision)
                    ))
                }
            } else if rename == nil {
                unchangedCount += 1
            }
            var previous = previousDocs[newPath]
            previous?.lastSeenAt = timestamp
            if previous?.matchesStorage(record) != true { updates.documents[incoming.id] = record }
        }

        // Phase 3: Classify previously tracked documents missing from this snapshot.
        let sortedOldPaths = previousDocs.keys.sorted()
        for oldPath in sortedOldPaths {
            guard incomingByPath[oldPath] == nil, !consumedSourcePaths.contains(oldPath) else {
                continue
            }
            reconcileMissing(previousDocs[oldPath]!, in: snapshot, presence: &presence, updates: &updates)
        }

        var summary = ReviewReconcileSummary(
            libraryID: snapshot.libraryID,
            wasInitialBaseline: false,
            reconnectedFromDisconnected: reconnectedFromDisconnected,
            baselinedDocuments: [],
            addedDocuments: addedDocuments,
            changedDocuments: changedDocuments,
            renamedDocuments: renamedDocuments,
            deletedDocuments: presence.deleted,
            excludedDocuments: presence.excluded,
            restoredDocuments: presence.restored,
            unchangedCount: unchangedCount,
            reconciledAt: timestamp
        )
        // A failed participant must not stop the Inbox tracking later scans.
        // Keep subsequent deltas in order until their predecessor can finish.
        let hasDelta = !addedDocuments.isEmpty || !presence.deleted.isEmpty || !changedDocuments.isEmpty
        let pending = current?.pendingRenames ?? []
        if stageRenames, !renamedDocuments.isEmpty || (!pending.isEmpty && hasDelta) {
            stage(&summary, pending: pending, updates: &updates)
        }

        if !updates.isEmpty || reconnectedFromDisconnected {
            library.lastReconciledAt = timestamp
            updates.library = library
        }
        return (updates, summary)
    }

    private struct PresenceChanges {
        var deleted: [DocumentID] = []
        var excluded: [DocumentID] = []
        var restored: [DocumentID] = []
    }

    /// Imported rows can predate the first complete scan. Apply the same
    /// availability and exclusion rules on that scan as on every later one.
    private func reconcileMissing(
        _ original: PersistedDocumentRecord, in snapshot: ReviewLibrarySnapshot,
        presence: inout PresenceChanges, updates: inout ReviewChanges
    ) {
        guard original.presence != .deleted,
              original.presence != .excluded || snapshot.pendingDocumentIDs.contains(original.id) else { return }
        var record = original
        let isExcluded = snapshot.excludedDocumentIDs.contains(record.id)
            || (snapshot.activeExclusions.map { LibraryFileSystem.isPathExcluded(relativePath: record.id.relativePath, exclusions: $0) } ?? false)
        if !isExcluded, snapshot.hasUnverifiedAbsence(record.id) {
            if record.presence == .disconnected || record.presence == .excluded {
                record.presence = .present
                record.excludedAt = nil
                presence.restored.append(record.id)
            }
            record.filesystemIdentity = nil
            if record != original { updates.documents[record.id] = record }
            return
        }
        guard record.presence == .present || record.presence == .disconnected else { return }
        if isExcluded {
            record.presence = .excluded
            record.excludedAt = snapshot.capturedAt
            updates.documents[record.id] = record
            presence.excluded.append(record.id)
            if record.hasSubmission {
                updates.history.append(ReviewHistoryEvent(
                    libraryID: snapshot.libraryID, documentID: record.id, documentFormat: record.format,
                    timestamp: snapshot.capturedAt, kind: .documentExcluded(lastRevision: record.currentRevision)
                ))
            }
        } else {
            delete(record, at: snapshot.capturedAt, updates: &updates)
            presence.deleted.append(record.id)
        }
    }

    private struct BaselineDelta {
        var moves: [ReviewRenamedDocument] = []
        var modified: [DocumentID] = []
        var added: [DocumentID] = []
        var presence = PresenceChanges()
        var priorAuthorities: [String: DocumentRevisionAuthority] = [:]

        var hasChanges: Bool { !added.isEmpty || !modified.isEmpty || !presence.deleted.isEmpty }
    }

    /// Every participant must see the same changes on the first pass and on
    /// replay. Imported observations take precedence over an older checkpoint.
    private func baselineDelta(
        _ snapshot: ReviewLibrarySnapshot, staged: [String: PersistedDocumentRecord],
        changes: LibraryReconciliation?, previous: LibraryBaseline?, updates: inout ReviewChanges
    ) -> BaselineDelta {
        let rules = LibraryFileSystem.ExclusionRules(snapshot.activeExclusions ?? [])
        func eligible(_ id: DocumentID) -> Bool {
            id.libraryID == snapshot.libraryID && !snapshot.excludedDocumentIDs.contains(id) && !rules.excludes(id.relativePath)
        }
        func previousRevision(_ id: DocumentID) -> String? {
            previous?.lastRevision(of: id)
        }

        var byTarget: [DocumentID: DocumentID] = [:]
        var ambiguous: Set<DocumentID> = []
        for (source, target) in snapshot.renames where source != target {
            guard eligible(source), eligible(target),
                  updates.documents[target] != nil || snapshot.pendingDocumentIDs.contains(target) else { continue }
            if byTarget.updateValue(source, forKey: target) != nil { ambiguous.insert(target) }
        }
        for target in ambiguous { byTarget[target] = nil }
        let sources = Set(byTarget.values)
        var delta = BaselineDelta()
        if !staged.isEmpty {
            reconcileImportedRows(staged, in: snapshot, byTarget: byTarget, sources: sources, delta: &delta, updates: &updates)
        }

        // A staged first scan supersedes the monitor delta downstream. Include
        // every eligible checkpoint change not already covered by an import.
        if !byTarget.isEmpty || delta.hasChanges, let changes, changes.libraryID == snapshot.libraryID {
            for id in changes.added where eligible(id) && updates.documents[id] != nil && byTarget[id] == nil {
                if staged[id.relativePath] == nil || sources.contains(id) { delta.added.append(id) }
            }
            for id in changes.modified where eligible(id) && updates.documents[id] != nil {
                let source = byTarget[id] ?? id
                guard staged[source.relativePath] == nil else { continue }
                delta.modified.append(id)
                updates.documents[id]?.previousRevision = previousRevision(source)
                updates.documents[id]?.revisionGeneration = 1
            }
            for id in changes.removed where eligible(id) && staged[id.relativePath] == nil && updates.documents[id] == nil
                && !snapshot.hasUnverifiedAbsence(id) && snapshot.renames[id] == nil {
                delta.presence.deleted.append(id)
                if let revision = previousRevision(id) {
                    delta.priorAuthorities[id.relativePath] = DocumentRevisionAuthority(revision: revision, revisionGeneration: 0)
                }
            }
        }
        if !staged.isEmpty {
            delta.added.sort { $0.relativePath < $1.relativePath }
            delta.modified.sort { $0.relativePath < $1.relativePath }
            delta.presence.deleted.sort { $0.relativePath < $1.relativePath }
        }
        let modified = Set(delta.modified)
        delta.moves = byTarget.map { target, source in
            ReviewRenamedDocument(from: source, to: target, matchedByFilesystemIdentity: false, contentChanged: modified.contains(target))
        }.sorted { $0.to.relativePath < $1.to.relativePath }
        for (target, source) in byTarget where snapshot.pendingDocumentIDs.contains(target) {
            if let revision = previousRevision(source) {
                delta.priorAuthorities[target.relativePath] = DocumentRevisionAuthority(revision: revision, revisionGeneration: 0)
            }
        }
        return delta
    }

    private func reconcileImportedRows(
        _ staged: [String: PersistedDocumentRecord], in snapshot: ReviewLibrarySnapshot,
        byTarget: [DocumentID: DocumentID], sources: Set<DocumentID>, delta: inout BaselineDelta, updates: inout ReviewChanges
    ) {
        // Read all move sources from the original rows so a swap or a new
        // note at a vacated path cannot inherit the wrong generation.
        for incoming in snapshot.documents {
            let id = incoming.id
            let source = byTarget[id] ?? id
            guard source != id || !sources.contains(id), var record = staged[source.relativePath] else { continue }
            if record.presence == .deleted {
                guard source == id else { continue }
                updates.documents[id] = recreated(record, with: incoming, at: snapshot.capturedAt)
                delta.added.append(id)
                continue
            }
            if record.observe(incoming, at: snapshot.capturedAt) { delta.modified.append(id) }
            if source != id {
                record.renamedFrom = source
                record.lastRenamedAt = snapshot.capturedAt
            }
            updates.documents[id] = record
        }
        for (target, source) in byTarget where snapshot.pendingDocumentIDs.contains(target) {
            guard var record = staged[source.relativePath], record.presence != .deleted else { continue }
            record.id = target
            record.format = target.format
            record.title = (target.fileName as NSString).deletingPathExtension
            record.presence = .present
            record.filesystemIdentity = nil
            record.renamedFrom = source
            record.lastRenamedAt = snapshot.capturedAt
            updates.documents[target] = record
        }
        for path in staged.keys.sorted() {
            guard let record = staged[path], updates.documents[record.id] == nil else { continue }
            if sources.contains(record.id) || byTarget[record.id] != nil {
                updates.removed.insert(record.id)
            } else {
                reconcileMissing(record, in: snapshot, presence: &delta.presence, updates: &updates)
            }
        }
    }

    private func stage(
        _ summary: inout ReviewReconcileSummary, pending: [ReviewReconcileSummary], updates: inout ReviewChanges,
        priorAuthorities: [String: DocumentRevisionAuthority] = [:]
    ) {
        summary.renameOperationID = UUID()
        summary.renameStagedAt = Date()
        // A later scan may reuse any of these paths while a participant is
        // blocked. Replay needs this scan's revisions, including deletions.
        var authorities = priorAuthorities
        var former: [String: String] = [:]
        for id in summary.addedDocuments + summary.deletedDocuments + summary.changedDocuments + summary.renamedDocuments.map(\.to) {
            guard let record = updates.documents[id] ?? storage.document(id) else { continue }
            authorities[id.relativePath] = DocumentRevisionAuthority(revision: record.currentRevision,
                                                                     revisionGeneration: record.revisionGeneration)
            former[id.relativePath] = record.previousRevision
        }
        summary.stagedAuthorities = authorities
        summary.stagedPreviousRevisions = former
        var queued = summary
        queued.baselinedDocuments = []
        // Coalesce edits behind the blocked head. Moves and lifecycle changes
        // remain ordered because an intervening path reuse changes their meaning.
        if let previous = pending.last, let priorID = previous.renameOperationID, priorID != pending.first?.renameOperationID,
           previous.importedFromWorkspace != true, previous.publishedPositionPaths == nil, previous.renamedDocuments.isEmpty,
           previous.addedDocuments.isEmpty, previous.deletedDocuments.isEmpty,
           summary.renamedDocuments.isEmpty, summary.addedDocuments.isEmpty, summary.deletedDocuments.isEmpty {
            queued.changedDocuments = Set(previous.changedDocuments).union(summary.changedDocuments).sorted { $0.relativePath < $1.relativePath }
            queued.stagedAuthorities = (previous.stagedAuthorities ?? [:]).merging(authorities) { _, latest in latest }
            queued.stagedPreviousRevisions = (previous.stagedPreviousRevisions ?? [:]).merging(former) { _, latest in latest }
            // A later edit to Y must not move X's cutoff past an approval of X.
            var dates: [String: Date] = [:]
            for id in previous.changedDocuments { dates[id.relativePath] = previous.stagedAt(for: id) }
            for id in summary.changedDocuments { dates[id.relativePath] = summary.renameStagedAt }
            queued.stagedChangeDates = dates
            updates.dequeue = (summary.libraryID, priorID)
        }
        updates.enqueue = queued
    }

    /// Marks a library as temporarily unavailable/disconnected without deleting tracked documents,
    /// read/review history, or retained last-read diff sources.
    public func markLibraryDisconnected(
        libraryID: UUID,
        reason: String? = nil,
        at date: Date = Date()
    ) throws {
        try storage.prepare()
        let existing = storage.libraries[libraryID]
        var library = existing?.record ?? PersistedLibraryRecord(libraryID: libraryID)
        if case .disconnected(let currentReason, _) = library.connectionState, currentReason == reason { return }
        library.connectionState = .disconnected(reason: reason, since: date)
        var updates = ReviewChanges(library: library)
        if let existing {
            for var record in existing.documents.values where record.presence == .present {
                record.presence = .disconnected
                updates.documents[record.id] = record
            }
        }
        updates.history.append(ReviewHistoryEvent(
            libraryID: libraryID, documentID: nil, documentFormat: nil, timestamp: date, kind: .libraryDisconnected(reason: reason)
        ))
        try storage.commit(updates)
    }

    /// Removes this library's review state without accessing user documents.
    public func removeLibrary(_ libraryID: UUID) throws {
        try storage.prepare()
        guard storage.libraries[libraryID] != nil else { return }
        try storage.removeLibraries([libraryID])
    }

    /// Keeps all records, including offline libraries, in the authoritative registry.
    @discardableResult
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws -> Set<UUID> {
        try storage.prepare()
        let ids = Set(storage.libraries.keys).subtracting(allowedLibraryIDs)
        try storage.removeLibraries(ids)
        return ids
    }

    // MARK: - Per-Revision Read & Review Actions (Revision-Guarded)

    private enum RevisionTarget {
        case present(PersistedDocumentRecord)
        case rejected(ReviewActionRejection)
    }

    private func revisionTarget(_ id: DocumentID, expectedRevision: String) -> RevisionTarget {
        storage.work.documentsVisited += 1
        guard let record = storage.document(id) else {
            return .rejected(.unknownDocument(id))
        }
        guard record.presence == .present else {
            return .rejected(.documentUnavailable(documentID: id, presence: record.presence))
        }
        guard record.currentRevision == expectedRevision else {
            return .rejected(.staleRevision(documentID: id, expectedRevision: expectedRevision, currentRevision: record.currentRevision))
        }
        return .present(record)
    }

    /// Marks `expectedRevision` as read for `documentID`. Does not mark the revision reviewed.
    ///
    /// When `sourceText` is provided, retains it as the bounded last-read source for future diffs
    /// according to `retentionPolicy`. Rejects stale revisions and unavailable documents.
    public func markRead(
        documentID: DocumentID,
        expectedRevision: String,
        sourceText: String? = nil,
        at date: Date = Date()
    ) throws -> ReviewActionResult {
        try storage.prepare()
        var updates = ReviewChanges()

        var record: PersistedDocumentRecord
        switch revisionTarget(documentID, expectedRevision: expectedRevision) {
        case .present(let current): record = current
        case .rejected(let reason): return .rejected(reason)
        }

        let wasAlreadyReadForCurrent = record.isCurrentRevisionRead
        let original = record

        record.lastReadRevision = expectedRevision
        record.lastReadGeneration = record.revisionGeneration
        record.lastReadAt = date

        if let sourceText {
            retain(sourceText, for: &record, in: &updates, at: date)
        } else if !wasAlreadyReadForCurrent {
            record.retainedSource = nil
            record.retainedSourceUnavailableReason = .notCaptured
        }

        if record != original { updates.documents[documentID] = record }

        if !wasAlreadyReadForCurrent {
            updates.history.append(ReviewHistoryEvent(
                libraryID: documentID.libraryID,
                documentID: documentID,
                documentFormat: record.format,
                timestamp: date,
                kind: .markedRead(revision: expectedRevision)
            ))
        }

        try storage.commit(updates, expiringAt: date)
        return .applied((storage.document(documentID) ?? record).toPublicState())
    }

    private func reviewTarget(_ id: DocumentID, expected: ReviewInboxTarget) -> RevisionTarget {
        let target = revisionTarget(id, expectedRevision: expected.revision)
        guard case .present(let record) = target else { return target }
        guard record.revisionGeneration == expected.revisionGeneration,
              record.submission?.generation == expected.submittedGeneration else {
            return .rejected(.staleRevision(documentID: id, expectedRevision: expected.revision, currentRevision: record.currentRevision))
        }
        return target
    }

    /// Explicitly marks `expected.revision` as reviewed for `documentID`. Does not alter read state.
    ///
    /// When the document has a tracked agent submission that was later modified locally on disk
    /// (`isModifiedSinceSubmission == true`), `expected.revision` still guards against concurrent disk
    /// changes, while review is recorded against the *submitted* revision/generation rather than the
    /// newer on-disk bytes. That clears the submission from Needs Review (`status == .reviewed`,
    /// `isPendingInInbox == false`) without approving or implying a review of the newer bytes
    /// (`isCurrentRevisionReviewed` remains `false`), and never rewinds an existing review receipt
    /// recorded at a newer generation.
    public func markReviewed(
        documentID: DocumentID,
        expected: ReviewInboxTarget,
        at date: Date = Date()
    ) throws -> ReviewActionResult {
        try storage.prepare()
        var updates = ReviewChanges()

        var record: PersistedDocumentRecord
        switch reviewTarget(documentID, expected: expected) {
        case .present(let current): record = current
        case .rejected(let reason): return .rejected(reason)
        }

        let didRecordNewReview: Bool
        let recordedRevision: String

        if let submission = record.submission, record.isModifiedSinceSubmission {
            didRecordNewReview = !record.isSubmissionReviewed
            recordedRevision = submission.revision
            if didRecordNewReview {
                record.lastReviewedRevision = submission.revision
                record.lastReviewedGeneration = submission.generation
                record.lastReviewedAt = date
            }
        } else {
            let hasNewerReview = record.lastReviewedRevision != nil
                && (record.lastReviewedGeneration.map { $0 > record.revisionGeneration } ?? false)
            didRecordNewReview = !record.isCurrentRevisionReviewed && !hasNewerReview
            recordedRevision = expected.revision
            if !hasNewerReview {
                record.lastReviewedRevision = expected.revision
                record.lastReviewedGeneration = record.revisionGeneration
                record.lastReviewedAt = date
            }
        }

        if record != storage.document(documentID) { updates.documents[documentID] = record }

        if didRecordNewReview {
            updates.history.append(ReviewHistoryEvent(
                libraryID: documentID.libraryID,
                documentID: documentID,
                documentFormat: record.format,
                timestamp: date,
                kind: .markedReviewed(revision: recordedRevision)
            ))
        }

        try storage.commit(updates)
        return .applied(record.toPublicState())
    }

    /// Clears reviewed status for `expected.revision` (or the cleared submission when
    /// `isModifiedSinceSubmission == true`), returning a submitted document to Needs Review.
    public func markUnreviewed(
        documentID: DocumentID,
        expected: ReviewInboxTarget,
        at date: Date = Date()
    ) throws -> ReviewActionResult {
        try storage.prepare()
        var updates = ReviewChanges()

        var record: PersistedDocumentRecord
        switch reviewTarget(documentID, expected: expected) {
        case .present(let current): record = current
        case .rejected(let reason): return .rejected(reason)
        }

        let wasReviewed = record.isCurrentRevisionReviewed || record.isSubmissionReviewed
        let unreviewedRevision = record.isCurrentRevisionReviewed
            ? expected.revision
            : (record.submission?.revision ?? expected.revision)
        if wasReviewed {
            record.lastReviewedRevision = nil
            record.lastReviewedGeneration = nil
            record.lastReviewedAt = nil
        }

        if record != storage.document(documentID) { updates.documents[documentID] = record }

        if wasReviewed {
            updates.history.append(ReviewHistoryEvent(
                libraryID: documentID.libraryID,
                documentID: documentID,
                documentFormat: record.format,
                timestamp: date,
                kind: .markedUnreviewed(revision: unreviewedRevision)
            ))
        }

        try storage.commit(updates)
        return .applied(record.toPublicState())
    }

    /// Applies an agent submission (automatic MCP write or explicit `request_review`) for
    /// `expectedRevision` of `documentID`.
    ///
    /// - Enters or updates the document as a single Inbox row (latest submission wins across
    ///   revisions) while preserving read status (already-read revisions become `.readPendingReview`,
    ///   unread revisions become `.unread`).
    /// - Leaves already-reviewed current revisions `.reviewed` without reopening or altering read state.
    /// - Supports same-revision enrichment (promoting an automatic submission to explicit
    ///   `request_review` and/or merging newly supplied metadata fields without clobbering existing
    ///   populated fields with `nil`), returning `.requested` whenever state changes so UI refreshes.
    /// - Deduplicates repeated identical requests for `(documentID, revision, generation)` across
    ///   restarts with `.alreadyRequested` and no duplicate history.
    /// - Rejects unknown, unavailable, or stale revisions and never auto-approves or auto-reviews.
    public func applyReviewRequest(
        documentID: DocumentID,
        expectedRevision: String,
        at date: Date = Date(),
        metadata: ReviewSubmissionMetadata? = nil,
        isAutomatic: Bool = false
    ) throws -> ReviewRequestApplicationOutcome {
        try storage.prepare()
        var updates = ReviewChanges()

        var record: PersistedDocumentRecord
        switch revisionTarget(documentID, expectedRevision: expectedRevision) {
        case .present(let current): record = current
        case .rejected(let reason): return .rejected(reason)
        }

        if record.isCurrentRevisionReviewed {
            return .alreadyReviewed(record.toPublicState())
        }

        let normalizedIncoming = metadata.flatMap { $0.isEmpty ? nil : $0 }

        if var submission = record.submission, record.isCurrentRevisionSubmitted {
            let promotedToExplicit = submission.isAutomatic && !isAutomatic
            let preserveExistingExplicit = isAutomatic && !submission.isAutomatic
            let mergedMetadata = ReviewSubmissionMetadata.merge(
                existing: submission.metadata,
                incoming: normalizedIncoming,
                preserveExisting: preserveExistingExplicit
            )

            let metadataChanged = mergedMetadata != submission.metadata
            guard promotedToExplicit || metadataChanged else {
                return .alreadyRequested(record.toPublicState())
            }

            submission.metadata = mergedMetadata
            if promotedToExplicit {
                submission.reason = .reviewRequested
            }
            submission.date = max(submission.date, date)
            record.submission = submission
            if let existingChangedAt = record.lastChangedAt {
                if date > existingChangedAt {
                    record.lastChangedAt = date
                }
            } else {
                record.lastChangedAt = date
            }

            if record != storage.document(documentID) { updates.documents[documentID] = record }

            if promotedToExplicit {
                updates.history.append(ReviewHistoryEvent(
                    libraryID: documentID.libraryID,
                    documentID: documentID,
                    documentFormat: record.format,
                    timestamp: date,
                    kind: .reviewRequested(revision: expectedRevision)
                ))
            }

            try storage.commit(updates)
            return .requested(record.toPublicState())
        }

        // New submission for this revision/generation: latest submission wins.
        let isNewDocument = record.origin == .addedAfterBaseline && record.previousRevision == nil
        record.submission = PersistedSubmission(
            revision: expectedRevision,
            generation: record.revisionGeneration,
            date: date,
            reason: isAutomatic ? (isNewDocument ? .newDocument : .changed) : .reviewRequested,
            metadata: normalizedIncoming
        )

        if let existingChangedAt = record.lastChangedAt {
            if date > existingChangedAt {
                record.lastChangedAt = date
            }
        } else {
            record.lastChangedAt = date
        }

        if record != storage.document(documentID) { updates.documents[documentID] = record }

        updates.history.append(ReviewHistoryEvent(
            libraryID: documentID.libraryID,
            documentID: documentID,
            documentFormat: record.format,
            timestamp: date,
            kind: .reviewRequested(revision: expectedRevision)
        ))

        try storage.commit(updates)
        return .requested(record.toPublicState())
    }

    // MARK: - Bounded Last-Read Source Retention

    /// Returns the retained last-read source snapshot for `documentID` if available on disk.
    ///
    /// Note: The retained snapshot remains anchored to `lastReadRevision` even after newer
    /// revisions arrive, so callers can diff the last-read source against the current file on disk.
    public func retainedLastReadSource(for documentID: DocumentID) -> RetainedReadSource? {
        guard let record = storage.document(documentID),
              let retained = record.retainedSource,
              record.lastReadRevision == retained.revision,
              let text = storage.files.read(retained) else { return nil }

        return RetainedReadSource(
            documentID: record.id,
            revision: retained.revision,
            text: text,
            byteCount: retained.byteCount,
            capturedAt: retained.capturedAt,
            matchesCurrentRevision: record.isCurrentRevisionRead
        )
    }

    /// Clears the retained last-read source snapshot for a single document while preserving
    /// read/reviewed state and history.
    public func clearRetainedSource(for documentID: DocumentID) throws {
        try storage.prepare()
        guard var record = storage.document(documentID), record.retainedSource != nil else { return }
        record.retainedSource = nil
        record.retainedSourceUnavailableReason = .clearedByUser
        try storage.commit(ReviewChanges(documents: [record.id: record]))
    }

    /// Clears retained versions while preserving read and reviewed state and history.
    public func clearRetainedSources(forLibraryID libraryID: UUID? = nil) throws {
        try storage.prepare()
        var updates = ReviewChanges()
        for library in selectedLibraries(libraryID) {
            for path in library.retained {
                guard var record = library.documents[path] else { continue }
                record.retainedSource = nil
                record.retainedSourceUnavailableReason = .clearedByUser
                updates.documents[record.id] = record
            }
        }
        try storage.commit(updates)
    }

    // MARK: - Queries

    public func documentState(for documentID: DocumentID) -> ReviewDocumentState? {
        storage.document(documentID)?.toPublicState()
    }

    public func libraryState(for libraryID: UUID) -> ReviewLibraryState? {
        storage.libraries[libraryID]?.publicState
    }

    public func allLibraryStates() -> [ReviewLibraryState] {
        storage.libraries.values.map(\.publicState).sorted { $0.libraryID.uuidString < $1.libraryID.uuidString }
    }

    private func selectedLibraries(_ id: UUID?) -> [ReviewLibrary] {
        guard let id else { return Array(storage.libraries.values) }
        return storage.libraries[id].map { [$0] } ?? []
    }

    public func documents(
        in libraryID: UUID? = nil,
        filter: ReviewInboxFilter = .pending,
        format: DocumentFormat? = nil
    ) -> [ReviewDocumentState] {
        var results: [ReviewDocumentState] = []
        func appendIfMatching(_ record: PersistedDocumentRecord) {
            if let format, record.format != format { return }
            if matchesFilter(record, filter: filter) { results.append(record.toPublicState()) }
        }
        for library in selectedLibraries(libraryID) {
            if filter == .allPresent {
                for record in library.documents.values { appendIfMatching(record) }
            } else {
                for path in library.candidates {
                    if let record = library.documents[path] { appendIfMatching(record) }
                }
            }
        }

        results.sort { lhs, rhs in
            let lhsDate = lhs.lastChangedAt ?? lhs.lastSeenAt
            let rhsDate = rhs.lastChangedAt ?? rhs.lastSeenAt
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            if lhs.id.libraryID.uuidString != rhs.id.libraryID.uuidString {
                return lhs.id.libraryID.uuidString < rhs.id.libraryID.uuidString
            }
            return lhs.id.relativePath.localizedStandardCompare(rhs.id.relativePath) == .orderedAscending
        }
        return results
    }

    /// Present documents the Inbox or the changed-since-reading filter can show, in no particular order.
    /// Sorting every document by name after each library's scan dominated launches of large workspaces.
    public func inboxCandidates() -> [ReviewDocumentState] {
        storage.libraries.values.flatMap { library in
            library.candidates.compactMap { library.documents[$0]?.toPublicState() }
        }
    }

    public func counts(in libraryID: UUID? = nil) -> ReviewInboxCounts {
        let libraries = selectedLibraries(libraryID)
        let unread = libraries.reduce(0) { $0 + $1.unread }
        let readPending = libraries.reduce(0) { $0 + $1.readPending }
        return ReviewInboxCounts(
            pending: unread + readPending, unread: unread, readPendingReview: readPending,
            reviewed: libraries.reduce(0) { $0 + $1.reviewed }, totalPresent: libraries.reduce(0) { $0 + $1.present },
            disconnected: libraries.reduce(0) { $0 + $1.disconnected }
        )
    }

    /// Returns durable history events in reverse-chronological order (most recent first).
    public func history(
        forLibraryID libraryID: UUID? = nil,
        documentID: DocumentID? = nil,
        limit: Int? = nil
    ) -> [ReviewHistoryEvent] {
        var filtered = storage.history.reversed().filter { event in
            if let libraryID, event.libraryID != libraryID {
                return false
            }
            if let documentID {
                if event.documentID == documentID {
                    return true
                }
                if case .documentRenamed(let from, let to, _, _) = event.kind {
                    return from == documentID || to == documentID
                }
                return false
            }
            return true
        }

        if let limit {
            if limit <= 0 {
                return []
            }
            if filtered.count > limit {
                filtered = Array(filtered.prefix(limit))
            }
        }
        return filtered
    }

    // MARK: - Private Helpers

    private func validateSnapshot(_ snapshot: ReviewLibrarySnapshot) throws {
        var seen = Set<DocumentID>()
        seen.reserveCapacity(snapshot.documents.count)

        for doc in snapshot.documents {
            guard doc.id.libraryID == snapshot.libraryID else {
                throw ReviewStoreError.invalidSnapshotLibraryMismatch(
                    expected: snapshot.libraryID,
                    actual: doc.id.libraryID,
                    documentID: doc.id
                )
            }
            if !seen.insert(doc.id).inserted {
                throw ReviewStoreError.duplicateDocumentInSnapshot(doc.id)
            }
        }

        for (oldID, newID) in snapshot.renames {
            guard oldID.libraryID == snapshot.libraryID else {
                throw ReviewStoreError.invalidSnapshotLibraryMismatch(
                    expected: snapshot.libraryID,
                    actual: oldID.libraryID,
                    documentID: oldID
                )
            }
            guard newID.libraryID == snapshot.libraryID else {
                throw ReviewStoreError.invalidSnapshotLibraryMismatch(
                    expected: snapshot.libraryID,
                    actual: newID.libraryID,
                    documentID: newID
                )
            }
        }

        for excludedID in snapshot.excludedDocumentIDs.union(snapshot.pendingDocumentIDs).union(snapshot.downloadedDocumentIDs) {
            guard excludedID.libraryID == snapshot.libraryID else {
                throw ReviewStoreError.invalidSnapshotLibraryMismatch(
                    expected: snapshot.libraryID,
                    actual: excludedID.libraryID,
                    documentID: excludedID
                )
            }
        }
    }

    private struct ResolvedRenameInfo {
        let fromPath: String
        let matchedByIdentity: Bool
    }

    private struct RenameResolution {
        let byTargetPath: [String: ResolvedRenameInfo]
        let consumedSourcePaths: Set<String>
    }

    private func resolveRenames(
        previousDocs: [String: PersistedDocumentRecord],
        incomingByPath: [String: ReviewSnapshotDocument],
        explicitRenames: [DocumentID: DocumentID],
        excludedDocumentIDs: Set<DocumentID>
    ) -> RenameResolution {
        var byTargetPath: [String: ResolvedRenameInfo] = [:]
        var consumedSourcePaths = Set<String>()

        // 1. Explicit rename mappings (supporting swaps and transitive chains).
        var rawRenamePaths: [String: String] = [:]
        for (oldID, newID) in explicitRenames where oldID.relativePath != newID.relativePath {
            rawRenamePaths[oldID.relativePath] = newID.relativePath
        }

        let knownIdentities: Set<FilesystemIdentity> = rawRenamePaths.isEmpty ? [] : Set(previousDocs.values.compactMap { record in
            record.presence == .present || record.presence == .disconnected ? record.filesystemIdentity : nil
        })
        var candidateTargets: [String: [String]] = [:]
        for oldPath in rawRenamePaths.keys.sorted() {
            guard let oldRecord = previousDocs[oldPath],
                  oldRecord.presence == .present || oldRecord.presence == .disconnected else {
                continue
            }

            guard let finalTarget = resolveRenameTarget(
                from: oldPath,
                rawRenamePaths: rawRenamePaths,
                previousDocs: previousDocs,
                incomingByPath: incomingByPath
            ) else {
                continue
            }
            // A stale monitor can report A → C after the Inbox already saw A → B.
            // Let the identity pass below resolve B → C instead of consuming a reused A.
            if let incoming = incomingByPath[finalTarget]?.filesystemIdentity,
               let previous = oldRecord.filesystemIdentity, previous != incoming,
               knownIdentities.contains(incoming) { continue }
            if let target = previousDocs[finalTarget], target.renamedFrom == oldRecord.id,
               let identity = target.filesystemIdentity,
               incomingByPath[finalTarget]?.filesystemIdentity == identity { continue }
            candidateTargets[finalTarget, default: []].append(oldPath)
        }

        for (targetPath, sourcePaths) in candidateTargets where sourcePaths.count == 1 {
            let sourcePath = sourcePaths[0]
            byTargetPath[targetPath] = ResolvedRenameInfo(fromPath: sourcePath, matchedByIdentity: false)
            consumedSourcePaths.insert(sourcePath)
        }

        // 2. Offline rename detection via unique FilesystemIdentity matching.
        var oldCandidatesByIdentity: [FilesystemIdentity: [String]] = [:]
        for (oldPath, oldRecord) in previousDocs {
            guard oldRecord.presence == .present || oldRecord.presence == .disconnected,
                  !consumedSourcePaths.contains(oldPath),
                  !excludedDocumentIDs.contains(oldRecord.id),
                  let oldIdentity = oldRecord.filesystemIdentity else {
                continue
            }

            let disappeared = incomingByPath[oldPath] == nil
            let replacedByDifferentFile: Bool = {
                guard let incomingAtSamePath = incomingByPath[oldPath],
                      let incomingIdentity = incomingAtSamePath.filesystemIdentity else {
                    return false
                }
                return incomingIdentity != oldIdentity
            }()

            if disappeared || replacedByDifferentFile {
                oldCandidatesByIdentity[oldIdentity, default: []].append(oldPath)
            }
        }

        var newCandidatesByIdentity: [FilesystemIdentity: [String]] = [:]
        for (newPath, incomingDoc) in incomingByPath {
            guard byTargetPath[newPath] == nil,
                  let newIdentity = incomingDoc.filesystemIdentity else {
                continue
            }

            let isNewPathOrNonActive: Bool = {
                guard let prev = previousDocs[newPath] else { return true }
                return prev.presence == .deleted || prev.presence == .excluded
            }()

            let replacedPreviousIdentity: Bool = {
                guard let prev = previousDocs[newPath],
                      prev.presence == .present || prev.presence == .disconnected,
                      let prevIdentity = prev.filesystemIdentity else {
                    return false
                }
                return prevIdentity != newIdentity
            }()

            if isNewPathOrNonActive || replacedPreviousIdentity {
                newCandidatesByIdentity[newIdentity, default: []].append(newPath)
            }
        }

        for (identity, oldPaths) in oldCandidatesByIdentity where oldPaths.count == 1 {
            guard let newPaths = newCandidatesByIdentity[identity], newPaths.count == 1 else {
                continue
            }
            let oldPath = oldPaths[0]
            let newPath = newPaths[0]
            guard oldPath != newPath,
                  let oldRecord = previousDocs[oldPath],
                  let incomingDoc = incomingByPath[newPath],
                  oldRecord.format == incomingDoc.format else {
                continue
            }
            byTargetPath[newPath] = ResolvedRenameInfo(fromPath: oldPath, matchedByIdentity: true)
            consumedSourcePaths.insert(oldPath)
        }

        return RenameResolution(
            byTargetPath: byTargetPath,
            consumedSourcePaths: consumedSourcePaths
        )
    }

    private func resolveRenameTarget(
        from startPath: String,
        rawRenamePaths: [String: String],
        previousDocs: [String: PersistedDocumentRecord],
        incomingByPath: [String: ReviewSnapshotDocument]
    ) -> String? {
        guard let directTarget = rawRenamePaths[startPath] else { return nil }
        // Direct target exists and either does not chain further or is itself an existing file (e.g., swap A <-> B).
        if incomingByPath[directTarget] != nil && (rawRenamePaths[directTarget] == nil || previousDocs[directTarget] != nil) {
            return directTarget
        }

        var visited: Set<String> = [startPath]
        var current = directTarget
        while !visited.contains(current) {
            visited.insert(current)
            if let next = rawRenamePaths[current] {
                current = next
            } else {
                break
            }
        }

        guard current != startPath, incomingByPath[current] != nil else {
            return nil
        }
        return current
    }

    private func retain(_ text: String, for record: inout PersistedDocumentRecord, in updates: inout ReviewChanges, at date: Date) {
        let count = text.utf8.count
        let prior = record.retainedSource
        record.retainedSource = nil
        if count > retentionPolicy.maxBytesPerDocument {
            record.retainedSourceUnavailableReason = .exceedsPerDocumentLimit(actualBytes: count, limitBytes: retentionPolicy.maxBytesPerDocument)
        } else if retentionPolicy.maxSnapshotCount == 0 || count > retentionPolicy.maxTotalBytes {
            record.retainedSourceUnavailableReason = .exceedsTotalBudget(actualBytes: count, budgetBytes: retentionPolicy.maxTotalBytes)
        } else {
            let data = Data(text.utf8)
            let digest = DocumentRevisionHasher.sha256Hex(data: data)
            if var prior, prior.revision == record.currentRevision, prior.digest == digest, storage.files.read(prior) != nil {
                prior.capturedAt = date
                record.retainedSource = prior
                return
            }
            let file = "\(UUID().uuidString).utf8"
            record.retainedSource = PersistedRetainedSource(
                revision: record.currentRevision, fileName: file, byteCount: count, capturedAt: date,
                digest: digest
            )
            record.retainedSourceUnavailableReason = nil
            updates.stagedSource = (file, data)
        }
    }

    private func matchesFilter(_ record: PersistedDocumentRecord, filter: ReviewInboxFilter) -> Bool {
        switch filter {
        case .pending:
            return record.isPendingInInbox
        case .reviewed:
            return record.presence == .present && record.status == .reviewed
        case .allPresent:
            return record.presence == .present
        }
    }
}
