import Darwin
import Foundation

extension EditorDraftStore {
    struct CycleRenameJournal: Codable, Equatable, Sendable {
        static let currentSchemaVersion = 2

        struct Entry: Codable, Equatable, Sendable {
            let oldDocumentID: DocumentID
            let newDocumentID: DocumentID
            let targetFileName: String
            let tempFileName: String
            let backupFileName: String
            let relocatedVersion: UInt64
            let originalDigest: String?
            let stagedDigest: String?
        }

        let schemaVersion: Int
        let journalID: String
        let entries: [Entry]
    }

    private struct RenameBatchPlan {
        var outcomes: [DocumentID: EditorDraftRelocateOutcome]
        var activeMoves: [DocumentID: DocumentID]
        var sourceDrafts: [DocumentID: EditorDraft]
    }

    private struct StagedCycleMove {
        let oldID: DocumentID
        let newID: DocumentID
        let draft: EditorDraft
        let identity: StagedIdentity?
        let tempFileName: String
        let backupFileName: String
        let targetFileName: String
    }

    // MARK: - Public Rename API

    /// Migrates a recoverable draft from `oldDocumentID` to `newDocumentID` following a rename.
    /// Crash-safe: writes and syncs the relocated draft atomically to `newDocumentID` before
    /// unlinking `oldDocumentID` and syncing the directory. Never overwrites an existing draft
    /// at `newDocumentID`.
    @discardableResult
    public func relocateDraft(
        from oldDocumentID: DocumentID,
        to newDocumentID: DocumentID,
        updatedAt: Date = Date()
    ) throws -> EditorDraftRelocateOutcome {
        try ensureDraftRecovery()

        guard Self.isValidRelativePath(newDocumentID.relativePath) else {
            throw EditorDraftStoreError.invalidDraft(.invalidDocumentID)
        }

        if oldDocumentID == newDocumentID {
            switch loadResult(for: oldDocumentID) {
            case .loaded(let existing):
                return .relocated(existing)
            case .missing:
                return .sourceNotFound
            case .invalid(let reason):
                return .invalidSourceRecord(reason)
            }
        }

        let sourceDraft: EditorDraft
        switch loadResult(for: oldDocumentID) {
        case .loaded(let loaded):
            sourceDraft = loaded
        case .missing:
            return .sourceNotFound
        case .invalid(let reason):
            return .invalidSourceRecord(reason)
        }

        switch loadResult(for: newDocumentID) {
        case .loaded(let existingDestination):
            return .destinationAlreadyHasDraft(existing: existingDestination)
        case .invalid(let reason):
            throw EditorDraftStoreError.invalidDraft(reason)
        case .missing:
            break
        }

        let relocated = try relocateLoadedDraft(
            sourceDraft,
            from: oldDocumentID,
            to: newDocumentID,
            updatedAt: updatedAt
        )
        return .relocated(relocated)
    }

    /// Applies a batch of unambiguous renames (`oldID -> newID`, e.g. `LibraryReconciliation.renamed`),
    /// handling rename chains (`A -> B, B -> C`) and cycles (`A <-> B`, `A -> B -> C -> A`) safely
    /// without clobbering drafts. Invalid duplicate targets, blocked dependencies, and invalid existing
    /// destination drafts are detected before any mutation.
    @discardableResult
    public func applyRenames(
        _ renames: [DocumentID: DocumentID],
        operationID: UUID? = nil,
        recoveringSince: Date? = nil, partial: Bool = false,
        updatedAt: Date = Date()
    ) throws -> [DocumentID: EditorDraftRelocateOutcome] {
        try ensureDraftRecovery()
        guard !renames.isEmpty else { return [:] }

        guard let operationID, let libraryID = renames.keys.first?.libraryID else {
            return try relocateBatch(renames, operationID: nil, updatedAt: updatedAt)
        }
        if partial { return try relocateBatch(renames, operationID: operationID, updatedAt: updatedAt) }
        // Keep the completed batch independent of later saves and discards. Per-file
        // receipts below bridge a crash before this final atomic write.
        let directory = try openSafeDraftsDirectoryForWrite()
        defer { _ = Darwin.close(directory) }
        let name = ".rename-" + libraryID.uuidString
        let path = draftsDirectoryURL.appendingPathComponent(name).path
        let marker = Data(operationID.uuidString.utf8)
        let previous = try AppStateFileStorage.readBoundedRegularFile(inDirectoryFD: directory, name: name,
                                                                      fullPath: path, maxBytes: marker.count)
        if previous?.data == marker { return [:] }
        var outstanding = renames
        if let recoveringSince {
            // Do not pick up a draft newly created at a reused source.
            for source in renames.keys {
                if let draft = loadDraft(for: source), draft.createdAt > recoveringSince, draft.renameReceipt == nil {
                    outstanding[source] = nil
                }
            }
        }
        let outcomes = try relocateBatch(outstanding, operationID: operationID, updatedAt: updatedAt)
        try AppStateFileStorage.writeAtomically(data: marker, inDirectoryFD: directory, targetName: name, targetPath: path,
                                                noClobber: false, operation: "record draft rename")
        return outcomes
    }

