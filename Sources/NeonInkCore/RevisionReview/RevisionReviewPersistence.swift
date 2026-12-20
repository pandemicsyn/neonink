import Darwin
import Foundation

// MARK: - Internal Codable Schema

struct PersistedBaselineSnapshot: Codable, Equatable, Hashable, Sendable {
    var fileName: String
    var byteCount: Int
    var contentSHA256: String
    var capturedAt: Date
}

struct PersistedReviewBaseline: Codable, Equatable, Hashable, Sendable {
    var authority: DocumentRevisionAuthority
    var format: DocumentFormat
    var trigger: RevisionBaselineTrigger
    var capturedAt: Date
    var snapshot: PersistedBaselineSnapshot?
    var snapshotUnavailableReason: RevisionBaselineSnapshotUnavailableReason?

    func metadata(for documentID: DocumentID) -> RevisionBaselineMetadata {
        RevisionBaselineMetadata(
            documentID: documentID,
            format: format,
            authority: authority,
            trigger: trigger,
            capturedAt: capturedAt,
            snapshotByteCount: snapshot?.byteCount,
            snapshotUnavailableReason: snapshotUnavailableReason
        )
    }
}

struct PersistedDocumentApproval: Codable, Equatable, Hashable, Sendable {
    var authority: DocumentRevisionAuthority
    var approvedBy: RevisionApprovalActor
    var approvedAt: Date

    func record(for documentID: DocumentID) -> RevisionApprovalRecord {
        RevisionApprovalRecord(
            documentID: documentID,
            authority: authority,
            approvedBy: approvedBy,
            approvedAt: approvedAt
        )
    }
}

struct PersistedDocumentReviewRecord: Codable, Equatable, Sendable {
    var documentID: DocumentID
    var format: DocumentFormat
    var lastObservedAuthority: DocumentRevisionAuthority?
    var isDeleted: Bool
    var deletedAt: Date?
    var baseline: PersistedReviewBaseline?
    var approval: PersistedDocumentApproval?

    init(
        documentID: DocumentID,
        format: DocumentFormat? = nil,
        lastObservedAuthority: DocumentRevisionAuthority? = nil,
        isDeleted: Bool = false,
        deletedAt: Date? = nil,
        baseline: PersistedReviewBaseline? = nil,
        approval: PersistedDocumentApproval? = nil
    ) {
        self.documentID = documentID
        self.format = format ?? documentID.format
        self.lastObservedAuthority = lastObservedAuthority
        self.isDeleted = isDeleted
        self.deletedAt = deletedAt
        self.baseline = baseline
        self.approval = approval
    }
}

struct PersistedLibraryReviewRecord: Codable, Equatable, Sendable {
    var libraryID: UUID
    var documents: [String: PersistedDocumentReviewRecord]

    init(libraryID: UUID, documents: [String: PersistedDocumentReviewRecord] = [:]) {
        self.libraryID = libraryID
        self.documents = documents
    }
}

struct PersistedRevisionReviewStore: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var libraries: [String: PersistedLibraryReviewRecord]

    init(
        schemaVersion: Int = PersistedRevisionReviewStore.currentSchemaVersion,
        libraries: [String: PersistedLibraryReviewRecord] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.libraries = libraries
    }

    func libraryKey(for libraryID: UUID) -> String {
        libraryID.uuidString
    }
}

private struct RevisionReviewSchemaProbe: Decodable {
    let schemaVersion: Int
}

enum SnapshotReadFailure: Error, Equatable, Sendable {
    case missing
    case corrupted
}

// MARK: - Isolated Storage Engine

struct RevisionReviewStorageEngine: Sendable {
    static let storageDirectoryName = "RevisionReview"
    static let stateFileName = "state.json"
    static let snapshotsDirectoryName = "snapshots"
    static let maxStateFileBytes = 32 * 1024 * 1024
    static let maxSnapshotFileBytes = 32 * 1024 * 1024

    let stateURL: URL
    let stateDirectoryURL: URL
    let storageDirectoryURL: URL
    let storeFileURL: URL
    let snapshotsDirectoryURL: URL

