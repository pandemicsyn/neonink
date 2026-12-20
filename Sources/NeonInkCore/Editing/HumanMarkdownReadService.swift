import Darwin
import Foundation

/// Verified, byte-exact Markdown snapshot returned by `HumanMarkdownReadService.read(...)`.
public struct HumanMarkdownReadResult: Equatable, Sendable {
    public let data: Data
    public let revision: String
    public let canonicalRelativePath: String
    public let onDiskFileName: String
    public let filesystemIdentity: FilesystemIdentity?
    public let modifiedAt: Date?
    public let rootIdentity: FilesystemIdentity

    public init(
        data: Data,
        revision: String,
        canonicalRelativePath: String,
        onDiskFileName: String,
        filesystemIdentity: FilesystemIdentity?,
        modifiedAt: Date?,
        rootIdentity: FilesystemIdentity
    ) {
        self.data = data
        self.revision = revision
        self.canonicalRelativePath = canonicalRelativePath
        self.onDiskFileName = onDiskFileName
        self.filesystemIdentity = filesystemIdentity
        self.modifiedAt = modifiedAt
        self.rootIdentity = rootIdentity
    }
}

/// Safe, pinned-descriptor, reauthorized Markdown reader for Neon Ink's human source editor.
///
/// Reuses `MCPFileAccess.openPinnedRoot` and `MCPWritePathGuard` primitives rather than
/// duplicating POSIX traversal or containment logic:
/// - Validates relative path syntax, hidden-segment policy, package-ancestor policy, and Markdown format.
/// - Reauthorizes live library registration via `reauthorize` (independent of `MCPAccessStore` grants)
///   before probing the root and again after reading.
/// - Pins the library root without following user symlinks and verifies stable canonical path and
///   `(dev, ino)` root identity between caller's `LibraryRecord` and the live registered library.
/// - Enforces library exclusions (exact and case-insensitive) and macOS package exclusions
///   (UTI package extensions and Finder `isPackageKey`) on every ancestor and on the verified canonical path.
/// - Reads regular Markdown files bounded by `maxBytes` with exact byte fidelity and canonical
///   on-disk filename/relative path verification.
public enum HumanMarkdownReadService {
    /// Validates relative Markdown path syntax, hidden-segment policy, package-ancestor policy,
    /// and Markdown format without touching the filesystem or library metadata.
    public static func validateRelativeMarkdownPath(_ path: String) throws -> [String] {
        try validateMarkdownTarget(path: path).components
    }

    /// Returns a live-registration reauthorization closure backed by `PersistenceStore(fileURL: stateURL)`.
    /// Works for private libraries independent of `MCPAccessStore` agent grants.
    public static func makeStateReauthorizer(
        libraryID: UUID,
        stateURL: URL
    ) -> @Sendable () throws -> LibraryRecord {
        let standardizedStateURL = stateURL.standardizedFileURL
        return {
            let persistence = PersistenceStore(fileURL: standardizedStateURL)
            switch persistence.loadResult() {
            case .loaded(let snapshot):
                guard let liveLibrary = snapshot.libraries.first(where: { $0.id == libraryID }) else {
                    throw MCPWriteError.libraryUnavailable(libraryID: libraryID)
                }
                return liveLibrary
            case .missing, .invalid:
                throw MCPWriteError.libraryUnavailable(libraryID: libraryID)
            }
        }
    }

    /// Reads an existing regular Markdown document using `PersistenceStore(fileURL: stateURL)`
    /// for live library registration reauthorization (independent of MCP grants).
    public static func read(
        library: LibraryRecord,
        path: String,
        maxBytes: Int,
        stateURL: URL
    ) throws -> HumanMarkdownReadResult {
        try read(
            library: library,
            path: path,
            maxBytes: maxBytes,
            reauthorize: makeStateReauthorizer(libraryID: library.id, stateURL: stateURL)
        )
    }

