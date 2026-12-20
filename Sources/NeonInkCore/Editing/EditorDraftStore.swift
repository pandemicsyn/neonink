import Darwin
import Foundation

/// Lean, actor-isolated durable draft store persisted beside `state.json` (in `<stateDir>/Drafts/`),
/// strictly outside all user library directories.
///
/// Guarantees:
/// - Atomic, `fsync`-backed per-document file replacement (`O_NOFOLLOW`, `0o600`).
/// - Strict monotonic version gating to ignore stale saves and stale deletes.
/// - Fail-closed protection against corrupted JSON, non-regular files/symlinks, oversized files,
///   unsupported schema versions, mismatched `DocumentID`s, invalid UTF-8 bases, and SHA-256 mismatches.
/// - Safe recovery across external disk changes, deletions, and renames, plus deliberate discard.
public actor EditorDraftStore {
    public static let defaultMaxDraftFileBytes: Int = 64 * 1024 * 1024 // 64 MiB

    public nonisolated let stateURL: URL
    public nonisolated let draftsDirectoryURL: URL
    public nonisolated let maxDraftFileBytes: Int

    struct StorageMetrics: Equatable, Sendable {
        var draftFileReads: Int = 0
        var draftJSONDecodes: Int = 0
        var baseSHA256Hashes: Int = 0
    }

    typealias CycleRenameOperation = @Sendable (_ index: Int, _ fromPath: String, _ toPath: String) -> Int32

    private struct FileStatSignature: Equatable {
        let device: dev_t
        let inode: UInt64
        let generation: UInt32
        let mode: mode_t
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int

        init(_ st: stat) {
            self.device = st.st_dev
            self.inode = st.st_ino
            self.generation = st.st_gen
            self.mode = st.st_mode
            self.size = st.st_size
            self.mtimeSec = st.st_mtimespec.tv_sec
            self.mtimeNsec = st.st_mtimespec.tv_nsec
            self.ctimeSec = st.st_ctimespec.tv_sec
            self.ctimeNsec = st.st_ctimespec.tv_nsec
        }
    }

    private struct ValidDraftSummary: Equatable {
        let documentID: DocumentID
        let version: UInt64
        let baseFilesystemIdentity: FilesystemIdentity?

        init(_ draft: EditorDraft) {
            self.documentID = draft.documentID
            self.version = draft.version
            self.baseFilesystemIdentity = draft.baseFilesystemIdentity
        }
    }

    private enum CachedDraftStatus: Equatable {
        case valid(ValidDraftSummary)
        case invalid(EditorDraftInvalidReason)
    }

    private struct CachedDraftMetadata: Equatable {
        let signature: FileStatSignature
        let status: CachedDraftStatus
    }

    private enum DraftMetadataInspection {
        case valid(ValidDraftSummary)
        case missing
        case invalid(EditorDraftInvalidReason)
    }

    private struct DraftPayloadEnvelope: Decodable {
        enum Payload {
            case supported(EditorDraft)
            case unsupportedSchema(Int)
        }

        let payload: Payload

        private enum SchemaKey: String, CodingKey {
            case schemaVersion
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: SchemaKey.self)
            let schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
            if schemaVersion < 1 || schemaVersion > EditorDraft.currentSchemaVersion {
                self.payload = .unsupportedSchema(schemaVersion)
                return
            }
            self.payload = .supported(try EditorDraft(from: decoder))
        }
    }

    private struct DraftCleanupHeader: Decodable {
        let schemaVersion: Int
        let documentID: DocumentID
        let version: UInt64
    }

    private enum DraftsDirectoryOpenResult {
        case missing
        case opened(Int32)
    }

    private enum CleanupSlotProbe {
        case safeToUnlink
        case skipMissing
        case skipRetainedMismatch
        case unsafeNonRegular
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
        let tempURL: URL
        let backupURL: URL
        let targetURL: URL
    }

    /// Monotonic version high-water mark per `DocumentID` across saves, discards, and relocations.
    private var versionHighWaterByDocumentID: [DocumentID: UInt64] = [:]

    /// Stat-validated lightweight file summaries keyed by draft filename (`<lib>.<hash>.draft.json`).
    /// Invalidates automatically whenever inode, generation, mode, size, mtime, or ctime changes.
    private var metadataCacheByFileName: [String: CachedDraftMetadata] = [:]

    private(set) var storageMetrics = StorageMetrics()
    private var cycleRenameOperation: CycleRenameOperation?

    public init(
        stateURL: URL,
        maxDraftFileBytes: Int = EditorDraftStore.defaultMaxDraftFileBytes
    ) {
        let standardizedStateURL = stateURL.standardizedFileURL
        self.stateURL = standardizedStateURL
        self.draftsDirectoryURL = standardizedStateURL
            .deletingLastPathComponent()
            .appendingPathComponent("Drafts", isDirectory: true)
            .standardizedFileURL
        self.maxDraftFileBytes = max(1_024, maxDraftFileBytes)
    }

    func resetStorageMetricsForTesting() {
        storageMetrics = StorageMetrics()
    }

    func setCycleRenameOperationForTesting(_ operation: CycleRenameOperation?) {
        cycleRenameOperation = operation
    }

    // MARK: - Paths & Versioning

    /// Deterministic storage URL inside `draftsDirectoryURL` for `documentID`.
    public nonisolated func draftFileURL(for documentID: DocumentID) -> URL {
        let fileName = Self.draftFileName(for: documentID)
        return draftsDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Returns the next monotonic draft version strictly greater than any persisted or
    /// previously observed/discarded version for `documentID`.
    public func nextVersion(for documentID: DocumentID) -> UInt64 {
        let floor = effectiveHighWater(for: documentID)
        return floor == UInt64.max ? UInt64.max : floor + 1
    }

    // MARK: - Loading & Restore Inspection

    /// Strictly loads the draft for `documentID`, distinguishing missing vs invalid/corrupt records.
    public func loadResult(for documentID: DocumentID) -> EditorDraftLoadResult {
        let url = draftFileURL(for: documentID)
        let result = readDraftFile(at: url, expectedDocumentID: documentID)
        if case .loaded(let draft) = result {
            recordHighWater(draft.version, for: documentID)
        }
        return result
    }

    /// Loads a valid draft for `documentID`, returning `nil` if missing or invalid.
    public func loadDraft(for documentID: DocumentID) -> EditorDraft? {
        if case .loaded(let draft) = loadResult(for: documentID) {
            return draft
        }
        return nil
    }

    /// Lists all valid persisted drafts (optionally filtered to a single library),
    /// skipping corrupt, non-regular, or temporary files without mutating them.
    public func listDrafts(forLibraryID libraryID: UUID? = nil) -> [EditorDraft] {
        guard isNonSymlinkDirectory(atPath: draftsDirectoryURL.path) else {
            return []
        }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: draftsDirectoryURL.path)
        } catch {
            return []
        }

        let libraryPrefix = libraryID.map(Self.libraryFilePrefix(for:))
        var drafts: [EditorDraft] = []
        for entry in entries {
            guard entry.hasSuffix(".draft.json"), !entry.hasPrefix(".") else {
                continue
            }
            if let libraryPrefix, !entry.hasPrefix(libraryPrefix) {
                continue
            }
            let url = draftsDirectoryURL.appendingPathComponent(entry, isDirectory: false)
            if case .loaded(let draft) = readDraftFile(at: url, expectedDocumentID: nil) {
                recordHighWater(draft.version, for: draft.documentID)
                if let libraryID, draft.documentID.libraryID != libraryID {
                    continue
                }
                drafts.append(draft)
            }
        }

        drafts.sort { lhs, rhs in
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt > rhs.updatedAt
            }
            if lhs.documentID.libraryID != rhs.documentID.libraryID {
                return lhs.documentID.libraryID.uuidString < rhs.documentID.libraryID.uuidString
            }
            return lhs.documentID.relativePath < rhs.documentID.relativePath
        }
        return drafts
    }

    /// Evaluates restore status for `documentID` against the current on-disk revision and optional
    /// rename provenance (`renamedFrom`) or unambiguous `baseFilesystemIdentity` fallback.
    /// Does not mutate persisted files; call `relocateDraft(from:to:)` to migrate a renamed draft.
    public func restoreOutcome(
        for documentID: DocumentID,
        currentDiskRevision: String?,
        currentFilesystemIdentity: FilesystemIdentity? = nil,
        renamedFrom: DocumentID? = nil
    ) -> EditorDraftRestoreOutcome {
        switch loadResult(for: documentID) {
        case .loaded(let draft):
            let relation = Self.diskRelation(
                draftBaseRevision: draft.baseRevision,
                currentDiskRevision: currentDiskRevision
            )
            return .found(draft: draft, diskRelation: relation)
        case .invalid(let reason):
            return .invalidRecord(reason)
        case .missing:
            break
        }

        if let renamedFrom, renamedFrom != documentID {
            switch loadResult(for: renamedFrom) {
            case .loaded(let oldDraft):
                let relation = Self.diskRelation(
                    draftBaseRevision: oldDraft.baseRevision,
                    currentDiskRevision: currentDiskRevision
                )
                return .foundRenamed(draft: oldDraft, from: renamedFrom, diskRelation: relation)
            case .invalid(let reason):
                return .invalidRecord(reason)
            case .missing:
                break
            }
        }

        if let currentFilesystemIdentity,
           let matched = findUniqueRenamedDraft(
               for: documentID,
               filesystemIdentity: currentFilesystemIdentity
           ) {
            let relation = Self.diskRelation(
                draftBaseRevision: matched.baseRevision,
                currentDiskRevision: currentDiskRevision
            )
            return .foundRenamed(draft: matched, from: matched.documentID, diskRelation: relation)
        }

        return .none
    }

    // MARK: - Saving, Discarding & Renaming

    /// Atomically persists `draft` if its `version` is strictly newer than the latest persisted
    /// or discarded version for `draft.documentID`.
    /// Validates structural integrity, UTF-8 base validity, and exact SHA-256 match before writing.
    @discardableResult
    public func save(_ draft: EditorDraft) throws -> EditorDraftSaveOutcome {
        if let invalidReason = validateDraft(
            draft,
            expectedDocumentID: nil,
            expectedFileName: nil
        ) {
            throw EditorDraftStoreError.invalidDraft(invalidReason)
        }

        let currentFloor = effectiveHighWater(for: draft.documentID)
        if draft.version <= currentFloor {
            return .ignoredStale(currentVersion: currentFloor)
        }

        let targetURL = draftFileURL(for: draft.documentID)
        try writeDraftAtomically(draft, to: targetURL)
        recordHighWater(draft.version, for: draft.documentID)
        return .saved(draft)
    }

    /// Discards the draft for `documentID`.
    ///
    /// - When `upToVersion` is non-nil (version-guarded cleanup, e.g. after saving to disk):
    ///   refuses to delete if a newer draft (`version > upToVersion`) exists, fails closed on
    ///   invalid records, and advances the version floor to `upToVersion` so delayed stale saves
    ///   cannot resurrect the discarded draft.
    /// - When `upToVersion` is `nil` (deliberate user discard):
    ///   removes any regular draft file (including corrupted records, but never symlinks or
    ///   directories) and retains the version floor so queued saves from before discard stay blocked.
    @discardableResult
    public func discard(
        for documentID: DocumentID,
        upToVersion: UInt64? = nil
    ) throws -> EditorDraftDiscardOutcome {
        let targetURL = draftFileURL(for: documentID)

        switch inspectDraftMetadata(for: documentID) {
        case .valid(let existing):
            let currentFloor = max(versionHighWaterByDocumentID[documentID] ?? 0, existing.version)
            versionHighWaterByDocumentID[documentID] = currentFloor

            if let upToVersion {
                if currentFloor > upToVersion {
                    return .ignoredStale(currentVersion: currentFloor)
                }
                try removeRegularDraftFile(at: targetURL)
                recordHighWater(upToVersion, for: documentID)
                return .discarded(previousVersion: existing.version)
            } else {
                try removeRegularDraftFile(at: targetURL)
                return .discarded(previousVersion: existing.version)
            }

        case .missing:
            let currentFloor = versionHighWaterByDocumentID[documentID] ?? 0
            if let upToVersion {
                if currentFloor > upToVersion {
                    return .ignoredStale(currentVersion: currentFloor)
                }
                recordHighWater(upToVersion, for: documentID)
            }
            return .notFound

        case .invalid(let reason):
            if upToVersion != nil {
                throw EditorDraftStoreError.invalidDraft(reason)
            }
            if reason == .nonRegularFile {
                throw EditorDraftStoreError.unsafeTargetFile(path: targetURL.path)
            }
            try removeRegularDraftFile(at: targetURL)
            return .discarded(previousVersion: nil)
        }
    }

    /// Migrates a recoverable draft from `oldDocumentID` to `newDocumentID` following a rename.
    /// Crash-safe: writes the relocated draft atomically to `newDocumentID` before unlinking `oldDocumentID`.
    /// Never overwrites an existing draft at `newDocumentID`.
    @discardableResult
    public func relocateDraft(
        from oldDocumentID: DocumentID,
        to newDocumentID: DocumentID,
        updatedAt: Date = Date()
    ) throws -> EditorDraftRelocateOutcome {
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
        updatedAt: Date = Date()
    ) throws -> [DocumentID: EditorDraftRelocateOutcome] {
        guard !renames.isEmpty else { return [:] }

        var plan = try planRenameBatch(renames)
        if plan.activeMoves.isEmpty {
            return plan.outcomes
        }

        try peelAcyclicRenameChains(
            activeMoves: &plan.activeMoves,
            sourceDrafts: plan.sourceDrafts,
            outcomes: &plan.outcomes,
            updatedAt: updatedAt
        )

        if !plan.activeMoves.isEmpty {
            try commitCycleRenames(
                activeMoves: plan.activeMoves,
                sourceDrafts: plan.sourceDrafts,
                outcomes: &plan.outcomes,
                updatedAt: updatedAt
            )
        }

        return plan.outcomes
    }

    // MARK: - Library Cleanup

    /// Removes all owned canonical regular draft files belonging to `libraryID` inside the real
    /// `Drafts` directory, including corrupted or oversized canonical regular slots for that
    /// explicitly removed library.
    ///
    /// Leaves drafts for other libraries, malformed/unrecognized/temporary files, symlinks, and
    /// directories untouched, preserves monotonic version floors for delayed writes, checks task
    /// cancellation, and surfaces directory/slot safety or I/O errors.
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
    /// Preserves monotonic version floors for delayed writes, checks task cancellation, and
    /// surfaces directory/slot safety or I/O errors.
    @discardableResult
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws -> Int {
        try cleanupCanonicalDraftSlots(
            shouldRemoveLibrary: { !allowedLibraryIDs.contains($0) },
            retainedLibraryIDs: allowedLibraryIDs
        )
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
            return 0
        case .opened(let openedFD):
            dirFD = openedFD
        }
        defer { _ = Darwin.close(dirFD) }

        let entries = try listEntryNames(inDirectoryFD: dirFD)
        var candidateSlots: [(fileName: String, libraryID: UUID)] = []
        for entry in entries {
            try Task.checkCancellation()
            guard let slotLibraryID = Self.parseCanonicalDraftFileName(entry),
                  shouldRemoveLibrary(slotLibraryID) else {
                continue
            }
            candidateSlots.append((fileName: entry, libraryID: slotLibraryID))
        }

        var removedCount = 0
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
                metadataCacheByFileName.removeValue(forKey: fileName)
                if firstError == nil {
                    firstError = EditorDraftStoreError.unsafeTargetFile(path: slotURL.path)
                }
                continue
            }

            let probe = try probeCleanupSlotForVersionFloor(
                inDirectoryFD: dirFD,
                fileName: fileName,
                slotLibraryID: candidate.libraryID,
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

        if let firstError {
            throw firstError
        }
        return removedCount
    }

    private func openSafeDraftsDirectoryForCleanup() throws -> DraftsDirectoryOpenResult {
        let path = draftsDirectoryURL.path
        var st = stat()
        if Darwin.lstat(path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                return .missing
            }
            if err == ENOTDIR {
                throw EditorDraftStoreError.unsafeStorageDirectory(path: path)
            }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "inspect drafts directory",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw EditorDraftStoreError.unsafeStorageDirectory(path: path)
        }

        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return .missing
            }
            if err == ELOOP || err == ENOTDIR {
                throw EditorDraftStoreError.unsafeStorageDirectory(path: path)
            }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open drafts directory",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }

        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            throw EditorDraftStoreError.persistenceFailed(
                operation: "stat drafts directory",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        guard (fst.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(fd)
            throw EditorDraftStoreError.unsafeStorageDirectory(path: path)
        }

        return .opened(fd)
    }

    private func listEntryNames(inDirectoryFD dirFD: Int32) throws -> [String] {
        let dupFD = Darwin.fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0 else {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "duplicate drafts directory descriptor",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }
        guard let dirStream = Darwin.fdopendir(dupFD) else {
            let err = errno
            _ = Darwin.close(dupFD)
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open drafts directory stream",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        defer { _ = Darwin.closedir(dirStream) }

        var entries: [String] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let entryPtr = Darwin.readdir(dirStream) else {
                let err = errno
                if err != 0 {
                    throw EditorDraftStoreError.persistenceFailed(
                        operation: "read drafts directory",
                        underlyingDescription: Self.posixErrorDescription(err)
                    )
                }
                break
            }
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr -> String in
                let capacity = MemoryLayout.size(ofValue: entryPtr.pointee.d_name)
                return ptr.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            entries.append(name)
        }
        entries.sort()
        return entries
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
                return .safeToUnlink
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
        switch readBoundedData(from: fd, maxBytes: maxDraftFileBytes) {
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
           Self.draftFileName(for: header.documentID) == fileName {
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

    // MARK: - Rename Batch Planning & Execution

    private func planRenameBatch(_ renames: [DocumentID: DocumentID]) throws -> RenameBatchPlan {
        let sortedOldIDs = Self.sortDocumentIDs(renames.keys)
        for oldID in sortedOldIDs {
            if let newID = renames[oldID], !Self.isValidRelativePath(newID.relativePath) {
                throw EditorDraftStoreError.invalidDraft(.invalidDocumentID)
            }
        }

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
                    updatedAt: updatedAt
                )
                outcomes[oldID] = .relocated(relocated)
                activeMoves.removeValue(forKey: oldID)
                peeled = true
            }
        }
    }

    /// Commits remaining disjoint cycles (`A <-> B`, `A -> B -> C -> A`, etc.).
    /// Every original destination file is preserved in a backup before any slot is overwritten,
    /// and all new payloads are staged and `fsync`-ed before the commit rename pass.
    /// If any commit rename fails, every previously overwritten slot is rolled back from its backup.
    private func commitCycleRenames(
        activeMoves: [DocumentID: DocumentID],
        sourceDrafts: [DocumentID: EditorDraft],
        outcomes: inout [DocumentID: EditorDraftRelocateOutcome],
        updatedAt: Date
    ) throws {
        let cycleKeys = Self.sortDocumentIDs(activeMoves.keys)
        var staged: [StagedCycleMove] = []
        staged.reserveCapacity(cycleKeys.count)

        // Phase 1: Preserve backups of all cycle targets and stage all new files before touching targets.
        do {
            try ensureSafeDraftsDirectory()
            for oldID in cycleKeys {
                guard let newID = activeMoves[oldID],
                      let sourceDraft = sourceDrafts[oldID] else { continue }
                let targetURL = draftFileURL(for: newID)
                try verifyTargetSlotWritable(at: targetURL)
                let relocated = makeRelocatedDraft(
                    from: sourceDraft,
                    oldID: oldID,
                    newID: newID,
                    updatedAt: updatedAt
                )
                let backupURL = try preserveCycleTargetBackup(at: targetURL)
                do {
                    let tempURL = try stageDraftTempFile(relocated)
                    staged.append(
                        StagedCycleMove(
                            oldID: oldID,
                            newID: newID,
                            draft: relocated,
                            tempURL: tempURL,
                            backupURL: backupURL,
                            targetURL: targetURL
                        )
                    )
                } catch {
                    _ = unlink(backupURL.path)
                    throw error
                }
            }
        } catch {
            for entry in staged {
                _ = unlink(entry.tempURL.path)
                _ = unlink(entry.backupURL.path)
            }
            throw error
        }

        // Phase 2: Commit staged renames; roll back all already-overwritten slots on any failure.
        var committedCount = 0
        for index in staged.indices {
            let entry = staged[index]
            let renameError = performCycleRename(
                index: index,
                fromPath: entry.tempURL.path,
                toPath: entry.targetURL.path
            )
            if renameError != 0 {
                rollbackCommittedCycleMoves(staged, committedCount: committedCount)
                for remaining in staged[index...] {
                    _ = unlink(remaining.tempURL.path)
                    _ = unlink(remaining.backupURL.path)
                }
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "rename staged cycle draft",
                    underlyingDescription: Self.posixErrorDescription(renameError)
                )
            }
            committedCount += 1
        }

        // Phase 3: All cycle renames succeeded — clean up backups, refresh cache, and record versions.
        for entry in staged {
            _ = unlink(entry.backupURL.path)
            cacheValidDraftMetadata(entry.draft, at: entry.targetURL)
            recordHighWater(entry.draft.version, for: entry.newID)
            outcomes[entry.oldID] = .relocated(entry.draft)
        }
    }

    private func performCycleRename(index: Int, fromPath: String, toPath: String) -> Int32 {
        if let cycleRenameOperation {
            return cycleRenameOperation(index, fromPath, toPath)
        }
        return rename(fromPath, toPath) == 0 ? 0 : errno
    }

    private func rollbackCommittedCycleMoves(_ staged: [StagedCycleMove], committedCount: Int) {
        guard committedCount > 0 else { return }
        for rollbackIndex in stride(from: committedCount - 1, through: 0, by: -1) {
            let committed = staged[rollbackIndex]
            metadataCacheByFileName.removeValue(forKey: committed.targetURL.lastPathComponent)
            // Keep backup file intact on disk if rollback rename fails so original bytes remain recoverable.
            _ = rename(committed.backupURL.path, committed.targetURL.path)
        }
    }

    private func relocateLoadedDraft(
        _ sourceDraft: EditorDraft,
        from oldDocumentID: DocumentID,
        to newDocumentID: DocumentID,
        updatedAt: Date
    ) throws -> EditorDraft {
        let relocated = makeRelocatedDraft(
            from: sourceDraft,
            oldID: oldDocumentID,
            newID: newDocumentID,
            updatedAt: updatedAt
        )
        let newURL = draftFileURL(for: newDocumentID)
        try writeDraftAtomically(relocated, to: newURL)
        recordHighWater(relocated.version, for: newDocumentID)
        recordHighWater(sourceDraft.version, for: oldDocumentID)

        let oldURL = draftFileURL(for: oldDocumentID)
        try removeRegularDraftFile(at: oldURL)
        return relocated
    }

    private func makeRelocatedDraft(
        from sourceDraft: EditorDraft,
        oldID: DocumentID,
        newID: DocumentID,
        updatedAt: Date
    ) -> EditorDraft {
        let destFloor = max(versionHighWaterByDocumentID[newID] ?? 0, sourceDraft.version)
        let relocatedVersion = destFloor == UInt64.max ? UInt64.max : destFloor + 1
        return EditorDraft(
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
    }

    // MARK: - Rename Discovery & Metadata Caching

    private func findUniqueRenamedDraft(
        for documentID: DocumentID,
        filesystemIdentity: FilesystemIdentity
    ) -> EditorDraft? {
        guard isNonSymlinkDirectory(atPath: draftsDirectoryURL.path) else {
            return nil
        }

        let entries: [String]
        do {
            entries = try FileManager.default.contentsOfDirectory(atPath: draftsDirectoryURL.path)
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
            let url = draftsDirectoryURL.appendingPathComponent(entry, isDirectory: false)
            var st = stat()
            guard lstat(url.path, &st) == 0,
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

            if case .loaded(let draft) = readDraftFile(at: url, expectedDocumentID: nil) {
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

    private func pruneStaleCacheEntries(withPrefix prefix: String, keeping liveEntries: Set<String>) {
        let staleKeys = metadataCacheByFileName.keys.filter { key in
            key.hasPrefix(prefix) && !liveEntries.contains(key)
        }
        for key in staleKeys {
            metadataCacheByFileName.removeValue(forKey: key)
        }
    }

    private func effectiveHighWater(for documentID: DocumentID) -> UInt64 {
        _ = inspectDraftMetadata(for: documentID)
        return versionHighWaterByDocumentID[documentID] ?? 0
    }

    private func inspectDraftMetadata(for documentID: DocumentID) -> DraftMetadataInspection {
        let url = draftFileURL(for: documentID)
        let fileName = url.lastPathComponent

        var st = stat()
        if lstat(url.path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                metadataCacheByFileName.removeValue(forKey: fileName)
                return .missing
            }
            return .invalid(.unreadableFile(Self.posixErrorDescription(err)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            metadataCacheByFileName.removeValue(forKey: fileName)
            return .invalid(.nonRegularFile)
        }

        let signature = FileStatSignature(st)
        if let cached = metadataCacheByFileName[fileName], cached.signature == signature {
            switch cached.status {
            case .valid(let summary):
                guard summary.documentID == documentID else {
                    return .invalid(.documentIDMismatch)
                }
                recordHighWater(summary.version, for: documentID)
                return .valid(summary)
            case .invalid(let reason):
                return .invalid(reason)
            }
        }

        switch readDraftFile(at: url, expectedDocumentID: documentID) {
        case .loaded(let draft):
            recordHighWater(draft.version, for: documentID)
            return .valid(ValidDraftSummary(draft))
        case .missing:
            return .missing
        case .invalid(let reason):
            return .invalid(reason)
        }
    }

    private func cacheValidDraftMetadata(_ draft: EditorDraft, at url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            metadataCacheByFileName.removeValue(forKey: url.lastPathComponent)
            return
        }
        metadataCacheByFileName[url.lastPathComponent] = CachedDraftMetadata(
            signature: FileStatSignature(st),
            status: .valid(ValidDraftSummary(draft))
        )
    }

    private func recordHighWater(_ version: UInt64, for documentID: DocumentID) {
        let existing = versionHighWaterByDocumentID[documentID] ?? 0
        if version > existing {
            versionHighWaterByDocumentID[documentID] = version
        }
    }

    // MARK: - Internal Storage & Validation Helpers

    private func readDraftFile(
        at url: URL,
        expectedDocumentID: DocumentID?
    ) -> EditorDraftLoadResult {
        let fileName = url.lastPathComponent
        var st = stat()
        if lstat(url.path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                metadataCacheByFileName.removeValue(forKey: fileName)
                return .missing
            }
            return .invalid(.unreadableFile(Self.posixErrorDescription(err)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            metadataCacheByFileName.removeValue(forKey: fileName)
            return .invalid(.nonRegularFile)
        }
        let lstatSignature = FileStatSignature(st)
        if st.st_size <= 0 {
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: lstatSignature,
                status: .invalid(.corruptedJSON)
            )
            return .invalid(.corruptedJSON)
        }
        if st.st_size > Int64(maxDraftFileBytes) {
            let reason = EditorDraftInvalidReason.fileTooLarge(
                actualBytes: st.st_size,
                maxBytes: maxDraftFileBytes
            )
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: lstatSignature,
                status: .invalid(reason)
            )
            return .invalid(reason)
        }

        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                metadataCacheByFileName.removeValue(forKey: fileName)
                return .missing
            }
            if err == ELOOP {
                metadataCacheByFileName.removeValue(forKey: fileName)
                return .invalid(.nonRegularFile)
            }
            return .invalid(.unreadableFile(Self.posixErrorDescription(err)))
        }
        defer { _ = close(fd) }

        var fst = stat()
        if fstat(fd, &fst) != 0 {
            return .invalid(.unreadableFile(Self.posixErrorDescription(errno)))
        }
        guard (fst.st_mode & S_IFMT) == S_IFREG else {
            metadataCacheByFileName.removeValue(forKey: fileName)
            return .invalid(.nonRegularFile)
        }
        let fileSignature = FileStatSignature(fst)
        if fst.st_size <= 0 {
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .invalid(.corruptedJSON)
            )
            return .invalid(.corruptedJSON)
        }
        if fst.st_size > Int64(maxDraftFileBytes) {
            let reason = EditorDraftInvalidReason.fileTooLarge(
                actualBytes: fst.st_size,
                maxBytes: maxDraftFileBytes
            )
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .invalid(reason)
            )
            return .invalid(reason)
        }

        storageMetrics.draftFileReads += 1
        let data: Data
        switch readBoundedData(from: fd, maxBytes: maxDraftFileBytes) {
        case .success(let bytes):
            data = bytes
        case .tooLarge(let actual):
            let reason = EditorDraftInvalidReason.fileTooLarge(
                actualBytes: actual,
                maxBytes: maxDraftFileBytes
            )
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .invalid(reason)
            )
            return .invalid(reason)
        case .failure(let message):
            return .invalid(.unreadableFile(message))
        }

        guard !data.isEmpty else {
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .invalid(.corruptedJSON)
            )
            return .invalid(.corruptedJSON)
        }

        storageMetrics.draftJSONDecodes += 1
        let envelope: DraftPayloadEnvelope
        do {
            envelope = try JSONDecoder().decode(DraftPayloadEnvelope.self, from: data)
        } catch {
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .invalid(.corruptedJSON)
            )
            return .invalid(.corruptedJSON)
        }

        let decoded: EditorDraft
        switch envelope.payload {
        case .unsupportedSchema(let found):
            let reason = EditorDraftInvalidReason.unsupportedSchemaVersion(
                found: found,
                supported: EditorDraft.currentSchemaVersion
            )
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .invalid(reason)
            )
            return .invalid(reason)
        case .supported(let draft):
            decoded = draft
        }

        if let invalidReason = validateDraft(
            decoded,
            expectedDocumentID: expectedDocumentID,
            expectedFileName: fileName
        ) {
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .invalid(invalidReason)
            )
            return .invalid(invalidReason)
        }

        metadataCacheByFileName[fileName] = CachedDraftMetadata(
            signature: fileSignature,
            status: .valid(ValidDraftSummary(decoded))
        )
        return .loaded(decoded)
    }

    private enum BoundedReadResult {
        case success(Data)
        case tooLarge(Int64)
        case failure(String)
    }

    private func readBoundedData(from fd: Int32, maxBytes: Int) -> BoundedReadResult {
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while true {
            let result = buffer.withUnsafeMutableBytes { raw -> (Int, Int32) in
                guard let base = raw.baseAddress else { return (0, 0) }
                while true {
                    let count = Darwin.read(fd, base, raw.count)
                    if count < 0 {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        return (-1, err)
                    }
                    return (count, 0)
                }
            }
            if result.0 < 0 {
                return .failure(Self.posixErrorDescription(result.1))
            }
            if result.0 == 0 {
                break
            }
            let newTotal = output.count + result.0
            if newTotal > maxBytes {
                return .tooLarge(Int64(newTotal))
            }
            output.append(contentsOf: buffer[0..<result.0])
        }

        return .success(output)
    }

    private func ensureSafeDraftsDirectory() throws {
        do {
            try FileManager.default.createDirectory(
                at: draftsDirectoryURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "create drafts directory",
                underlyingDescription: error.localizedDescription
            )
        }

        guard isNonSymlinkDirectory(atPath: draftsDirectoryURL.path) else {
            throw EditorDraftStoreError.unsafeStorageDirectory(path: draftsDirectoryURL.path)
        }
    }

    private func verifyTargetSlotWritable(at url: URL) throws {
        var st = stat()
        if lstat(url.path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                throw EditorDraftStoreError.unsafeTargetFile(path: url.path)
            }
        } else if errno != ENOENT {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "inspect draft slot",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }
    }

    private func preserveCycleTargetBackup(at targetURL: URL) throws -> URL {
        let backupURL = draftsDirectoryURL.appendingPathComponent(
            ".draft.backup.\(UUID().uuidString).tmp",
            isDirectory: false
        )
        if linkat(AT_FDCWD, targetURL.path, AT_FDCWD, backupURL.path, 0) == 0 {
            return backupURL
        }

        let err = errno
        if err == ENOTSUP || err == EPERM || err == EXDEV || err == EMLINK || err == EOPNOTSUPP {
            try copyRegularFileWithFsync(from: targetURL, to: backupURL)
            return backupURL
        }

        throw EditorDraftStoreError.persistenceFailed(
            operation: "preserve cycle draft backup",
            underlyingDescription: Self.posixErrorDescription(err)
        )
    }

    private func copyRegularFileWithFsync(from sourceURL: URL, to destinationURL: URL) throws {
        let srcFD = open(sourceURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open cycle draft for backup",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }
        defer { _ = close(srcFD) }

        var srcStat = stat()
        guard fstat(srcFD, &srcStat) == 0, (srcStat.st_mode & S_IFMT) == S_IFREG else {
            throw EditorDraftStoreError.unsafeTargetFile(path: sourceURL.path)
        }

        let dstFD = open(
            destinationURL.path,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard dstFD >= 0 else {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "create cycle draft backup file",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }

        var copiedSuccessfully = false
        defer {
            _ = close(dstFD)
            if !copiedSuccessfully {
                _ = unlink(destinationURL.path)
            }
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let readResult = buffer.withUnsafeMutableBytes { raw -> (Int, Int32) in
                guard let base = raw.baseAddress else { return (0, 0) }
                while true {
                    let count = Darwin.read(srcFD, base, raw.count)
                    if count < 0 {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        return (-1, err)
                    }
                    return (count, 0)
                }
            }
            if readResult.0 < 0 {
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "read cycle draft for backup",
                    underlyingDescription: Self.posixErrorDescription(readResult.1)
                )
            }
            if readResult.0 == 0 {
                break
            }
            let writeErr: Int32? = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                return Self.writeBuffer(base, count: readResult.0, to: dstFD)
            }
            if let writeErr {
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "write cycle draft backup",
                    underlyingDescription: Self.posixErrorDescription(writeErr)
                )
            }
        }

        if fsync(dstFD) != 0 {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "fsync cycle draft backup",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }
        copiedSuccessfully = true
    }

    private func stageDraftTempFile(_ draft: EditorDraft) throws -> URL {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        let data: Data
        do {
            data = try encoder.encode(draft)
        } catch {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "encode draft",
                underlyingDescription: error.localizedDescription
            )
        }

        let tempURL = draftsDirectoryURL.appendingPathComponent(
            ".draft.\(UUID().uuidString).tmp",
            isDirectory: false
        )

        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "create temporary draft file",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }

        var stagedSuccessfully = false
        defer {
            _ = close(fd)
            if !stagedSuccessfully {
                _ = unlink(tempURL.path)
            }
        }

        let writeError: Int32? = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return Self.writeBuffer(base, count: raw.count, to: fd)
        }

        if let writeError {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "write temporary draft file",
                underlyingDescription: Self.posixErrorDescription(writeError)
            )
        }

        if fsync(fd) != 0 {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "fsync temporary draft file",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }

        stagedSuccessfully = true
        return tempURL
    }

    private func writeDraftAtomically(_ draft: EditorDraft, to targetURL: URL) throws {
        try ensureSafeDraftsDirectory()
        try verifyTargetSlotWritable(at: targetURL)
        let tempURL = try stageDraftTempFile(draft)

        if rename(tempURL.path, targetURL.path) != 0 {
            let err = errno
            _ = unlink(tempURL.path)
            throw EditorDraftStoreError.persistenceFailed(
                operation: "replace draft file atomically",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }

        cacheValidDraftMetadata(draft, at: targetURL)
    }

    private func removeRegularDraftFile(at url: URL) throws {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                metadataCacheByFileName.removeValue(forKey: url.lastPathComponent)
                return
            }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "inspect draft file before removal",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw EditorDraftStoreError.unsafeTargetFile(path: url.path)
        }
        if unlink(url.path) != 0 {
            let err = errno
            if err == ENOENT {
                metadataCacheByFileName.removeValue(forKey: url.lastPathComponent)
                return
            }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "remove draft file",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        metadataCacheByFileName.removeValue(forKey: url.lastPathComponent)
    }

    private func isNonSymlinkDirectory(atPath path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return false
        }
        return (st.st_mode & S_IFMT) == S_IFDIR
    }

    private func validateDraft(
        _ draft: EditorDraft,
        expectedDocumentID: DocumentID?,
        expectedFileName: String?
    ) -> EditorDraftInvalidReason? {
        if draft.schemaVersion < 1 || draft.schemaVersion > EditorDraft.currentSchemaVersion {
            return .unsupportedSchemaVersion(
                found: draft.schemaVersion,
                supported: EditorDraft.currentSchemaVersion
            )
        }

        guard Self.isValidRelativePath(draft.documentID.relativePath) else {
            return .invalidDocumentID
        }

        if let relocatedFrom = draft.relocatedFrom,
           !Self.isValidRelativePath(relocatedFrom.relativePath) {
            return .invalidDocumentID
        }

        if let expectedDocumentID, draft.documentID != expectedDocumentID {
            return .documentIDMismatch
        }

        if let expectedFileName, Self.draftFileName(for: draft.documentID) != expectedFileName {
            return .documentIDMismatch
        }

        guard draft.version >= 1 else {
            return .invalidVersion
        }

        guard Self.isValidLowercaseSHA256Hex(draft.baseRevision) else {
            return .baseRevisionMismatch
        }

        storageMetrics.baseSHA256Hashes += 1
        let computedRevision = DocumentRevisionHasher.sha256Hex(data: draft.baseRawData)
        guard draft.baseRevision == computedRevision else {
            return .baseRevisionMismatch
        }

        guard Self.isValidUTF8(draft.baseRawData) else {
            return .invalidBaseUTF8
        }

        return nil
    }

    // MARK: - Static Helpers

    static func libraryFilePrefix(for libraryID: UUID) -> String {
        "\(libraryID.uuidString.lowercased())."
    }

    static func draftFileName(for documentID: DocumentID) -> String {
        let key = "\(documentID.libraryID.uuidString)\0\(documentID.relativePath)"
        let digest = DocumentRevisionHasher.sha256Hex(data: Data(key.utf8))
        return "\(libraryFilePrefix(for: documentID.libraryID))\(digest).draft.json"
    }

    /// Parses an exact canonical draft filename (`<lowercase-uuid>.<64-lowercase-hex-sha256>.draft.json`)
    /// and returns its owning library UUID, or `nil` for any malformed, temporary, or unrecognized name.
    static func parseCanonicalDraftFileName(_ fileName: String) -> UUID? {
        let suffix = ".draft.json"
        let bytes = Array(fileName.utf8)
        // 36 (canonical lowercase UUID) + 1 ('.') + 64 (lowercase SHA-256 hex) + 11 (".draft.json") = 112
        guard bytes.count == 112, fileName.hasSuffix(suffix) else {
            return nil
        }
        guard bytes[36] == 0x2E else {
            return nil
        }
        for index in 0..<36 {
            let byte = bytes[index]
            if index == 8 || index == 13 || index == 18 || index == 23 {
                guard byte == 0x2D else { return nil }
            } else {
                guard isLowercaseHexByte(byte) else { return nil }
            }
        }
        for index in 37..<101 {
            guard isLowercaseHexByte(bytes[index]) else { return nil }
        }
        let uuidString = String(decoding: bytes[0..<36], as: UTF8.self)
        guard let uuid = UUID(uuidString: uuidString),
              uuid.uuidString.lowercased() == uuidString else {
            return nil
        }
        return uuid
    }

    private static func sortDocumentIDs(_ ids: some Sequence<DocumentID>) -> [DocumentID] {
        ids.sorted { lhs, rhs in
            if lhs.libraryID != rhs.libraryID {
                return lhs.libraryID.uuidString < rhs.libraryID.uuidString
            }
            return lhs.relativePath < rhs.relativePath
        }
    }

    private static func writeBuffer(_ base: UnsafeRawPointer, count: Int, to fd: Int32) -> Int32? {
        var offset = 0
        while offset < count {
            let written = Darwin.write(fd, base.advanced(by: offset), count - offset)
            if written < 0 {
                let err = errno
                if err == EINTR {
                    continue
                }
                return err
            }
            if written == 0 {
                return EIO
            }
            offset += written
        }
        return nil
    }

    private static func diskRelation(
        draftBaseRevision: String,
        currentDiskRevision: String?
    ) -> EditorDraftDiskRelation {
        guard let currentDiskRevision else {
            return .missingOnDisk
        }
        if currentDiskRevision == draftBaseRevision {
            return .matchesBase
        }
        return .externallyModified(currentDiskRevision: currentDiskRevision)
    }

    private static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else {
                return true
            }
            var iterator = UnsafeBufferPointer(start: bytes, count: raw.count).makeIterator()
            var decoder = UTF8()
            while true {
                switch decoder.decode(&iterator) {
                case .scalarValue:
                    continue
                case .emptyInput:
                    return true
                case .error:
                    return false
                }
            }
        }
    }

    private static func isValidRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty,
              !path.contains("\0"),
              !path.hasPrefix("/"),
              !path.hasSuffix("/"),
              !path.contains("\\") else {
            return false
        }
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            if component.isEmpty || component == "." || component == ".." {
                return false
            }
        }
        return true
    }

    private static func isValidLowercaseSHA256Hex(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        for byte in value.utf8 {
            if !isLowercaseHexByte(byte) {
                return false
            }
        }
        return true
    }

    private static func isLowercaseHexByte(_ byte: UInt8) -> Bool {
        let isDigit = byte >= 0x30 && byte <= 0x39
        let isLowerHex = byte >= 0x61 && byte <= 0x66
        return isDigit || isLowerHex
    }

    private static func posixErrorDescription(_ code: Int32) -> String {
        if let cString = strerror(code) {
            return String(cString: cString)
        }
        return "POSIX error \(code)"
    }
}
