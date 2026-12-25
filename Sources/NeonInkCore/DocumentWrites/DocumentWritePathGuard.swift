import Darwin
import Foundation

struct ValidatedWriteTarget: Sendable {
    let relativePath: String
    let components: [String]
    let directoryComponents: [String]
    let fileName: String
    let format: DocumentFormat
}

struct OpenedRootDirectory {
    let fd: Int32
    let canonicalRootURL: URL
    let realPath: String
    let identity: FilesystemIdentity

    func close() {
        _ = Darwin.close(fd)
    }
}

struct VerifiedRegularFileRead {
    let data: Data
    let mode: mode_t
    let filesystemIdentity: FilesystemIdentity
    let modifiedAt: Date
    let canonicalRelativePath: String
    let onDiskFileName: String
}

struct CreatedDirectoryRecord: Sendable {
    let parentRelativePath: String
    let parentIdentity: FilesystemIdentity
    let name: String
    let createdIdentity: FilesystemIdentity
}

struct OpenedParentDirectory {
    let fd: Int32
    let ownsFD: Bool
    let identity: FilesystemIdentity
    /// Directories created during create-mode traversal (parent-to-child order),
    /// paired with exact `(dev, ino)` identities so failure cleanup can never remove a swapped directory.
    let createdDirectories: [CreatedDirectoryRecord]

    func close() {
        if ownsFD {
            _ = Darwin.close(fd)
        }
    }
}

enum LeafInspection {
    case missing
    case regularFile(size: Int64, mode: mode_t)
}

enum DocumentWritePathGuard {
    static let maxPathBytes = 4096
    static let maxComponentBytes = 255
    static let maxComponentCount = 64

    /// Independently validates a caller-supplied relative path syntax
    /// without reading any library-specific metadata (safe to run before authorization).
    static func validateComponents(path: String) throws -> [String] {
        guard !path.isEmpty else {
            throw DocumentWriteError.invalidPath(reason: "Path must not be empty.")
        }
        guard path.utf8.count <= maxPathBytes else {
            throw DocumentWriteError.invalidPath(reason: "Path exceeds maximum length.")
        }
        if path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw DocumentWriteError.invalidPath(reason: "Path must not be blank.")
        }
        if path.unicodeScalars.contains(where: { $0.value <= 0x1F || $0.value == 0x7F }) {
            throw DocumentWriteError.invalidPath(reason: "Path must not contain control characters or NUL bytes.")
        }
        if path.unicodeScalars.contains("\\") {
            throw DocumentWriteError.invalidPath(reason: "Path must use forward slashes only.")
        }
        if path.unicodeScalars.first == "/" {
            throw DocumentWriteError.invalidPath(reason: "Path must be relative to the library root.")
        }
        if path.unicodeScalars.last == "/" {
            throw DocumentWriteError.invalidPath(reason: "Path must refer to a file, not a directory.")
        }

        // A combining mark can join a slash in one Swift Character. Each openat
        // argument must still be exactly one filesystem component.
        let components = LibraryFileSystem.pathComponents(path)
        guard !components.isEmpty else {
            throw DocumentWriteError.invalidPath(reason: "Path must not be empty.")
        }
        guard components.count <= maxComponentCount else {
            throw DocumentWriteError.invalidPath(reason: "Path exceeds maximum directory depth.")
        }

        for component in components {
            guard !component.isEmpty else {
                throw DocumentWriteError.invalidPath(reason: "Path must not contain empty segments.")
            }
            guard component != ".", component != ".." else {
                throw DocumentWriteError.invalidPath(reason: "Path must not contain '.' or '..' segments.")
            }
            guard component.utf8.count <= maxComponentBytes else {
                throw DocumentWriteError.invalidPath(reason: "Path component exceeds maximum byte length.")
            }
        }

        let normalizedPath = components.joined(separator: "/")

        // Hidden files and directories are universally disallowed regardless of library exclusions.
        if components.contains(where: { $0.unicodeScalars.first == "." }) {
            throw DocumentWriteError.excludedPath(path: normalizedPath)
        }

