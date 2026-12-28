import Darwin
import Foundation

// MARK: - Pinned App-State File Storage Primitives

/// Structured error surfaced by `AppStateFileStorage` so individual stores can map failures
/// onto their own domain error types without duplicating POSIX hardening logic.
enum AppStateFileStorageError: Error, Equatable, Sendable {
    case symlinkRefused(path: String)
    case notRegularFile(path: String)
    case exceedsLimit(path: String, maxBytes: Int)
    case ioFailure(operation: String, path: String, errnoValue: Int32, detail: String)
}

/// Snapshot of regular-file metadata captured from an already-pinned `fstat` or `fstatat` call.
struct PinnedRegularFileStat: Equatable, Hashable, Sendable {
    let size: Int64

    init(_ st: stat) {
        self.size = st.st_size
    }
}

/// Outcome of a non-following regular-file metadata inspection under a pinned directory descriptor.
enum PinnedRegularFileInspection: Equatable, Sendable {
    case regularFile(PinnedRegularFileStat)
    case missing
    case invalidOrSymlink
}

/// Outcome of opening an existing pinned directory chain without creating missing directories.
enum PinnedDirectoryLookup: Equatable, Sendable {
    case opened(Int32)
    case missing
    case rejected
}

/// Shared descriptor-pinned file storage primitives for app-owned state directories.
///
/// Enforces:
/// - `0o700` owner-only directories created via `mkdirat` + `O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC`.
/// - Symlink refusal on every child directory and file operation (`O_NOFOLLOW`, `AT_SYMLINK_NOFOLLOW`).
/// - Bounded regular-file reads verified by `fstat` before allocation and per-chunk during read.
/// - Atomic `0o600` temp-file staging (`O_EXCL | O_NOFOLLOW`), `F_FULLFSYNC` with `fsync` fallback, atomic replace or
///   no-clobber (`RENAME_EXCL` with `linkat` fallback), and parent directory `fsync`.
/// - Nonrecursive, regular-file-only directory enumeration and unlinking.
package enum AppStateFileStorage {
    package static func writeAtomically(_ data: Data, to url: URL, noClobber: Bool) throws {
        guard let directory = try openBaseDirectory(at: url.deletingLastPathComponent(), createIfMissing: true) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { Darwin.close(directory) }
        try writeAtomically(data: data, inDirectoryFD: directory, targetName: url.lastPathComponent,
                            targetPath: url.path, noClobber: noClobber, operation: "write app state")
    }

    static func isCanonicalUUIDString(_ value: String) -> Bool {
        guard value.count == 36,
              let parsed = UUID(uuidString: value),
              parsed.uuidString == value else {
            return false
        }
        return true
    }

    static func openBaseDirectory(at url: URL, createIfMissing: Bool) throws -> Int32? {
        var fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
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
                    at: url,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw AppStateFileStorageError.ioFailure(
                    operation: "create state directory",
                    path: url.path,
                    errnoValue: 0,
                    detail: error.localizedDescription
                )
            }
            fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if fd >= 0 {
                return fd
            }
            let retryErr = errno
            throw AppStateFileStorageError.ioFailure(
                operation: "open state directory",
                path: url.path,
                errnoValue: retryErr,
                detail: posixErrorDescription(retryErr)
            )
        }

        throw AppStateFileStorageError.ioFailure(
            operation: "open state directory",
            path: url.path,
            errnoValue: openErr,
            detail: posixErrorDescription(openErr)
        )
    }

    static func openChildDirectory(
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
                throw AppStateFileStorageError.ioFailure(
                    operation: "create directory",
                    path: fullPath,
                    errnoValue: mkdirErr,
                    detail: posixErrorDescription(mkdirErr)
                )
            }

            let openedFD = Darwin.openat(
                parentFD,
                name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard openedFD >= 0 else {
                throw directoryOpenError(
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
                    throw AppStateFileStorageError.ioFailure(
                        operation: "chmod directory",
                        path: fullPath,
                        errnoValue: chmodErr,
                        detail: posixErrorDescription(chmodErr)
                    )
                }
            }
            return openedFD
        }

        throw directoryOpenError(
            parentFD: parentFD,
            name: name,
            fullPath: fullPath,
            errnoValue: openErr
        )
    }

    static func openExistingDirectoryChain(
        baseURL: URL,
        childNames: [String]
    ) -> PinnedDirectoryLookup {
        var currentFD = Darwin.open(baseURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if currentFD < 0 {
            return errno == ENOENT ? .missing : .rejected
        }

        for childName in childNames {
            let nextFD = Darwin.openat(
                currentFD,
                childName,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            let err = nextFD < 0 ? errno : 0
            _ = Darwin.close(currentFD)
            if nextFD < 0 {
                return err == ENOENT ? .missing : .rejected
            }
            currentFD = nextFD
        }

        return .opened(currentFD)
    }

    static func inspectRegularFile(
        inDirectoryFD dirFD: Int32,
        name: String
    ) -> PinnedRegularFileInspection {
        var st = stat()
        if Darwin.fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT ? .missing : .invalidOrSymlink
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .invalidOrSymlink
        }
        return .regularFile(PinnedRegularFileStat(st))
    }

    static func readBoundedRegularFile(
        inDirectoryFD dirFD: Int32,
        name: String,
        fullPath: String,
        maxBytes: Int
    ) throws -> (data: Data, stat: PinnedRegularFileStat)? {
        let fd = Darwin.openat(
            dirFD,
            name,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return nil
            }
            if err == ELOOP {
                throw AppStateFileStorageError.symlinkRefused(path: fullPath)
            }
            throw AppStateFileStorageError.ioFailure(
                operation: "open file",
                path: fullPath,
                errnoValue: err,
                detail: posixErrorDescription(err)
            )
        }
        defer { _ = Darwin.close(fd) }

        return try readBoundedRegularFile(fd: fd, fullPath: fullPath, maxBytes: maxBytes)
    }

    static func readBoundedRegularFile(
        fd: Int32,
        fullPath: String,
        maxBytes: Int
    ) throws -> (data: Data, stat: PinnedRegularFileStat) {
        guard maxBytes >= 0 else {
            throw AppStateFileStorageError.exceedsLimit(path: fullPath, maxBytes: maxBytes)
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            throw AppStateFileStorageError.ioFailure(
                operation: "stat file",
                path: fullPath,
                errnoValue: err,
                detail: posixErrorDescription(err)
            )
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AppStateFileStorageError.notRegularFile(path: fullPath)
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            throw AppStateFileStorageError.exceedsLimit(path: fullPath, maxBytes: maxBytes)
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
                throw AppStateFileStorageError.ioFailure(
                    operation: "read file",
                    path: fullPath,
                    errnoValue: readResult.err,
                    detail: posixErrorDescription(readResult.err)
                )
            }
            if readResult.count == 0 {
                break
            }
            if readResult.count > maxBytes - data.count {
                throw AppStateFileStorageError.exceedsLimit(path: fullPath, maxBytes: maxBytes)
            }
            data.append(buffer, count: readResult.count)
        }

        return (data: data, stat: PinnedRegularFileStat(st))
    }

    static func writeAtomically(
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
                    throw AppStateFileStorageError.notRegularFile(path: targetPath)
                }
            } else {
                let statErr = errno
                if statErr != ENOENT {
                    throw AppStateFileStorageError.ioFailure(
                        operation: operation,
                        path: targetPath,
                        errnoValue: statErr,
                        detail: posixErrorDescription(statErr)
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
            let err = errno
            throw AppStateFileStorageError.ioFailure(
                operation: operation,
                path: targetPath,
                errnoValue: err,
                detail: posixErrorDescription(err)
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
            let err = errno
            throw AppStateFileStorageError.ioFailure(
                operation: operation,
                path: targetPath,
                errnoValue: err,
                detail: posixErrorDescription(err)
            )
        }

        if let writeErr = writeAllBytes(data, to: tempFD) {
            throw AppStateFileStorageError.ioFailure(
                operation: operation,
                path: targetPath,
                errnoValue: writeErr,
                detail: posixErrorDescription(writeErr)
            )
        }

        // Flush device caches when supported, falling back to POSIX synchronization.
        if let syncErr = syncDescriptor(tempFD) {
            throw AppStateFileStorageError.ioFailure(
                operation: operation,
                path: targetPath,
                errnoValue: syncErr,
                detail: posixErrorDescription(syncErr)
            )
        }

        let closeResult = Darwin.close(tempFD)
        tempFD = -1
        guard closeResult == 0 else {
            let err = errno
            throw AppStateFileStorageError.ioFailure(
                operation: operation,
                path: targetPath,
                errnoValue: err,
                detail: posixErrorDescription(err)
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
                        let linkErr = errno
                        throw AppStateFileStorageError.ioFailure(
                            operation: operation,
                            path: targetPath,
                            errnoValue: linkErr,
                            detail: posixErrorDescription(linkErr)
                        )
                    }
                    _ = Darwin.unlinkat(dirFD, tempName, 0)
                } else {
                    throw AppStateFileStorageError.ioFailure(
                        operation: operation,
                        path: targetPath,
                        errnoValue: err,
                        detail: posixErrorDescription(err)
                    )
                }
            }
        } else {
            guard Darwin.renameat(dirFD, tempName, dirFD, targetName) == 0 else {
                let err = errno
                throw AppStateFileStorageError.ioFailure(
                    operation: operation,
                    path: targetPath,
                    errnoValue: err,
                    detail: posixErrorDescription(err)
                )
            }
        }

        committed = true
        _ = syncDescriptor(dirFD, fullSync: false)
    }

    static func listRegularFileCandidates(
        inDirectoryFD dirFD: Int32,
        matching predicate: (String) -> Bool
    ) -> [String] {
        let dupFD = Darwin.fcntl(dirFD, F_DUPFD_CLOEXEC, 0)
        guard dupFD >= 0 else {
            return []
        }
        guard let dirStream = Darwin.fdopendir(dupFD) else {
            _ = Darwin.close(dupFD)
            return []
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
            guard predicate(name) else {
                continue
            }
            let dType = Int32(entryPtr.pointee.d_type)
            if dType != DT_UNKNOWN && dType != DT_REG {
                continue
            }
            candidates.append(name)
        }
        return candidates
    }

    static func unlinkRegularFile(
        named fileName: String,
        inDirectoryFD dirFD: Int32
    ) {
        var st = stat()
        guard Darwin.fstatat(dirFD, fileName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            return
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        _ = Darwin.unlinkat(dirFD, fileName, 0)
    }

    static func posixErrorDescription(_ err: Int32) -> String {
        String(cString: strerror(err))
    }

    static func writeAllBytes(_ data: Data, to fd: Int32) -> Int32? {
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

    /// Request a device flush where supported. Callers decide how to handle unsupported
    /// directory barriers and map any other failure into their store-specific error.
    static func syncDescriptor(_ fd: Int32, fullSync: Bool = true) -> Int32? {
        if fullSync, Darwin.fcntl(fd, F_FULLFSYNC) == 0 { return nil }
        while Darwin.fsync(fd) != 0 {
            let err = errno
            if err == EINTR {
                continue
            }
            return err
        }
        return nil
    }

    private static func directoryOpenError(
        parentFD: Int32,
        name: String,
        fullPath: String,
        errnoValue: Int32
    ) -> AppStateFileStorageError {
        var st = stat()
        if errnoValue == ELOOP
            || (errnoValue == ENOTDIR
                && Darwin.fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0
                && (st.st_mode & S_IFMT) == S_IFLNK) {
            return .symlinkRefused(path: fullPath)
        }
        return .ioFailure(
            operation: "open directory",
            path: fullPath,
            errnoValue: errnoValue,
            detail: posixErrorDescription(errnoValue)
        )
    }
}