    /// Reads an existing regular Markdown document using an explicit `reauthorize` callback.
    public static func read(
        library: LibraryRecord,
        path: String,
        maxBytes: Int,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> HumanMarkdownReadResult {
        // 1. Pure syntax, hidden-path, package-ancestor, and Markdown-format validation before disk touches.
        let target = try validateMarkdownTarget(path: path)
        let effectiveMaxBytes = max(0, maxBytes)

        // 2. Reauthorize live library registration before inspecting exclusions or probing the root.
        let authorizedLibrary = try reauthorize()
        guard authorizedLibrary.id == library.id else {
            throw MCPWriteError.rootIdentityChanged(libraryID: library.id)
        }

        // 3. Pin the authorized root without following unexpected user symlinks and verify caller's
        //    LibraryRecord still points to the exact same canonical root and (dev, ino) identity.
        let pinnedLive = try openPinnedAuthorizedRoot(for: authorizedLibrary, expectedLibraryID: library.id)
        defer { pinnedLive.close() }

        guard let liveRootIdentity = MCPWritePathGuard.directoryIdentity(of: pinnedLive.fd) else {
            throw MCPWriteError.libraryUnavailable(libraryID: library.id)
        }

        try PinnedRootIdentityGuard.verifyBoundRootIdentity(
            callerLibrary: library,
            authorizedLibrary: authorizedLibrary,
            pinnedRootFD: pinnedLive.fd,
            expectedLibraryID: library.id
        )

        let caseInsensitive = MCPWritePathGuard.isRootCaseInsensitive(rootFD: pinnedLive.fd)
        try verifyRootMatchesPinned(
            library: library,
            expectedLibraryID: library.id,
            expectedRealPath: pinnedLive.realPath,
            expectedIdentity: liveRootIdentity,
            caseInsensitive: caseInsensitive
        )

        // 4. Enforce exclusions (exact, case-insensitive, hidden, package ancestors) against both
        //    the caller's library snapshot and the live registered library record.
        try MCPWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: library.exclusions,
            caseInsensitive: caseInsensitive
        )
        try MCPWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: authorizedLibrary.exclusions,
            caseInsensitive: caseInsensitive
        )

        let openedRoot = OpenedRootDirectory(
            fd: pinnedLive.fd,
            canonicalRootURL: URL(fileURLWithPath: pinnedLive.realPath, isDirectory: true),
            realPath: pinnedLive.realPath,
            identity: liveRootIdentity
        )

        // 5. Walk intermediate directories strictly with O_NOFOLLOW + package-directory checks.
        guard let parentDir = try MCPWritePathGuard.walkToParentDirectory(
            rootFD: openedRoot.fd,
            target: target,
            createMissing: false,
            stopOnMissingForPreview: false
        ) else {
            throw MCPWriteError.fileNotFound(path: target.relativePath)
        }
        defer { parentDir.close() }

        // 6. Read existing regular Markdown file bounded via shared MCPWritePathGuard primitive
        //    (O_NOFOLLOW | O_NONBLOCK, S_IFREG, pre- and post-read F_GETPATH confinement, exclusions,
        //    on-disk package ancestor checks, Markdown format, canonical path & filename verification).
        let verified = try MCPWritePathGuard.readRegularFileBounded(
            in: parentDir.fd,
            fileName: target.fileName,
            relativePath: target.relativePath,
            root: openedRoot,
            libraryID: library.id,
            exclusions: authorizedLibrary.exclusions,
            caseInsensitive: caseInsensitive,
            expectedFormat: .markdown,
            maxBytes: effectiveMaxBytes
        )

        // Capture leaf identity and mtime via fstatat(AT_SYMLINK_NOFOLLOW) on the verified parent FD
        // using the verified canonical on-disk filename.
        var leafStat = stat()
        let filesystemIdentity: FilesystemIdentity?
        let modifiedAt: Date?
        if Darwin.fstatat(parentDir.fd, verified.onDiskFileName, &leafStat, AT_SYMLINK_NOFOLLOW) == 0,
           (leafStat.st_mode & S_IFMT) == S_IFREG {
            filesystemIdentity = FilesystemIdentity(
                systemNumber: UInt64(bitPattern: Int64(leafStat.st_dev)),
                fileNumber: UInt64(leafStat.st_ino)
            )
            modifiedAt = Date(
                timeIntervalSince1970: Double(leafStat.st_mtimespec.tv_sec)
                    + Double(leafStat.st_mtimespec.tv_nsec) / 1_000_000_000.0
            )
        } else {
            filesystemIdentity = nil
            modifiedAt = nil
        }

        // 7. Post-read revalidation: confirm live registration, root identity, and exclusions did not
        //    change while reading.
        let postReadLibrary = try reauthorize()
        guard postReadLibrary.id == library.id else {
            throw MCPWriteError.rootIdentityChanged(libraryID: library.id)
        }
        try PinnedRootIdentityGuard.verifyBoundRootIdentity(
            callerLibrary: library,
            authorizedLibrary: postReadLibrary,
            pinnedRootFD: pinnedLive.fd,
            expectedLibraryID: library.id
        )
        try verifyRootMatchesPinned(
            library: postReadLibrary,
            expectedLibraryID: library.id,
            expectedRealPath: openedRoot.realPath,
            expectedIdentity: liveRootIdentity,
            caseInsensitive: caseInsensitive
        )

        let canonicalComponents = verified.canonicalRelativePath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        try MCPWritePathGuard.enforceExclusions(
            relativePath: verified.canonicalRelativePath,
            components: canonicalComponents,
            exclusions: library.exclusions,
            caseInsensitive: caseInsensitive
        )
        try MCPWritePathGuard.enforceExclusions(
            relativePath: verified.canonicalRelativePath,
            components: canonicalComponents,
            exclusions: postReadLibrary.exclusions,
            caseInsensitive: caseInsensitive
        )

