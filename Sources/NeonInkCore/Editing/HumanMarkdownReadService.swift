import Darwin
import Foundation
import os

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
/// Reuses `PinnedFileAccess.openPinnedRoot` and `DocumentWritePathGuard` primitives rather than
/// duplicating POSIX traversal or containment logic:
/// - Validates relative path syntax, hidden-segment policy, package-ancestor policy, and Markdown format.
/// - Reauthorizes live library registration via `reauthorize` (independent of `MCPAccessStore` grants)
///   before probing the root and again after reading.
/// - Pins the library root without following user symlinks and verifies stable canonical path and
///   `(dev, ino)` root identity between caller's `LibraryRecord` and the live registered library.
/// - Enforces library exclusions (exact and case-insensitive) and macOS package exclusions
///   (UTI package extensions and Finder `isPackageKey`) on every ancestor and on the verified canonical path.
/// - Reads regular Markdown files bounded by `maxBytes` with exact byte fidelity and canonical
///   on-disk filename/relative path verification, capturing `filesystemIdentity` and `modifiedAt`
///   from the exact same opened regular-file descriptor as `data`.
public enum HumanMarkdownReadService {
    /// Validates relative Markdown path syntax, hidden-segment policy, package-ancestor policy,
    /// and Markdown format without touching the filesystem or library metadata.
    public static func validateRelativeMarkdownPath(_ path: String) throws -> [String] {
        try validateMarkdownTarget(path: path).components
    }

    /// Returns a live-registration reauthorization closure backed by `stateURL`.
    /// Works for private libraries independent of `MCPAccessStore` agent grants.
    ///
    /// On every invocation (including in-lock and pre-commit checks), opens `stateURL` fresh with
    /// `O_NOFOLLOW` and checks its `(st_dev, st_ino, st_size, mtime, ctime, st_gen, ATTR_CMN_GEN_COUNT)`
    /// signature. When the file is unchanged, returns the cached registration without re-reading or
    /// re-parsing JSON; when changed (or on volumes without `ATTR_CMN_GEN_COUNT`), decodes only
    /// `schemaVersion` and the lightweight library registration fields in a single pass.
    public static func makeStateReauthorizer(
        libraryID: UUID,
        stateURL: URL
    ) -> @Sendable () throws -> LibraryRecord {
        makeStateReauthorizerInternal(
            libraryID: libraryID,
            stateURL: stateURL,
            onStateParse: nil
        )
    }

    static func makeStateReauthorizerInternal(
        libraryID: UUID,
        stateURL: URL,
        onStateParse: (@Sendable () -> Void)? = nil
    ) -> @Sendable () throws -> LibraryRecord {
        let statePath = stateURL.standardizedFileURL.path
        let cache = OSAllocatedUnfairLock<CachedStateRegistration?>(initialState: nil)

        return {
            let fd = Darwin.open(statePath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else {
                cache.withLock { $0 = nil }
                throw DocumentWriteError.libraryUnavailable(libraryID: libraryID)
            }
            defer { _ = Darwin.close(fd) }

            var stBefore = stat()
            guard Darwin.fstat(fd, &stBefore) == 0,
                  (stBefore.st_mode & S_IFMT) == S_IFREG else {
                cache.withLock { $0 = nil }
                throw DocumentWriteError.libraryUnavailable(libraryID: libraryID)
            }

            let sigBefore = stateFileSignature(forFD: fd, statInfo: stBefore)
            if let sigBefore,
               let cached = cache.withLock({ $0 }),
               cached.signature == sigBefore {
                return cached.library
            }

            let initialCapacity = max(0, min(Int(clamping: stBefore.st_size), 4 * 1024 * 1024))
            guard let data = readAllBytes(fromFD: fd, initialCapacity: initialCapacity) else {
                cache.withLock { $0 = nil }
                throw DocumentWriteError.libraryUnavailable(libraryID: libraryID)
            }

            var stAfter = stat()
            let sigAfter: StateFileSignature?
            if Darwin.fstat(fd, &stAfter) == 0,
               (stAfter.st_mode & S_IFMT) == S_IFREG {
                sigAfter = stateFileSignature(forFD: fd, statInfo: stAfter)
            } else {
                sigAfter = nil
            }

            onStateParse?()

            guard let liveLibrary = decodeRegisteredLibrary(id: libraryID, fromStateData: data) else {
                cache.withLock { $0 = nil }
                throw DocumentWriteError.libraryUnavailable(libraryID: libraryID)
            }

            if let sigBefore, let sigAfter, sigBefore == sigAfter {
                cache.withLock { $0 = CachedStateRegistration(signature: sigAfter, library: liveLibrary) }
            } else {
                cache.withLock { $0 = nil }
            }

            return liveLibrary
        }
    }

    /// Reads an existing regular Markdown document using `stateURL` for live library registration
    /// reauthorization (independent of MCP grants).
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
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
        }

