import Darwin
import Foundation

/// Asynchronous, off-main-thread library scanner that reuses `LibraryFileSystem.scanLibrary`,
/// `LibraryRecord.exclusions`, and bounded-memory streaming SHA-256 hashing.
public struct LibrarySnapshotScanner: Sendable {
    public let chunkSize: Int

    public init(chunkSize: Int = DocumentRevisionHasher.defaultChunkSize) {
        self.chunkSize = max(1024, chunkSize)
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
        let worker = Task.detached(priority: .utility) { () -> Result<ScanData, LibraryScanError> in
            Self.performBlockingScan(
                library: library,
                chunkSize: chunkSize,
                previousCache: previousCache,
                dirtyRelativePaths: dirtyRelativePaths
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
        dirtyRelativePaths: Set<String>?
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

        var documents: [DocumentID: DocumentSnapshot] = [:]
        var nextCache: [DocumentID: CachedFileEntry] = [:]
        documents.reserveCapacity(discoveredItems.count)
        nextCache.reserveCapacity(discoveredItems.count)

        for item in discoveredItems {
            if Task.isCancelled {
                return .failure(.cancelled)
            }

            let fileURL = canonicalRoot.appendingPathComponent(item.relativePath, isDirectory: false)
            let fileStat: RegularFileStat
            switch readRegularFileStat(at: fileURL) {
            case .regular(let statInfo):
                fileStat = statInfo
            case .vanishedOrNonRegular:
                // File vanished or turned into a non-regular file mid-scan; skip cleanly.
                continue
            case .unreadable(let path):
                return .failure(.unreadable(path))
            }

            let updatedItem = DocumentItem(
                id: item.id,
                title: item.title,
                fileName: item.fileName,
                relativePath: item.relativePath,
                directoryPath: item.directoryPath,
                format: item.format,
                fileSize: fileStat.fileSize,
                modifiedAt: fileStat.modifiedAt
            )

            // Only reuse cached SHA-256 when FSEvents supplied exact non-dropped dirty paths,
            // this path is not dirty, and (device, inode, size, mtime sec+nsec) all match identically.
            if let dirtyRelativePaths,
               !dirtyRelativePaths.contains(item.relativePath),
               let cached = previousCache[item.id],
               cached.snapshot.filesystemIdentity == fileStat.identity,
               cached.snapshot.item.fileSize == fileStat.fileSize,
               cached.mtimeSeconds == fileStat.mtimeSeconds,
               cached.mtimeNanoseconds == fileStat.mtimeNanoseconds {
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
                let revision = try DocumentRevisionHasher.sha256Hex(ofFileAt: fileURL, chunkSize: chunkSize)
                let docSnapshot = DocumentSnapshot(
                    item: updatedItem,
                    revision: revision,
                    filesystemIdentity: fileStat.identity
                )
                documents[item.id] = docSnapshot
                nextCache[item.id] = CachedFileEntry(
                    snapshot: docSnapshot,
                    mtimeSeconds: fileStat.mtimeSeconds,
                    mtimeNanoseconds: fileStat.mtimeNanoseconds
                )
            } catch LibraryScanError.cancelled {
                return .failure(.cancelled)
            } catch {
                if LibraryFileSystem.isTransientNotFoundError(error) {
                    // Transiently removed/replaced mid-scan; FSEvents will deliver the subsequent state.
                    continue
                }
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

    private struct RegularFileStat {
        let identity: FilesystemIdentity
        let fileSize: Int64
        let modifiedAt: Date
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64
    }

    private enum RegularFileStatResult {
        case regular(RegularFileStat)
        case vanishedOrNonRegular
        case unreadable(String)
    }

    private static func readRegularFileStat(at url: URL) -> RegularFileStatResult {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                return .vanishedOrNonRegular
            }
            return .unreadable(url.path)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .vanishedOrNonRegular
        }
        let identity = FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
        let mtimeSec = Int64(st.st_mtimespec.tv_sec)
        let mtimeNsec = Int64(st.st_mtimespec.tv_nsec)
        let timestamp = TimeInterval(mtimeSec) + (TimeInterval(mtimeNsec) / 1_000_000_000.0)
        return .regular(
            RegularFileStat(
                identity: identity,
                fileSize: Int64(st.st_size),
                modifiedAt: Date(timeIntervalSince1970: timestamp),
                mtimeSeconds: mtimeSec,
                mtimeNanoseconds: mtimeNsec
            )
        )
    }
}