        return components
    }

    static func validateTargetSyntaxAndFormat(path: String) throws -> ValidatedWriteTarget {
        let components = try validateComponents(path: path)
        let normalizedPath = path
        let fileName = components[components.count - 1]
        let fileExtension = (fileName as NSString).pathExtension
        guard let format = DocumentFormat.from(fileExtension: fileExtension) else {
            throw DocumentWriteError.unsupportedFileType(path: normalizedPath)
        }

        return ValidatedWriteTarget(
            relativePath: normalizedPath,
            components: components,
            directoryComponents: Array(components.dropLast()),
            fileName: fileName,
            format: format
        )
    }

    static func isRootCaseInsensitive(rootFD: Int32) -> Bool {
        #if os(macOS)
            return Darwin.fpathconf(rootFD, _PC_CASE_SENSITIVE) == 0
        #else
            return false
        #endif
    }

    static func enforceExclusions(
        relativePath: String,
        components: [String],
        exclusions: [String],
        caseInsensitive: Bool = false, isDirectory: Bool = false
    ) throws {
        if components.contains(where: { $0.unicodeScalars.first == "." })
            || DocumentPathUtilities.hasPackageAncestorComponent(components, includeLeaf: isDirectory)
            || PinnedFileAccess.isPathExcluded(
                relativePath: relativePath, exclusions: exclusions,
                isCaseSensitiveVolume: !caseInsensitive, isDirectory: isDirectory
            ) {
            throw DocumentWriteError.excludedPath(path: relativePath)
        }
    }

    /// Pins the canonical library root to an open directory descriptor using `O_NOFOLLOW`
    /// and captures its `(dev, ino)` filesystem identity.
    static func openPinnedRootDirectory(for library: LibraryRecord) throws -> OpenedRootDirectory {
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        let fd = LocalFileAccess.openat(AT_FDCWD, PinnedFileAccess.directoryOpenPath(canonicalRoot), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            throw DocumentWriteError.libraryUnavailable(libraryID: library.id)
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(fd)
            throw DocumentWriteError.libraryUnavailable(libraryID: library.id)
        }

        guard let realPath = DocumentPathUtilities.realPathForFD(fd) else {
            _ = Darwin.close(fd)
            throw DocumentWriteError.libraryUnavailable(libraryID: library.id)
        }

        let identity = FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
        return OpenedRootDirectory(
            fd: fd,
            canonicalRootURL: canonicalRoot,
            realPath: realPath,
            identity: identity
        )
    }

    /// Re-opens the library root and confirms that both its canonical path and `(dev, ino)` identity
    /// still match the initially pinned root.
    static func reopenAndVerifyRoot(
        for library: LibraryRecord,
        expectedCanonicalRoot: URL,
        expectedIdentity: FilesystemIdentity
    ) throws -> OpenedRootDirectory {
        let currentCanonical = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        guard currentCanonical.path == expectedCanonicalRoot.path else {
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
        }

        let reopened: OpenedRootDirectory
        do {
            reopened = try openPinnedRootDirectory(for: library)
        } catch {
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
        }

        guard reopened.identity == expectedIdentity else {
            reopened.close()
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
        }
        return reopened
    }

    static func directoryIdentity(of fd: Int32) -> FilesystemIdentity? {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
    }

    static func regularFileIdentity(of fd: Int32) -> FilesystemIdentity? {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
    }

    /// Walks directory components from `rootFD` strictly with `O_NOFOLLOW | O_DIRECTORY`.
    /// - When `createMissing == false`:
    ///   - If `stopOnMissingForPreview == true`, returns `nil` as soon as a missing intermediate directory is hit
    ///     (all existing ancestors were already verified symlink-free).
    ///   - Otherwise throws `.fileNotFound`.
    /// - When `createMissing == true`:
    ///   - Creates missing intermediate directories component-by-component with `mkdirat` and opens each with `O_NOFOLLOW`.
    static func walkToParentDirectory(
        rootFD: Int32,
        target: ValidatedWriteTarget,
        createMissing: Bool,
        stopOnMissingForPreview: Bool
    ) throws -> OpenedParentDirectory? {
        try walkToParentDirectory(rootFD: rootFD, directoryComponents: target.directoryComponents,
                                  relativePath: target.relativePath, createMissing: createMissing,
                                  stopOnMissingForPreview: stopOnMissingForPreview)
    }

    static func walkToParentDirectory(
        rootFD: Int32,
        directoryComponents: [String], relativePath: String,
        createMissing: Bool,
        stopOnMissingForPreview: Bool
    ) throws -> OpenedParentDirectory? {
        guard let rootIdentity = directoryIdentity(of: rootFD) else {
            throw DocumentWriteError.ioFailure(operation: "fstat", errno: errno)
        }

        guard !directoryComponents.isEmpty else {
            return OpenedParentDirectory(
                fd: rootFD,
                ownsFD: false,
                identity: rootIdentity,
                createdDirectories: []
            )
        }

        var currentFD = rootFD
        var currentIdentity = rootIdentity
        var ownsCurrentFD = false
        var createdDirectories: [CreatedDirectoryRecord] = []
        var parentPrefix = ""

        func cleanupOnFailure() {
            if ownsCurrentFD {
                _ = Darwin.close(currentFD)
            }
            if !createdDirectories.isEmpty {
                safelyRemoveCreatedDirectories(rootFD: rootFD, records: createdDirectories)
            }
        }

        for dirComponent in directoryComponents {
            let nextFD = LocalFileAccess.openat(
                currentFD,
                dirComponent,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            if nextFD >= 0 {
                guard let nextIdentity = directoryIdentity(of: nextFD) else {
                    _ = Darwin.close(nextFD)
                    cleanupOnFailure()
                    throw DocumentWriteError.invalidFileType(path: relativePath)
                }
                guard let nextRealPath = DocumentPathUtilities.realPathForFD(nextFD) else {
                    let err = errno
                    _ = Darwin.close(nextFD)
                    cleanupOnFailure()
                    throw DocumentWriteError.ioFailure(operation: "fcntl(F_GETPATH)", errno: err)
                }
                if !DocumentPathUtilities.isFinderVisible(directoryFD: nextFD) ||
                    DocumentPathUtilities.isPackageDirectory(atRealPath: nextRealPath) {
                    _ = Darwin.close(nextFD)
                    cleanupOnFailure()
                    throw DocumentWriteError.excludedPath(path: relativePath)
                }
                if ownsCurrentFD {
                    _ = Darwin.close(currentFD)
                }
                currentFD = nextFD
                currentIdentity = nextIdentity
                ownsCurrentFD = true
                parentPrefix = parentPrefix.isEmpty ? dirComponent : "\(parentPrefix)/\(dirComponent)"
                continue
            }

            let openErr = errno
            if openErr == ELOOP {
                cleanupOnFailure()
                throw DocumentWriteError.symlinkNotAllowed(path: relativePath)
            }

            if openErr == ENOTDIR {
                var st = stat()
                if Darwin.fstatat(currentFD, dirComponent, &st, AT_SYMLINK_NOFOLLOW) == 0,
                   (st.st_mode & S_IFMT) == S_IFLNK {
                    cleanupOnFailure()
                    throw DocumentWriteError.symlinkNotAllowed(path: relativePath)
                }
                cleanupOnFailure()
                throw DocumentWriteError.invalidFileType(path: relativePath)
            }

            if openErr == ENOENT {
                if LocalFileAccess.hasPlaceholder(in: currentFD, named: dirComponent) {
                    cleanupOnFailure()
                    throw DocumentWriteError.invalidFileType(path: relativePath)
                }
                if !createMissing {
                    if ownsCurrentFD {
                        _ = Darwin.close(currentFD)
                    }
                    if stopOnMissingForPreview {
                        return nil
                    }
                    throw DocumentWriteError.fileNotFound(path: relativePath)
                }

                // Create missing directory safely relative to currentFD, then open with O_NOFOLLOW.
                let mkdirResult = Darwin.mkdirat(currentFD, dirComponent, 0o755)
                let mkdirErr = mkdirResult == 0 ? 0 : errno
                let createdByUs = (mkdirResult == 0)
                if !createdByUs && mkdirErr != EEXIST {
                    cleanupOnFailure()
                    throw DocumentWriteError.ioFailure(operation: "mkdirat", errno: mkdirErr)
                }

                let openedCreatedFD = LocalFileAccess.openat(
                    currentFD,
                    dirComponent,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                )
                if openedCreatedFD < 0 {
                    let retryErr = errno
                    var st = stat()
                    if retryErr == ELOOP ||
                        (retryErr == ENOTDIR &&
                            Darwin.fstatat(currentFD, dirComponent, &st, AT_SYMLINK_NOFOLLOW) == 0 &&
                            (st.st_mode & S_IFMT) == S_IFLNK) {
                        cleanupOnFailure()
                        throw DocumentWriteError.symlinkNotAllowed(path: relativePath)
                    }
                    cleanupOnFailure()
                    if retryErr == ENOTDIR {
                        throw DocumentWriteError.invalidFileType(path: relativePath)
                    }
                    throw DocumentWriteError.ioFailure(operation: "openat", errno: retryErr)
                }

                guard let createdIdentity = directoryIdentity(of: openedCreatedFD) else {
                    _ = Darwin.close(openedCreatedFD)
                    cleanupOnFailure()
                    throw DocumentWriteError.invalidFileType(path: relativePath)
                }

                if createdByUs {
                    createdDirectories.append(
                        CreatedDirectoryRecord(
                            parentRelativePath: parentPrefix,
                            parentIdentity: currentIdentity,
                            name: dirComponent,
                            createdIdentity: createdIdentity
                        )
                    )
                }

                guard let createdRealPath = DocumentPathUtilities.realPathForFD(openedCreatedFD) else {
                    let err = errno
                    _ = Darwin.close(openedCreatedFD)
                    cleanupOnFailure()
                    throw DocumentWriteError.ioFailure(operation: "fcntl(F_GETPATH)", errno: err)
                }
                if !DocumentPathUtilities.isFinderVisible(directoryFD: openedCreatedFD) ||
                    DocumentPathUtilities.isPackageDirectory(atRealPath: createdRealPath) {
                    _ = Darwin.close(openedCreatedFD)
                    cleanupOnFailure()
                    throw DocumentWriteError.excludedPath(path: relativePath)
                }

                if ownsCurrentFD {
                    _ = Darwin.close(currentFD)
                }
                currentFD = openedCreatedFD
                currentIdentity = createdIdentity
                ownsCurrentFD = true
                parentPrefix = parentPrefix.isEmpty ? dirComponent : "\(parentPrefix)/\(dirComponent)"
                continue
            }

            cleanupOnFailure()
            throw DocumentWriteError.ioFailure(operation: "openat", errno: openErr)
        }

        return OpenedParentDirectory(
            fd: currentFD,
            ownsFD: ownsCurrentFD,
            identity: currentIdentity,
            createdDirectories: createdDirectories
        )
    }

    /// Safely unlinks a staged temp file from its pinned staging directory FD only if the leaf
    /// is still a regular file matching `expectedIdentity` (never follows symlinks or touches swapped paths).
    static func safelyUnlinkTempFile(
        in parentFD: Int32,
        name: String,
        expectedIdentity: FilesystemIdentity
    ) {
        var st = stat()
        guard Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        let observed = FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
        guard observed == expectedIdentity else {
            return
        }
        _ = Darwin.unlinkat(parentFD, name, 0)
    }

    /// Best-effort cleanup of empty directories created during a failed create-mode write.
    /// Verifies every parent and target directory `(dev, ino)` with `O_NOFOLLOW` before `unlinkat(..., AT_REMOVEDIR)`
    /// so a concurrent directory swap can never cause us to remove a user or swapped directory.
    static func safelyRemoveCreatedDirectories(rootFD: Int32, records: [CreatedDirectoryRecord]) {
        for record in records.reversed() {
            var currentFD = rootFD
            var ownsFD = false
            var walkFailed = false

            if !record.parentRelativePath.isEmpty {
                let parts = record.parentRelativePath.unicodeScalars.split(separator: "/").map(String.init)
                for comp in parts {
                    let nextFD = LocalFileAccess.openat(currentFD, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    if ownsFD {
                        _ = Darwin.close(currentFD)
                    }
                    if nextFD < 0 {
                        walkFailed = true
                        break
                    }
                    currentFD = nextFD
                    ownsFD = true
                }
            }

            if walkFailed {
                continue
            }
            defer {
                if ownsFD {
                    _ = Darwin.close(currentFD)
                }
            }

            guard let observedParentIdentity = directoryIdentity(of: currentFD),
                  observedParentIdentity == record.parentIdentity else {
                continue
            }

            var st = stat()
            guard Darwin.fstatat(currentFD, record.name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR else {
                continue
            }
            let observedTargetIdentity = FilesystemIdentity(
                systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
                fileNumber: UInt64(st.st_ino)
            )
            guard observedTargetIdentity == record.createdIdentity else {
                continue
            }

            _ = Darwin.unlinkat(currentFD, record.name, AT_REMOVEDIR)
        }
    }

    /// Inspects the leaf entry in `parentFD` without following symlinks.
    static func inspectLeaf(
        in parentFD: Int32,
        fileName: String,
        relativePath: String
    ) throws -> LeafInspection {
        var st = stat()
        if Darwin.fstatat(parentFD, fileName, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            let err = errno
            if err == ENOENT {
                guard !LocalFileAccess.hasPlaceholder(in: parentFD, named: fileName) else {
                    throw DocumentWriteError.ioFailure(operation: "create", errno: EEXIST)
                }
                return .missing
            }
            throw DocumentWriteError.ioFailure(operation: "fstatat", errno: err)
        }

        let fileType = st.st_mode & S_IFMT
        if fileType == S_IFLNK {
            throw DocumentWriteError.symlinkNotAllowed(path: relativePath)
        }
        guard fileType == S_IFREG else {
            throw DocumentWriteError.invalidFileType(path: relativePath)
        }
        guard st.st_flags & UInt32(UF_HIDDEN) == 0 else {
            throw DocumentWriteError.excludedPath(path: relativePath)
        }
        // All callers are checking for exclusive creation. An offloaded item owns
        // the name even though a revision for the conflict cannot be read locally.
        if st.st_flags & UInt32(SF_DATALESS) != 0 {
            throw DocumentWriteError.ioFailure(operation: "create", errno: EEXIST)
        }
        if let parent = DocumentPathUtilities.realPathForFD(parentFD),
           ICloudDrive.current.metadata(at: URL(fileURLWithPath: parent + "/" + fileName, isDirectory: false)).needsDownload {
            throw DocumentWriteError.ioFailure(operation: "create", errno: EEXIST)
        }
        return .regularFile(size: Int64(st.st_size), mode: st.st_mode & 0o777)
    }

    /// Opens an existing regular file strictly with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`,
    /// verifies descriptor containment and canonical on-disk spelling via `F_GETPATH` before
    /// and after reading, checks size before allocating, and reads up to `maxBytes` into memory.
    static func readRegularFileBounded(
        in parentFD: Int32,
        fileName: String,
        relativePath: String,
        root: OpenedRootDirectory,
        libraryID: UUID,
        exclusions: [String],
        caseInsensitive: Bool,
        expectedFormat: DocumentFormat,
        maxBytes: Int
    ) throws -> VerifiedRegularFileRead {
        let fd = LocalFileAccess.openat(parentFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ELOOP {
                throw DocumentWriteError.symlinkNotAllowed(path: relativePath)
            }
            if err == ENOENT {
                throw DocumentWriteError.fileNotFound(path: relativePath)
            }
            if err == EISDIR {
                throw DocumentWriteError.invalidFileType(path: relativePath)
            }
            throw DocumentWriteError.ioFailure(operation: "openat", errno: err)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw DocumentWriteError.ioFailure(operation: "fstat", errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw DocumentWriteError.invalidFileType(path: relativePath)
        }
        guard st.st_flags & UInt32(UF_HIDDEN) == 0 else {
            throw DocumentWriteError.excludedPath(path: relativePath)
        }

        // Verify descriptor containment, exclusions, package policy, and canonical on-disk
        // spelling before checking size or allocating memory.
        _ = try verifyOpenedRegularFileWithinRoot(
            fd: fd,
            parentFD: parentFD,
            requestedPath: relativePath,
            root: root,
            libraryID: libraryID,
            exclusions: exclusions,
            caseInsensitive: caseInsensitive,
            expectedFormat: expectedFormat
        )

        if st.st_size > Int64(maxBytes) {
            throw DocumentWriteError.inputTooLarge(
                actualBytes: Int(min(st.st_size, Int64(Int.max))),
                limitBytes: maxBytes
            )
        }

        let result = try LocalFileAccess.withContents(of: fd, or: DocumentWriteError.ioFailure(operation: "read", errno: EIO)) {
            try readLocalBytes(fd: fd, size: st.st_size, maxBytes: maxBytes)
        }

        // Re-verify descriptor containment and canonical on-disk spelling after reading.
        let verifiedPath = try verifyOpenedRegularFileWithinRoot(
            fd: fd,
            parentFD: parentFD,
            requestedPath: relativePath,
            root: root,
            libraryID: libraryID,
            exclusions: exclusions,
            caseInsensitive: caseInsensitive,
            expectedFormat: expectedFormat
        )

        let filesystemIdentity = FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
        let modifiedAt = Date(
            timeIntervalSince1970: Double(st.st_mtimespec.tv_sec)
                + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )

        return VerifiedRegularFileRead(
            data: result,
            mode: st.st_mode & 0o777,
            filesystemIdentity: filesystemIdentity,
            modifiedAt: modifiedAt,
            canonicalRelativePath: verifiedPath.canonicalRelativePath,
            onDiskFileName: verifiedPath.onDiskFileName
        )
    }

    private static func readLocalBytes(fd: Int32, size: off_t, maxBytes: Int) throws -> Data {
        let initialCapacity = max(0, min(Int(size), maxBytes))
        var result = Data()
        result.reserveCapacity(initialCapacity)

        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        while true {
            let outcome = buffer.withUnsafeMutableBytes { rawBuffer -> (bytesRead: Int, err: Int32) in
                guard let base = rawBuffer.baseAddress else { return (0, 0) }
                while true {
                    let count = Darwin.read(fd, base, rawBuffer.count)
                    if count < 0 {
                        let err = errno
                        if err == EINTR { continue }
                        return (-1, err)
                    }
                    return (count, 0)
                }
            }
            if outcome.bytesRead < 0 {
                throw DocumentWriteError.ioFailure(operation: "read", errno: outcome.err)
            }
            if outcome.bytesRead == 0 {
                break
            }
            if result.count + outcome.bytesRead > maxBytes {
                throw DocumentWriteError.inputTooLarge(
                    actualBytes: result.count + outcome.bytesRead,
                    limitBytes: maxBytes
                )
            }
            result.append(buffer, count: outcome.bytesRead)
        }
        return result
    }

    private static func verifyOpenedRegularFileWithinRoot(
        fd: Int32,
        parentFD: Int32,
        requestedPath: String,
        root: OpenedRootDirectory,
        libraryID: UUID,
        exclusions: [String],
        caseInsensitive: Bool,
        expectedFormat: DocumentFormat
    ) throws -> (canonicalRelativePath: String, onDiskFileName: String) {
        let isCaseSensitive = !caseInsensitive

        guard let currentRootRealPath = DocumentPathUtilities.realPathForFD(root.fd),
              pathsMatch(currentRootRealPath, root.realPath, isCaseSensitive: isCaseSensitive) else {
            throw DocumentWriteError.rootIdentityChanged(libraryID: libraryID)
        }

        guard let realFilePath = DocumentPathUtilities.realPathForFD(fd) else {
            let err = errno
            throw DocumentWriteError.ioFailure(operation: "fcntl(F_GETPATH)", errno: err != 0 ? err : EIO)
        }

        guard let canonicalRelativePath = DocumentPathUtilities.relativePath(
            fromRootRealPath: root.realPath,
            toFileRealPath: realFilePath,
            isCaseSensitive: isCaseSensitive
        ) else {
            throw DocumentWriteError.ioFailure(operation: "path_confinement", errno: ESTALE)
        }

        guard pathsMatch(canonicalRelativePath, requestedPath, isCaseSensitive: isCaseSensitive) else {
            throw DocumentWriteError.ioFailure(operation: "path_confinement", errno: ESTALE)
        }

        let canonicalComponents = canonicalRelativePath.unicodeScalars
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        try enforceExclusions(
            relativePath: canonicalRelativePath,
            components: canonicalComponents,
            exclusions: exclusions,
            caseInsensitive: caseInsensitive
        )
        if DocumentPathUtilities.hasPackageAncestorOnDisk(
            realRelativePath: canonicalRelativePath,
            pinnedRootRealPath: root.realPath,
            includeLeaf: false
        ) {
            throw DocumentWriteError.excludedPath(path: canonicalRelativePath)
        }

        let canonicalExt = (canonicalRelativePath as NSString).pathExtension
        guard DocumentFormat.from(fileExtension: canonicalExt) == expectedFormat else {
            throw DocumentWriteError.unsupportedFileType(path: canonicalRelativePath)
        }

        guard let parentRealPath = DocumentPathUtilities.realPathForFD(parentFD) else {
            let err = errno
            throw DocumentWriteError.ioFailure(operation: "fcntl(F_GETPATH)", errno: err != 0 ? err : EIO)
        }
        guard let (fileParentPath, onDiskFileName) = rawParentAndFileName(of: realFilePath),
              pathsMatch(fileParentPath, parentRealPath, isCaseSensitive: isCaseSensitive),
              let canonicalFileName = canonicalComponents.last,
              onDiskFileName.precomposedStringWithCanonicalMapping == canonicalFileName else {
            throw DocumentWriteError.ioFailure(operation: "canonical_filename", errno: ESTALE)
        }

        return (canonicalRelativePath: canonicalRelativePath, onDiskFileName: onDiskFileName)
    }

    private static func rawParentAndFileName(
        of realPath: String
    ) -> (parentPath: String, fileName: String)? {
        guard realPath.unicodeScalars.first == "/" else { return nil }
        let scalars = realPath.unicodeScalars
        guard let lastSlash = scalars.lastIndex(of: "/") else { return nil }
        let afterSlash = scalars.index(after: lastSlash)
        let fileName = String(String.UnicodeScalarView(scalars[afterSlash...]))
        guard !fileName.isEmpty,
              fileName != ".",
              fileName != "..",
              !fileName.utf8.contains(0) else {
            return nil
        }
        let parentPath: String
        if lastSlash == scalars.startIndex {
            parentPath = "/"
        } else {
            parentPath = String(String.UnicodeScalarView(scalars[..<lastSlash]))
        }
        return (parentPath: parentPath, fileName: fileName)
    }

    static func pathsMatch(_ lhs: String, _ rhs: String, isCaseSensitive: Bool) -> Bool {
        let normL = lhs.precomposedStringWithCanonicalMapping
        let normR = rhs.precomposedStringWithCanonicalMapping
        if isCaseSensitive {
            return normL == normR
        }
        return normL.caseInsensitiveCompare(normR) == .orderedSame
    }

    /// Verifies that an existing regular file inside `parentFD` permits writing under the effective
    /// user/group credentials, ACLs, immutable flags, and volume mount state without following symlinks.
    static func verifyRegularFileWritable(
        in parentFD: Int32,
        fileName: String,
        relativePath: String
    ) throws {
        guard Darwin.faccessat(parentFD, fileName, W_OK, AT_EACCESS | AT_SYMLINK_NOFOLLOW) == 0 else {
            let err = errno
            if err == ENOENT {
                throw DocumentWriteError.fileNotFound(path: relativePath)
            }
            if err == ELOOP {
                throw DocumentWriteError.symlinkNotAllowed(path: relativePath)
            }
            throw DocumentWriteError.ioFailure(operation: "access", errno: err)
        }
    }

    /// Streams SHA-256 of an existing regular file without loading it all into memory.
    /// Used to return a fresh revision in conflict errors even if the existing file is large.
    static func streamRevisionOfRegularFile(
        in parentFD: Int32,
        fileName: String,
        relativePath: String
    ) throws -> String {
        let fd = LocalFileAccess.openat(parentFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ELOOP {
                throw DocumentWriteError.symlinkNotAllowed(path: relativePath)
            }
            if err == ENOENT {
                throw DocumentWriteError.fileNotFound(path: relativePath)
            }
            if err == EISDIR {
                throw DocumentWriteError.invalidFileType(path: relativePath)
            }
            throw DocumentWriteError.ioFailure(operation: "openat", errno: err)
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw DocumentWriteError.ioFailure(operation: "fstat", errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw DocumentWriteError.invalidFileType(path: relativePath)
        }
        guard st.st_flags & UInt32(UF_HIDDEN) == 0 else {
            throw DocumentWriteError.excludedPath(path: relativePath)
        }

        do {
            return try DocumentRevisionHasher.sha256Hex(fileDescriptor: fd)
        } catch {
            let nsErr = error as NSError
            let code = nsErr.domain == NSPOSIXErrorDomain ? Int32(nsErr.code) : EIO
            throw DocumentWriteError.ioFailure(operation: "read", errno: code)
        }
    }
}
