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
    private var state: PersistedReviewStore
    /// The file this store last read or wrote. Only "last seen" times may be newer in memory.
    private var savedFile: DocumentFileStat?

    public static func defaultStorageDirectoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return appSupport
            .appendingPathComponent("NeonInk", isDirectory: true)
            .appendingPathComponent("Review", isDirectory: true)
            .standardizedFileURL
    }

    public init(
        storageDirectoryURL: URL? = nil,
        retentionPolicy: ReviewRetentionPolicy = .default
    ) throws {
        let dir = (storageDirectoryURL ?? Self.defaultStorageDirectoryURL()).standardizedFileURL
        let engine = ReviewStorageEngine(storageDirectoryURL: dir)
        self.storageDirectoryURL = engine.storageDirectoryURL
        self.stateFileURL = engine.stateFileURL
        self.snapshotsDirectoryURL = engine.snapshotsDirectoryURL
        self.retentionPolicy = retentionPolicy
        self.storage = engine
        (state, savedFile) = try engine.loadState()
    }

    // MARK: - Reconciliation & Library Lifecycle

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
    public func reconcile(_ snapshot: ReviewLibrarySnapshot) throws -> ReviewReconcileSummary {
        try validateSnapshot(snapshot)

        var nextState = state
        let libKey = nextState.libraryKey(for: snapshot.libraryID)
        var library = nextState.libraries[libKey] ?? PersistedLibraryRecord(libraryID: snapshot.libraryID)
        let reconnectedFromDisconnected = !library.connectionState.isConnected
        let timestamp = snapshot.capturedAt

        if reconnectedFromDisconnected {
            library.connectionState = .connected
            appendHistory(
                to: &nextState,
                event: ReviewHistoryEvent(
                    libraryID: snapshot.libraryID,
                    documentID: nil,
                    documentFormat: nil,
                    timestamp: timestamp,
                    kind: .libraryReconnected
                )
            )
        }

        // First successful full scan: establish silent baseline.
        if !library.isBaselined {
            var baselinedDocs: [DocumentID] = []
            var nextDocs: [String: PersistedDocumentRecord] = [:]

            for doc in snapshot.documents.sorted(by: { $0.id.relativePath < $1.id.relativePath }) {
                let record = PersistedDocumentRecord(
                    id: doc.id,
                    title: doc.title,
                    format: doc.format,
                    fileSize: doc.fileSize,
                    modifiedAt: doc.modifiedAt,
                    filesystemIdentity: doc.filesystemIdentity.map(PersistedFilesystemIdentity.init),
                    presence: .present,
                    origin: .baseline,
                    inboxReason: nil,
                    currentRevision: doc.contentRevision,
                    previousRevision: nil,
                    baselineRevision: doc.contentRevision,
                    revisionGeneration: 0,
                    lastReadRevision: nil,
                    lastReadGeneration: nil,
                    lastReadAt: nil,
                    lastReviewedRevision: nil,
                    lastReviewedGeneration: nil,
                    lastReviewedAt: nil,
                    lastReviewRequestedRevision: nil,
                    lastReviewRequestedGeneration: nil,
                    lastReviewRequestedAt: nil,
                    firstSeenAt: timestamp,
                    lastSeenAt: timestamp,
                    lastChangedAt: nil,
                    renamedFrom: nil,
                    lastRenamedAt: nil,
                    deletedAt: nil,
                    excludedAt: nil,
                    retainedSource: nil,
                    retainedSourceUnavailableReason: nil
                )
                nextDocs[doc.id.relativePath] = record
                baselinedDocs.append(doc.id)
            }

            library.isBaselined = true
            library.connectionState = .connected
            library.baselineEstablishedAt = timestamp
            library.lastReconciledAt = timestamp
            library.documents = nextDocs
            nextState.libraries[libKey] = library

            appendHistory(
                to: &nextState,
                event: ReviewHistoryEvent(
                    libraryID: snapshot.libraryID,
                    documentID: nil,
                    documentFormat: nil,
                    timestamp: timestamp,
                    kind: .libraryBaselined(documentCount: baselinedDocs.count)
                )
            )

            try commit(nextState, deletingSnapshots: [])

            return ReviewReconcileSummary(
                libraryID: snapshot.libraryID,
                wasInitialBaseline: true,
                reconnectedFromDisconnected: reconnectedFromDisconnected,
                baselinedDocuments: baselinedDocs,
                addedDocuments: [],
                changedDocuments: [],
                renamedDocuments: [],
                deletedDocuments: [],
                excludedDocuments: [],
                restoredDocuments: [],
                unchangedCount: 0,
                reconciledAt: timestamp
            )
        }

        // Subsequent full snapshot reconciliation.
        var filesToDeleteAfterCommit: [String] = []
        var previousDocs = library.documents
        var renamedDocuments: [ReviewRenamedDocument] = []
        // A stable, single-link placeholder can move without ever yielding a revision.
        for (source, destination) in snapshot.renames where snapshot.pendingDocumentIDs.contains(destination) {
            guard var record = previousDocs[source.relativePath],
                  record.presence == .present || record.presence == .disconnected,
                  previousDocs[destination.relativePath].map({ $0.presence == .deleted || $0.presence == .excluded }) ?? true else { continue }
            if let stale = previousDocs[destination.relativePath]?.retainedSource {
                filesToDeleteAfterCommit.append(stale.fileName)
            }
            previousDocs[source.relativePath] = nil
            record.id = destination
            record.title = (destination.fileName as NSString).deletingPathExtension
            record.renamedFrom = source
            record.lastRenamedAt = timestamp
            previousDocs[destination.relativePath] = record
            renamedDocuments.append(ReviewRenamedDocument(
                from: source, to: destination, matchedByFilesystemIdentity: true, contentChanged: false
            ))
            if record.hasSubmission {
                appendHistory(to: &nextState, event: ReviewHistoryEvent(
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

        var nextDocs: [String: PersistedDocumentRecord] = [:]

        var addedDocuments: [DocumentID] = []
        var changedDocuments: [DocumentID] = []
        var deletedDocuments: [DocumentID] = []
        var excludedDocuments: [DocumentID] = []
        var restoredDocuments: [DocumentID] = []
        var unchangedCount = 0

        // Phase 2: Reconcile all incoming present documents.
        let sortedIncoming = snapshot.documents.sorted { $0.id.relativePath < $1.id.relativePath }
        for incoming in sortedIncoming {
            let newPath = incoming.id.relativePath

            if let rename = resolvedRenamesByTarget[newPath],
               var migrated = previousDocs[rename.fromPath] {
                let oldID = migrated.id
                let oldRevision = migrated.currentRevision

                // If an unrelated tombstone existed at newPath, clean up any retained file it held.
                if newPath != rename.fromPath,
                   !consumedSourcePaths.contains(newPath),
                   let overwritten = previousDocs[newPath],
                   let staleRetained = overwritten.retainedSource {
                    filesToDeleteAfterCommit.append(staleRetained.fileName)
                }

                migrated.id = incoming.id
                migrated.title = incoming.title
                migrated.format = incoming.format
                migrated.fileSize = incoming.fileSize
                migrated.modifiedAt = incoming.modifiedAt
                migrated.filesystemIdentity = incoming.filesystemIdentity.map(PersistedFilesystemIdentity.init)
                migrated.presence = .present
                migrated.lastSeenAt = timestamp
                migrated.deletedAt = nil
                migrated.excludedAt = nil
                migrated.renamedFrom = oldID
                migrated.lastRenamedAt = timestamp

                let contentChanged = incoming.contentRevision != oldRevision
                if contentChanged {
                    migrated.previousRevision = oldRevision
                    migrated.currentRevision = incoming.contentRevision
                    migrated.revisionGeneration &+= 1
                    migrated.lastChangedAt = timestamp
                    changedDocuments.append(incoming.id)
                }

                nextDocs[newPath] = migrated
                renamedDocuments.append(
                    ReviewRenamedDocument(
                        from: oldID,
                        to: incoming.id,
                        matchedByFilesystemIdentity: rename.matchedByIdentity,
                        contentChanged: contentChanged
                    )
                )

                if migrated.hasSubmission {
                    appendHistory(
                        to: &nextState,
                        event: ReviewHistoryEvent(
                            libraryID: snapshot.libraryID,
                            documentID: incoming.id,
                            documentFormat: incoming.format,
                            timestamp: timestamp,
                            kind: .documentRenamed(
                                from: oldID,
                                to: incoming.id,
                                matchedByFilesystemIdentity: rename.matchedByIdentity,
                                contentChanged: contentChanged
                            )
                        )
                    )
                    if contentChanged {
                        appendHistory(
                            to: &nextState,
                            event: ReviewHistoryEvent(
                                libraryID: snapshot.libraryID,
                                documentID: incoming.id,
                                documentFormat: incoming.format,
                                timestamp: timestamp,
                                kind: .documentChanged(fromRevision: oldRevision, toRevision: incoming.contentRevision)
                            )
                        )
                    }
                }
                continue
            }

            if var existing = previousDocs[newPath], !consumedSourcePaths.contains(newPath) {
                let oldPresence = existing.presence
                let oldRevision = existing.currentRevision

                existing.id = incoming.id
                existing.title = incoming.title
                existing.format = incoming.format
                existing.fileSize = incoming.fileSize
                existing.modifiedAt = incoming.modifiedAt
                existing.filesystemIdentity = incoming.filesystemIdentity.map(PersistedFilesystemIdentity.init)
                existing.presence = .present
                existing.lastSeenAt = timestamp

                switch oldPresence {
                case .present, .disconnected:
                    if incoming.contentRevision != oldRevision {
                        existing.previousRevision = oldRevision
                        existing.currentRevision = incoming.contentRevision
                        existing.revisionGeneration &+= 1
                        existing.lastChangedAt = timestamp
                        changedDocuments.append(incoming.id)
                        if existing.hasSubmission {
                            appendHistory(
                                to: &nextState,
                                event: ReviewHistoryEvent(
                                    libraryID: snapshot.libraryID,
                                    documentID: incoming.id,
                                    documentFormat: incoming.format,
                                    timestamp: timestamp,
                                    kind: .documentChanged(fromRevision: oldRevision, toRevision: incoming.contentRevision)
                                )
                            )
                        }
                    } else {
                        unchangedCount += 1
                    }

                case .excluded:
                    existing.excludedAt = nil
                    let contentChanged = incoming.contentRevision != oldRevision
                    if contentChanged {
                        existing.previousRevision = oldRevision
                        existing.currentRevision = incoming.contentRevision
                        existing.revisionGeneration &+= 1
                        existing.lastChangedAt = timestamp
                        changedDocuments.append(incoming.id)
                    }
                    restoredDocuments.append(incoming.id)
                    if existing.hasSubmission {
                        appendHistory(
                            to: &nextState,
                            event: ReviewHistoryEvent(
                                libraryID: snapshot.libraryID,
                                documentID: incoming.id,
                                documentFormat: incoming.format,
                                timestamp: timestamp,
                                kind: .documentRestoredFromExcluded(
                                    revision: incoming.contentRevision,
                                    contentChanged: contentChanged
                                )
                            )
                        )
                    }

                case .deleted:
                    existing.deletedAt = nil
                    existing.renamedFrom = nil
                    existing.lastRenamedAt = nil
                    existing.clearSubmission()
                    existing.previousRevision = nil
                    existing.currentRevision = incoming.contentRevision
                    existing.revisionGeneration &+= 1
                    existing.lastChangedAt = timestamp
                    if let staleRetained = existing.retainedSource {
                        filesToDeleteAfterCommit.append(staleRetained.fileName)
                        existing.retainedSource = nil
                    }
                    existing.retainedSourceUnavailableReason = nil
                    addedDocuments.append(incoming.id)
                }

                nextDocs[newPath] = existing
                continue
            }

            // Brand new document (including a brand new file created at a path vacated by a rename).
            let downloaded = snapshot.downloadedDocumentIDs.contains(incoming.id)
            let created = PersistedDocumentRecord(
                id: incoming.id,
                title: incoming.title,
                format: incoming.format,
                fileSize: incoming.fileSize,
                modifiedAt: incoming.modifiedAt,
                filesystemIdentity: incoming.filesystemIdentity.map(PersistedFilesystemIdentity.init),
                presence: .present,
                origin: downloaded ? .baseline : .addedAfterBaseline,
                inboxReason: nil,
                currentRevision: incoming.contentRevision,
                previousRevision: nil,
                baselineRevision: downloaded ? incoming.contentRevision : nil,
                revisionGeneration: 0,
                lastReadRevision: nil,
                lastReadGeneration: nil,
                lastReadAt: nil,
                lastReviewedRevision: nil,
                lastReviewedGeneration: nil,
                lastReviewedAt: nil,
                lastReviewRequestedRevision: nil,
                lastReviewRequestedGeneration: nil,
                lastReviewRequestedAt: nil,
                firstSeenAt: timestamp,
                lastSeenAt: timestamp,
                lastChangedAt: downloaded ? nil : timestamp,
                renamedFrom: nil,
                lastRenamedAt: nil,
                deletedAt: nil,
                excludedAt: nil,
                retainedSource: nil,
                retainedSourceUnavailableReason: nil
            )
            nextDocs[newPath] = created
            if !downloaded { addedDocuments.append(incoming.id) }
        }

        // Phase 3: Classify previously tracked documents missing from this snapshot.
        let sortedOldPaths = previousDocs.keys.sorted()
        for oldPath in sortedOldPaths {
            guard incomingByPath[oldPath] == nil, !consumedSourcePaths.contains(oldPath) else {
                continue
            }
            var oldRecord = previousDocs[oldPath]!
            // Eviction says nothing about the current bytes. Preserve submissions and retained sources.
            if snapshot.pendingDocumentIDs.contains(oldRecord.id) {
                if oldRecord.presence == .disconnected || oldRecord.presence == .excluded {
                    oldRecord.presence = .present
                    oldRecord.excludedAt = nil
                    restoredDocuments.append(oldRecord.id)
                }
                oldRecord.filesystemIdentity = nil
                nextDocs[oldPath] = oldRecord
                continue
            }
            switch oldRecord.presence {
            case .present, .disconnected:
                let isExcluded = snapshot.excludedDocumentIDs.contains(oldRecord.id)
                    || (snapshot.activeExclusions.map {
                        ReviewExclusionMatcher.matches(relativePath: oldPath, exclusions: $0)
                    } ?? false)

                if isExcluded {
                    oldRecord.presence = .excluded
                    oldRecord.excludedAt = timestamp
                    nextDocs[oldPath] = oldRecord
                    excludedDocuments.append(oldRecord.id)
                    if oldRecord.hasSubmission {
                        appendHistory(
                            to: &nextState,
                            event: ReviewHistoryEvent(
                                libraryID: snapshot.libraryID,
                                documentID: oldRecord.id,
                                documentFormat: oldRecord.format,
                                timestamp: timestamp,
                                kind: .documentExcluded(lastRevision: oldRecord.currentRevision)
                            )
                        )
                    }
                } else {
                    let hadSubmission = oldRecord.hasSubmission
                    let lastRevision = oldRecord.currentRevision
                    oldRecord.presence = .deleted
                    oldRecord.deletedAt = timestamp
                    oldRecord.clearSubmission()
                    if let retained = oldRecord.retainedSource {
                        filesToDeleteAfterCommit.append(retained.fileName)
                        oldRecord.retainedSource = nil
                        oldRecord.retainedSourceUnavailableReason = .documentUnavailable(.deleted)
                    }
                    nextDocs[oldPath] = oldRecord
                    deletedDocuments.append(oldRecord.id)
                    if hadSubmission {
                        appendHistory(
                            to: &nextState,
                            event: ReviewHistoryEvent(
                                libraryID: snapshot.libraryID,
                                documentID: oldRecord.id,
                                documentFormat: oldRecord.format,
                                timestamp: timestamp,
                                kind: .documentDeleted(lastRevision: lastRevision)
                            )
                        )
                    }
                }

            case .deleted, .excluded:
                nextDocs[oldPath] = oldRecord
            }
        }

        // An unchanged relaunch only moves "last seen" times. Keep those in memory instead of
        // rewriting every library's records once per library.
        let onlySeenAgain = !reconnectedFromDisconnected && nextDocs.count == library.documents.count
            && nextDocs.allSatisfy { path, record in
                guard var saved = library.documents[path] else { return false }
                saved.lastSeenAt = record.lastSeenAt
                return saved == record
            }

        library.connectionState = .connected
        library.lastReconciledAt = timestamp
        library.documents = nextDocs
        nextState.libraries[libKey] = library

        // Expire aged retained snapshots if policy configures a max age.
        let expiredFiles = expireAgedSnapshots(in: &nextState, now: timestamp)
        filesToDeleteAfterCommit.append(contentsOf: expiredFiles)

        if onlySeenAgain, filesToDeleteAfterCommit.isEmpty, let savedFile, savedFile == DocumentFileStat.verifiable(at: stateFileURL) {
            state = nextState
        } else {
            try commit(nextState, deletingSnapshots: filesToDeleteAfterCommit)
        }

        return ReviewReconcileSummary(
            libraryID: snapshot.libraryID,
            wasInitialBaseline: false,
            reconnectedFromDisconnected: reconnectedFromDisconnected,
            baselinedDocuments: [],
            addedDocuments: addedDocuments,
            changedDocuments: changedDocuments,
            renamedDocuments: renamedDocuments,
            deletedDocuments: deletedDocuments,
            excludedDocuments: excludedDocuments,
            restoredDocuments: restoredDocuments,
            unchangedCount: unchangedCount,
            reconciledAt: timestamp
        )
    }

    /// Marks a library as temporarily unavailable/disconnected without deleting tracked documents,
    /// read/review history, or retained last-read diff sources.
    public func markLibraryDisconnected(
        libraryID: UUID,
        reason: String? = nil,
        at date: Date = Date()
    ) throws {
        var nextState = state
        let libKey = nextState.libraryKey(for: libraryID)
        var library = nextState.libraries[libKey] ?? PersistedLibraryRecord(libraryID: libraryID)

        let wasConnected = library.connectionState.isConnected
        let previousReason: String? = {
            if case .disconnected(let existingReason, _) = library.connectionState {
                return existingReason
            }
            return nil
        }()

        library.connectionState = .disconnected(reason: reason, since: date)
        for (relPath, var doc) in library.documents where doc.presence == .present {
            doc.presence = .disconnected
            library.documents[relPath] = doc
        }
        nextState.libraries[libKey] = library

        if wasConnected || previousReason != reason {
            appendHistory(
                to: &nextState,
                event: ReviewHistoryEvent(
                    libraryID: libraryID,
                    documentID: nil,
                    documentFormat: nil,
                    timestamp: date,
                    kind: .libraryDisconnected(reason: reason)
                )
            )
        }

        try commit(nextState, deletingSnapshots: [])
    }

    /// Removes all durable review state, history, and retained source snapshots for `libraryID`.
    /// Never accesses or modifies files inside any user library directory.
    public func removeLibrary(_ libraryID: UUID) throws {
        var nextState = state
        let libKey = nextState.libraryKey(for: libraryID)

        var filesToDelete: [String] = []
        if let removedLibrary = nextState.libraries.removeValue(forKey: libKey) {
            for doc in removedLibrary.documents.values {
                if let retained = doc.retainedSource {
                    filesToDelete.append(retained.fileName)
                }
            }
        }
        nextState.history.removeAll { $0.libraryID == libraryID }

        try commit(nextState, deletingSnapshots: filesToDelete)
    }

    /// Removes all durable review state, history, and retained source snapshots for any library
    /// whose ID is not in `allowedLibraryIDs`.
    /// Never accesses or modifies files inside any user library directory.
    @discardableResult
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws -> Set<UUID> {
        var nextState = state
        var filesToDelete: [String] = []
        var prunedIDs: Set<UUID> = []

        for (libKey, library) in state.libraries where !allowedLibraryIDs.contains(library.libraryID) {
            prunedIDs.insert(library.libraryID)
            nextState.libraries.removeValue(forKey: libKey)
            for doc in library.documents.values {
                if let retained = doc.retainedSource {
                    filesToDelete.append(retained.fileName)
                }
            }
        }

        let originalHistoryCount = nextState.history.count
        nextState.history.removeAll { !allowedLibraryIDs.contains($0.libraryID) }
        let historyChanged = nextState.history.count != originalHistoryCount

        guard !prunedIDs.isEmpty || historyChanged else {
            return []
        }

        try commit(nextState, deletingSnapshots: filesToDelete)
        return prunedIDs
    }

    // MARK: - Per-Revision Read & Review Actions (Revision-Guarded)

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
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)

        guard var record = nextState.libraries[libKey]?.documents[documentID.relativePath] else {
            return .rejected(.unknownDocument(documentID))
        }
        guard record.presence == .present else {
            return .rejected(.documentUnavailable(documentID: documentID, presence: record.presence))
        }
        guard record.currentRevision == expectedRevision else {
            return .rejected(
                .staleRevision(
                    documentID: documentID,
                    expectedRevision: expectedRevision,
                    currentRevision: record.currentRevision
                )
            )
        }

        let wasAlreadyReadForCurrent = record.isCurrentRevisionRead
        let previousReadRevision = record.lastReadRevision

        record.lastReadRevision = expectedRevision
        record.lastReadGeneration = record.revisionGeneration
        record.lastReadAt = date

        var stagedFiles: [String] = []
        var filesToDeleteAfterCommit: [String] = []

        if let sourceText {
            let outcome = try stageRetainedSource(
                text: sourceText,
                revision: expectedRevision,
                for: &record,
                in: &nextState,
                excludingKey: (libKey: libKey, relativePath: documentID.relativePath),
                capturedAt: date
            )
            stagedFiles.append(contentsOf: outcome.stagedFiles)
            filesToDeleteAfterCommit.append(contentsOf: outcome.filesToDeleteAfterCommit)
        } else if previousReadRevision != expectedRevision {
            // Last-read revision advanced without source text; clear any older revision's snapshot
            // so future diffs never misattribute an older revision as `expectedRevision`.
            if let oldRetained = record.retainedSource {
                filesToDeleteAfterCommit.append(oldRetained.fileName)
                record.retainedSource = nil
            }
            record.retainedSourceUnavailableReason = .notCaptured
        }

        nextState.libraries[libKey]?.documents[documentID.relativePath] = record

        if !wasAlreadyReadForCurrent {
            appendHistory(
                to: &nextState,
                event: ReviewHistoryEvent(
                    libraryID: documentID.libraryID,
                    documentID: documentID,
                    documentFormat: record.format,
                    timestamp: date,
                    kind: .markedRead(revision: expectedRevision)
                )
            )
        }

        do {
            try commit(nextState, deletingSnapshots: filesToDeleteAfterCommit)
        } catch {
            storage.deleteSnapshotFiles(stagedFiles)
            throw error
        }

        return .applied(record.toPublicState())
    }

    /// Marks `expectedRevision` as unread for `documentID`, leaving reviewed state unchanged.
    public func markUnread(
        documentID: DocumentID,
        expectedRevision: String,
        at date: Date = Date()
    ) throws -> ReviewActionResult {
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)

        guard var library = nextState.libraries[libKey],
              var record = library.documents[documentID.relativePath] else {
            return .rejected(.unknownDocument(documentID))
        }
        guard record.presence == .present else {
            return .rejected(.documentUnavailable(documentID: documentID, presence: record.presence))
        }
        guard record.currentRevision == expectedRevision else {
            return .rejected(
                .staleRevision(
                    documentID: documentID,
                    expectedRevision: expectedRevision,
                    currentRevision: record.currentRevision
                )
            )
        }

        let wasRead = record.isCurrentRevisionRead
        var filesToDeleteAfterCommit: [String] = []

        if record.isCurrentRevisionRead {
            record.lastReadRevision = nil
            record.lastReadGeneration = nil
            record.lastReadAt = nil
            if let retained = record.retainedSource, retained.revision == expectedRevision {
                filesToDeleteAfterCommit.append(retained.fileName)
                record.retainedSource = nil
                record.retainedSourceUnavailableReason = .notCaptured
            }
        }

        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        if wasRead {
            appendHistory(
                to: &nextState,
                event: ReviewHistoryEvent(
                    libraryID: documentID.libraryID,
                    documentID: documentID,
                    documentFormat: record.format,
                    timestamp: date,
                    kind: .markedUnread(revision: expectedRevision)
                )
            )
        }

        try commit(nextState, deletingSnapshots: filesToDeleteAfterCommit)
        return .applied(record.toPublicState())
    }

    /// Explicitly marks `expectedRevision` as reviewed for `documentID`. Does not alter read state.
    ///
    /// When the document has a tracked agent submission that was later modified locally on disk
    /// (`isModifiedSinceSubmission == true`), `expectedRevision` still guards against concurrent disk
    /// changes, while review is recorded against the *submitted* revision/generation rather than the
    /// newer on-disk bytes. That clears the submission from Needs Review (`status == .reviewed`,
    /// `isPendingInInbox == false`) without approving or implying a review of the newer bytes
    /// (`isCurrentRevisionReviewed` remains `false`), and never rewinds an existing review receipt
    /// recorded at a newer generation.
    public func markReviewed(
        documentID: DocumentID,
        expectedRevision: String,
        at date: Date = Date()
    ) throws -> ReviewActionResult {
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)

        guard var library = nextState.libraries[libKey],
              var record = library.documents[documentID.relativePath] else {
            return .rejected(.unknownDocument(documentID))
        }
        guard record.presence == .present else {
            return .rejected(.documentUnavailable(documentID: documentID, presence: record.presence))
        }
        guard record.currentRevision == expectedRevision else {
            return .rejected(
                .staleRevision(
                    documentID: documentID,
                    expectedRevision: expectedRevision,
                    currentRevision: record.currentRevision
                )
            )
        }

        let didRecordNewReview: Bool
        let recordedRevision: String

        if record.hasSubmission && record.isModifiedSinceSubmission,
           let submittedRevision = record.submittedRevision,
           let submittedGeneration = record.submittedGeneration {
            let hasNewerReview = record.lastReviewedRevision != nil
                && (record.lastReviewedGeneration.map { $0 > submittedGeneration } ?? false)
            didRecordNewReview = !record.isSubmissionReviewed && !hasNewerReview
            recordedRevision = submittedRevision
            if didRecordNewReview {
                record.lastReviewedRevision = submittedRevision
                record.lastReviewedGeneration = submittedGeneration
                record.lastReviewedAt = date
            }
        } else {
            let hasNewerReview = record.lastReviewedRevision != nil
                && (record.lastReviewedGeneration.map { $0 > record.revisionGeneration } ?? false)
            didRecordNewReview = !record.isCurrentRevisionReviewed && !hasNewerReview
            recordedRevision = expectedRevision
            if !hasNewerReview {
                record.lastReviewedRevision = expectedRevision
                record.lastReviewedGeneration = record.revisionGeneration
                record.lastReviewedAt = date
            }
        }

        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        if didRecordNewReview {
            appendHistory(
                to: &nextState,
                event: ReviewHistoryEvent(
                    libraryID: documentID.libraryID,
                    documentID: documentID,
                    documentFormat: record.format,
                    timestamp: date,
                    kind: .markedReviewed(revision: recordedRevision)
                )
            )
        }

        try commit(nextState, deletingSnapshots: [])
        return .applied(record.toPublicState())
    }

    /// Clears reviewed status for `expectedRevision` (or the cleared submission when
    /// `isModifiedSinceSubmission == true`), returning a submitted document to Needs Review.
    public func markUnreviewed(
        documentID: DocumentID,
        expectedRevision: String,
        at date: Date = Date()
    ) throws -> ReviewActionResult {
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)

        guard var library = nextState.libraries[libKey],
              var record = library.documents[documentID.relativePath] else {
            return .rejected(.unknownDocument(documentID))
        }
        guard record.presence == .present else {
            return .rejected(.documentUnavailable(documentID: documentID, presence: record.presence))
        }
        guard record.currentRevision == expectedRevision else {
            return .rejected(
                .staleRevision(
                    documentID: documentID,
                    expectedRevision: expectedRevision,
                    currentRevision: record.currentRevision
                )
            )
        }

        let wasReviewed = record.isCurrentRevisionReviewed || record.isSubmissionReviewed
        let unreviewedRevision = record.isCurrentRevisionReviewed
            ? expectedRevision
            : (record.submittedRevision ?? expectedRevision)
        if wasReviewed {
            record.lastReviewedRevision = nil
            record.lastReviewedGeneration = nil
            record.lastReviewedAt = nil
        }

        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        if wasReviewed {
            appendHistory(
                to: &nextState,
                event: ReviewHistoryEvent(
                    libraryID: documentID.libraryID,
                    documentID: documentID,
                    documentFormat: record.format,
                    timestamp: date,
                    kind: .markedUnreviewed(revision: unreviewedRevision)
                )
            )
        }

        try commit(nextState, deletingSnapshots: [])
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
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)

        guard var library = nextState.libraries[libKey],
              var record = library.documents[documentID.relativePath] else {
            return .rejected(.unknownDocument(documentID))
        }
        guard record.presence == .present else {
            return .rejected(.documentUnavailable(documentID: documentID, presence: record.presence))
        }
        guard record.currentRevision == expectedRevision else {
            return .rejected(
                .staleRevision(
                    documentID: documentID,
                    expectedRevision: expectedRevision,
                    currentRevision: record.currentRevision
                )
            )
        }

        if record.isCurrentRevisionReviewed {
            return .alreadyReviewed(record.toPublicState())
        }

        let normalizedIncoming = metadata.flatMap { $0.isEmpty ? nil : $0 }

        if record.isCurrentRevisionSubmitted {
            let promotedToExplicit = record.isAutomaticSubmission && !isAutomatic
            let preserveExistingExplicit = isAutomatic && !record.isAutomaticSubmission
            let mergedMetadata = ReviewSubmissionMetadata.merge(
                existing: record.submissionMetadata,
                incoming: normalizedIncoming,
                preserveExisting: preserveExistingExplicit
            )

            let metadataChanged = mergedMetadata != record.submissionMetadata
            guard promotedToExplicit || metadataChanged else {
                return .alreadyRequested(record.toPublicState())
            }

            record.submissionMetadata = mergedMetadata
            if promotedToExplicit {
                record.isAutomaticSubmission = false
                record.inboxReason = .reviewRequested
            }
            if let existingSubmittedAt = record.submittedAt {
                if date > existingSubmittedAt {
                    record.submittedAt = date
                    record.lastReviewRequestedAt = date
                }
            } else {
                record.submittedAt = date
                record.lastReviewRequestedAt = date
            }
            if let existingChangedAt = record.lastChangedAt {
                if date > existingChangedAt {
                    record.lastChangedAt = date
                }
            } else {
                record.lastChangedAt = date
            }

            library.documents[documentID.relativePath] = record
            nextState.libraries[libKey] = library

            if promotedToExplicit {
                appendHistory(
                    to: &nextState,
                    event: ReviewHistoryEvent(
                        libraryID: documentID.libraryID,
                        documentID: documentID,
                        documentFormat: record.format,
                        timestamp: date,
                        kind: .reviewRequested(revision: expectedRevision)
                    )
                )
            }

            try commit(nextState, deletingSnapshots: [])
            return .requested(record.toPublicState())
        }

        // New submission for this revision/generation: latest submission wins.
        record.submittedRevision = expectedRevision
        record.submittedGeneration = record.revisionGeneration
        record.submittedAt = date
        record.submissionMetadata = normalizedIncoming
        record.isAutomaticSubmission = isAutomatic
        record.lastReviewRequestedRevision = expectedRevision
        record.lastReviewRequestedGeneration = record.revisionGeneration
        record.lastReviewRequestedAt = date

        if isAutomatic {
            record.inboxReason = (record.origin == .addedAfterBaseline && record.previousRevision == nil)
                ? .newDocument
                : .changed
        } else {
            record.inboxReason = .reviewRequested
        }

        if let existingChangedAt = record.lastChangedAt {
            if date > existingChangedAt {
                record.lastChangedAt = date
            }
        } else {
            record.lastChangedAt = date
        }

        library.documents[documentID.relativePath] = record
        nextState.libraries[libKey] = library

        appendHistory(
            to: &nextState,
            event: ReviewHistoryEvent(
                libraryID: documentID.libraryID,
                documentID: documentID,
                documentFormat: record.format,
                timestamp: date,
                kind: .reviewRequested(revision: expectedRevision)
            )
        )

        try commit(nextState, deletingSnapshots: [])
        return .requested(record.toPublicState())
    }

    // MARK: - Bounded Last-Read Source Retention

    /// Attaches or replaces the retained last-read source text for `documentID`.
    /// Succeeds only when `revision` matches the document's `lastReadRevision`.
    public func retainLastReadSource(
        _ sourceText: String,
        for documentID: DocumentID,
        revision: String,
        at date: Date = Date()
    ) throws -> ReviewActionResult {
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)

        guard var record = nextState.libraries[libKey]?.documents[documentID.relativePath] else {
            return .rejected(.unknownDocument(documentID))
        }
        guard record.presence == .present else {
            return .rejected(.documentUnavailable(documentID: documentID, presence: record.presence))
        }
        guard let lastReadRevision = record.lastReadRevision, lastReadRevision == revision else {
            return .rejected(
                .staleRevision(
                    documentID: documentID,
                    expectedRevision: revision,
                    currentRevision: record.lastReadRevision ?? record.currentRevision
                )
            )
        }

        let outcome = try stageRetainedSource(
            text: sourceText,
            revision: revision,
            for: &record,
            in: &nextState,
            excludingKey: (libKey: libKey, relativePath: documentID.relativePath),
            capturedAt: date
        )

        nextState.libraries[libKey]?.documents[documentID.relativePath] = record

        do {
            try commit(nextState, deletingSnapshots: outcome.filesToDeleteAfterCommit)
        } catch {
            storage.deleteSnapshotFiles(outcome.stagedFiles)
            throw error
        }

        return .applied(record.toPublicState())
    }

    /// Returns the retained last-read source snapshot for `documentID` if available on disk.
    ///
    /// Note: The retained snapshot remains anchored to `lastReadRevision` even after newer
    /// revisions arrive, so callers can diff the last-read source against the current file on disk.
    public func retainedLastReadSource(for documentID: DocumentID) -> RetainedReadSource? {
        let libKey = state.libraryKey(for: documentID.libraryID)
        guard let record = state.libraries[libKey]?.documents[documentID.relativePath],
              let retained = record.retainedSource,
              record.lastReadRevision == retained.revision,
              let text = storage.readSnapshotText(fileName: retained.fileName) else {
            return nil
        }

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
        var nextState = state
        let libKey = nextState.libraryKey(for: documentID.libraryID)
        guard var library = nextState.libraries[libKey],
              var record = library.documents[documentID.relativePath] else {
            return
        }

        var filesToDelete: [String] = []
        if let retained = record.retainedSource {
            filesToDelete.append(retained.fileName)
            record.retainedSource = nil
            record.retainedSourceUnavailableReason = .clearedByUser
            library.documents[documentID.relativePath] = record
            nextState.libraries[libKey] = library
            try commit(nextState, deletingSnapshots: filesToDelete)
        }
    }

    /// Clears retained last-read source snapshots for one library (or all libraries when `nil`)
    /// while preserving read/reviewed state and history.
    public func clearRetainedSources(forLibraryID libraryID: UUID? = nil) throws {
        var nextState = state
        var filesToDelete: [String] = []

        let targetKeys: [String]
        if let libraryID {
            targetKeys = [nextState.libraryKey(for: libraryID)]
        } else {
            targetKeys = Array(nextState.libraries.keys)
        }

        for libKey in targetKeys {
            guard var library = nextState.libraries[libKey] else { continue }
            var modified = false
            for (relPath, var record) in library.documents {
                if let retained = record.retainedSource {
                    filesToDelete.append(retained.fileName)
                    record.retainedSource = nil
                    record.retainedSourceUnavailableReason = .clearedByUser
                    library.documents[relPath] = record
                    modified = true
                }
            }
            if modified {
                nextState.libraries[libKey] = library
            }
        }

        if !filesToDelete.isEmpty {
            try commit(nextState, deletingSnapshots: filesToDelete)
        }
    }

    public func retentionUsage() -> ReviewRetentionUsage {
        var count = 0
        var totalBytes = 0
        for library in state.libraries.values {
            for doc in library.documents.values {
                if let retained = doc.retainedSource {
                    count += 1
                    totalBytes += retained.byteCount
                }
            }
        }
        return ReviewRetentionUsage(snapshotCount: count, totalBytes: totalBytes, policy: retentionPolicy)
    }

    // MARK: - Queries

    public func documentState(for documentID: DocumentID) -> ReviewDocumentState? {
        let libKey = state.libraryKey(for: documentID.libraryID)
        return state.libraries[libKey]?.documents[documentID.relativePath]?.toPublicState()
    }

    public func libraryState(for libraryID: UUID) -> ReviewLibraryState? {
        let libKey = state.libraryKey(for: libraryID)
        guard let library = state.libraries[libKey] else { return nil }
        return makeLibraryState(from: library)
    }

    public func allLibraryStates() -> [ReviewLibraryState] {
        state.libraries.values
            .map(makeLibraryState(from:))
            .sorted { $0.libraryID.uuidString < $1.libraryID.uuidString }
    }

    public func documents(
        in libraryID: UUID? = nil,
        filter: ReviewInboxFilter = .pending,
        format: DocumentFormat? = nil
    ) -> [ReviewDocumentState] {
        let libraries: [PersistedLibraryRecord]
        if let libraryID {
            if let lib = state.libraries[state.libraryKey(for: libraryID)] {
                libraries = [lib]
            } else {
                libraries = []
            }
        } else {
            libraries = Array(state.libraries.values)
        }

        var results: [ReviewDocumentState] = []
        for library in libraries {
            for record in library.documents.values {
                if let format, record.format != format {
                    continue
                }
                guard matchesFilter(record, filter: filter) else {
                    continue
                }
                results.append(record.toPublicState())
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
        state.libraries.values.flatMap { library in
            library.documents.values.lazy
                .filter { $0.presence == .present && ($0.hasSubmission || $0.lastReadRevision != nil) }
                .map { $0.toPublicState() }
        }
    }

    public func counts(in libraryID: UUID? = nil) -> ReviewInboxCounts {
        let libraries: [PersistedLibraryRecord]
        if let libraryID {
            if let lib = state.libraries[state.libraryKey(for: libraryID)] {
                libraries = [lib]
            } else {
                libraries = []
            }
        } else {
            libraries = Array(state.libraries.values)
        }

        var pending = 0
        var unread = 0
        var readPendingReview = 0
        var reviewed = 0
        var totalPresent = 0
        var disconnected = 0

        for library in libraries {
            for record in library.documents.values {
                switch record.presence {
                case .present:
                    totalPresent += 1
                    switch record.status {
                    case .baseline:
                        break
                    case .unread:
                        unread += 1
                        pending += 1
                    case .readPendingReview:
                        readPendingReview += 1
                        pending += 1
                    case .reviewed:
                        reviewed += 1
                    }
                case .disconnected:
                    disconnected += 1
                case .deleted, .excluded:
                    break
                }
            }
        }

        return ReviewInboxCounts(
            pending: pending,
            unread: unread,
            readPendingReview: readPendingReview,
            reviewed: reviewed,
            totalPresent: totalPresent,
            disconnected: disconnected
        )
    }

    /// Returns durable history events in reverse-chronological order (most recent first).
    public func history(
        forLibraryID libraryID: UUID? = nil,
        documentID: DocumentID? = nil,
        limit: Int? = nil
    ) -> [ReviewHistoryEvent] {
        var filtered = state.history.reversed().filter { event in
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
                  let oldIdentity = oldRecord.filesystemIdentity?.filesystemIdentity else {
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
                      let prevIdentity = prev.filesystemIdentity?.filesystemIdentity else {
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

    private struct StageRetainedSourceOutcome {
        var stagedFiles: [String]
        var filesToDeleteAfterCommit: [String]
    }

    private func stageRetainedSource(
        text: String,
        revision: String,
        for record: inout PersistedDocumentRecord,
        in nextState: inout PersistedReviewStore,
        excludingKey: (libKey: String, relativePath: String),
        capturedAt: Date
    ) throws -> StageRetainedSourceOutcome {
        var stagedFiles: [String] = []
        var filesToDelete: [String] = []

        // First expire any aged snapshots in the store.
        filesToDelete.append(contentsOf: expireAgedSnapshots(in: &nextState, now: capturedAt))

        let byteCount = text.utf8.count

        // Check per-document byte limit.
        if byteCount > retentionPolicy.maxBytesPerDocument {
            if let old = record.retainedSource {
                filesToDelete.append(old.fileName)
                record.retainedSource = nil
            }
            record.retainedSourceUnavailableReason = .exceedsPerDocumentLimit(
                actualBytes: byteCount,
                limitBytes: retentionPolicy.maxBytesPerDocument
            )
            return StageRetainedSourceOutcome(stagedFiles: stagedFiles, filesToDeleteAfterCommit: filesToDelete)
        }

        // Check global budget limits (do not evict other documents if this single snapshot can never fit).
        if retentionPolicy.maxSnapshotCount == 0 || byteCount > retentionPolicy.maxTotalBytes {
            if let old = record.retainedSource {
                filesToDelete.append(old.fileName)
                record.retainedSource = nil
            }
            record.retainedSourceUnavailableReason = .exceedsTotalBudget(
                actualBytes: byteCount,
                budgetBytes: retentionPolicy.maxTotalBytes
            )
            return StageRetainedSourceOutcome(stagedFiles: stagedFiles, filesToDeleteAfterCommit: filesToDelete)
        }

        // Write new snapshot file BEFORE committing state.json.
        let written = try storage.writeSnapshotText(text)
        stagedFiles.append(written.fileName)

        if let old = record.retainedSource {
            filesToDelete.append(old.fileName)
        }
        record.retainedSource = PersistedRetainedSource(
            revision: revision,
            fileName: written.fileName,
            byteCount: written.byteCount,
            capturedAt: capturedAt
        )
        record.retainedSourceUnavailableReason = nil

        // Enforce global count & byte budgets via deterministic LRU (oldest capturedAt evicted first).
        let evictedFiles = enforceGlobalRetentionBudgets(
            in: &nextState,
            incomingBytes: written.byteCount,
            excludingKey: excludingKey
        )
        filesToDelete.append(contentsOf: evictedFiles)

        return StageRetainedSourceOutcome(stagedFiles: stagedFiles, filesToDeleteAfterCommit: filesToDelete)
    }

    private func enforceGlobalRetentionBudgets(
        in nextState: inout PersistedReviewStore,
        incomingBytes: Int,
        excludingKey: (libKey: String, relativePath: String)
    ) -> [String] {
        struct RetainedEntry {
            let libKey: String
            let relativePath: String
            let fileName: String
            let byteCount: Int
            let capturedAt: Date
        }

        var others: [RetainedEntry] = []
        var totalBytes = incomingBytes
        var totalCount = 1

        for (libKey, library) in nextState.libraries {
            for (relPath, doc) in library.documents {
                if libKey == excludingKey.libKey && relPath == excludingKey.relativePath {
                    continue
                }
                if let retained = doc.retainedSource {
                    totalBytes += retained.byteCount
                    totalCount += 1
                    others.append(
                        RetainedEntry(
                            libKey: libKey,
                            relativePath: relPath,
                            fileName: retained.fileName,
                            byteCount: retained.byteCount,
                            capturedAt: retained.capturedAt
                        )
                    )
                }
            }
        }

        guard totalBytes > retentionPolicy.maxTotalBytes || totalCount > retentionPolicy.maxSnapshotCount else {
            return []
        }

        // Oldest captured snapshots are evicted first, tie-broken deterministically by library + path.
        others.sort { lhs, rhs in
            if lhs.capturedAt != rhs.capturedAt {
                return lhs.capturedAt < rhs.capturedAt
            }
            if lhs.libKey != rhs.libKey {
                return lhs.libKey < rhs.libKey
            }
            return lhs.relativePath < rhs.relativePath
        }

        var evictedFiles: [String] = []
        for entry in others {
            guard totalBytes > retentionPolicy.maxTotalBytes || totalCount > retentionPolicy.maxSnapshotCount else {
                break
            }
            if var library = nextState.libraries[entry.libKey],
               var doc = library.documents[entry.relativePath] {
                doc.retainedSource = nil
                doc.retainedSourceUnavailableReason = .evictedForBudget
                library.documents[entry.relativePath] = doc
                nextState.libraries[entry.libKey] = library
                evictedFiles.append(entry.fileName)
                totalBytes -= entry.byteCount
                totalCount -= 1
            }
        }
        return evictedFiles
    }

    private func expireAgedSnapshots(in nextState: inout PersistedReviewStore, now: Date) -> [String] {
        guard let maxAge = retentionPolicy.maxSnapshotAge else { return [] }
        var expiredFiles: [String] = []
        for (libKey, var library) in nextState.libraries {
            var modified = false
            for (relPath, var doc) in library.documents {
                if let retained = doc.retainedSource,
                   now.timeIntervalSince(retained.capturedAt) > maxAge {
                    expiredFiles.append(retained.fileName)
                    doc.retainedSource = nil
                    doc.retainedSourceUnavailableReason = .expired
                    library.documents[relPath] = doc
                    modified = true
                }
            }
            if modified {
                nextState.libraries[libKey] = library
            }
        }
        return expiredFiles
    }

    private func appendHistory(to nextState: inout PersistedReviewStore, event: ReviewHistoryEvent) {
        guard retentionPolicy.maxHistoryEvents > 0 else { return }
        nextState.history.append(event)
        if nextState.history.count > retentionPolicy.maxHistoryEvents {
            let overflow = nextState.history.count - retentionPolicy.maxHistoryEvents
            nextState.history.removeFirst(overflow)
        }
    }

    private func commit(_ nextState: PersistedReviewStore, deletingSnapshots filesToDelete: [String]) throws {
        savedFile = try storage.saveState(nextState)
        self.state = nextState
        if !filesToDelete.isEmpty {
            storage.deleteSnapshotFiles(filesToDelete)
        }
    }

    private func matchesFilter(_ record: PersistedDocumentRecord, filter: ReviewInboxFilter) -> Bool {
        switch filter {
        case .pending:
            return record.isPendingInInbox
        case .unreadOnly:
            return record.presence == .present && record.status == .unread
        case .readPendingReviewOnly:
            return record.presence == .present && record.status == .readPendingReview
        case .reviewed:
            return record.presence == .present && record.status == .reviewed
        case .allPresent:
            return record.presence == .present
        case .allTracked:
            return true
        }
    }

    private func makeLibraryState(from library: PersistedLibraryRecord) -> ReviewLibraryState {
        var presentCount = 0
        var pendingCount = 0
        var unreadCount = 0
        var readPendingCount = 0
        var retainedCount = 0
        var retainedBytes = 0

        for doc in library.documents.values {
            if doc.presence == .present {
                presentCount += 1
                switch doc.status {
                case .unread:
                    unreadCount += 1
                    pendingCount += 1
                case .readPendingReview:
                    readPendingCount += 1
                    pendingCount += 1
                case .baseline, .reviewed:
                    break
                }
            }
            if let retained = doc.retainedSource {
                retainedCount += 1
                retainedBytes += retained.byteCount
            }
        }

        return ReviewLibraryState(
            libraryID: library.libraryID,
            isBaselined: library.isBaselined,
            connectionState: library.connectionState,
            baselineEstablishedAt: library.baselineEstablishedAt,
            lastReconciledAt: library.lastReconciledAt,
            trackedDocumentCount: library.documents.count,
            presentDocumentCount: presentCount,
            pendingInboxCount: pendingCount,
            unreadCount: unreadCount,
            readPendingReviewCount: readPendingCount,
            retainedSourceCount: retainedCount,
            retainedSourceBytes: retainedBytes
        )
    }
}
