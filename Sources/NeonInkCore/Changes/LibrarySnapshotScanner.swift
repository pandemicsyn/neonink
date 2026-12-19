import Darwin
import Foundation

/// Asynchronous, off-main-thread library scanner that reuses `LibraryFileSystem.scanLibrary`,
/// `LibraryRecord.exclusions`, and bounded-memory streaming SHA-256 hashing.
public struct LibrarySnapshotScanner: Sendable {
    public let chunkSize: Int
    internal let beforeOpenFileForTesting: (@Sendable (String) -> Void)?

    public init(chunkSize: Int = DocumentRevisionHasher.defaultChunkSize) {
        self.chunkSize = max(1024, chunkSize)
        self.beforeOpenFileForTesting = nil
    }

    internal init(
        chunkSize: Int = DocumentRevisionHasher.defaultChunkSize,
        beforeOpenFileForTesting: (@Sendable (String) -> Void)?
    ) {
        self.chunkSize = max(1024, chunkSize)
        self.beforeOpenFileForTesting = beforeOpenFileForTesting
    }

    internal struct CachedFileEntry: Sendable {
        let snapshot: DocumentSnapshot
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64
    }

    internal struct ScanData: Sendable {
        let snapshot: LibrarySnapshot
        let cache: [DocumentID: CachedFileEntry]
        let rootIdentity: FilesystemIdentity?
    }

    /// Captures a fresh asynchronous snapshot of `library` off the main thread.
    /// Returns `.failure` if the library root is unavailable, unreadable, not a directory, or cancelled;
    /// never returns an empty snapshot in place of a failed scan.
    public func scanSnapshot(for library: LibraryRecord) async -> Result<LibrarySnapshot, LibraryScanError> {
        let result = await scanSnapshotData(for: library, previousCache: [:], dirtyRelativePaths: nil)
        return result.map(\.snapshot)
    }

    /// Scans `library` and reconciles the result against persisted cold-start `baseline` metadata.
    public func scanAndReconcile(
        _ library: LibraryRecord,
        against baseline: LibraryBaseline
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        let result = await scanSnapshot(for: library)
        return result.map { snapshot in
            let reconciliation = LibraryReconciler.reconcile(baseline: baseline, current: snapshot)
            return LibraryScanOutcome(snapshot: snapshot, reconciliation: reconciliation)
        }
    }

    /// Scans `library` and reconciles the result against a previous `LibrarySnapshot`.
    public func scanAndReconcile(
        _ library: LibraryRecord,
        against previous: LibrarySnapshot
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        let result = await scanSnapshot(for: library)
        return result.map { snapshot in
            let reconciliation = LibraryReconciler.reconcile(previous: previous, current: snapshot)
            return LibraryScanOutcome(snapshot: snapshot, reconciliation: reconciliation)
        }
    }