    init(stateURL: URL) {
        let standardizedStateURL = stateURL.standardizedFileURL
        let stateDirectory = standardizedStateURL
            .deletingLastPathComponent()
            .standardizedFileURL
        let storageDir = stateDirectory
            .appendingPathComponent(Self.storageDirectoryName, isDirectory: true)
            .standardizedFileURL

        self.stateURL = standardizedStateURL
        self.stateDirectoryURL = stateDirectory
        self.storageDirectoryURL = storageDir
        self.storeFileURL = storageDir.appendingPathComponent(Self.stateFileName, isDirectory: false)
        self.snapshotsDirectoryURL = storageDir.appendingPathComponent(Self.snapshotsDirectoryName, isDirectory: true)
    }

    static func isCanonicalSnapshotFileName(_ fileName: String) -> Bool {
        guard fileName.hasSuffix(".utf8") else {
            return false
        }
        let stem = String(fileName.dropLast(5))
        guard stem.count == 36,
              let parsed = UUID(uuidString: stem),
              parsed.uuidString == stem else {
            return false
        }
        return true
    }

    func loadState() throws -> PersistedRevisionReviewStore {
        guard let baseFD = try openBaseDirectory(createIfMissing: false) else {
            return PersistedRevisionReviewStore()
        }
        defer { _ = Darwin.close(baseFD) }

        guard let storageDirFD = try openChildDirectory(
            parentFD: baseFD,
            name: Self.storageDirectoryName,
            fullPath: storageDirectoryURL.path,
            createIfMissing: false
        ) else {
            return PersistedRevisionReviewStore()
        }
        defer { _ = Darwin.close(storageDirFD) }

        let snapshotsDirFD = try openChildDirectory(
            parentFD: storageDirFD,
            name: Self.snapshotsDirectoryName,
            fullPath: snapshotsDirectoryURL.path,
            createIfMissing: false
        )
        defer {
            if let snapshotsDirFD {
                _ = Darwin.close(snapshotsDirFD)
            }
        }

        let stateFD = Darwin.openat(
            storageDirFD,
            Self.stateFileName,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        if stateFD < 0 {
            let err = errno
            if err == ENOENT {
                return PersistedRevisionReviewStore()
            }
            if err == ELOOP {
                throw RevisionReviewStoreError.corruptedStateFile(
                    path: storeFileURL.path,
                    underlyingDescription: "State path is a symbolic link."
                )
            }
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "open state",
                path: storeFileURL.path,
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }
        defer { _ = Darwin.close(stateFD) }

        let data: Data
        switch Self.readBoundedRegularFile(fd: stateFD, maxBytes: Self.maxStateFileBytes) {
        case .success(let bytes):
            data = bytes
        case .failure(.notRegularFile):
            throw RevisionReviewStoreError.corruptedStateFile(
                path: storeFileURL.path,
                underlyingDescription: "State path is not a regular file."
            )
        case .failure(.exceedsLimit):
            throw RevisionReviewStoreError.corruptedStateFile(
                path: storeFileURL.path,
                underlyingDescription: "State file exceeds maximum size limit (\(Self.maxStateFileBytes) bytes)."
            )
        case .failure(.ioFailure(let err)):
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "read state",
                path: storeFileURL.path,
                underlyingDescription: Self.posixErrorDescription(err)
            )
        }

        let decoder = JSONDecoder()
        if let probe = try? decoder.decode(RevisionReviewSchemaProbe.self, from: data),
           probe.schemaVersion > PersistedRevisionReviewStore.currentSchemaVersion || probe.schemaVersion < 1 {
            throw RevisionReviewStoreError.unsupportedSchemaVersion(
                found: probe.schemaVersion,
                supported: PersistedRevisionReviewStore.currentSchemaVersion
            )
        }

        var decoded: PersistedRevisionReviewStore
        do {
            decoded = try decoder.decode(PersistedRevisionReviewStore.self, from: data)
        } catch {
            throw RevisionReviewStoreError.corruptedStateFile(
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        if decoded.schemaVersion > PersistedRevisionReviewStore.currentSchemaVersion || decoded.schemaVersion < 1 {
            throw RevisionReviewStoreError.unsupportedSchemaVersion(
                found: decoded.schemaVersion,
                supported: PersistedRevisionReviewStore.currentSchemaVersion
            )
        }

        // Validate integrity of persisted authorities and verify referenced baseline snapshots.
        var referencedFiles = Set<String>()
        for (libKey, var library) in decoded.libraries {
            var changed = false
            for (relPath, var doc) in library.documents {
                if let observed = doc.lastObservedAuthority, !observed.isValidRevision {
                    throw RevisionReviewStoreError.corruptedStateFile(
                        path: storeFileURL.path,
                        underlyingDescription: "Invalid persisted observed revision for \(relPath)."
                    )
                }
                if let approval = doc.approval, !approval.authority.isValidRevision {
                    throw RevisionReviewStoreError.corruptedStateFile(
                        path: storeFileURL.path,
                        underlyingDescription: "Invalid persisted approval revision for \(relPath)."
                    )
                }
                if var baseline = doc.baseline {
                    if !baseline.authority.isValidRevision {
                        throw RevisionReviewStoreError.corruptedStateFile(
                            path: storeFileURL.path,
                            underlyingDescription: "Invalid persisted baseline revision for \(relPath)."
                        )
                    }
                    if let snapshot = baseline.snapshot {
                        if !Self.isCanonicalSnapshotFileName(snapshot.fileName)
                            || snapshot.byteCount < 0
                            || snapshot.byteCount > Self.maxSnapshotFileBytes {
                            baseline.snapshot = nil
                            baseline.snapshotUnavailableReason = .corruptedSnapshot
                            doc.baseline = baseline
                            library.documents[relPath] = doc
                            changed = true
                        } else if let snapshotsDirFD {
                            switch readVerifiedSnapshotText(
                                inSnapshotsDirFD: snapshotsDirFD,
                                fileName: snapshot.fileName,
                                expectedSHA256: snapshot.contentSHA256,
                                maxBytes: snapshot.byteCount
                            ) {
                            case .success:
                                referencedFiles.insert(snapshot.fileName)
                            case .failure(.missing):
                                baseline.snapshot = nil
                                baseline.snapshotUnavailableReason = .missingFromStorage
                                doc.baseline = baseline
                                library.documents[relPath] = doc
                                changed = true
                            case .failure(.corrupted):
                                baseline.snapshot = nil
                                baseline.snapshotUnavailableReason = .corruptedSnapshot
                                doc.baseline = baseline
                                library.documents[relPath] = doc
                                changed = true
                            }
                        } else {
                            baseline.snapshot = nil
                            baseline.snapshotUnavailableReason = .missingFromStorage
                            doc.baseline = baseline
                            library.documents[relPath] = doc
                            changed = true
                        }
                    }
                }
            }
            if changed {
                decoded.libraries[libKey] = library
            }
        }

        if let snapshotsDirFD {
            pruneOrphanSnapshots(inSnapshotsDirFD: snapshotsDirFD, keeping: referencedFiles)
        }
        return decoded
    }

    func saveState(_ store: PersistedRevisionReviewStore) throws {
        guard let baseFD = try openBaseDirectory(createIfMissing: true) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "open state directory",
                path: stateDirectoryURL.path,
                underlyingDescription: "State directory could not be opened."
            )
        }
        defer { _ = Darwin.close(baseFD) }

        guard let storageDirFD = try openChildDirectory(
            parentFD: baseFD,
            name: Self.storageDirectoryName,
            fullPath: storageDirectoryURL.path,
            createIfMissing: true
        ) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "create storage directory",
                path: storageDirectoryURL.path,
                underlyingDescription: "Storage directory could not be opened."
            )
        }
        defer { _ = Darwin.close(storageDirFD) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        let data: Data
        do {
            data = try encoder.encode(store)
        } catch {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "encode state",
                path: storeFileURL.path,
                underlyingDescription: error.localizedDescription
            )
        }

        guard data.count <= Self.maxStateFileBytes else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "write state",
                path: storeFileURL.path,
                underlyingDescription: "Encoded state exceeds maximum size limit (\(Self.maxStateFileBytes) bytes)."
            )
        }

        try Self.writeAtomically(
            data: data,
            inDirectoryFD: storageDirFD,
            targetName: Self.stateFileName,
            targetPath: storeFileURL.path,
            noClobber: false,
            operation: "write state"
        )
    }

    func writeSnapshotText(_ text: String) throws -> (fileName: String, byteCount: Int, contentSHA256: String) {
        guard let baseFD = try openBaseDirectory(createIfMissing: true) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "open state directory",
                path: stateDirectoryURL.path,
                underlyingDescription: "State directory could not be opened."
            )
        }
        defer { _ = Darwin.close(baseFD) }

        guard let storageDirFD = try openChildDirectory(
            parentFD: baseFD,
            name: Self.storageDirectoryName,
            fullPath: storageDirectoryURL.path,
            createIfMissing: true
        ) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "create storage directory",
                path: storageDirectoryURL.path,
                underlyingDescription: "Storage directory could not be opened."
            )
        }
        defer { _ = Darwin.close(storageDirFD) }

        guard let snapshotsDirFD = try openChildDirectory(
            parentFD: storageDirFD,
            name: Self.snapshotsDirectoryName,
            fullPath: snapshotsDirectoryURL.path,
            createIfMissing: true
        ) else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "create snapshots directory",
                path: snapshotsDirectoryURL.path,
                underlyingDescription: "Snapshots directory could not be opened."
            )
        }
        defer { _ = Darwin.close(snapshotsDirFD) }

        let fileName = "\(UUID().uuidString).utf8"
        let targetPath = snapshotsDirectoryURL.appendingPathComponent(fileName, isDirectory: false).path
        let data = Data(text.utf8)
        let contentSHA256 = DocumentRevisionHasher.sha256Hex(data: data)

        try Self.writeAtomically(
            data: data,
            inDirectoryFD: snapshotsDirFD,
            targetName: fileName,
            targetPath: targetPath,
            noClobber: true,
            operation: "write snapshot"
        )

        return (fileName: fileName, byteCount: data.count, contentSHA256: contentSHA256)
    }

    func readVerifiedSnapshotText(
        fileName: String,
        expectedSHA256: String,
        maxBytes: Int = RevisionReviewStorageEngine.maxSnapshotFileBytes
    ) -> Result<String, SnapshotReadFailure> {
        guard Self.isCanonicalSnapshotFileName(fileName) else {
            return .failure(.corrupted)
        }

        switch openExistingSnapshotsDirectory() {
        case .missing:
            return .failure(.missing)
        case .rejected:
            return .failure(.corrupted)
        case .opened(let snapshotsDirFD):
            defer { _ = Darwin.close(snapshotsDirFD) }
            return readVerifiedSnapshotText(
                inSnapshotsDirFD: snapshotsDirFD,
                fileName: fileName,
                expectedSHA256: expectedSHA256,
                maxBytes: maxBytes
            )
        }
    }

    func deleteSnapshotFiles(_ fileNames: [String]) {
        let canonicalNames = fileNames.filter(Self.isCanonicalSnapshotFileName)
        guard !canonicalNames.isEmpty else {
            return
        }
        guard case .opened(let snapshotsDirFD) = openExistingSnapshotsDirectory() else {
            return
        }
        defer { _ = Darwin.close(snapshotsDirFD) }

        for fileName in canonicalNames {
            unlinkCanonicalRegularSnapshot(named: fileName, inSnapshotsDirFD: snapshotsDirFD)
        }
    }

    func pruneOrphanSnapshots(keeping referencedFileNames: Set<String>) {
        guard case .opened(let snapshotsDirFD) = openExistingSnapshotsDirectory() else {
            return
        }
        defer { _ = Darwin.close(snapshotsDirFD) }

        pruneOrphanSnapshots(inSnapshotsDirFD: snapshotsDirFD, keeping: referencedFileNames)
    }

    // MARK: - Pinned Directory & File Primitives

    private enum PinnedDirectoryLookup {
        case opened(Int32)
        case missing
        case rejected
    }

    private enum BoundedFileReadError: Error {
        case notRegularFile
        case exceedsLimit
        case ioFailure(Int32)
    }

    private func openBaseDirectory(createIfMissing: Bool) throws -> Int32? {
        var fd = Darwin.open(stateDirectoryURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd >= 0 {
            return fd
        }

        let openErr = errno
        if openErr == ENOENT {
            guard createIfMissing else {
                return nil
            }
            do {
                try FileManager.default.createDirectory(
                    at: stateDirectoryURL,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw RevisionReviewStoreError.storageIOFailure(
                    operation: "create state directory",
                    path: stateDirectoryURL.path,
                    underlyingDescription: error.localizedDescription
                )
            }
            fd = Darwin.open(stateDirectoryURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if fd >= 0 {
                return fd
            }
            throw RevisionReviewStoreError.storageIOFailure(
                operation: "open state directory",
                path: stateDirectoryURL.path,
                underlyingDescription: Self.posixErrorDescription(errno)
            )
        }

        throw RevisionReviewStoreError.storageIOFailure(
            operation: "open state directory",
            path: stateDirectoryURL.path,
            underlyingDescription: Self.posixErrorDescription(openErr)
        )
    }

    private func openChildDirectory(
        parentFD: Int32,
        name: String,
        fullPath: String,
        createIfMissing: Bool
    ) throws -> Int32? {
        let fd = Darwin.openat(
            parentFD,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        if fd >= 0 {
            return fd
        }

        let openErr = errno
        if openErr == ENOENT {
            guard createIfMissing else {
                return nil
            }

            let mkdirResult = Darwin.mkdirat(parentFD, name, mode_t(0o700))
            let mkdirErr = mkdirResult == 0 ? 0 : errno
            let createdByUs = (mkdirResult == 0)
            if !createdByUs && mkdirErr != EEXIST {
                throw RevisionReviewStoreError.storageIOFailure(
                    operation: "create directory",
                    path: fullPath,
                    underlyingDescription: Self.posixErrorDescription(mkdirErr)
                )
            }

            let openedFD = Darwin.openat(
                parentFD,
                name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard openedFD >= 0 else {
                throw Self.directoryOpenError(
                    parentFD: parentFD,
                    name: name,
                    fullPath: fullPath,
                    errnoValue: errno
                )
            }

            if createdByUs {
                guard Darwin.fchmod(openedFD, mode_t(0o700)) == 0 else {
                    let chmodErr = errno
                    _ = Darwin.close(openedFD)
                    throw RevisionReviewStoreError.storageIOFailure(
                        operation: "chmod directory",
                        path: fullPath,
                        underlyingDescription: Self.posixErrorDescription(chmodErr)
                    )
                }
            }
            return openedFD
        }

        throw Self.directoryOpenError(
            parentFD: parentFD,
            name: name,
            fullPath: fullPath,
            errnoValue: openErr
        )
    }

    private func openExistingSnapshotsDirectory() -> PinnedDirectoryLookup {
        let baseFD = Darwin.open(stateDirectoryURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if baseFD < 0 {
            return errno == ENOENT ? .missing : .rejected
        }
        defer { _ = Darwin.close(baseFD) }

        let storageDirFD = Darwin.openat(
            baseFD,
            Self.storageDirectoryName,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        if storageDirFD < 0 {
            return errno == ENOENT ? .missing : .rejected
        }
        defer { _ = Darwin.close(storageDirFD) }

        let snapshotsDirFD = Darwin.openat(
            storageDirFD,
            Self.snapshotsDirectoryName,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        if snapshotsDirFD < 0 {
            return errno == ENOENT ? .missing : .rejected
        }
        return .opened(snapshotsDirFD)
    }

    private func readVerifiedSnapshotText(
        inSnapshotsDirFD snapshotsDirFD: Int32,
        fileName: String,
        expectedSHA256: String,
        maxBytes: Int
    ) -> Result<String, SnapshotReadFailure> {
        guard Self.isCanonicalSnapshotFileName(fileName) else {
            return .failure(.corrupted)
        }

        let fd = Darwin.openat(
            snapshotsDirFD,
            fileName,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return .failure(.missing)
            }
            return .failure(.corrupted)
        }
        defer { _ = Darwin.close(fd) }

        let data: Data
        switch Self.readBoundedRegularFile(fd: fd, maxBytes: maxBytes) {
        case .success(let bytes):
            data = bytes
        case .failure:
            return .failure(.corrupted)
        }

        let actualSHA256 = DocumentRevisionHasher.sha256Hex(data: data)
        guard actualSHA256 == expectedSHA256 else {
            return .failure(.corrupted)
        }

        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(.corrupted)
        }
        return .success(text)
    }

    private func pruneOrphanSnapshots(
        inSnapshotsDirFD snapshotsDirFD: Int32,
        keeping referencedFileNames: Set<String>
    ) {
        let dupFD = Darwin.fcntl(snapshotsDirFD, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0 else {
            return
        }
        guard let dirStream = Darwin.fdopendir(dupFD) else {
            _ = Darwin.close(dupFD)
            return
        }
        defer { _ = Darwin.closedir(dirStream) }

        var candidates: [String] = []
        while let entryPtr = Darwin.readdir(dirStream) {
            let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr -> String in
                let capacity = MemoryLayout.size(ofValue: entryPtr.pointee.d_name)
                return ptr.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(cString: $0)
                }
            }
            guard Self.isCanonicalSnapshotFileName(name),
                  !referencedFileNames.contains(name) else {
                continue
            }
            let dType = Int32(entryPtr.pointee.d_type)
            if dType != DT_UNKNOWN && dType != DT_REG {
                continue
            }
            candidates.append(name)
        }

        for fileName in candidates {
            unlinkCanonicalRegularSnapshot(named: fileName, inSnapshotsDirFD: snapshotsDirFD)
        }
    }

    private func unlinkCanonicalRegularSnapshot(
        named fileName: String,
        inSnapshotsDirFD snapshotsDirFD: Int32
    ) {
        guard Self.isCanonicalSnapshotFileName(fileName) else {
            return
        }
        var st = stat()
        guard Darwin.fstatat(snapshotsDirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        _ = Darwin.unlinkat(snapshotsDirFD, fileName, 0)
    }

    private static func readBoundedRegularFile(
        fd: Int32,
        maxBytes: Int
    ) -> Result<Data, BoundedFileReadError> {
        guard maxBytes >= 0 else {
            return .failure(.exceedsLimit)
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            return .failure(.ioFailure(errno))
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .failure(.notRegularFile)
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            return .failure(.exceedsLimit)
        }

        var data = Data()
        if st.st_size > 0 {
            data.reserveCapacity(Int(st.st_size))
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let readResult: (count: Int, err: Int32) = buffer.withUnsafeMutableBytes { rawBuffer in
                guard let baseAddress = rawBuffer.baseAddress else { return (0, 0) }
                while true {
                    let result = Darwin.read(fd, baseAddress, rawBuffer.count)
                    if result < 0 {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        return (-1, err)
                    }
                    return (result, 0)
                }
            }
            if readResult.count < 0 {
                return .failure(.ioFailure(readResult.err))
            }
            if readResult.count == 0 {
                break
            }
            if readResult.count > maxBytes - data.count {
                return .failure(.exceedsLimit)
            }
            data.append(buffer, count: readResult.count)
        }

        return .success(data)
    }

    private static func writeAtomically(
        data: Data,
        inDirectoryFD dirFD: Int32,
        targetName: String,
        targetPath: String,
        noClobber: Bool,
        operation: String
    ) throws {
        if !noClobber {
            var existingStat = stat()
            if Darwin.fstatat(dirFD, targetName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
                guard (existingStat.st_mode & S_IFMT) == S_IFREG else {
                    throw RevisionReviewStoreError.storageIOFailure(
                        operation: operation,
                        path: targetPath,
                        underlyingDescription: "Target path is a symbolic link or not a regular file."
                    )
                }
            } else {
                let statErr = errno
                if statErr != ENOENT {
                    throw RevisionReviewStoreError.storageIOFailure(
                        operation: operation,
                        path: targetPath,
                        underlyingDescription: posixErrorDescription(statErr)
                    )
                }
            }
        }

        let tempName = ".\(targetName).\(UUID().uuidString).tmp"
        var tempFD = Darwin.openat(
            dirFD,
            tempName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard tempFD >= 0 else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: operation,
                path: targetPath,
                underlyingDescription: posixErrorDescription(errno)
            )
        }

        var committed = false
        defer {
            if tempFD >= 0 {
                _ = Darwin.close(tempFD)
            }
            if !committed {
                _ = Darwin.unlinkat(dirFD, tempName, 0)
            }
        }

        guard Darwin.fchmod(tempFD, mode_t(0o600)) == 0 else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: operation,
                path: targetPath,
                underlyingDescription: posixErrorDescription(errno)
            )
        }

        if let writeErr = writeAllBytes(data, to: tempFD) {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: operation,
                path: targetPath,
                underlyingDescription: posixErrorDescription(writeErr)
            )
        }

        guard Darwin.fsync(tempFD) == 0 else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: operation,
                path: targetPath,
                underlyingDescription: posixErrorDescription(errno)
            )
        }

        let closeResult = Darwin.close(tempFD)
        tempFD = -1
        guard closeResult == 0 else {
            throw RevisionReviewStoreError.storageIOFailure(
                operation: operation,
                path: targetPath,
                underlyingDescription: posixErrorDescription(errno)
            )
        }

        if noClobber {
            let renameResult = Darwin.renameatx_np(
                dirFD,
                tempName,
                dirFD,
                targetName,
                UInt32(RENAME_EXCL)
            )
            if renameResult != 0 {
                let err = errno
                if err == ENOTSUP {
                    guard Darwin.linkat(dirFD, tempName, dirFD, targetName, 0) == 0 else {
                        throw RevisionReviewStoreError.storageIOFailure(
                            operation: operation,
                            path: targetPath,
                            underlyingDescription: posixErrorDescription(errno)
                        )
                    }
                    _ = Darwin.unlinkat(dirFD, tempName, 0)
                } else {
                    throw RevisionReviewStoreError.storageIOFailure(
                        operation: operation,
                        path: targetPath,
                        underlyingDescription: posixErrorDescription(err)
                    )
                }
            }
        } else {
            guard Darwin.renameat(dirFD, tempName, dirFD, targetName) == 0 else {
                throw RevisionReviewStoreError.storageIOFailure(
                    operation: operation,
                    path: targetPath,
                    underlyingDescription: posixErrorDescription(errno)
                )
            }
        }

        committed = true
        _ = Darwin.fsync(dirFD)
    }

    private static func writeAllBytes(_ data: Data, to fd: Int32) -> Int32? {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return nil }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(
                    fd,
                    baseAddress.advanced(by: offset),
                    rawBuffer.count - offset
                )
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
    }

    private static func directoryOpenError(
        parentFD: Int32,
        name: String,
        fullPath: String,
        errnoValue: Int32
    ) -> RevisionReviewStoreError {
        var st = stat()
        if errnoValue == ELOOP
            || (errnoValue == ENOTDIR
                && Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0
                && (st.st_mode & S_IFMT) == S_IFLNK) {
            return .storageIOFailure(
                operation: "open directory",
                path: fullPath,
                underlyingDescription: "Refused to follow symbolic link at app-owned storage directory."
            )
        }
        return .storageIOFailure(
            operation: "open directory",
            path: fullPath,
            underlyingDescription: posixErrorDescription(errnoValue)
        )
    }

    private static func posixErrorDescription(_ err: Int32) -> String {
        String(cString: strerror(err))
    }
}
