import Darwin
import Foundation

/// Lean, actor-isolated durable draft store persisted beside `state.json` (in `<stateDir>/Drafts/`),
/// strictly outside all user library directories.
///
/// Guarantees:
/// - Atomic, `F_FULLFSYNC`/`fsync`-backed per-document file replacement and directory durability
///   (`O_DIRECTORY | O_NOFOLLOW`, `O_NOFOLLOW`, `0o600`).
/// - Strict monotonic version gating to ignore stale saves and stale deletes.
/// - Fail-closed protection against corrupted JSON, non-regular files/symlinks, oversized files,
///   unsupported schema versions, mismatched `DocumentID`s, invalid UTF-8 bases, and SHA-256 mismatches.
/// - Crash-recoverable journaled cycle renames, safe recovery across external disk changes, deletions,
///   and renames, plus deliberate discard and bounded per-library cleanup.
public actor EditorDraftStore {
    public static let defaultMaxDraftFileBytes: Int = 64 * 1024 * 1024 // 64 MiB
    public static let defaultStaleTempFileAge: TimeInterval = 3_600 // 1 hour
    static let defaultMaxValidatedBaseEntries: Int = 8
    static let defaultMaxValidatedBaseTotalBytes: Int = 16 * 1024 * 1024 // 16 MiB
    static let maxCycleJournalBytes: Int = 1 * 1024 * 1024 // 1 MiB

    public nonisolated let stateURL: URL
    public nonisolated let draftsDirectoryURL: URL
    public nonisolated let maxDraftFileBytes: Int

    struct StorageMetrics: Equatable, Sendable {
        var draftFileReads: Int = 0
        var draftJSONDecodes: Int = 0
        var baseSHA256Hashes: Int = 0
        var baseUTF8Validations: Int = 0
        var directoryFsyncs: Int = 0
    }

    typealias CycleRenameOperation = @Sendable (_ index: Int, _ fromPath: String, _ toPath: String) -> Int32

    struct FileStatSignature: Equatable {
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

    struct ValidDraftSummary: Equatable {
        let documentID: DocumentID
        let version: UInt64
        let baseFilesystemIdentity: FilesystemIdentity?

        let renameReceipt: EditorDraft.RenameReceipt?

        init(_ draft: EditorDraft) {
            self.renameReceipt = draft.renameReceipt
            self.documentID = draft.documentID
            self.version = draft.version
            self.baseFilesystemIdentity = draft.baseFilesystemIdentity
        }
    }

    enum CachedDraftStatus: Equatable {
        case valid(ValidDraftSummary)
        case invalid(EditorDraftInvalidReason)
    }

    struct StagedIdentity: Equatable {
        let device: dev_t
        let inode: UInt64
        let generation: UInt32
        let writeGeneration: UInt32

        init?(fd: Int32, stat st: stat) {
            guard let count = PinnedFileAccess.dataWriteGenerationCount(forFD: fd) else { return nil }
            device = st.st_dev
            inode = st.st_ino
            generation = st.st_gen
            writeGeneration = count
        }
    }

    struct CachedDraftMetadata: Equatable {
        let signature: FileStatSignature
        let status: CachedDraftStatus
        var reusableBaseRevision: String?
        var stagedIdentity: StagedIdentity?
    }

    enum DraftMetadataInspection {
        case valid(ValidDraftSummary)
        case missing
        case invalid(EditorDraftInvalidReason)
    }

    struct ValidatedBaseCacheEntry {
        let baseRevision: String
        let baseRawData: Data
        var lastAccessTick: UInt64
    }

    enum DraftsDirectoryOpenOutcome {
        case missing
        case opened(Int32)
        case unsafe
        case ioError(Int32)
    }

    enum BoundedReadResult {
        case success(Data)
        case tooLarge(Int64)
        case failure(String)
    }

    /// Monotonic version high-water mark per `DocumentID` across saves, discards, and relocations.
    var versionHighWaterByDocumentID: [DocumentID: UInt64] = [:]

    /// Stat-validated lightweight file summaries keyed by draft filename (`<lib>.<hash>.draft.json`).
    /// Invalidates automatically whenever inode, generation, mode, size, mtime, or ctime changes.
    var metadataCacheByFileName: [String: CachedDraftMetadata] = [:]

    /// Bounded LRU cache of already-validated `(baseRevision, baseRawData)` per `DocumentID` used
    /// only on the `save(_:)` hot path so repeated debounced autosaves do not re-hash or re-validate
    /// unchanged base bytes. Load paths always run full SHA-256 and UTF-8 verification.
    var validatedBaseCacheByDocumentID: [DocumentID: ValidatedBaseCacheEntry] = [:]
    var validatedBaseCacheTotalBytes: Int = 0
    var validatedBaseAccessTick: UInt64 = 0

    /// Tracks whether cold-start pending cycle-journal recovery has already run cleanly.
    var hasCompletedStartupRecovery = false
    var betaSlotsByLibrary: [UUID: [DocumentID: Set<String>]] = [:]

    var storageMetrics = StorageMetrics()
    var cycleRenameOperation: CycleRenameOperation?
    var beforeRenameUnlink: (@Sendable () throws -> Void)?
    func setBeforeRenameUnlinkForTesting(_ hook: (@Sendable () throws -> Void)?) {
        beforeRenameUnlink = hook
    }

    var cycleCrashAfterRenamesForTesting: Int?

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

    func setCycleCrashAfterRenamesForTesting(_ completedRenames: Int?) {
        cycleCrashAfterRenamesForTesting = completedRenames
    }

    func validatedBaseCacheCountForTesting() -> Int {
        validatedBaseCacheByDocumentID.count
    }

    func validatedBaseCacheTotalBytesForTesting() -> Int {
        validatedBaseCacheTotalBytes
    }

    // MARK: - Paths, Presence & Versioning

    /// Deterministic storage URL inside `draftsDirectoryURL` for `documentID`.
    public nonisolated func draftFileURL(for documentID: DocumentID) -> URL {
        let fileName = Self.draftFileName(for: documentID)
        return draftsDirectoryURL.appendingPathComponent(fileName, isDirectory: false)
    }

    /// Safely probes whether any persisted draft (or pending crash-recovery cycle journal) exists
    /// for `libraryID` without mutating or creating the `Drafts` directory and without reading
    /// draft bodies. Refuses symlinks and non-directories fail-closed.
    public nonisolated func hasRecords(forLibraryID libraryID: UUID) throws -> Bool {
        guard case .opened(let dirFD) = try openSafeDraftsDirectoryForCleanup() else { return false }
        defer { _ = Darwin.close(dirFD) }

        let entries = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: false)
        for entry in entries {
            if Self.parseCanonicalDraftFileName(entry) == libraryID {
                var st = stat()
                guard Darwin.fstatat(dirFD, entry, &st, AT_SYMLINK_NOFOLLOW) == 0,
                      (st.st_mode & S_IFMT) == S_IFREG else {
                    throw EditorDraftStoreError.unsafeTargetFile(path: draftsDirectoryURL.appendingPathComponent(entry).path)
                }
                return true
            }
            if Self.isSafeCycleJournalFileName(entry) {
                guard let journal = Self.readAndValidateCycleJournal(inDirectoryFD: dirFD, fileName: entry, directoryEntries: entries) else {
                    throw EditorDraftStoreError.persistenceFailed(operation: "inspect editor drafts",
                                                                  underlyingDescription: "Pending cycle rename journal could not be verified.")
                }
                if journal.entries.contains(where: {
                    $0.oldDocumentID.libraryID == libraryID || $0.newDocumentID.libraryID == libraryID
                }) { return true }
            }
        }
        return false
    }

    /// Returns the next monotonic draft version strictly greater than any persisted or
    /// previously observed/discarded version for `documentID`.
    public func nextVersion(for documentID: DocumentID) -> UInt64 {
        try? ensureDraftRecovery()
        let floor = hasCompletedStartupRecovery ? effectiveHighWater(for: documentID) : (versionHighWaterByDocumentID[documentID] ?? 0)
        return floor == UInt64.max ? UInt64.max : floor + 1
    }

    // MARK: - Loading & Restore Inspection

    /// Strictly loads the draft for `documentID`, distinguishing missing vs invalid/corrupt records.
    public func loadResult(for documentID: DocumentID) -> EditorDraftLoadResult {
        do {
            try ensureDraftRecovery()
        } catch {
            return .invalid(.unreadableFile("Recovery storage is unavailable."))
        }
        let fileName = Self.draftFileName(for: documentID)
        switch Self.openSafeDirectory(atPath: draftsDirectoryURL.path) {
        case .missing:
            metadataCacheByFileName.removeValue(forKey: fileName)
            return .missing
        case .unsafe:
            metadataCacheByFileName.removeValue(forKey: fileName)
            return .invalid(.unreadableFile("Recovery storage is not a directory."))
        case .ioError(let err):
            return .invalid(.unreadableFile(Self.posixErrorDescription(err)))
        case .opened(let dirFD):
            defer { _ = Darwin.close(dirFD) }
            if let reason = migrateBetaSlot(for: documentID, inDirectoryFD: dirFD) { return .invalid(reason) }
            let result = readDraftFile(
                inDirectoryFD: dirFD,
                fileName: fileName,
                expectedDocumentID: documentID,
                expectedSlotFileName: fileName,
                recordMetrics: true
            )
            if case .loaded(let draft) = result {
                recordHighWater(draft.version, for: documentID)
            }
            return result
        }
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
        try? ensureDraftRecovery()

        guard hasCompletedStartupRecovery, case .opened(let dirFD) = Self.openSafeDirectory(atPath: draftsDirectoryURL.path) else {
            return []
        }
        defer { _ = Darwin.close(dirFD) }

        let entries: [String]
        do {
            entries = try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: false)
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
            if case .loaded(let draft) = readDraftFile(
                inDirectoryFD: dirFD,
                fileName: entry,
                expectedDocumentID: nil,
                expectedSlotFileName: entry,
                recordMetrics: true
            ) {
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
    /// May migrate a beta slot. Call `relocateDraft(from:to:)` to migrate a renamed document.
    public func restoreOutcome(
        for documentID: DocumentID,
        currentDiskRevision: String?,
        currentFilesystemIdentity: FilesystemIdentity? = nil,
        renamedFrom: DocumentID? = nil,
        library: LibraryRecord? = nil
    ) -> EditorDraftRestoreOutcome {
        switch loadResult(for: documentID) {
        case .loaded(let draft):
            if let library, library.id == documentID.libraryID,
               Self.distinctFiles(documentID, draft.documentID, in: library) {
                return .invalidRecord(.ambiguousDocument)
            }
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

    /// Compare the two live entries, never a historical inode that an atomic save may have replaced.
    static func distinctFiles(_ current: DocumentID, _ stored: DocumentID, in library: LibraryRecord) -> Bool {
        guard !current.relativePath.utf8.elementsEqual(stored.relativePath.utf8),
              let root = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity) else { return false }
        defer { root.close() }
        func identity(_ path: String) -> FilesystemIdentity? {
            guard let file = try? PinnedFileAccess.openDocument(pinnedRoot: root, library: library, path: path, hooks: .init()) else { return nil }
            defer { Darwin.close(file.fd) }
            return DocumentWritePathGuard.regularFileIdentity(of: file.fd)
        }
        guard let first = identity(current.relativePath), let second = identity(stored.relativePath) else { return false }
        return first != second
    }

    // MARK: - Saving & Discarding

    /// A cached version floor survives deletion and unreadable replacements.
    /// Check the actual slot before allowing a coalesced editor write.
    package func saveEditorDraft(_ draft: EditorDraft, ownedVersion: UInt64?) throws -> EditorDraftSaveOutcome {
        try ensureDraftRecovery()
        switch inspectDraftMetadata(for: draft.documentID) {
        case .missing:
            break
        case .valid(let current):
            guard current.version == ownedVersion else { return .ignoredStale(currentVersion: current.version) }
        case .invalid(let reason):
            throw EditorDraftStoreError.invalidDraft(reason)
        }
        return try save(draft)
    }

    /// Atomically persists `draft` if its `version` is strictly newer than the latest persisted
    /// or discarded version for `draft.documentID`.
    /// Validates structural integrity, UTF-8 base validity, and exact SHA-256 match before writing,
    /// reusing the bounded per-document validated base cache when `baseRawData` is unchanged.
    @discardableResult
    public func save(_ draft: EditorDraft) throws -> EditorDraftSaveOutcome {
        try ensureDraftRecovery()

        if let invalidReason = validateDraft(
            draft,
            expectedDocumentID: nil,
            expectedFileName: nil,
            allowValidatedBaseCache: true
        ) {
            throw EditorDraftStoreError.invalidDraft(invalidReason)
        }

        let slot = inspectDraftMetadata(for: draft.documentID)
        if case .invalid(.ambiguousDocument) = slot {
            throw EditorDraftStoreError.invalidDraft(.ambiguousDocument)
        }
        let currentFloor = versionHighWaterByDocumentID[draft.documentID] ?? 0
        if draft.version <= currentFloor {
            return .ignoredStale(currentVersion: currentFloor)
        }

        let targetFileName = Self.draftFileName(for: draft.documentID)
        // A save may race recovery after publication but before the batch marker.
        // Keep the slot's receipt through edits so a swap cannot move it back.
        var draft = draft
        if draft.renameReceipt == nil, case .valid(let current) = slot { draft.renameReceipt = current.renameReceipt }
        try writeDraftAtomically(draft, toFileName: targetFileName)
        recordHighWater(draft.version, for: draft.documentID)
        recordValidatedBase(
            for: draft.documentID,
            baseRevision: draft.baseRevision,
            baseRawData: draft.baseRawData
        )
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
        try ensureDraftRecovery()

        let fileName = Self.draftFileName(for: documentID)
        let targetURL = draftsDirectoryURL.appendingPathComponent(fileName, isDirectory: false)

        switch inspectDraftMetadata(for: documentID) {
        case .valid(let existing):
            let currentFloor = max(versionHighWaterByDocumentID[documentID] ?? 0, existing.version)
            versionHighWaterByDocumentID[documentID] = currentFloor

            if let upToVersion {
                if currentFloor > upToVersion {
                    return .ignoredStale(currentVersion: currentFloor)
                }
                try removeRegularDraftFile(named: fileName, fullPath: targetURL.path)
                recordHighWater(upToVersion, for: documentID)
                evictValidatedBase(for: documentID)
                return .discarded(previousVersion: existing.version)
            } else {
                try removeRegularDraftFile(named: fileName, fullPath: targetURL.path)
                evictValidatedBase(for: documentID)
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
            evictValidatedBase(for: documentID)
            return .notFound

        case .invalid(let reason):
            if upToVersion != nil || reason == .ambiguousDocument {
                throw EditorDraftStoreError.invalidDraft(reason)
            }
            if reason == .nonRegularFile {
                throw EditorDraftStoreError.unsafeTargetFile(path: targetURL.path)
            }
            try removeRegularDraftFile(named: fileName, fullPath: targetURL.path)
            evictValidatedBase(for: documentID)
            return .discarded(previousVersion: nil)
        }
    }

    // MARK: - Internal Cache & High-Water Helpers

    func effectiveHighWater(for documentID: DocumentID) -> UInt64 {
        _ = inspectDraftMetadata(for: documentID)
        return versionHighWaterByDocumentID[documentID] ?? 0
    }

    func inspectDraftMetadata(for documentID: DocumentID) -> DraftMetadataInspection {
        let fileName = Self.draftFileName(for: documentID)
        switch Self.openSafeDirectory(atPath: draftsDirectoryURL.path) {
        case .missing:
            metadataCacheByFileName.removeValue(forKey: fileName)
            return .missing
        case .unsafe:
            metadataCacheByFileName.removeValue(forKey: fileName)
            return .invalid(.unreadableFile("Recovery storage is not a directory."))
        case .ioError(let err):
            return .invalid(.unreadableFile(Self.posixErrorDescription(err)))
        case .opened(let dirFD):
            defer { _ = Darwin.close(dirFD) }

            if let reason = migrateBetaSlot(for: documentID, inDirectoryFD: dirFD) { return .invalid(reason) }
            var st = stat()
            if Darwin.fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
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

            switch readDraftFile(
                inDirectoryFD: dirFD,
                fileName: fileName,
                expectedDocumentID: documentID,
                expectedSlotFileName: fileName,
                recordMetrics: true
            ) {
            case .loaded(let draft):
                recordHighWater(draft.version, for: documentID)
                return .valid(ValidDraftSummary(draft))
            case .missing:
                return .missing
            case .invalid(let reason):
                return .invalid(reason)
            }
        }
    }

    func cacheValidDraftMetadata(_ draft: EditorDraft, stagedIdentity: StagedIdentity?, fileName: String, inDirectoryFD dirFD: Int32) {
        metadataCacheByFileName.removeValue(forKey: fileName)
        guard let stagedIdentity else { return }
        // Rename can change ctime. Bind the new stat signature to the exact bytes we staged.
        let fd = Darwin.openat(dirFD, fileName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              StagedIdentity(fd: fd, stat: st) == stagedIdentity else { return }
        metadataCacheByFileName[fileName] = CachedDraftMetadata(
            signature: FileStatSignature(st),
            status: .valid(ValidDraftSummary(draft)),
            reusableBaseRevision: draft.baseRevision, stagedIdentity: stagedIdentity
        )
    }

    func recordHighWater(_ version: UInt64, for documentID: DocumentID) {
        let existing = versionHighWaterByDocumentID[documentID] ?? 0
        if version > existing {
            versionHighWaterByDocumentID[documentID] = version
        }
    }

    func isValidatedBaseCacheHit(
        for documentID: DocumentID,
        baseRevision: String,
        baseRawData: Data
    ) -> Bool {
        guard var entry = validatedBaseCacheByDocumentID[documentID],
              entry.baseRevision == baseRevision,
              entry.baseRawData.count == baseRawData.count else {
            return false
        }
        guard Self.sharesBackingBytes(entry.baseRawData, baseRawData) || entry.baseRawData == baseRawData else {
            return false
        }
        validatedBaseAccessTick &+= 1
        entry.lastAccessTick = validatedBaseAccessTick
        validatedBaseCacheByDocumentID[documentID] = entry
        return true
    }

    func recordValidatedBase(
        for documentID: DocumentID,
        baseRevision: String,
        baseRawData: Data
    ) {
        if var existing = validatedBaseCacheByDocumentID[documentID],
           existing.baseRevision == baseRevision,
           existing.baseRawData.count == baseRawData.count,
           Self.sharesBackingBytes(existing.baseRawData, baseRawData) {
            validatedBaseAccessTick &+= 1
            existing.lastAccessTick = validatedBaseAccessTick
            validatedBaseCacheByDocumentID[documentID] = existing
            return
        }

        evictValidatedBase(for: documentID)

        let byteCount = baseRawData.count
        guard byteCount <= Self.defaultMaxValidatedBaseTotalBytes else {
            return
        }

        while validatedBaseCacheByDocumentID.count >= Self.defaultMaxValidatedBaseEntries
            || validatedBaseCacheTotalBytes + byteCount > Self.defaultMaxValidatedBaseTotalBytes {
            guard let oldestKey = validatedBaseCacheByDocumentID.min(by: { lhs, rhs in
                lhs.value.lastAccessTick < rhs.value.lastAccessTick
            })?.key else {
                break
            }
            evictValidatedBase(for: oldestKey)
        }

        validatedBaseAccessTick &+= 1
        validatedBaseCacheByDocumentID[documentID] = ValidatedBaseCacheEntry(
            baseRevision: baseRevision,
            baseRawData: baseRawData,
            lastAccessTick: validatedBaseAccessTick
        )
        validatedBaseCacheTotalBytes += byteCount
    }

    func evictValidatedBase(for documentID: DocumentID) {
        if let removed = validatedBaseCacheByDocumentID.removeValue(forKey: documentID) {
            validatedBaseCacheTotalBytes = max(0, validatedBaseCacheTotalBytes - removed.baseRawData.count)
        }
    }

    func evictValidatedBases(matching shouldRemoveLibrary: (UUID) -> Bool) {
        let staleIDs = validatedBaseCacheByDocumentID.keys.filter { shouldRemoveLibrary($0.libraryID) }
        for id in staleIDs {
            evictValidatedBase(for: id)
        }
    }

    func pruneStaleCacheEntries(withPrefix prefix: String, keeping liveEntries: Set<String>) {
        let staleKeys = metadataCacheByFileName.keys.filter { key in
            key.hasPrefix(prefix) && !liveEntries.contains(key)
        }
        for key in staleKeys {
            metadataCacheByFileName.removeValue(forKey: key)
        }
    }
}