    private func relocateBatch(
        _ renames: [DocumentID: DocumentID], operationID: UUID?, updatedAt: Date
    ) throws -> [DocumentID: EditorDraftRelocateOutcome] {
        var remaining = renames
        if let operationID {
            // A cycle journal publishes the receipts together with its staged drafts.
            // For a chain, each published destination closes just its own edge.
            for (source, target) in renames {
                guard let moved = loadDraft(for: target), let receipt = moved.renameReceipt,
                      receipt.operationID == operationID else { continue }
                remaining[source] = nil
                // A destination that used to be empty can itself be a source.
                remaining[target] = nil
                if let original = loadDraft(for: source), original.renameReceipt?.operationID != operationID,
                   original.version == receipt.sourceVersion,
                   original.createdAt == moved.createdAt, original.baseRawData == moved.baseRawData,
                   original.editedText.utf8.elementsEqual(moved.editedText.utf8),
                   original.selection == moved.selection, original.baseFilesystemIdentity == moved.baseFilesystemIdentity {
                    // Copy committed, unlink interrupted. Never discard a newer draft at a reused path.
                    try discard(for: source, upToVersion: original.version)
                }
            }
        }
        var plan = try planRenameBatch(remaining)
        if plan.activeMoves.isEmpty {
            return plan.outcomes
        }

        try peelAcyclicRenameChains(
            activeMoves: &plan.activeMoves,
            sourceDrafts: plan.sourceDrafts,
            outcomes: &plan.outcomes,
            operationID: operationID, updatedAt: updatedAt
        )

        if !plan.activeMoves.isEmpty {
            try commitCycleRenames(
                activeMoves: plan.activeMoves,
                sourceDrafts: plan.sourceDrafts,
                outcomes: &plan.outcomes,
                operationID: operationID, updatedAt: updatedAt
            )
        }

        return plan.outcomes
    }

    // MARK: - Crash Recovery for Pending Cycle Journals

