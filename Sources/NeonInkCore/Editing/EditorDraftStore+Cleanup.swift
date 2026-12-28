import Darwin
import Foundation

extension EditorDraftStore {
    private struct DraftCleanupHeader: Decodable {
        let schemaVersion: Int
        let documentID: DocumentID
        let version: UInt64
    }

    private enum CleanupSlotProbe {
        case safeToUnlink
        case skipMissing
        case skipRetainedMismatch
        case unsafeNonRegular
    }

    // MARK: - Library Cleanup & Stale Temp Sweeping

    /// Removes all owned canonical regular draft files belonging to `libraryID` inside the real
    /// `Drafts` directory, including corrupted or oversized canonical regular slots for that
    /// explicitly removed library.
    ///
    /// Also removes verified, unjournaled cycle backups and stages for this library.
    /// Leaves drafts for other libraries, malformed/unrecognized files, other temps, symlinks, and
    /// directories untouched, preserves monotonic version floors for delayed writes, checks task
    /// cancellation, syncs the `Drafts` directory on mutation, and surfaces directory/slot safety
    /// or I/O errors.
    @discardableResult
    public func purgeLibrary(_ libraryID: UUID) throws -> Int {
        try cleanupCanonicalDraftSlots(
            shouldRemoveLibrary: { $0 == libraryID },
            retainedLibraryIDs: nil
        )
    }

    /// Removes owned canonical regular draft files belonging to libraries not in `allowedLibraryIDs`
    /// inside the real `Drafts` directory.
    ///
    /// Retained libraries in `allowedLibraryIDs` are skipped strictly by their canonical filename
    /// UUID prefix before any file stat, read, or body decode. Non-canonical, temporary, and
    /// unrecognized files, as well as symlinks and directories, are never unlinked or traversed.
    /// Preserves monotonic version floors for delayed writes, checks task cancellation, syncs the
    /// `Drafts` directory on mutation, and surfaces directory/slot safety or I/O errors.
    @discardableResult
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws -> Int {
        try cleanupCanonicalDraftSlots(
            shouldRemoveLibrary: { !allowedLibraryIDs.contains($0) },
            retainedLibraryIDs: allowedLibraryIDs
        )
    }

