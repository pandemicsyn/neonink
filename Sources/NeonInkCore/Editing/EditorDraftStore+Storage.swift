import Darwin
import Foundation

extension EditorDraftStore {
    enum DraftsDirectoryCleanupOpenResult {
        case missing
        case opened(Int32)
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

    // MARK: - Pinned Directory Opening & Listing

    nonisolated static func openSafeDirectory(atPath path: String) -> DraftsDirectoryOpenOutcome {
        var st = stat()
        if Darwin.lstat(path, &st) != 0 {
            let err = errno
            if err == ENOENT {
                return .missing
            }
            if err == ENOTDIR {
                return .unsafe
            }
            return .ioError(err)
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            return .unsafe
        }

        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return .missing
            }
            if err == ELOOP || err == ENOTDIR {
                return .unsafe
            }
            return .ioError(err)
        }

        var fst = stat()
        guard Darwin.fstat(fd, &fst) == 0 else {
            let err = errno
            _ = Darwin.close(fd)
            return .ioError(err)
        }
        guard (fst.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(fd)
            return .unsafe
        }

        return .opened(fd)
    }

    func openSafeDraftsDirectoryForWrite() throws -> Int32 {
        let path = draftsDirectoryURL.path
        switch Self.openSafeDirectory(atPath: path) {
        case .opened(let fd):
            return fd
        case .unsafe:
            throw EditorDraftStoreError.unsafeStorageDirectory(path: path)
        case .ioError(let err):
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open drafts directory",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        case .missing:
            break
        }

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

        let parentPath = draftsDirectoryURL.deletingLastPathComponent().path
        let parentFD = Darwin.open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if parentFD >= 0 {
            defer { _ = Darwin.close(parentFD) }
            try? Self.syncDirectoryDescriptorRaw(parentFD)
        }

        switch Self.openSafeDirectory(atPath: path) {
        case .opened(let fd):
            return fd
        case .unsafe:
            throw EditorDraftStoreError.unsafeStorageDirectory(path: path)
        case .missing:
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open drafts directory",
                underlyingDescription: Self.posixErrorDescription(ENOENT)
            )
        case .ioError(let err):
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open drafts directory",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
    }

    nonisolated func openSafeDraftsDirectoryForCleanup() throws -> DraftsDirectoryCleanupOpenResult {
        let path = draftsDirectoryURL.path
        switch Self.openSafeDirectory(atPath: path) {
        case .missing:
            return .missing
        case .opened(let fd):
            return .opened(fd)
        case .unsafe:
            throw EditorDraftStoreError.unsafeStorageDirectory(path: path)
        case .ioError(let err):
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open drafts directory",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
    }

    nonisolated static func listEntryNames(
        inDirectoryFD dirFD: Int32,
        checkCancellation: Bool
    ) throws -> [String] {
        // dup shares the directory offset, so a recovery scan would exhaust later cleanup scans.
        let streamFD = Darwin.openat(dirFD, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard streamFD >= 0 else {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "reopen pinned drafts directory",
                underlyingDescription: posixErrorDescription(errno)
            )
        }
        guard let dirStream = Darwin.fdopendir(streamFD) else {
            let err = errno
            _ = Darwin.close(streamFD)
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open drafts directory stream",
                underlyingDescription: posixErrorDescription(err)
            )
        }
        defer { _ = Darwin.closedir(dirStream) }

        var entries: [String] = []
        while true {
            if checkCancellation {
                try Task.checkCancellation()
            }
            errno = 0
            guard let entryPtr = Darwin.readdir(dirStream) else {
                let err = errno
                if err != 0 {
                    throw EditorDraftStoreError.persistenceFailed(
                        operation: "read drafts directory",
                        underlyingDescription: posixErrorDescription(err)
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

    // MARK: - Durability Barriers

    nonisolated static func syncFileDescriptor(_ fd: Int32, operation: String) throws {
        if let err = AppStateFileStorage.syncDescriptor(fd) {
            throw EditorDraftStoreError.persistenceFailed(
                operation: operation,
                underlyingDescription: posixErrorDescription(err)
            )
        }
    }

    nonisolated static func syncDirectoryDescriptorRaw(_ dirFD: Int32) throws {
        if let err = AppStateFileStorage.syncDescriptor(dirFD), err != EINVAL, err != ENOTSUP, err != EROFS {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "fsync drafts directory",
                underlyingDescription: posixErrorDescription(err)
            )
        }
    }

    func syncDirectoryDescriptor(_ dirFD: Int32) throws {
        try Self.syncDirectoryDescriptorRaw(dirFD)
        storageMetrics.directoryFsyncs += 1
    }

    // MARK: - Reading, Staging, Atomic Replace & Removal

    func readDraftFile(
        inDirectoryFD dirFD: Int32,
        fileName: String,
        expectedDocumentID: DocumentID?,
        expectedSlotFileName: String?,
        recordMetrics: Bool
    ) -> EditorDraftLoadResult {
        let shouldUpdateMetadataCache = recordMetrics && expectedSlotFileName == fileName

        var st = stat()
        if Darwin.fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = errno
            if err == ENOENT {
                if shouldUpdateMetadataCache {
                    metadataCacheByFileName.removeValue(forKey: fileName)
                }
                return .missing
            }
            return .invalid(.unreadableFile(Self.posixErrorDescription(err)))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            if shouldUpdateMetadataCache {
                metadataCacheByFileName.removeValue(forKey: fileName)
            }
            return .invalid(.nonRegularFile)
        }
        let lstatSignature = FileStatSignature(st)
        if st.st_size <= 0 {
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: lstatSignature,
                    status: .invalid(.corruptedJSON)
                )
            }
            return .invalid(.corruptedJSON)
        }
        if st.st_size > Int64(maxDraftFileBytes) {
            let reason = EditorDraftInvalidReason.fileTooLarge(
                actualBytes: st.st_size,
                maxBytes: maxDraftFileBytes
            )
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: lstatSignature,
                    status: .invalid(reason)
                )
            }
            return .invalid(reason)
        }

        let fd = Darwin.openat(dirFD, fileName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                if shouldUpdateMetadataCache {
                    metadataCacheByFileName.removeValue(forKey: fileName)
                }
                return .missing
            }
            if err == ELOOP {
                if shouldUpdateMetadataCache {
                    metadataCacheByFileName.removeValue(forKey: fileName)
                }
                return .invalid(.nonRegularFile)
            }
            return .invalid(.unreadableFile(Self.posixErrorDescription(err)))
        }
        defer { _ = Darwin.close(fd) }

        var fst = stat()
        if Darwin.fstat(fd, &fst) != 0 {
            return .invalid(.unreadableFile(Self.posixErrorDescription(errno)))
        }
        guard (fst.st_mode & S_IFMT) == S_IFREG else {
            if shouldUpdateMetadataCache {
                metadataCacheByFileName.removeValue(forKey: fileName)
            }
            return .invalid(.nonRegularFile)
        }
        let fileSignature = FileStatSignature(fst)
        if fst.st_size <= 0 {
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: fileSignature,
                    status: .invalid(.corruptedJSON)
                )
            }
            return .invalid(.corruptedJSON)
        }
        if fst.st_size > Int64(maxDraftFileBytes) {
            let reason = EditorDraftInvalidReason.fileTooLarge(
                actualBytes: fst.st_size,
                maxBytes: maxDraftFileBytes
            )
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: fileSignature,
                    status: .invalid(reason)
                )
            }
            return .invalid(reason)
        }

        if recordMetrics {
            storageMetrics.draftFileReads += 1
        }
        let data: Data
        switch Self.readBoundedData(from: fd, maxBytes: maxDraftFileBytes) {
        case .success(let bytes):
            data = bytes
        case .tooLarge(let actual):
            let reason = EditorDraftInvalidReason.fileTooLarge(
                actualBytes: actual,
                maxBytes: maxDraftFileBytes
            )
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: fileSignature,
                    status: .invalid(reason)
                )
            }
            return .invalid(reason)
        case .failure(let message):
            return .invalid(.unreadableFile(message))
        }

        guard !data.isEmpty else {
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: fileSignature,
                    status: .invalid(.corruptedJSON)
                )
            }
            return .invalid(.corruptedJSON)
        }

        if recordMetrics {
            storageMetrics.draftJSONDecodes += 1
        }
        let envelope: DraftPayloadEnvelope
        do {
            envelope = try JSONDecoder().decode(DraftPayloadEnvelope.self, from: data)
        } catch {
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: fileSignature,
                    status: .invalid(.corruptedJSON)
                )
            }
            return .invalid(.corruptedJSON)
        }

        let decoded: EditorDraft
        switch envelope.payload {
        case .unsupportedSchema(let found):
            let reason = EditorDraftInvalidReason.unsupportedSchemaVersion(
                found: found,
                supported: EditorDraft.currentSchemaVersion
            )
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: fileSignature,
                    status: .invalid(reason)
                )
            }
            return .invalid(reason)
        case .supported(let draft):
            decoded = draft
        }

        if let invalidReason = validateDraft(
            decoded,
            expectedDocumentID: expectedDocumentID,
            expectedFileName: expectedSlotFileName,
            allowValidatedBaseCache: false,
            recordMetrics: recordMetrics
        ) {
            if shouldUpdateMetadataCache {
                metadataCacheByFileName[fileName] = CachedDraftMetadata(
                    signature: fileSignature,
                    status: .invalid(invalidReason)
                )
            }
            return .invalid(invalidReason)
        }

        if shouldUpdateMetadataCache {
            metadataCacheByFileName[fileName] = CachedDraftMetadata(
                signature: fileSignature,
                status: .valid(ValidDraftSummary(decoded))
            )
        }
        return .loaded(decoded)
    }

    /// A beta key can mix normalization forms anywhere in the path. Discover those keys
    /// once per library, on its first potentially ambiguous lookup, without decoding draft bodies.
    nonisolated func betaSlotIndex(for libraryID: UUID, inDirectoryFD dirFD: Int32) throws -> [DocumentID: Set<String>] {
        struct Header: Decodable { let documentID: DocumentID }
        var index: [DocumentID: Set<String>] = [:]
        for name in try Self.listEntryNames(inDirectoryFD: dirFD, checkCancellation: false)
            where Self.parseCanonicalDraftFileName(name) == libraryID {
            let fd = Darwin.openat(dirFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { Darwin.close(fd) }
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size > 0, info.st_size <= Int64(maxDraftFileBytes),
                  case .success(let data) = Self.readBoundedData(from: fd, maxBytes: maxDraftFileBytes),
                  let id = try? JSONDecoder().decode(Header.self, from: data).documentID,
                  id.libraryID == libraryID, Self.isValidRelativePath(id.relativePath),
                  Self.betaFileName(for: id) == name, Self.draftFileName(for: id) != name else { continue }
            index[id, default: []].insert(name)
        }
        return index
    }

    nonisolated static func mayHaveBetaSlot(_ path: String) -> Bool {
        // The Kelvin sign, Greek question mark and Greek varia normalize to
        // ASCII alone. Other ASCII paths never need a beta index scan.
        path.utf8.contains { $0 >= 128 || $0 == 0x4B || $0 == 0x3B || $0 == 0x60 }
    }

    /// Only after cycle recovery: a pending beta journal still owns its original filenames.
    /// Leave validation to the normal reader so a lone corrupt draft remains discardable.
    func migrateBetaSlot(for id: DocumentID, inDirectoryFD dirFD: Int32) -> EditorDraftInvalidReason? {
        guard Self.mayHaveBetaSlot(id.relativePath) else { return nil }
        if betaSlotsByLibrary[id.libraryID] == nil {
            do { betaSlotsByLibrary[id.libraryID] = try betaSlotIndex(for: id.libraryID, inDirectoryFD: dirFD) }
            catch { return .ambiguousDocument }
        }
        var source: String?
        for name in Self.betaSlots(for: id).union(betaSlotsByLibrary[id.libraryID]?[id] ?? []) {
            var info = stat()
            if Darwin.fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { continue }
                return .ambiguousDocument
            }
            guard source == nil, (info.st_mode & S_IFMT) == S_IFREG else { return .ambiguousDocument }
            source = name
        }
        guard let source else { return nil }
        let target = Self.draftFileName(for: id)
        guard (try? lockDraftDirectory(dirFD)) != nil, Darwin.renameatx_np(dirFD, source, dirFD, target, UInt32(RENAME_EXCL)) == 0 else { return .ambiguousDocument }
        metadataCacheByFileName.removeValue(forKey: source)
        do { try syncDirectoryDescriptor(dirFD) }
        catch { return .unreadableFile(error.localizedDescription) }
        return nil
    }

    /// The pinned descriptor owns the lock until close. Other stores must not
    /// publish a save between recovery preflight and rename, or purge a live stage.
    func lockDraftDirectory(_ dirFD: Int32) throws {
        guard flock(dirFD, LOCK_EX | LOCK_NB) == 0 else {
            throw EditorDraftStoreError.persistenceFailed(operation: "lock draft storage", underlyingDescription: Self.posixErrorDescription(errno))
        }
    }

    func verifyTargetSlotWritable(named fileName: String, inDirectoryFD dirFD: Int32) throws {
        var st = stat()
        if Darwin.fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                let path = draftsDirectoryURL.appendingPathComponent(fileName, isDirectory: false).path
                throw EditorDraftStoreError.unsafeTargetFile(path: path)
            }
            // Only replace the valid record inspected by save or rename planning.
            // A concurrent replacement or an unreadable slot needs a fresh decision.
            guard let cached = metadataCacheByFileName[fileName], cached.signature == FileStatSignature(st) else {
                throw EditorDraftStoreError.invalidDraft(.ambiguousDocument)
            }
            if case .invalid(let reason) = cached.status {
                throw EditorDraftStoreError.invalidDraft(reason)
            }
        } else {
            let err = errno
            if err != ENOENT {
                throw EditorDraftStoreError.persistenceFailed(
                    operation: "inspect draft slot",
                    underlyingDescription: Self.posixErrorDescription(err)
                )
            }
        }
    }

    @discardableResult
    func writeStagedFile(
        _ data: Data,
        fileName: String,
        inDirectoryFD dirFD: Int32,
        operationSubject: String,
        clonedPrefixBytes: Int? = nil
    ) throws -> StagedIdentity? {
        let fd = Darwin.openat(
            dirFD,
            fileName,
            O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | (clonedPrefixBytes == nil ? O_CREAT | O_EXCL : 0),
            mode_t(0o600)
        )
        guard fd >= 0 else {
            let err = errno
            if clonedPrefixBytes != nil { _ = Darwin.unlinkat(dirFD, fileName, 0) }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "create \(operationSubject)",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }

        var stagedSuccessfully = false
        defer {
            _ = Darwin.close(fd)
            if !stagedSuccessfully {
                _ = Darwin.unlinkat(dirFD, fileName, 0)
            }
        }

        if let clonedPrefixBytes {
            let offset = off_t(clonedPrefixBytes)
            var st = stat()
            guard Darwin.fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_nlink == 1,
                  st.st_size >= offset, Darwin.ftruncate(fd, offset) == 0, Darwin.lseek(fd, offset, SEEK_SET) == offset else {
                throw EditorDraftStoreError.persistenceFailed(operation: "truncate cloned draft", underlyingDescription: Self.posixErrorDescription(errno))
            }
        }

        if let writeError = AppStateFileStorage.writeAllBytes(data, to: fd) {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "write \(operationSubject)",
                underlyingDescription: Self.posixErrorDescription(writeError)
            )
        }

        try Self.syncFileDescriptor(fd, operation: "fsync \(operationSubject)")
        stagedSuccessfully = true
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else { return nil }
        return StagedIdentity(fd: fd, stat: st)
    }

    func stageDraftTempFile(
        _ draft: EditorDraft,
        fileName: String,
        inDirectoryFD dirFD: Int32
    ) throws -> StagedIdentity? {
        // Keep v1 JSON self-contained. Put the immutable base first so APFS can share its
        // blocks across atomic replacements without encoding or writing it again.
        let header = Data(#"{"baseRawData":""#.utf8)
        let prefixBytes = header.count + (draft.baseRawData.count + 2) / 3 * 4 + 1
        var suffix = try JSONEncoder().encode(EditorDraft.Metadata(draft: draft))
        suffix[0] = 0x2C // Replace the metadata object's opening brace with a comma.
        let totalBytes = prefixBytes + suffix.count
        guard totalBytes <= maxDraftFileBytes else {
            throw EditorDraftStoreError.invalidDraft(.fileTooLarge(actualBytes: Int64(totalBytes), maxBytes: maxDraftFileBytes))
        }

        let cloned = clonePreviousDraft(draft, to: fileName, inDirectoryFD: dirFD)
        if !cloned {
            var data = header
            data.reserveCapacity(totalBytes)
            data.append(draft.baseRawData.base64EncodedData())
            data.append(0x22) // Close the base64 string.
            data.append(suffix)
            suffix = data
        }
        return try writeStagedFile(suffix, fileName: fileName, inDirectoryFD: dirFD,
                                   operationSubject: "temporary draft file", clonedPrefixBytes: cloned ? prefixBytes : nil)
    }

    private func clonePreviousDraft(_ draft: EditorDraft, to temp: String, inDirectoryFD dirFD: Int32) -> Bool {
        guard draft.baseRawData.count >= 32 * 1024 else { return false }
        let name = Self.draftFileName(for: draft.documentID)
        guard let cached = metadataCacheByFileName[name], cached.reusableBaseRevision == draft.baseRevision, let identity = cached.stagedIdentity else {
            return false
        }
        let fd = Darwin.openat(dirFD, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, FileStatSignature(st) == cached.signature, StagedIdentity(fd: fd, stat: st) == identity,
              Darwin.fclonefileat(fd, dirFD, temp, 0) == 0 else { return false }
        guard Darwin.fstat(fd, &st) == 0, FileStatSignature(st) == cached.signature, StagedIdentity(fd: fd, stat: st) == identity else {
            _ = Darwin.unlinkat(dirFD, temp, 0)
            return false
        }
        return true
    }

    func writeDraftAtomically(_ draft: EditorDraft, toFileName targetFileName: String) throws {
        let dirFD = try openSafeDraftsDirectoryForWrite()
        defer { _ = Darwin.close(dirFD) }

        try lockDraftDirectory(dirFD)
        try verifyTargetSlotWritable(named: targetFileName, inDirectoryFD: dirFD)

        let tempFileName = ".draft.\(UUID().uuidString).tmp"
        let identity = try stageDraftTempFile(draft, fileName: tempFileName, inDirectoryFD: dirFD)

        if Darwin.renameat(dirFD, tempFileName, dirFD, targetFileName) != 0 {
            let err = errno
            _ = Darwin.unlinkat(dirFD, tempFileName, 0)
            throw EditorDraftStoreError.persistenceFailed(
                operation: "replace draft file atomically",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }

        try syncDirectoryDescriptor(dirFD)
        cacheValidDraftMetadata(draft, stagedIdentity: identity, fileName: targetFileName, inDirectoryFD: dirFD)
    }

    func removeRegularDraftFile(named fileName: String, fullPath: String) throws {
        let dirFD: Int32
        switch try openSafeDraftsDirectoryForCleanup() {
        case .missing:
            metadataCacheByFileName.removeValue(forKey: fileName)
            return
        case .opened(let openedFD):
            dirFD = openedFD
        }
        defer { _ = Darwin.close(dirFD) }

        if Self.parseCanonicalDraftFileName(fileName) != nil { try lockDraftDirectory(dirFD) }
        var st = stat()
        if Darwin.fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = errno
            if err == ENOENT {
                metadataCacheByFileName.removeValue(forKey: fileName)
                return
            }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "inspect draft file before removal",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw EditorDraftStoreError.unsafeTargetFile(path: fullPath)
        }
        if Darwin.unlinkat(dirFD, fileName, 0) != 0 {
            let err = errno
            if err == ENOENT {
                metadataCacheByFileName.removeValue(forKey: fileName)
                return
            }
            throw EditorDraftStoreError.persistenceFailed(
                operation: "remove draft file",
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }

        try syncDirectoryDescriptor(dirFD)
        metadataCacheByFileName.removeValue(forKey: fileName)
    }

    func copyRegularFileWithFsync(
        inDirectoryFD dirFD: Int32,
        fromName: String,
        toName: String
    ) throws {
        let srcFD = Darwin.openat(dirFD, fromName, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard srcFD >= 0 else {
            throw EditorDraftStoreError.persistenceFailed(
                operation: "open cycle draft for backup",
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }
        defer { _ = Darwin.close(srcFD) }

        var srcStat = stat()
        guard Darwin.fstat(srcFD, &srcStat) == 0, (srcStat.st_mode & S_IFMT) == S_IFREG else {
            let sourcePath = draftsDirectoryURL.appendingPathComponent(fromName, isDirectory: false).path
            throw EditorDraftStoreError.unsafeTargetFile(path: sourcePath)
        }

        let bytes = try AppStateFileStorage.readBoundedRegularFile(
            fd: srcFD, fullPath: fromName, maxBytes: maxDraftFileBytes
        ).data
        try writeStagedFile(bytes, fileName: toName, inDirectoryFD: dirFD, operationSubject: "cycle draft backup")
    }

    // MARK: - Validation

    func validateDraft(
        _ draft: EditorDraft,
        expectedDocumentID: DocumentID?,
        expectedFileName: String?,
        allowValidatedBaseCache: Bool,
        recordMetrics: Bool = true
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

        if let expectedFileName, Self.draftFileName(for: draft.documentID) != expectedFileName,
           Self.betaFileName(for: draft.documentID) != expectedFileName {
            return .documentIDMismatch
        }

        guard draft.version >= 1 else {
            return .invalidVersion
        }

        guard DocumentRevisionHasher.isValidRevision(draft.baseRevision) else {
            return .baseRevisionMismatch
        }

        if allowValidatedBaseCache,
           isValidatedBaseCacheHit(
               for: draft.documentID,
               baseRevision: draft.baseRevision,
               baseRawData: draft.baseRawData
           ) {
            return nil
        }

        if recordMetrics {
            storageMetrics.baseSHA256Hashes += 1
        }
        let computedRevision = DocumentRevisionHasher.sha256Hex(data: draft.baseRawData)
        guard draft.baseRevision == computedRevision else {
            return .baseRevisionMismatch
        }

        if recordMetrics {
            storageMetrics.baseUTF8Validations += 1
        }
        guard UTF8Validation.isValid(draft.baseRawData) else {
            return .invalidBaseUTF8
        }

        return nil
    }

    // MARK: - Low-Level Static POSIX & Filename Helpers

    nonisolated static func readBoundedData(from fd: Int32, maxBytes: Int) -> BoundedReadResult {
        do {
            return .success(try AppStateFileStorage.readBoundedRegularFile(
                fd: fd, fullPath: "draft", maxBytes: maxBytes
            ).data)
        } catch AppStateFileStorageError.exceedsLimit {
            var st = stat()
            return .tooLarge(Darwin.fstat(fd, &st) == 0 ? st.st_size : Int64(maxBytes))
        } catch AppStateFileStorageError.ioFailure(_, _, _, let detail) {
            return .failure(detail)
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    nonisolated static func sharesBackingBytes(_ lhs: Data, _ rhs: Data) -> Bool {
        if lhs.isEmpty && rhs.isEmpty {
            return true
        }
        guard lhs.count == rhs.count else {
            return false
        }
        return lhs.withUnsafeBytes { lhsRaw in
            rhs.withUnsafeBytes { rhsRaw in
                guard let lhsBase = lhsRaw.baseAddress, let rhsBase = rhsRaw.baseAddress else {
                    return false
                }
                return lhsBase == rhsBase
            }
        }
    }

    nonisolated static func libraryFilePrefix(for libraryID: UUID) -> String {
        "\(libraryID.uuidString.lowercased())."
    }

    nonisolated static func draftFileName(for documentID: DocumentID) -> String {
        slotName(libraryID: documentID.libraryID, path: documentID.relativePath.precomposedStringWithCanonicalMapping)
    }

    nonisolated static func betaFileName(for documentID: DocumentID) -> String {
        slotName(libraryID: documentID.libraryID, path: documentID.relativePath)
    }

    /// Probe the supplied spelling and the decomposed spelling used by older Mac filesystems.
    nonisolated static func betaSlots(for id: DocumentID) -> Set<String> {
        guard !id.relativePath.utf8.allSatisfy({ $0 < 128 }) else { return [] }
        let decomposed = slotName(libraryID: id.libraryID, path: id.relativePath.decomposedStringWithCanonicalMapping)
        return Set([betaFileName(for: id), decomposed]).subtracting([draftFileName(for: id)])
    }

    private nonisolated static func slotName(libraryID: UUID, path: String) -> String {
        let key = "\(libraryID.uuidString)\0\(path)"
        let digest = DocumentRevisionHasher.sha256Hex(data: Data(key.utf8))
        return "\(libraryFilePrefix(for: libraryID))\(digest).draft.json"
    }

    /// Parses an exact canonical draft filename (`<lowercase-uuid>.<64-lowercase-hex-sha256>.draft.json`)
    /// and returns its owning library UUID, or `nil` for any malformed, temporary, or unrecognized name.
    nonisolated static func parseCanonicalDraftFileName(_ fileName: String) -> UUID? {
        let suffix = ".draft.json"
        let bytes = Array(fileName.utf8)
        // 36 (canonical lowercase UUID) + 1 ('.') + 64 (lowercase SHA-256 hex) + 11 (".draft.json") = 112
        guard bytes.count == 112, fileName.hasSuffix(suffix) else {
            return nil
        }
        guard bytes[36] == 0x2E else {
            return nil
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

    nonisolated static func isSafeSingleComponentName(_ name: String) -> Bool {
        !name.isEmpty
            && name != "."
            && name != ".."
            && !name.contains("/")
            && !name.contains("\0")
    }

    nonisolated static func isSafeCycleJournalFileName(_ fileName: String) -> Bool {
        isSafeSingleComponentName(fileName)
            && fileName.hasPrefix(".draft.cycle-journal.")
            && fileName.hasSuffix(".json")
            && fileName.utf8.count > ".draft.cycle-journal..json".utf8.count
    }

    nonisolated static func isOwnedTempFileName(_ fileName: String) -> Bool {
        isSafeSingleComponentName(fileName)
            && fileName.hasPrefix(".draft.")
            && fileName.hasSuffix(".tmp")
            && fileName.utf8.count > ".draft..tmp".utf8.count
    }

    nonisolated static func sortDocumentIDs(_ ids: some Sequence<DocumentID>) -> [DocumentID] {
        ids.sorted { lhs, rhs in
            if lhs.libraryID != rhs.libraryID {
                return lhs.libraryID.uuidString < rhs.libraryID.uuidString
            }
            return lhs.relativePath < rhs.relativePath
        }
    }

    nonisolated static func diskRelation(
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

    nonisolated static func isValidRelativePath(_ path: String) -> Bool {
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

    nonisolated static func isLowercaseHexByte(_ byte: UInt8) -> Bool {
        let isDigit = byte >= 0x30 && byte <= 0x39
        let isLowerHex = byte >= 0x61 && byte <= 0x66
        return isDigit || isLowerHex
    }

    nonisolated static func posixErrorDescription(_ code: Int32) -> String {
        if let cString = strerror(code) {
            return String(cString: cString)
        }
        return "POSIX error \(code)"
    }
}
