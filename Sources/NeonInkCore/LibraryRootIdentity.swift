import Darwin
import Foundation

public extension LibraryRootIdentity {
    private enum CaptureOutcome {
        case captured(LibraryRootIdentity)
        case missing
        case unverifiable
    }

    /// Captures the stable directory identity for `url` after canonicalizing path symlinks.
    /// Returns `nil` when the canonical path does not exist, is unreadable, or is not a real directory.
    static func capture(at url: URL) -> LibraryRootIdentity? {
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
        let fd = Darwin.open(PinnedFileAccess.directoryOpenPath(canonical), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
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
    func matches(_ other: LibraryRootIdentity) -> Bool {
        guard fileNumber == other.fileNumber else {
            return false
        }
        if let lhsVolume = volumeUUID, let rhsVolume = other.volumeUUID {
            return lhsVolume == rhsVolume
        }
        return systemNumber == other.systemNumber
    }

    /// Pin a scan to the current directory. A path alone cannot authorize reconnecting private state.
    static func captureInitialIdentity(for library: LibraryRecord) -> LibraryRootIdentity? {
        if let known = registeredIdentity(for: library) { return known }
        guard !isLeafSymbolicLink(atPath: library.rootURL.path) else { return nil }
        return capture(at: library.rootURL)
    }

    /// Only a saved identity or a resolved bookmark can identify a previously registered folder.
    package static func registeredIdentity(for library: LibraryRecord) -> LibraryRootIdentity? {
        if let existing = library.rootIdentity { return existing }
        guard let bookmarkData = library.bookmarkData else { return nil }
        var isStale = false
        guard let resolvedURL = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else { return nil }
        let resolved = LibraryFileSystem.canonicalDirectoryURL(for: resolvedURL)
        if resolved.path == LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).path {
            guard !isStale, !isLeafSymbolicLink(atPath: library.rootURL.path) else { return nil }
        }
        return capture(at: resolved)
    }

    /// Evaluates whether `candidateURL` refers to the same real directory as `library`.
    static func evaluateReconnect(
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

        if let expectedIdentity = registeredIdentity(for: library) {
            if expectedIdentity.matches(candidateIdentity) {
                return (.matched(candidateIdentity), candidateIdentity)
            }
            return (.mismatched(expected: expectedIdentity, actual: candidateIdentity), candidateIdentity)
        }

        return (.unverifiable, candidateIdentity)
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
