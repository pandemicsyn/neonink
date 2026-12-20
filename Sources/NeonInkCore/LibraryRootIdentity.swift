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

    private enum CaptureOutcome {
        case captured(LibraryRootIdentity)
        case missing
        case unverifiable
    }

    /// Captures the stable directory identity for `url` after canonicalizing path symlinks.
    /// Returns `nil` when the canonical path does not exist, is unreadable, or is not a real directory.
    public static func capture(at url: URL) -> LibraryRootIdentity? {
        switch captureOutcome(at: url) {
        case .captured(let identity):
            return identity
        case .missing, .unverifiable:
            return nil
        }
    }

    private static func captureOutcome(at url: URL) -> CaptureOutcome {
        let standardized = url.standardizedFileURL
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: standardized)
        let fd = Darwin.open(canonical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let openErrno = errno
            // A leaf symlink at the registered path (e.g. a dangling symlink) is present and
            // changed rather than an unmounted or missing drive.
            if isLeafSymbolicLink(atPath: standardized.path) {
                return .unverifiable
            }
            if openErrno == ENOENT {
                return .missing
            }
            if openErrno == ENOTDIR {
                // Distinguish a missing intermediate component (`lstat` fails with ENOENT/ENOTDIR)
                // from a present non-directory entry (such as a regular file replacing the folder).
                var st = stat()
                if Darwin.lstat(canonical.path, &st) != 0 {
                    let statErrno = errno
                    if statErrno == ENOENT || statErrno == ENOTDIR {
                        return .missing
                    }
                }
            }
            return .unverifiable
        }
        defer { _ = Darwin.close(fd) }

        guard let identity = PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: fd) else {
            return .unverifiable
        }
        return .captured(identity)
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
        let candidateIdentity: LibraryRootIdentity
        switch captureOutcome(at: candidateURL) {
        case .captured(let identity):
            candidateIdentity = identity
        case .missing:
            return (.missing, nil)
        case .unverifiable:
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
        let trimmedPath: String
        if path.count > 1 && path.hasSuffix("/") {
            trimmedPath = String(path.dropLast())
        } else {
            trimmedPath = path
        }
        var st = stat()
        guard Darwin.lstat(trimmedPath, &st) == 0 else {
            return false
        }
        return (st.st_mode & S_IFMT) == S_IFLNK
    }
}

/// Outcome of comparing a reconnect candidate folder against a library's known root identity.
public enum LibraryReconnectIdentityMatch: Equatable, Sendable {
    case matched(LibraryRootIdentity)
    case mismatched(expected: LibraryRootIdentity, actual: LibraryRootIdentity)
    case missing
    case unverifiable
}