    func ensureDraftRecovery() throws {
        guard !hasCompletedStartupRecovery else { return }
        guard case .opened(let dirFD) = try openSafeDraftsDirectoryForCleanup() else {
            hasCompletedStartupRecovery = true
            return
        }
        defer { _ = Darwin.close(dirFD) }
        let entries = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: false)
        let hasJournal = entries.contains(where: Self.isSafeCycleJournalFileName)
        // Only stale, sweepable temps justify competing with an autosave.
        let cutoff = Date().timeIntervalSince1970 - Self.defaultStaleTempFileAge
        guard hasJournal || entries.contains(where: { (try? isStaleTemporaryFile($0, inDirectoryFD: dirFD, cutoff: cutoff)) == true }) else {
            hasCompletedStartupRecovery = true
            return
        }
        do {
            try lockDraftDirectory(dirFD)
        } catch {
            // Housekeeping can wait, but never bypass a newly published journal.
            guard !hasJournal else { throw error }
            let current = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: false)
            guard !current.contains(where: Self.isSafeCycleJournalFileName) else { throw error }
            hasCompletedStartupRecovery = true
            return
        }
        recoverPendingCycleJournals(inLockedDirectoryFD: dirFD, sweepStaleTemps: true)
        guard hasCompletedStartupRecovery else {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "recover editor drafts", underlyingDescription: "Recovery storage could not be verified."
            )
        }
    }

    func recoverPendingCycleJournals(inLockedDirectoryFD dirFD: Int32, sweepStaleTemps: Bool) {
        hasCompletedStartupRecovery = false
        let entries: [String]
        do {
            entries = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: false)
        } catch {
            return
        }

        let journalNames = entries.filter { Self.isSafeCycleJournalFileName($0) }
        for journalName in journalNames {
            guard let journal = Self.readAndValidateCycleJournal(inDirectoryFD: dirFD, fileName: journalName, directoryEntries: entries),
                  recoverSingleCycleJournal(journal, journalFileName: journalName, inDirectoryFD: dirFD) else {
                // An unreadable journal may reference any backup. Leave every temp intact for retry.
                return
            }
        }
        hasCompletedStartupRecovery = true
        if sweepStaleTemps {
            _ = try? sweepTemporaryFiles(inDirectoryFD: dirFD, entries: entries,
                                         olderThan: Self.defaultStaleTempFileAge, now: Date(), checkCancellation: false)
        }
    }

    private func cycleFile(_ name: String, inDirectoryFD dirFD: Int32) throws -> Data? {
        try AppStateFileStorage.readBoundedRegularFile(inDirectoryFD: dirFD, name: name,
                                                       fullPath: draftsDirectoryURL.appendingPathComponent(name).path, maxBytes: maxDraftFileBytes)?.data
    }

    private func cycleDigest(_ name: String, inDirectoryFD dirFD: Int32) throws -> String {
        guard let data = try cycleFile(name, inDirectoryFD: dirFD) else {
            throw EditorDraftStoreError.persistenceFailed(operation: "stage draft rename", underlyingDescription: "Missing recovery file.")
        }
        return DocumentRevisionHasher.sha256Hex(data: data)
    }

    private struct CycleRecord {
        let draft: EditorDraft
        let digest: String
    }

    private func cycleRecord(_ name: String, for entry: CycleRenameJournal.Entry, inDirectoryFD dirFD: Int32) throws -> CycleRecord? {
        guard let data = try cycleFile(name, inDirectoryFD: dirFD) else { return nil }
        let draft = try JSONDecoder().decode(EditorDraft.self, from: data)
        if let reason = validateDraft(draft, expectedDocumentID: entry.newDocumentID, expectedFileName: entry.targetFileName,
                                      allowValidatedBaseCache: false, recordMetrics: false) {
            throw EditorDraftStoreError.invalidDraft(reason)
        }
        return CycleRecord(draft: draft, digest: DocumentRevisionHasher.sha256Hex(data: data))
    }

    /// Older journals have no payload digests. Require the original source backup
    /// and compare every field carried across the rename, including exact text bytes.
    private func matchesLegacyMove(_ moved: EditorDraft, from source: CycleRenameJournal.Entry, inDirectoryFD dirFD: Int32) throws -> Bool {
        guard let original = try cycleRecord(source.backupFileName, for: source, inDirectoryFD: dirFD)?.draft else { return false }
        return moved.relocatedFrom == (original.relocatedFrom ?? source.newDocumentID)
            && moved.createdAt == original.createdAt && moved.baseRawData == original.baseRawData
            && moved.encodingProfile == original.encodingProfile && moved.baseFilesystemIdentity == original.baseFilesystemIdentity
            && moved.selection == original.selection && moved.editedText.utf8.elementsEqual(original.editedText.utf8)
            && (moved.renameReceipt == nil || moved.renameReceipt?.sourceVersion == original.version)
    }

    private func recoverSingleCycleJournal(
        _ journal: CycleRenameJournal,
        journalFileName: String,
        inDirectoryFD dirFD: Int32,
        forceRollback: Bool = false
    ) -> Bool {
        // Validate the whole permutation before changing any target, including on
        // runtime rollback. A version alone never identifies a staged payload.
        let byDestination = Dictionary(uniqueKeysWithValues: journal.entries.map { ($0.newDocumentID, $0) })
        var pending: [CycleRenameJournal.Entry] = []
        var restore: [CycleRenameJournal.Entry] = []
        var rollback = forceRollback
        do {
            for entry in journal.entries {
                let backup = try cycleRecord(entry.backupFileName, for: entry, inDirectoryFD: dirFD)
                let target = try cycleRecord(entry.targetFileName, for: entry, inDirectoryFD: dirFD)
                let stage = try cycleRecord(entry.tempFileName, for: entry, inDirectoryFD: dirFD)
                if let backup {
                    guard backup.draft.version < entry.relocatedVersion,
                          journal.schemaVersion == 1 || backup.digest == entry.originalDigest else { return false }
                } else {
                    // A previous rollback may have consumed this backup.
                    guard let target, target.digest == entry.originalDigest else { return false }
                    rollback = true
                }

                let committed = target?.draft.version == entry.relocatedVersion
                if !committed, let target {
                    guard target.digest == (entry.originalDigest ?? backup?.digest) else { return false }
                }
                if let moved = stage ?? (committed ? target : nil) {
                    guard moved.draft.version == entry.relocatedVersion else { return false }
                    if journal.schemaVersion == 1 {
                        guard let source = byDestination[entry.oldDocumentID],
                              try matchesLegacyMove(moved.draft, from: source, inDirectoryFD: dirFD) else { return false }
                    } else if moved.digest != entry.stagedDigest { return false }
                    if committed {
                        guard target?.digest == moved.digest else { return false }
                    } else { pending.append(entry) }
                } else { rollback = true }
                if committed || target == nil { restore.append(entry) }
            }
        } catch { return false }

        if rollback {
            for entry in restore {
                guard Darwin.renameat(dirFD, entry.backupFileName, dirFD, entry.targetFileName) == 0 else { return false }
            }
        } else {
            for entry in pending {
                guard Darwin.renameat(dirFD, entry.tempFileName, dirFD, entry.targetFileName) == 0 else { return false }
            }
        }
        return finalizeRecovery(journal, journalFileName: journalFileName, inDirectoryFD: dirFD, committed: !rollback)
    }

    private func finalizeRecovery(
        _ journal: CycleRenameJournal, journalFileName: String, inDirectoryFD dirFD: Int32, committed: Bool
    ) -> Bool {
        guard (try? syncDirectoryDescriptor(dirFD)) != nil,
              Darwin.unlinkat(dirFD, journalFileName, 0) == 0 || errno == ENOENT,
              (try? syncDirectoryDescriptor(dirFD)) != nil else { return false }

        for entry in journal.entries {
            // rename is a no-op when backup and untouched target are hard links to the same inode.
            _ = Darwin.unlinkat(dirFD, entry.backupFileName, 0)
            _ = Darwin.unlinkat(dirFD, entry.tempFileName, 0)
            metadataCacheByFileName.removeValue(forKey: entry.targetFileName)
            evictValidatedBase(for: entry.newDocumentID)
            if committed { recordHighWater(entry.relocatedVersion, for: entry.newDocumentID) }
        }
        try? syncDirectoryDescriptor(dirFD)
        return true
    }

    nonisolated static func readAndValidateCycleJournal(
        inDirectoryFD dirFD: Int32,
        fileName: String, directoryEntries: [String]
    ) -> CycleRenameJournal? {
        guard isSafeCycleJournalFileName(fileName) else {
            return nil
        }

        let fd = Darwin.openat(dirFD, fileName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            return nil
        }
        defer { _ = Darwin.close(fd) }

        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0,
              (fst.st_mode & S_IFMT) == S_IFREG,
              fst.st_size > 0,
              fst.st_size <= Int64(maxCycleJournalBytes) else {
            return nil
        }

        guard case .success(let data) = readBoundedData(from: fd, maxBytes: maxCycleJournalBytes),
              !data.isEmpty,
              let journal = try? JSONDecoder().decode(CycleRenameJournal.self, from: data) else {
            return nil
        }

        guard journal.schemaVersion == 1 || journal.schemaVersion == CycleRenameJournal.currentSchemaVersion,
              UUID(uuidString: journal.journalID) != nil,
              fileName == ".draft.cycle-journal.\(journal.journalID).json",
              !journal.entries.isEmpty else {
            return nil
        }

        // A beta journal must replay against its original slots before any migration.
        let canonical = journal.entries.allSatisfy { draftFileName(for: $0.newDocumentID) == $0.targetFileName }
        let slot = canonical ? draftFileName(for:) : betaFileName(for:)
        var seenTargets = Set<String>()
        var sources = Set<String>()
        var destinations = Set<DocumentID>()
        for (index, entry) in journal.entries.enumerated() {
            guard entry.relocatedVersion >= 1,
                  journal.schemaVersion == 1 ? (entry.originalDigest == nil && entry.stagedDigest == nil)
                  : (entry.originalDigest != nil && entry.stagedDigest != nil),
                  isValidRelativePath(entry.oldDocumentID.relativePath),
                  isValidRelativePath(entry.newDocumentID.relativePath),
                  parseCanonicalDraftFileName(entry.targetFileName) != nil,
                  slot(entry.newDocumentID) == entry.targetFileName,
                  entry.tempFileName == ".draft.stage.\(journal.journalID).\(index).tmp",
                  entry.backupFileName == ".draft.backup.\(journal.journalID).\(index).tmp",
                  destinations.insert(entry.newDocumentID).inserted,
                  seenTargets.insert(entry.targetFileName).inserted,
                  sources.insert(slot(entry.oldDocumentID)).inserted else {
                return nil
            }
        }
        guard sources == seenTargets else { return nil }

        // Removing a whole disjoint cycle still leaves a permutation. Every surviving
        // stage and backup for this transaction must also belong to the manifest.
        let referenced = Set(journal.entries.flatMap { [$0.tempFileName, $0.backupFileName] })
        for name in directoryEntries where name.hasPrefix(".draft.stage.\(journal.journalID).") ||
            name.hasPrefix(".draft.backup.\(journal.journalID).") {
            guard referenced.contains(name) else { return nil }
        }
        return journal
    }

    // MARK: - Rename Batch Planning & Execution

    private func planRenameBatch(_ renames: [DocumentID: DocumentID]) throws -> RenameBatchPlan {
        let sortedOldIDs = Self.sortDocumentIDs(renames.keys)
        var outcomes: [DocumentID: EditorDraftRelocateOutcome] = [:]
        var activeMoves: [DocumentID: DocumentID] = [:]
        var sourceDrafts: [DocumentID: EditorDraft] = [:]
        var inspectedDisk: [DocumentID: EditorDraftLoadResult] = [:]

        for oldID in sortedOldIDs {
            guard let newID = renames[oldID] else { continue }
            let result = loadResult(for: oldID)
            inspectedDisk[oldID] = result
            switch result {
            case .missing:
                outcomes[oldID] = .sourceNotFound
            case .invalid(let reason):
                outcomes[oldID] = .invalidSourceRecord(reason)
            case .loaded(let draft):
                guard Self.isValidRelativePath(newID.relativePath) else {
                    throw EditorDraftStoreError.invalidDraft(.invalidDocumentID)
                }
                sourceDrafts[oldID] = draft
                if oldID == newID {
                    outcomes[oldID] = .relocated(draft)
                } else {
                    activeMoves[oldID] = newID
                }
            }
        }

        // Detect invalid duplicate targets before any mutation. All sources claiming the same
        // destination are blocked and left intact so no partial cycle or chain can clobber them.
        var claimantsByDestination: [DocumentID: [DocumentID]] = [:]
        for oldID in Self.sortDocumentIDs(activeMoves.keys) {
            guard let newID = activeMoves[oldID] else { continue }
            claimantsByDestination[newID, default: []].append(oldID)
        }

        var duplicateBlockedByDestination: [DocumentID: [DocumentID]] = [:]
        for newID in Self.sortDocumentIDs(claimantsByDestination.keys) {
            guard let claimants = claimantsByDestination[newID], claimants.count > 1 else {
                continue
            }
            duplicateBlockedByDestination[newID] = claimants
            for oldID in claimants {
                activeMoves.removeValue(forKey: oldID)
            }
        }

        // Propagate blocked dependencies in a fixed-point pass and fail closed on any invalid
        // existing destination record before mutating a single file.
        var changed = true
        while changed {
            changed = false
            for oldID in Self.sortDocumentIDs(activeMoves.keys) {
                guard let newID = activeMoves[oldID] else { continue }
                if activeMoves[newID] != nil {
                    continue
                }
                if let stationarySource = sourceDrafts[newID] {
                    outcomes[oldID] = .destinationAlreadyHasDraft(existing: stationarySource)
                    activeMoves.removeValue(forKey: oldID)
                    changed = true
                    continue
                }
                let destinationResult = cachedDestinationLoad(for: newID, cache: &inspectedDisk)
                switch destinationResult {
                case .loaded(let existing):
                    outcomes[oldID] = .destinationAlreadyHasDraft(existing: existing)
                    activeMoves.removeValue(forKey: oldID)
                    changed = true
                case .invalid(let reason):
                    throw EditorDraftStoreError.invalidDraft(reason)
                case .missing:
                    break
                }
            }
        }

        // Report conflict outcomes for every duplicate-target claimant after stationary blocks settle.
        for newID in Self.sortDocumentIDs(duplicateBlockedByDestination.keys) {
            guard let claimants = duplicateBlockedByDestination[newID] else { continue }
            let existingAtDestination: EditorDraft?
            if activeMoves[newID] != nil {
                existingAtDestination = nil
            } else if let stationarySource = sourceDrafts[newID] {
                existingAtDestination = stationarySource
            } else {
                switch cachedDestinationLoad(for: newID, cache: &inspectedDisk) {
                case .loaded(let existing):
                    existingAtDestination = existing
                case .invalid(let reason):
                    throw EditorDraftStoreError.invalidDraft(reason)
                case .missing:
                    existingAtDestination = nil
                }
            }

            for oldID in claimants {
                if let existingAtDestination {
                    outcomes[oldID] = .destinationAlreadyHasDraft(existing: existingAtDestination)
                } else if let otherID = claimants.first(where: { $0 != oldID }),
                          let conflictingDraft = sourceDrafts[otherID] {
                    outcomes[oldID] = .destinationAlreadyHasDraft(existing: conflictingDraft)
                }
            }
        }

        return RenameBatchPlan(
            outcomes: outcomes,
            activeMoves: activeMoves,
            sourceDrafts: sourceDrafts
        )
    }

    private func cachedDestinationLoad(
        for documentID: DocumentID,
        cache: inout [DocumentID: EditorDraftLoadResult]
    ) -> EditorDraftLoadResult {
        if let cached = cache[documentID] {
            return cached
        }
        let loaded = loadResult(for: documentID)
        cache[documentID] = loaded
        return loaded
    }

    private func peelAcyclicRenameChains(
        activeMoves: inout [DocumentID: DocumentID],
        sourceDrafts: [DocumentID: EditorDraft],
        outcomes: inout [DocumentID: EditorDraftRelocateOutcome],
        operationID: UUID? = nil,
        updatedAt: Date
    ) throws {
        var peeled = true
        while peeled {
            peeled = false
            let tailSources = Self.sortDocumentIDs(
                activeMoves.keys.filter { oldID in
                    guard let newID = activeMoves[oldID] else { return false }
                    return activeMoves[newID] == nil
                }
            )

            for oldID in tailSources {
                guard let newID = activeMoves[oldID],
                      let sourceDraft = sourceDrafts[oldID] else { continue }
                let relocated = try relocateLoadedDraft(
                    sourceDraft,
                    from: oldID,
                    to: newID,
                    operationID: operationID, updatedAt: updatedAt
                )
                outcomes[oldID] = .relocated(relocated)
                activeMoves.removeValue(forKey: oldID)
                peeled = true
            }
        }
    }

    /// Commits remaining disjoint cycles (`A <-> B`, `A -> B -> C -> A`, etc.).
    ///
    /// Durability & crash-recovery protocol:
    /// - Phase 1: Preserve backups of all cycle targets and stage all relocated payloads (`fsync`ed),
    ///   then `fsync` the `Drafts` directory.
    /// - Phase 1b: Atomically persist and `fsync` a `CycleRenameJournal` manifest (plus directory `fsync`)
    ///   BEFORE any canonical target slot is modified.
    /// - Phase 2: Commit staged renames via `renameat`, then `fsync` the `Drafts` directory. On in-process
    ///   error, roll back all overwritten slots from their backups before cleaning up the journal.
    ///   On crash or power loss at any point in Phase 2, restart recovery deterministically rolls forward
    ///   (or rolls back from backups) using the journal so no draft is lost.
    /// - Phase 3: Unlink the journal FIRST (plus directory `fsync`), then unlink backups (plus directory
    ///   `fsync`), refresh metadata cache, and record monotonic version floors.
    private func commitCycleRenames(
        activeMoves: [DocumentID: DocumentID],
        sourceDrafts: [DocumentID: EditorDraft],
        outcomes: inout [DocumentID: EditorDraftRelocateOutcome],
        operationID: UUID? = nil,
        updatedAt: Date
    ) throws {
        let dirFD = try openSafeDraftsDirectoryForWrite()
        defer { _ = Darwin.close(dirFD) }

        try lockDraftDirectory(dirFD)
        let cycleKeys = Self.sortDocumentIDs(activeMoves.keys)
        let journalID = UUID().uuidString.lowercased()
        let journalTempName = ".draft.cycle-journal.\(journalID).tmp"
        let journalFileName = ".draft.cycle-journal.\(journalID).json"

        let journal: CycleRenameJournal
        var staged: [StagedCycleMove] = []
        staged.reserveCapacity(cycleKeys.count)

        // Phase 1: Preserve backups of all cycle targets and stage all new files before touching targets.
        do {
            for (index, oldID) in cycleKeys.enumerated() {
                guard let newID = activeMoves[oldID],
                      let sourceDraft = sourceDrafts[oldID] else { continue }
                let targetFileName = Self.draftFileName(for: newID)
                try verifyTargetSlotWritable(named: targetFileName, inDirectoryFD: dirFD)
                let relocated = makeRelocatedDraft(
                    from: sourceDraft,
                    oldID: oldID,
                    newID: newID,
                    operationID: operationID, updatedAt: updatedAt
                )
                guard relocated.version > (sourceDrafts[newID]?.version ?? 0) else {
                    throw EditorDraftStoreError.invalidDraft(.invalidVersion)
                }
                let backupFileName = ".draft.backup.\(journalID).\(index).tmp"
                try preserveCycleTargetBackup(
                    targetFileName: targetFileName,
                    backupFileName: backupFileName,
                    inDirectoryFD: dirFD
                )
                let tempFileName = ".draft.stage.\(journalID).\(index).tmp"
                do {
                    let identity = try stageDraftTempFile(relocated, fileName: tempFileName, inDirectoryFD: dirFD)
                    staged.append(
                        StagedCycleMove(
                            oldID: oldID,
                            newID: newID,
                            draft: relocated, identity: identity,
                            tempFileName: tempFileName,
                            backupFileName: backupFileName,
                            targetFileName: targetFileName
                        )
                    )
                } catch {
                    _ = Darwin.unlinkat(dirFD, backupFileName, 0)
                    throw error
                }
            }

            try syncDirectoryDescriptor(dirFD)

            // Phase 1b: Durably persist the cycle journal before any destructive target rename.
            journal = CycleRenameJournal(
                schemaVersion: CycleRenameJournal.currentSchemaVersion,
                journalID: journalID,
                entries: try staged.map {
                    CycleRenameJournal.Entry(
                        oldDocumentID: $0.oldID,
                        newDocumentID: $0.newID,
                        targetFileName: $0.targetFileName,
                        tempFileName: $0.tempFileName,
                        backupFileName: $0.backupFileName,
                        relocatedVersion: $0.draft.version,
                        originalDigest: try cycleDigest($0.backupFileName, inDirectoryFD: dirFD),
                        stagedDigest: try cycleDigest($0.tempFileName, inDirectoryFD: dirFD)
                    )
                }
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let journalData: Data
            do {
                journalData = try encoder.encode(journal)
            } catch {
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "encode cycle rename journal",
                    underlyingDescription: error.localizedDescription
                )
            }
            guard journalData.count <= Self.maxCycleJournalBytes else {
                throw EditorDraftStoreError.persistenceFailed(operation: "stage cycle rename journal",
                                                              underlyingDescription: "Journal exceeds the recovery size limit.")
            }
            try writeStagedFile(
                journalData,
                fileName: journalTempName,
                inDirectoryFD: dirFD,
                operationSubject: "cycle rename journal"
            )
            if Darwin.renameat(dirFD, journalTempName, dirFD, journalFileName) != 0 {
                let err = errno
                _ = Darwin.unlinkat(dirFD, journalTempName, 0)
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "commit cycle rename journal",
                    underlyingDescription: Self.posixErrorDescription(err)
                )
            }
            try syncDirectoryDescriptor(dirFD)
        } catch {
            _ = Darwin.unlinkat(dirFD, journalTempName, 0)
            _ = Darwin.unlinkat(dirFD, journalFileName, 0)
            for entry in staged {
                _ = Darwin.unlinkat(dirFD, entry.tempFileName, 0)
                _ = Darwin.unlinkat(dirFD, entry.backupFileName, 0)
            }
            try? syncDirectoryDescriptor(dirFD)
            throw error
        }

        hasCompletedStartupRecovery = false
        // Phase 2: Commit staged renames; roll back all already-overwritten slots on runtime error.
        if let crashAfter = cycleCrashAfterRenamesForTesting, crashAfter == 0 {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "simulated cycle commit crash",
                underlyingDescription: "injected crash after 0 cycle renames"
            )
        }

        var committedCount = 0
        for index in staged.indices {
            let entry = staged[index]
            let renameError = performCycleRename(
                index: index,
                dirFD: dirFD,
                fromName: entry.tempFileName,
                toName: entry.targetFileName
            )
            if renameError != 0 {
                hasCompletedStartupRecovery = recoverSingleCycleJournal(journal, journalFileName: journalFileName, inDirectoryFD: dirFD, forceRollback: true)
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "rename staged cycle draft",
                    underlyingDescription: Self.posixErrorDescription(renameError)
                )
            }
            committedCount += 1

            if let crashAfter = cycleCrashAfterRenamesForTesting, committedCount == crashAfter {
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "simulated cycle commit crash",
                    underlyingDescription: "injected crash after \(committedCount) cycle renames"
                )
            }
        }

        try syncDirectoryDescriptor(dirFD)

        // Phase 3: Finalize — unlink journal FIRST and sync directory before removing backups.
        if Darwin.unlinkat(dirFD, journalFileName, 0) != 0 {
            let err = errno
            if err != ENOENT {
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "remove cycle rename journal",
                    underlyingDescription: Self.posixErrorDescription(err)
                )
            }
        }
        try syncDirectoryDescriptor(dirFD)

        hasCompletedStartupRecovery = true
        for entry in staged {
            _ = Darwin.unlinkat(dirFD, entry.backupFileName, 0)
            cacheValidDraftMetadata(entry.draft, stagedIdentity: entry.identity, fileName: entry.targetFileName, inDirectoryFD: dirFD)
            evictValidatedBase(for: entry.oldID)
            evictValidatedBase(for: entry.newID)
            recordHighWater(entry.draft.version, for: entry.newID)
            outcomes[entry.oldID] = .relocated(entry.draft)
        }
        try? syncDirectoryDescriptor(dirFD)
    }

    private func preserveCycleTargetBackup(
        targetFileName: String,
        backupFileName: String,
        inDirectoryFD dirFD: Int32
    ) throws {
        if Darwin.linkat(dirFD, targetFileName, dirFD, backupFileName, 0) == 0 {
            return
        }

        let err = errno
        if err == ENOTSUP || err == EPERM || err == EXDEV || err == EMLINK || err == EOPNOTSUPP {
            try copyRegularFileWithFsync(
                inDirectoryFD: dirFD,
                fromName: targetFileName,
                toName: backupFileName
            )
            return
        }

        throw EditorDraftStoreError.persistenceFailed(
            operation: "preserve cycle draft backup",
            underlyingDescription: Self.posixErrorDescription(err)
        )
    }

    private func performCycleRename(
        index: Int,
        dirFD: Int32,
        fromName: String,
        toName: String
    ) -> Int32 {
        if let cycleRenameOperation {
            let fromPath = draftsDirectoryURL.appendingPathComponent(fromName, isDirectory: false).path
            let toPath = draftsDirectoryURL.appendingPathComponent(toName, isDirectory: false).path
            return cycleRenameOperation(index, fromPath, toPath)
        }
        return Darwin.renameat(dirFD, fromName, dirFD, toName) == 0 ? 0 : errno
    }

    private func relocateLoadedDraft(
        _ sourceDraft: EditorDraft,
        from oldDocumentID: DocumentID,
        to newDocumentID: DocumentID,
        operationID: UUID? = nil,
        updatedAt: Date
    ) throws -> EditorDraft {
        let relocated = makeRelocatedDraft(
            from: sourceDraft,
            oldID: oldDocumentID,
            newID: newDocumentID,
            operationID: operationID, updatedAt: updatedAt
        )
        let newFileName = Self.draftFileName(for: newDocumentID)
        try writeDraftAtomically(relocated, toFileName: newFileName)
        recordHighWater(relocated.version, for: newDocumentID)
        evictValidatedBase(for: oldDocumentID)
        evictValidatedBase(for: newDocumentID)

        let oldFileName = Self.draftFileName(for: oldDocumentID)
        let oldURL = draftsDirectoryURL.appendingPathComponent(oldFileName, isDirectory: false)
        try beforeRenameUnlink?()
        try removeRegularDraftFile(named: oldFileName, fullPath: oldURL.path)
        return relocated
    }

    private func makeRelocatedDraft(
        from sourceDraft: EditorDraft,
        oldID: DocumentID,
        newID: DocumentID,
        operationID: UUID? = nil,
        updatedAt: Date
    ) -> EditorDraft {
        let destFloor = max(versionHighWaterByDocumentID[newID] ?? 0, sourceDraft.version)
        let relocatedVersion = destFloor == UInt64.max ? UInt64.max : destFloor + 1
        var moved = EditorDraft(
            documentID: newID,
            baseRawData: sourceDraft.baseRawData,
            baseRevision: sourceDraft.baseRevision,
            encodingProfile: sourceDraft.encodingProfile,
            editedText: sourceDraft.editedText,
            selection: sourceDraft.selection,
            version: relocatedVersion,
            createdAt: sourceDraft.createdAt,
            updatedAt: updatedAt,
            baseFilesystemIdentity: sourceDraft.baseFilesystemIdentity,
            relocatedFrom: sourceDraft.relocatedFrom ?? oldID,
            schemaVersion: EditorDraft.currentSchemaVersion
        )
        moved.renameReceipt = operationID.map { .init(operationID: $0, sourceVersion: sourceDraft.version) }
        return moved
    }

    // MARK: - Rename Discovery (Pinned Directory FD)

    func findUniqueRenamedDraft(
        for documentID: DocumentID,
        filesystemIdentity: FilesystemIdentity
    ) -> EditorDraft? {
        guard case .opened(let dirFD) = Self.openSafeDirectory(atPath: draftsDirectoryURL.path) else {
            return nil
        }
        defer { _ = Darwin.close(dirFD) }

        let entries: [String]
        do {
            entries = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: false)
        } catch {
            return nil
        }

        let libraryPrefix = Self.libraryFilePrefix(for: documentID.libraryID)
        let selfFileName = Self.draftFileName(for: documentID)
        var libraryEntries: [String] = []
        var liveLibraryEntrySet = Set<String>()
        for entry in entries {
            guard entry.hasSuffix(".draft.json"),
                  !entry.hasPrefix("."),
                  entry.hasPrefix(libraryPrefix) else {
                continue
            }
            liveLibraryEntrySet.insert(entry)
            if entry != selfFileName {
                libraryEntries.append(entry)
            }
        }

        pruneStaleCacheEntries(withPrefix: libraryPrefix, keeping: liveLibraryEntrySet)

        guard !libraryEntries.isEmpty else {
            return nil
        }

        var matchedCandidates: [(documentID: DocumentID, loadedDraft: EditorDraft?)] = []
        for entry in libraryEntries {
            var st = stat()
            guard Darwin.fstatat(dirFD, entry, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG,
                  st.st_size > 0,
                  st.st_size <= Int64(maxDraftFileBytes) else {
                metadataCacheByFileName.removeValue(forKey: entry)
                continue
            }

            let signature = FileStatSignature(st)
            if let cached = metadataCacheByFileName[entry], cached.signature == signature {
                if case .valid(let summary) = cached.status {
                    recordHighWater(summary.version, for: summary.documentID)
                    if summary.documentID != documentID,
                       summary.baseFilesystemIdentity == filesystemIdentity {
                        matchedCandidates.append((summary.documentID, nil))
                    }
                }
                continue
            }

            if case .loaded(let draft) = readDraftFile(
                inDirectoryFD: dirFD,
                fileName: entry,
                expectedDocumentID: nil,
                expectedSlotFileName: entry,
                recordMetrics: true
            ) {
                recordHighWater(draft.version, for: draft.documentID)
                if draft.documentID != documentID,
                   draft.baseFilesystemIdentity == filesystemIdentity {
                    matchedCandidates.append((draft.documentID, draft))
                }
            }
        }

        guard matchedCandidates.count == 1, let match = matchedCandidates.first else {
            return nil
        }
        if let alreadyLoaded = match.loadedDraft {
            return alreadyLoaded
        }
        guard case .loaded(let loaded) = loadResult(for: match.documentID),
              loaded.baseFilesystemIdentity == filesystemIdentity else {
            return nil
        }
        return loaded
    }
}