    /// Sweeps stale store-owned temporary files (`.draft.*.tmp`) older than `minimumAge` inside
    /// the real `Drafts` directory, first resolving any pending crash-recovery cycle journals so
    /// recoverable staging/backup files are never discarded. Refuses symlinked directories and
    /// never unlinks symlinks, directories, or canonical draft files.
    @discardableResult
    public func sweepStaleTemporaryFiles(
        olderThan minimumAge: TimeInterval = EditorDraftStore.defaultStaleTempFileAge,
        now: Date = Date()
    ) throws -> Int {
        try Task.checkCancellation()

        let dirFD: Int32
        switch try openSafeDraftsDirectoryForCleanup() {
        case .missing:
            return 0
        case .opened(let openedFD):
            dirFD = openedFD
        }
        defer { _ = Darwin.close(dirFD) }

        guard (try? lockDraftDirectory(dirFD)) != nil else {
            hasCompletedStartupRecovery = false
            return 0
        }
        recoverPendingCycleJournals(inLockedDirectoryFD: dirFD, sweepStaleTemps: false)

        guard hasCompletedStartupRecovery else { return 0 }
        let entries = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: true)
        return try sweepTemporaryFiles(inDirectoryFD: dirFD, entries: entries,
                                       olderThan: minimumAge, now: now, checkCancellation: true)
    }

    func isStaleTemporaryFile(_ entry: String, inDirectoryFD dirFD: Int32, cutoff: TimeInterval) throws -> Bool {
        // Only a verified transaction can establish that its recovery files are expendable.
        guard Self.isOwnedTempFileName(entry), !entry.hasPrefix(".draft.backup."), !entry.hasPrefix(".draft.stage.") else {
            return false
        }

        var st = stat()
        if Darwin.fstatat(dirFD, entry, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = errno
            if err == ENOENT {
                return false
            }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "inspect temporary draft file",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return false
        }

        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        return mtime <= cutoff
    }

    func sweepTemporaryFiles(inDirectoryFD dirFD: Int32, entries: [String],
                             olderThan minimumAge: TimeInterval, now: Date, checkCancellation: Bool) throws -> Int {
        let cutoff = now.timeIntervalSince1970 - max(0, minimumAge)
        var removedCount = 0
        var synced = false
        defer {
            if !synced, removedCount > 0 { try? syncDirectoryDescriptor(dirFD) }
        }

        for entry in entries {
            if checkCancellation { try Task.checkCancellation() }
            guard try isStaleTemporaryFile(entry, inDirectoryFD: dirFD, cutoff: cutoff) else { continue }

            if Darwin.unlinkat(dirFD, entry, 0) != 0 {
                let err = errno
                if err == ENOENT {
                    continue
                }
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "remove stale temporary draft file",
                    underlyingDescription: Self.posixErrorDescription(err)
                )
            }
            removedCount += 1
        }

        if removedCount > 0 { try syncDirectoryDescriptor(dirFD) }
        synced = true
        return removedCount
    }

    private static func isCycleArtifact(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 6, parts[0].isEmpty, parts[1] == "draft",
              parts[2] == "backup" || parts[2] == "stage", parts[5] == "tmp",
              let id = UUID(uuidString: String(parts[3])), id.uuidString.lowercased() == parts[3],
              let index = Int(parts[4]), index >= 0, String(index) == parts[4] else { return false }
        return true
    }

    private func cleanupCanonicalDraftSlots(
        shouldRemoveLibrary: (UUID) -> Bool,
        retainedLibraryIDs: Set<UUID>?
    ) throws -> Int {
        try Task.checkCancellation()

        let dirFD: Int32
        switch try openSafeDraftsDirectoryForCleanup() {
        case .missing:
            pruneCachedMetadata(matching: shouldRemoveLibrary)
            evictValidatedBases(matching: shouldRemoveLibrary)
            return 0
        case .opened(let openedFD):
            dirFD = openedFD
        }
        defer { _ = Darwin.close(dirFD) }

        try lockDraftDirectory(dirFD)
        if !hasCompletedStartupRecovery {
            recoverPendingCycleJournals(inLockedDirectoryFD: dirFD, sweepStaleTemps: false)
        }

        let entries = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: true)
        guard hasCompletedStartupRecovery, !entries.contains(where: Self.isSafeCycleJournalFileName) else {
            throw EditorDraftStoreError.persistenceFailed(operation: "clean up drafts", underlyingDescription: "A renamed file still needs recovery.")
        }
        var candidateSlots: [(fileName: String, libraryID: UUID?)] = []
        for entry in entries {
            try Task.checkCancellation()
            if entry.hasPrefix(".rename-"), let id = UUID(uuidString: String(entry.dropFirst(8))),
               entry == ".rename-" + id.uuidString, shouldRemoveLibrary(id) {
                try removeRegularDraftFile(named: entry, fullPath: draftsDirectoryURL.appendingPathComponent(entry).path)
                continue
            }
            if retainedLibraryIDs == nil, Self.isCycleArtifact(entry) {
                candidateSlots.append((entry, nil))
                continue
            }
            guard let slotLibraryID = Self.parseCanonicalDraftFileName(entry),
                  shouldRemoveLibrary(slotLibraryID) else {
                continue
            }
            candidateSlots.append((fileName: entry, libraryID: slotLibraryID))
        }

        var removedCount = 0
        var synced = false
        defer {
            if !synced, removedCount > 0 { try? syncDirectoryDescriptor(dirFD) }
        }
        var firstError: Error?

        for candidate in candidateSlots {
            try Task.checkCancellation()
            let fileName = candidate.fileName
            let slotURL = draftsDirectoryURL.appendingPathComponent(fileName, isDirectory: false)

            var st = stat()
            if Darwin.fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                let err = errno
                if err == ENOENT {
                    metadataCacheByFileName.removeValue(forKey: fileName)
                    continue
                }
                if firstError == nil {
                    firstError = EditorDraftStoreError.persistenceFailed(
                        operation: "inspect draft file before removal",
                        underlyingDescription: Self.posixErrorDescription(err)
                    )
                }
                continue
            }

            guard (st.st_mode & S_IFMT) == S_IFREG else {
                if candidate.libraryID == nil { continue }
                metadataCacheByFileName.removeValue(forKey: fileName)
                if firstError == nil {
                    firstError = EditorDraftStoreError.unsafeTargetFile(path: slotURL.path)
                }
                continue
            }

            if let slotLibraryID = candidate.libraryID {
                let probe = try probeCleanupSlotForVersionFloor(
                    inDirectoryFD: dirFD,
                    fileName: fileName,
                    slotLibraryID: slotLibraryID,
                    entryStat: st,
                    retainedLibraryIDs: retainedLibraryIDs
                )
                switch probe {
                case .skipMissing:
                    metadataCacheByFileName.removeValue(forKey: fileName)
                    continue
                case .skipRetainedMismatch:
                    continue
                case .unsafeNonRegular:
                    metadataCacheByFileName.removeValue(forKey: fileName)
                    if firstError == nil {
                        firstError = EditorDraftStoreError.unsafeTargetFile(path: slotURL.path)
                    }
                    continue
                case .safeToUnlink:
                    break
                }

            } else {
                // Orphans carry no library prefix. Only explicit removal and a
                // fully validated payload establish authority to delete one.
                guard case .loaded(let draft) = readDraftFile(inDirectoryFD: dirFD, fileName: fileName,
                                                              expectedDocumentID: nil, expectedSlotFileName: nil, recordMetrics: false),
                    shouldRemoveLibrary(draft.documentID.libraryID) else { continue }
                recordHighWater(draft.version, for: draft.documentID)
            }

            var preUnlinkStat = stat()
            if Darwin.fstatat(dirFD, fileName, &preUnlinkStat, AT_SYMLINK_NOFOLLOW) != 0 {
                let err = errno
                if err == ENOENT {
                    metadataCacheByFileName.removeValue(forKey: fileName)
                    continue
                }
                if firstError == nil {
                    firstError = EditorDraftStoreError.persistenceFailed(
                        operation: "inspect draft file before removal",
                        underlyingDescription: Self.posixErrorDescription(err)
                    )
                }
                continue
            }
            guard (preUnlinkStat.st_mode & S_IFMT) == S_IFREG else {
                metadataCacheByFileName.removeValue(forKey: fileName)
                if firstError == nil {
                    firstError = EditorDraftStoreError.unsafeTargetFile(path: slotURL.path)
                }
                continue
            }

            guard FileStatSignature(preUnlinkStat) == FileStatSignature(st) else {
                throw EditorDraftStoreError.persistenceFailed(operation: "clean up drafts", underlyingDescription: "A draft changed during removal.")
            }
            if Darwin.unlinkat(dirFD, fileName, 0) != 0 {
                let err = errno
                if err == ENOENT {
                    metadataCacheByFileName.removeValue(forKey: fileName)
                    continue
                }
                if firstError == nil {
                    var postStat = stat()
                    if Darwin.fstatat(dirFD, fileName, &postStat, AT_SYMLINK_NOFOLLOW) == 0,
                       (postStat.st_mode & S_IFMT) != S_IFREG {
                        firstError = EditorDraftStoreError.unsafeTargetFile(path: slotURL.path)
                    } else {
                        firstError = EditorDraftStoreError.persistenceFailed(
                            operation: "remove draft file",
                            underlyingDescription: Self.posixErrorDescription(err)
                        )
                    }
                }
                continue
            }

            metadataCacheByFileName.removeValue(forKey: fileName)
            removedCount += 1
        }

        evictValidatedBases(matching: shouldRemoveLibrary)

        if let firstError {
            throw firstError
        }
        if removedCount > 0 { try syncDirectoryDescriptor(dirFD) }
        synced = true
        return removedCount
    }

    private func probeCleanupSlotForVersionFloor(
        inDirectoryFD dirFD: Int32,
        fileName: String,
        slotLibraryID: UUID,
        entryStat: stat,
        retainedLibraryIDs: Set<UUID>?
    ) throws -> CleanupSlotProbe {
        let signature = FileStatSignature(entryStat)
        if let cached = metadataCacheByFileName[fileName], cached.signature == signature {
            switch cached.status {
            case .valid(let summary):
                if let retainedLibraryIDs, retainedLibraryIDs.contains(summary.documentID.libraryID) {
                    return .skipRetainedMismatch
                }
                recordHighWater(summary.version, for: summary.documentID)
                return .safeToUnlink
            case .invalid:
                // A bad body can still have a readable owner and version.
                break
            }
        }

        guard entryStat.st_size > 0, entryStat.st_size <= Int64(maxDraftFileBytes) else {
            return .safeToUnlink
        }

        let fd = Darwin.openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return .skipMissing
            }
            if err == ELOOP {
                return .unsafeNonRegular
            }
            return .safeToUnlink
        }
        defer { _ = Darwin.close(fd) }

        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0 else {
            return .safeToUnlink
        }
        guard (fst.st_mode & S_IFMT) == S_IFREG else {
            return .unsafeNonRegular
        }
        guard fst.st_size > 0, fst.st_size <= Int64(maxDraftFileBytes) else {
            return .safeToUnlink
        }

        try Task.checkCancellation()

        storageMetrics.draftFileReads += 1
        let data: Data
        switch Self.readBoundedData(from: fd, maxBytes: maxDraftFileBytes) {
        case .success(let bytes):
            data = bytes
        case .tooLarge, .failure:
            return .safeToUnlink
        }

        guard !data.isEmpty else {
            return .safeToUnlink
        }

        storageMetrics.draftJSONDecodes += 1
        guard let header = try? JSONDecoder().decode(DraftCleanupHeader.self, from: data) else {
            return .safeToUnlink
        }

        if let retainedLibraryIDs, retainedLibraryIDs.contains(header.documentID.libraryID) {
            return .skipRetainedMismatch
        }

        if header.schemaVersion >= 1,
           header.schemaVersion <= EditorDraft.currentSchemaVersion,
           header.version >= 1,
           Self.isValidRelativePath(header.documentID.relativePath),
           header.documentID.libraryID == slotLibraryID,
           Self.draftFileName(for: header.documentID) == fileName || Self.betaFileName(for: header.documentID) == fileName {
            recordHighWater(header.version, for: header.documentID)
        }

        return .safeToUnlink
    }

    private func pruneCachedMetadata(matching shouldRemoveLibrary: (UUID) -> Bool) {
        let staleKeys = metadataCacheByFileName.keys.filter { key in
            guard let slotLibraryID = Self.parseCanonicalDraftFileName(key) else {
                return false
            }
            return shouldRemoveLibrary(slotLibraryID)
        }
        for key in staleKeys {
            metadataCacheByFileName.removeValue(forKey: key)
        }
    }
}