    /// Internal scan entry point that supports incremental stat-assisted caching when FSEvents
    /// provides an exact non-dropped set of dirty relative paths.
    internal func scanSnapshotData(
        for library: LibraryRecord,
        previousCache: [DocumentID: CachedFileEntry],
        dirtyRelativePaths: Set<String>?
    ) async -> Result<ScanData, LibraryScanError> {
        if Task.isCancelled {
            return .failure(.cancelled)
        }

        let chunkSize = self.chunkSize
        let beforeOpenFileForTesting = self.beforeOpenFileForTesting
        let worker = Task.detached(priority: .utility) { () -> Result<ScanData, LibraryScanError> in
            Self.performBlockingScan(
                library: library,
                chunkSize: chunkSize,
                previousCache: previousCache,
                dirtyRelativePaths: dirtyRelativePaths,
                beforeOpenFileForTesting: beforeOpenFileForTesting
            )
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func performBlockingScan(
        library: LibraryRecord,
        chunkSize: Int,
        previousCache: [DocumentID: CachedFileEntry],
        dirtyRelativePaths: Set<String>?,
        beforeOpenFileForTesting: (@Sendable (String) -> Void)?
    ) -> Result<ScanData, LibraryScanError> {
        if Task.isCancelled {
            return .failure(.cancelled)
        }

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        let preRootIdentity = LibraryFileSystem.filesystemIdentity(of: canonicalRoot)

        // Reuse LibraryFileSystem.scanLibrary for root validation, exclusions, symlink skipping, and format filtering.
        let discoveredItems: [DocumentItem]
        switch LibraryFileSystem.scanLibrary(library) {
        case .success(let items):
            discoveredItems = items
        case .failure(let error):
            return .failure(error)
        }

        // Pin the canonical library root to an open directory descriptor so per-file traversal
        // via openat(..., O_NOFOLLOW) never follows a symlink swapped at any path component.
        let rootFD = Darwin.open(canonicalRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if rootFD < 0 {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return .failure(.folderUnavailable(library.rootPath))
            }
            return .failure(.unreadable(library.rootPath))
        }
        defer { _ = Darwin.close(rootFD) }

        var documents: [DocumentID: DocumentSnapshot] = [:]
        var nextCache: [DocumentID: CachedFileEntry] = [:]
        documents.reserveCapacity(discoveredItems.count)
        nextCache.reserveCapacity(discoveredItems.count)

        for item in discoveredItems {
            if Task.isCancelled {
                return .failure(.cancelled)
            }

            beforeOpenFileForTesting?(item.relativePath)

            let fileURL = canonicalRoot.appendingPathComponent(item.relativePath, isDirectory: false)
            let openedFile: OpenedRegularFile
            switch openRegularFile(
                relativePath: item.relativePath,
                underRootFD: rootFD,
                fullPathForError: fileURL.path
            ) {
            case .opened(let file):
                openedFile = file
            case .vanishedOrNonRegular:
                // File vanished, or a path component turned into a symlink/non-regular file mid-scan; skip cleanly.
                continue
            case .unreadable(let path):
                return .failure(.unreadable(path))
            }

            defer { _ = Darwin.close(openedFile.fd) }

            var fileStat = openedFile.stat

            // Only reuse cached SHA-256 when FSEvents supplied exact non-dropped dirty paths,
            // this path is not dirty, and (device, inode, size, mtime sec+nsec) on the open fd match identically.
            if let dirtyRelativePaths,
               !dirtyRelativePaths.contains(item.relativePath),
               let cached = previousCache[item.id],
               cached.snapshot.filesystemIdentity == fileStat.identity,
               cached.snapshot.item.fileSize == fileStat.fileSize,
               cached.mtimeSeconds == fileStat.mtimeSeconds,
               cached.mtimeNanoseconds == fileStat.mtimeNanoseconds {
                let updatedItem = makeUpdatedItem(from: item, stat: fileStat)
                let reusedSnapshot = DocumentSnapshot(
                    item: updatedItem,
                    revision: cached.snapshot.revision,
                    filesystemIdentity: fileStat.identity
                )
                documents[item.id] = reusedSnapshot
                nextCache[item.id] = CachedFileEntry(
                    snapshot: reusedSnapshot,
                    mtimeSeconds: fileStat.mtimeSeconds,
                    mtimeNanoseconds: fileStat.mtimeNanoseconds
                )
                continue
            }

            do {
                var revision = try DocumentRevisionHasher.sha256Hex(
                    fileDescriptor: openedFile.fd,
                    chunkSize: chunkSize
                )
                var isStatStable = true

                if let postStat = readStat(of: openedFile.fd), postStat != fileStat {
                    // File was mutated in place while streaming from fd; rewind and retry once
                    // so stat metadata and digest stay consistent and never cache a torn read.
                    if Darwin.lseek(openedFile.fd, 0, SEEK_SET) == 0 {
                        fileStat = postStat
                        revision = try DocumentRevisionHasher.sha256Hex(
                            fileDescriptor: openedFile.fd,
                            chunkSize: chunkSize
                        )
                        if let retryPostStat = readStat(of: openedFile.fd), retryPostStat != fileStat {
                            fileStat = retryPostStat
                            isStatStable = false
                        }
                    } else {
                        fileStat = postStat
                        isStatStable = false
                    }
                }

                let updatedItem = makeUpdatedItem(from: item, stat: fileStat)
                let docSnapshot = DocumentSnapshot(
                    item: updatedItem,
                    revision: revision,
                    filesystemIdentity: fileStat.identity
                )
                documents[item.id] = docSnapshot
                if isStatStable {
                    nextCache[item.id] = CachedFileEntry(
                        snapshot: docSnapshot,
                        mtimeSeconds: fileStat.mtimeSeconds,
                        mtimeNanoseconds: fileStat.mtimeNanoseconds
                    )
                }
            } catch LibraryScanError.cancelled {
                return .failure(.cancelled)
            } catch {
                // Fail the scan on non-transient per-file permission/I/O errors so partial results
                // are never reconciled as deletions against either a live snapshot or cold-start baseline.
                return .failure(.unreadable(fileURL.path))
            }
        }

        if Task.isCancelled {
            return .failure(.cancelled)
        }

        // Guard against the root disappearing or unmounting mid-scan so a partial/empty enumeration
        // is never mistaken for mass deletion.
        guard LibraryFileSystem.isDirectoryAvailable(canonicalRoot) else {
            return .failure(.folderUnavailable(library.rootPath))
        }
        let postRootIdentity = LibraryFileSystem.filesystemIdentity(of: canonicalRoot)
        if preRootIdentity != nil && postRootIdentity == nil {
            return .failure(.folderUnavailable(library.rootPath))
        }

        let snapshot = LibrarySnapshot(
            libraryID: library.id,
            rootPath: canonicalRoot.path,
            capturedAt: Date(),
            documents: documents
        )
        return .success(
            ScanData(
                snapshot: snapshot,
                cache: nextCache,
                rootIdentity: postRootIdentity ?? preRootIdentity
            )
        )
    }

    private struct RegularFileStat: Equatable {
        let identity: FilesystemIdentity
        let fileSize: Int64
        let modifiedAt: Date
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64

        init(from st: stat) {
            self.identity = FilesystemIdentity(
                systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
                fileNumber: UInt64(st.st_ino)
            )
            self.fileSize = Int64(st.st_size)
            let mtimeSec = Int64(st.st_mtimespec.tv_sec)
            let mtimeNsec = Int64(st.st_mtimespec.tv_nsec)
            self.mtimeSeconds = mtimeSec
            self.mtimeNanoseconds = mtimeNsec
            let timestamp = TimeInterval(mtimeSec) + (TimeInterval(mtimeNsec) / 1_000_000_000.0)
            self.modifiedAt = Date(timeIntervalSince1970: timestamp)
        }
    }

    private struct OpenedRegularFile {
        let fd: Int32
        let stat: RegularFileStat
    }

    private enum OpenRegularFileResult {
        case opened(OpenedRegularFile)
        case vanishedOrNonRegular
        case unreadable(String)
    }

    private static func makeUpdatedItem(from item: DocumentItem, stat: RegularFileStat) -> DocumentItem {
        DocumentItem(
            id: item.id,
            title: item.title,
            fileName: item.fileName,
            relativePath: item.relativePath,
            directoryPath: item.directoryPath,
            format: item.format,
            fileSize: stat.fileSize,
            modifiedAt: stat.modifiedAt
        )
    }

    private static func readStat(of fd: Int32) -> RegularFileStat? {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        return RegularFileStat(from: st)
    }

    /// Walks `relativePath` component-by-component from `rootFD` using `openat` + `O_NOFOLLOW`
    /// so neither intermediate directories nor the leaf file can follow a symlink or block on a FIFO.
    private static func openRegularFile(
        relativePath: String,
        underRootFD rootFD: Int32,
        fullPathForError: String
    ) -> OpenRegularFileResult {
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            return .vanishedOrNonRegular
        }

        var currentDirFD = rootFD
        var ownsCurrentDirFD = false

        for dirComponent in components.dropLast() {
            let nextDirFD = Darwin.openat(
                currentDirFD,
                dirComponent,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            let openErr = nextDirFD < 0 ? errno : 0
            if ownsCurrentDirFD {
                _ = Darwin.close(currentDirFD)
            }
            if nextDirFD < 0 {
                if openErr == ENOENT || openErr == ENOTDIR || openErr == ELOOP {
                    return .vanishedOrNonRegular
                }
                return .unreadable(fullPathForError)
            }
            currentDirFD = nextDirFD
            ownsCurrentDirFD = true
        }

        let fileName = components[components.count - 1]
        let fileFD = Darwin.openat(
            currentDirFD,
            fileName,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        let openErr = fileFD < 0 ? errno : 0
        if ownsCurrentDirFD {
            _ = Darwin.close(currentDirFD)
        }
        if fileFD < 0 {
            if openErr == ENOENT || openErr == ENOTDIR || openErr == ELOOP || openErr == ENXIO {
                return .vanishedOrNonRegular
            }
            return .unreadable(fullPathForError)
        }

        var st = stat()
        if Darwin.fstat(fileFD, &st) != 0 {
            let err = errno
            _ = Darwin.close(fileFD)
            if err == ENOENT {
                return .vanishedOrNonRegular
            }
            return .unreadable(fullPathForError)
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fileFD)
            return .vanishedOrNonRegular
        }

        return .opened(OpenedRegularFile(fd: fileFD, stat: RegularFileStat(from: st)))
    }
}