        // 3. Pin the authorized root without following unexpected user symlinks and verify caller's
        //    LibraryRecord still points to the exact same canonical root and (dev, ino) identity.
        let pinnedLive = try openPinnedAuthorizedRoot(for: authorizedLibrary, expectedLibraryID: library.id)
        defer { pinnedLive.close() }

        guard let liveRootIdentity = DocumentWritePathGuard.directoryIdentity(of: pinnedLive.fd) else {
            throw DocumentWriteError.libraryUnavailable(libraryID: library.id)
        }

        try PinnedRootIdentityGuard.verifyBoundRootIdentity(
            callerLibrary: library,
            authorizedLibrary: authorizedLibrary,
            pinnedRootFD: pinnedLive.fd,
            expectedLibraryID: library.id
        )

        let caseInsensitive = DocumentWritePathGuard.isRootCaseInsensitive(rootFD: pinnedLive.fd)
        try verifyRootMatchesPinned(
            library: library,
            expectedLibraryID: library.id,
            expectedRealPath: pinnedLive.realPath,
            expectedIdentity: liveRootIdentity,
            caseInsensitive: caseInsensitive
        )

        // 4. Enforce exclusions (exact, case-insensitive, hidden, package ancestors) against both
        //    the caller's library snapshot and the live registered library record.
        try DocumentWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: library.exclusions,
            caseInsensitive: caseInsensitive
        )
        try DocumentWritePathGuard.enforceExclusions(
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
        guard let parentDir = try DocumentWritePathGuard.walkToParentDirectory(
            rootFD: openedRoot.fd,
            target: target,
            createMissing: false,
            stopOnMissingForPreview: false
        ) else {
            throw DocumentWriteError.fileNotFound(path: target.relativePath)
        }
        defer { parentDir.close() }

        // 6. Read existing regular Markdown file bounded via shared DocumentWritePathGuard primitive
        //    (O_NOFOLLOW | O_NONBLOCK, S_IFREG, pre- and post-read F_GETPATH confinement, exclusions,
        //    on-disk package ancestor checks, Markdown format, canonical path & filename verification,
        //    and leaf (dev, ino) + mtime captured from the exact same open FD).
        let verified = try DocumentWritePathGuard.readRegularFileBounded(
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

        // 7. Post-read revalidation: confirm live registration, root identity, and exclusions did not
        //    change while reading.
        let postReadLibrary = try reauthorize()
        guard postReadLibrary.id == library.id else {
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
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

        let canonicalComponents = verified.canonicalRelativePath.unicodeScalars
            .split(separator: "/", omittingEmptySubsequences: false)
            .map(String.init)
        try DocumentWritePathGuard.enforceExclusions(
            relativePath: verified.canonicalRelativePath,
            components: canonicalComponents,
            exclusions: library.exclusions,
            caseInsensitive: caseInsensitive
        )
        try DocumentWritePathGuard.enforceExclusions(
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
            filesystemIdentity: verified.filesystemIdentity,
            modifiedAt: verified.modifiedAt,
            rootIdentity: liveRootIdentity
        )
    }

    /// Safely resolves the `(dev, ino)` identity of an existing regular Markdown file via pinned
    /// descriptors without following symlinks or bypassing registration, root identity, or exclusions.
    ///
    /// Note: Post-save callers should prefer `DocumentWriteResult.filesystemIdentity` returned directly by
    /// `HumanMarkdownSaveService.save(...)`, which is captured from the committed descriptor inside
    /// the write lock and cannot race with a subsequent competing write.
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

        guard let liveRootIdentity = DocumentWritePathGuard.directoryIdentity(of: pinnedLive.fd) else {
            return nil
        }
        let caseInsensitive = DocumentWritePathGuard.isRootCaseInsensitive(rootFD: pinnedLive.fd)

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
            try DocumentWritePathGuard.enforceExclusions(
                relativePath: target.relativePath,
                components: target.components,
                exclusions: library.exclusions,
                caseInsensitive: caseInsensitive
            )
            try DocumentWritePathGuard.enforceExclusions(
                relativePath: target.relativePath,
                components: target.components,
                exclusions: liveLibrary.exclusions,
                caseInsensitive: caseInsensitive
            )
            guard let parentDir = try DocumentWritePathGuard.walkToParentDirectory(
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

    // MARK: - Lightweight State Registration Decode & Cache

    private struct StateFileSignature: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let flagsGen: UInt32
        let writeGenCount: UInt32
    }

    private struct CachedStateRegistration: Sendable {
        let signature: StateFileSignature
        let library: LibraryRecord
    }

    private struct StateRegistrationSnapshot: Decodable {
        let schemaVersion: Int?
        let libraries: [LibraryRegistrationEntry]

        private enum CodingKeys: String, CodingKey {
            case schemaVersion
            case libraries
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if container.contains(.schemaVersion) {
                let version = try container.decode(Int.self, forKey: .schemaVersion)
                guard version >= 1, version <= AppStateSnapshot.currentSchemaVersion else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .schemaVersion,
                        in: container,
                        debugDescription: "Unsupported state.json schemaVersion."
                    )
                }
                self.schemaVersion = version
            } else {
                self.schemaVersion = nil
            }
            self.libraries = try container.decode([LibraryRegistrationEntry].self, forKey: .libraries)
        }
    }

    private struct LibraryRegistrationEntry: Decodable {
        let id: UUID
        let displayName: String
        let rootPath: String
        let exclusions: [String]
        let rootIdentity: LibraryRootIdentity?

        func makeLibraryRecord() -> LibraryRecord {
            LibraryRecord(
                id: id,
                displayName: displayName,
                rootPath: rootPath,
                bookmarkData: nil,
                exclusions: exclusions,
                lastDocumentPath: nil,
                readingPositions: [:],
                rootIdentity: rootIdentity
            )
        }
    }

    private static func stateFileSignature(
        forFD fd: Int32,
        statInfo st: stat
    ) -> StateFileSignature? {
        guard let writeGenCount = PinnedFileAccess.dataWriteGenerationCount(forFD: fd) else {
            return nil
        }
        return StateFileSignature(
            device: UInt64(bitPattern: Int64(st.st_dev)),
            inode: UInt64(st.st_ino),
            size: Int64(st.st_size),
            mtimeSec: st.st_mtimespec.tv_sec,
            mtimeNsec: st.st_mtimespec.tv_nsec,
            ctimeSec: st.st_ctimespec.tv_sec,
            ctimeNsec: st.st_ctimespec.tv_nsec,
            flagsGen: st.st_gen,
            writeGenCount: writeGenCount
        )
    }

    private static func readAllBytes(fromFD fd: Int32, initialCapacity: Int) -> Data? {
        var result = Data()
        if initialCapacity > 0 {
            result.reserveCapacity(initialCapacity)
        }
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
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
                return nil
            }
            if outcome.bytesRead == 0 {
                return result
            }
            result.append(buffer, count: outcome.bytesRead)
        }
    }

    private static func decodeRegisteredLibrary(
        id: UUID,
        fromStateData data: Data
    ) -> LibraryRecord? {
        guard let snapshot = try? JSONDecoder().decode(StateRegistrationSnapshot.self, from: data) else {
            return nil
        }
        var seenIDs = Set<UUID>()
        seenIDs.reserveCapacity(snapshot.libraries.count)
        var matched: LibraryRecord?
        for entry in snapshot.libraries {
            guard seenIDs.insert(entry.id).inserted else {
                return nil
            }
            if entry.id == id {
                matched = entry.makeLibraryRecord()
            }
        }
        return matched
    }

    // MARK: - Helpers

    private static func validateMarkdownTarget(path: String) throws -> ValidatedWriteTarget {
        let target = try DocumentWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        guard target.format == .markdown else {
            throw DocumentWriteError.unsupportedFileType(path: target.relativePath)
        }
        if PinnedFileAccess.hasPackageAncestorComponent(target.components, includeLeaf: false) {
            throw DocumentWriteError.excludedPath(path: target.relativePath)
        }
        return target
    }

    private static func openPinnedAuthorizedRoot(
        for library: LibraryRecord,
        expectedLibraryID: UUID
    ) throws -> PinnedFileAccess.PinnedRoot {
        do {
            return try PinnedFileAccess.openPinnedRoot(for: library)
        } catch {
            throw DocumentWriteError.libraryUnavailable(libraryID: expectedLibraryID)
        }
    }

    private static func verifyRootMatchesPinned(
        library: LibraryRecord,
        expectedLibraryID: UUID,
        expectedRealPath: String,
        expectedIdentity: FilesystemIdentity,
        caseInsensitive: Bool
    ) throws {
        let reopened: PinnedFileAccess.PinnedRoot
        do {
            reopened = try PinnedFileAccess.openPinnedRoot(for: library)
        } catch {
            throw DocumentWriteError.rootIdentityChanged(libraryID: expectedLibraryID)
        }
        defer { reopened.close() }

        guard let observedIdentity = DocumentWritePathGuard.directoryIdentity(of: reopened.fd),
              observedIdentity == expectedIdentity,
              DocumentWritePathGuard.pathsMatch(reopened.realPath, expectedRealPath, isCaseSensitive: !caseInsensitive) else {
            throw DocumentWriteError.rootIdentityChanged(libraryID: expectedLibraryID)
        }
    }
}
