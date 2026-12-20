import Darwin
import Foundation

/// Stable on-disk identity for a library root directory, pairing the POSIX `(st_dev, st_ino)`
/// identity with the persistent volume UUID when available so moved folders stay recognizable
/// across relaunches and volume remounts without storing metadata inside user libraries.
public struct LibraryRootIdentity: Codable, Equatable, Hashable, Sendable {
    public let systemNumber: UInt64
    public let fileNumber: UInt64
    public let volumeUUID: String?

    public init(
        systemNumber: UInt64,
        fileNumber: UInt64,
        volumeUUID: String? = nil
    ) {
        self.systemNumber = systemNumber
        self.fileNumber = fileNumber
        let normalized = volumeUUID?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        self.volumeUUID = (normalized?.isEmpty == false) ? normalized : nil
    }

    public init(filesystemIdentity: FilesystemIdentity, volumeUUID: String? = nil) {
        self.init(
            systemNumber: filesystemIdentity.systemNumber,
            fileNumber: filesystemIdentity.fileNumber,
            volumeUUID: volumeUUID
        )
    }

    public var filesystemIdentity: FilesystemIdentity {
        FilesystemIdentity(systemNumber: systemNumber, fileNumber: fileNumber)
    }

    /// Captures the stable directory identity for `url` after canonicalizing path symlinks.
    /// Returns `nil` when the canonical path does not exist, is unreadable, or is not a real directory.
    public static func capture(at url: URL) -> LibraryRootIdentity? {
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: url)
        let fd = Darwin.open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            return nil
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }

        let rawVolumeUUID = (try? canonical.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
        var postStat = stat()
        let verifiedVolumeUUID: String?
        if Darwin.lstat(canonical.path, &postStat) == 0,
           postStat.st_dev == st.st_dev,
           postStat.st_ino == st.st_ino {
            verifiedVolumeUUID = rawVolumeUUID
        } else {
            verifiedVolumeUUID = nil
        }

        return LibraryRootIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino),
            volumeUUID: verifiedVolumeUUID
        )
    }

    /// Returns `true` when both identities refer to the same real directory on disk.
    ///
    /// Requires matching inode (`fileNumber`). When both records include a persistent `volumeUUID`,
    /// compares `volumeUUID` (surviving BSD `st_dev` changes across reboots or external volume
    /// remounts while rejecting distinct volumes reusing a device slot); otherwise requires
    /// matching `systemNumber`.
    public func matches(_ other: LibraryRootIdentity) -> Bool {
        guard fileNumber == other.fileNumber else {
            return false
        }
        if let lhsVolume = volumeUUID, let rhsVolume = other.volumeUUID {
            return lhsVolume == rhsVolume
        }
        return systemNumber == other.systemNumber
    }

    /// Captures an initial root identity for a legacy `LibraryRecord` that has not yet persisted
    /// `rootIdentity`. Prefers file-ID bookmark resolution when the folder has moved to a different
    /// path, and avoids binding to a leaf symlink at `library.rootPath`.
    public static func captureInitialIdentity(for library: LibraryRecord) -> LibraryRootIdentity? {
        if let existing = library.rootIdentity {
            return existing
        }

        let canonicalOldRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        if let movedIdentity = resolveMovedBookmarkIdentity(
            bookmarkData: library.bookmarkData,
            canonicalOldRootPath: canonicalOldRoot.path
        ) {
            return movedIdentity
        }

        guard !isLeafSymbolicLink(atPath: library.rootURL.path) else {
            return nil
        }
        return capture(at: canonicalOldRoot)
    }

    /// Evaluates whether `candidateURL` refers to the same real directory as `library`.
    public static func evaluateReconnect(
        for library: LibraryRecord,
        candidateURL: URL
    ) -> (match: LibraryReconnectIdentityMatch, candidateIdentity: LibraryRootIdentity?) {
        let canonicalCandidate = LibraryFileSystem.canonicalDirectoryURL(for: candidateURL)
        guard let candidateIdentity = capture(at: canonicalCandidate) else {
            return (.unverifiable, nil)
        }

        // 1. Persisted root identity is authoritative across offline periods, moves, relaunches,
        //    and in-place directory swaps at the original path.
        if let boundIdentity = library.rootIdentity {
            if boundIdentity.matches(candidateIdentity) {
                return (.matched(candidateIdentity), candidateIdentity)
            }
            return (.mismatched(expected: boundIdentity, actual: candidateIdentity), candidateIdentity)
        }

        // 2. Legacy records without persisted `rootIdentity`: resolve moved folder via bookmark
        //    file-ID tracking or fall back to the live non-symlink original folder.
        if let expectedIdentity = captureInitialIdentity(for: library) {
            if expectedIdentity.matches(candidateIdentity) {
                return (.matched(candidateIdentity), candidateIdentity)
            }
            return (.mismatched(expected: expectedIdentity, actual: candidateIdentity), candidateIdentity)
        }

        // 3. Legacy record with an unavailable original root and no verifiable identity.
        return (.unverifiable, candidateIdentity)
    }

    private static func resolveMovedBookmarkIdentity(
        bookmarkData: Data?,
        canonicalOldRootPath: String
    ) -> LibraryRootIdentity? {
        guard let bookmarkData else {
            return nil
        }
        var isStale = false
        guard let resolvedURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        let canonicalResolved = LibraryFileSystem.canonicalDirectoryURL(for: resolvedURL)
        guard canonicalResolved.path != canonicalOldRootPath else {
            return nil
        }
        return capture(at: canonicalResolved)
    }

    private static func isLeafSymbolicLink(atPath path: String) -> Bool {
        var st = stat()
        guard Darwin.lstat(path, &st) == 0 else {
            return false
        }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }
}

/// Outcome of comparing a reconnect candidate folder against a library's known root identity.
public enum LibraryReconnectIdentityMatch: Equatable, Sendable {
    case matched(LibraryRootIdentity)
    case mismatched(expected: LibraryRootIdentity, actual: LibraryRootIdentity)
    case unverifiable
}