        let revision = DocumentRevisionHasher.sha256Hex(data: verified.data)
        return HumanMarkdownReadResult(
            data: verified.data,
            revision: revision,
            canonicalRelativePath: verified.canonicalRelativePath,
            onDiskFileName: verified.onDiskFileName,
            filesystemIdentity: filesystemIdentity,
            modifiedAt: modifiedAt,
            rootIdentity: liveRootIdentity
        )
    }

    /// Safely resolves the `(dev, ino)` identity of an existing regular Markdown file via pinned
    /// descriptors without following symlinks or bypassing registration, root identity, or exclusions.
    public static func verifiedRegularFileIdentity(
        library: LibraryRecord,
        path: String,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) -> FilesystemIdentity? {
        guard let target = try? validateMarkdownTarget(path: path),
              let liveLibrary = try? reauthorize(),
              liveLibrary.id == library.id,
              let pinnedLive = try? openPinnedAuthorizedRoot(for: liveLibrary, expectedLibraryID: library.id) else {
            return nil
        }
        defer { pinnedLive.close() }

        guard let liveRootIdentity = MCPWritePathGuard.directoryIdentity(of: pinnedLive.fd) else {
            return nil
        }
        let caseInsensitive = MCPWritePathGuard.isRootCaseInsensitive(rootFD: pinnedLive.fd)

        do {
            try PinnedRootIdentityGuard.verifyBoundRootIdentity(
                callerLibrary: library,
                authorizedLibrary: liveLibrary,
                pinnedRootFD: pinnedLive.fd,
                expectedLibraryID: library.id
            )
            try verifyRootMatchesPinned(
                library: library,
                expectedLibraryID: library.id,
                expectedRealPath: pinnedLive.realPath,
                expectedIdentity: liveRootIdentity,
                caseInsensitive: caseInsensitive
            )
            try MCPWritePathGuard.enforceExclusions(
                relativePath: target.relativePath,
                components: target.components,
                exclusions: library.exclusions,
                caseInsensitive: caseInsensitive
            )
            try MCPWritePathGuard.enforceExclusions(
                relativePath: target.relativePath,
                components: target.components,
                exclusions: liveLibrary.exclusions,
                caseInsensitive: caseInsensitive
            )
            guard let parentDir = try MCPWritePathGuard.walkToParentDirectory(
                rootFD: pinnedLive.fd,
                target: target,
                createMissing: false,
                stopOnMissingForPreview: false
            ) else {
                return nil
            }
            defer { parentDir.close() }

            var st = stat()
            guard Darwin.fstatat(parentDir.fd, target.fileName, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  (st.st_mode & S_IFMT) == S_IFREG else {
                return nil
            }
            return FilesystemIdentity(
                systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
                fileNumber: UInt64(st.st_ino)
            )
        } catch {
            return nil
        }
    }

    // MARK: - Helpers

    private static func validateMarkdownTarget(path: String) throws -> ValidatedWriteTarget {
        let target = try MCPWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        guard target.format == .markdown else {
            throw MCPWriteError.unsupportedFileType(path: target.relativePath)
        }
        if MCPFileAccess.hasPackageAncestorComponent(target.components, includeLeaf: false) {
            throw MCPWriteError.excludedPath(path: target.relativePath)
        }
        return target
    }

    private static func openPinnedAuthorizedRoot(
        for library: LibraryRecord,
        expectedLibraryID: UUID
    ) throws -> MCPFileAccess.PinnedRoot {
        do {
            return try MCPFileAccess.openPinnedRoot(for: library)
        } catch {
            throw MCPWriteError.libraryUnavailable(libraryID: expectedLibraryID)
        }
    }

    private static func verifyRootMatchesPinned(
        library: LibraryRecord,
        expectedLibraryID: UUID,
        expectedRealPath: String,
        expectedIdentity: FilesystemIdentity,
        caseInsensitive: Bool
    ) throws {
        let reopened: MCPFileAccess.PinnedRoot
        do {
            reopened = try MCPFileAccess.openPinnedRoot(for: library)
        } catch {
            throw MCPWriteError.rootIdentityChanged(libraryID: expectedLibraryID)
        }
        defer { reopened.close() }

        guard let observedIdentity = MCPWritePathGuard.directoryIdentity(of: reopened.fd),
              observedIdentity == expectedIdentity,
              pathsMatch(reopened.realPath, expectedRealPath, isCaseSensitive: !caseInsensitive) else {
            throw MCPWriteError.rootIdentityChanged(libraryID: expectedLibraryID)
        }
    }

    private static func pathsMatch(_ lhs: String, _ rhs: String, isCaseSensitive: Bool) -> Bool {
        let normL = lhs.precomposedStringWithCanonicalMapping
        let normR = rhs.precomposedStringWithCanonicalMapping
        if isCaseSensitive {
            return normL == normR
        }
        return normL.caseInsensitiveCompare(normR) == .orderedSame
    }
}
