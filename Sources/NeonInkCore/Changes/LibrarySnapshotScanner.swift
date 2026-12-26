import Darwin
import Foundation

/// Asynchronous, off-main-thread library scanner that reuses `LibraryFileSystem.scanLibrary`,
/// `LibraryRecord.exclusions`, and bounded-memory streaming SHA-256 hashing.
public struct LibrarySnapshotScanner: Sendable {
    public let chunkSize: Int
    let beforeOpenRootForTesting: (@Sendable () -> Void)?
    let afterDiscoveryForTesting: (@Sendable () -> Void)?
    let beforeOpenFileForTesting: (@Sendable (String) -> Void)?
    let filterDiscoveredItemsForTesting: (@Sendable ([DocumentItem]) -> [DocumentItem])?
    let beforeHashForTesting: (@Sendable (String) throws -> Void)?
    private let isLocalVolume: @Sendable (Int32) -> Bool

    private static func localVolume(_ fd: Int32) -> Bool {
        var volume = statfs()
        return fstatfs(fd, &volume) == 0 && volume.f_flags & UInt32(MNT_LOCAL) != 0
    }

    let readWriteGeneration: @Sendable (Int32) -> UInt32?

    public init(chunkSize: Int = DocumentRevisionHasher.defaultChunkSize) {
        self.init(chunkSize: chunkSize, readWriteGeneration: PinnedFileAccess.dataWriteGenerationCount)
    }

    init(
        chunkSize: Int = DocumentRevisionHasher.defaultChunkSize,
        beforeOpenRootForTesting: (@Sendable () -> Void)? = nil,
        afterDiscoveryForTesting: (@Sendable () -> Void)? = nil,
        beforeOpenFileForTesting: (@Sendable (String) -> Void)? = nil,
        filterDiscoveredItemsForTesting: (@Sendable ([DocumentItem]) -> [DocumentItem])? = nil,
        beforeHashForTesting: (@Sendable (String) throws -> Void)? = nil,
        isLocalVolume: @escaping @Sendable (Int32) -> Bool = LibrarySnapshotScanner.localVolume,
        readWriteGeneration: @escaping @Sendable (Int32) -> UInt32? = PinnedFileAccess.dataWriteGenerationCount
    ) {
        self.chunkSize = max(1024, chunkSize)
        self.beforeOpenRootForTesting = beforeOpenRootForTesting
        self.afterDiscoveryForTesting = afterDiscoveryForTesting
        self.beforeOpenFileForTesting = beforeOpenFileForTesting
        self.filterDiscoveredItemsForTesting = filterDiscoveredItemsForTesting
        self.beforeHashForTesting = beforeHashForTesting
        self.isLocalVolume = isLocalVolume
        self.readWriteGeneration = readWriteGeneration
    }

    enum RevisionCache: Sendable {
        case coldStart(LibraryBaseline)
        case replacement(LibrarySnapshot, path: String)
        case live(LibrarySnapshot, dirtyPaths: Set<String>)

        func unchangedLiveDocument(for id: DocumentID, matching info: stat) -> DocumentSnapshot? {
            guard case .live(let previous, let dirtyPaths) = self, !dirtyPaths.contains(id.relativePath),
                  let saved = previous.documents[id], let version = saved.fileVersion else { return nil }
            // With precise watcher events, fstat alone is enough for paths outside the dirty set.
            // Keep the counter from the original read paired with its hash for the next launch.
            let file = DocumentFileStat(info, writeGeneration: nil)
            guard saved.filesystemIdentity == file.identity, saved.item.fileSize == file.fileSize,
                  version.inodeGeneration == file.version.inodeGeneration,
                  version.modifiedSeconds == file.version.modifiedSeconds,
                  version.modifiedNanoseconds == file.version.modifiedNanoseconds else { return nil }
            return saved
        }

        func launchRevision(for id: DocumentID, matching file: DocumentFileStat) -> String? {
            // There is no event history for the interval while Neon Ink was closed.
            guard case .coldStart(let baseline) = self,
                  file.version.hasWriteGeneration, baseline.libraryID == id.libraryID,
                  let saved = baseline.documents[id], saved.documentID == id,
                  saved.filesystemIdentity == file.identity, saved.fileSize == file.fileSize,
                  saved.modifiedAt == file.version.modifiedAt, saved.fileVersion == file.version,
                  DocumentRevisionHasher.isValidRevision(saved.revision) else { return nil }
            return saved.revision
        }
    }

    /// Captures a fresh asynchronous snapshot of `library` off the main thread.
    /// Returns `.failure` if the library root is unavailable, unreadable, not a directory, or cancelled;
    /// never returns an empty snapshot in place of a failed scan.
    public func scanSnapshot(for library: LibraryRecord) async -> Result<LibrarySnapshot, LibraryScanError> {
        await scanSnapshot(for: library, reusing: nil)
    }

    /// Scans `library` and reconciles the result against persisted cold-start `baseline` metadata.
    public func scanAndReconcile(
        _ library: LibraryRecord,
        against baseline: LibraryBaseline
    ) async -> Result<LibraryScanOutcome, LibraryScanError> {
        let result = await scanSnapshot(for: library, reusing: .coldStart(baseline))
        return result.map { snapshot in
            var snapshot = snapshot
            snapshot.rememberCloudHistory(from: baseline)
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
            var snapshot = snapshot
            if !snapshot.pendingPaths.isEmpty || !snapshot.unlistedFolders.isEmpty { snapshot.rememberCloudHistory(from: previous.baseline) }
            let reconciliation = LibraryReconciler.reconcile(previous: previous, current: snapshot)
            return LibraryScanOutcome(snapshot: snapshot, reconciliation: reconciliation)
        }
    }

    func scanSnapshot(
        for library: LibraryRecord, reusing cache: RevisionCache?
    ) async -> Result<LibrarySnapshot, LibraryScanError> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let drive = ICloudDrive.current
        let worker = Task.detached(priority: .utility) {
            ICloudDrive.$current.withValue(drive) {
                (try? ICloudDrive.withoutMaterializing {
                    performBlockingScan(library: library, cache: cache)
                }) ?? .failure(.unreadable(library.rootPath))
            }
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func performBlockingScan(
        library: LibraryRecord, cache: RevisionCache?
    ) -> Result<LibrarySnapshot, LibraryScanError> {
        guard !Task.isCancelled else { return .failure(.cancelled) }
        let scanStartedAt = Date()

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        beforeOpenRootForTesting?()

        // Pin the canonical library root to an open directory descriptor BEFORE discovery using
        // O_NOFOLLOW so the root cannot be swapped for a symlink and its (dev, ino) identity is
        // held alive for the duration of the scan (preventing inode recycling and binding all
        // subsequent openat(..., O_NOFOLLOW) traversals to the original directory).
        let pinnedRoot: OpenedRootDirectory
        switch Self.openPinnedRootDirectory(at: canonicalRoot, reportedRootPath: library.rootPath) {
        case .success(let opened):
            pinnedRoot = opened
        case .failure(let error):
            return .failure(error)
        }
        let rootFD = pinnedRoot.fd
        defer { _ = Darwin.close(rootFD) }

        var discoveryCache = cache
        if case .replacement(let previous, let path) = cache {
            if let updated = replacement(in: previous, path: path, library: library, root: pinnedRoot, canonicalRoot: canonicalRoot) {
                return Task.isCancelled ? .failure(.cancelled) : .success(updated)
            }

            guard !Task.isCancelled else { return .failure(.cancelled) }

            // A moved root can retain its inode while leaving the watched path.
            // A write through a hard link invalidates every name for the same file.
            if previous.rootPath == canonicalRoot.path, previous.scannedRootIdentity == pinnedRoot.identity {
                var dirty: Set<String> = [path]
                var info = stat()
                if fstatat(rootFD, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0,
                   info.st_mode & S_IFMT == S_IFREG, info.st_nlink > 1 {
                    let identity = DocumentFileStat(info, writeGeneration: nil).identity
                    for document in previous.documents.values where document.filesystemIdentity == identity {
                        dirty.insert(document.id.relativePath)
                    }
                }
                discoveryCache = .live(previous, dirtyPaths: dirty)
            } else {
                discoveryCache = nil
            }
        }

        // Reuse LibraryFileSystem.scanLibrary for exclusions, symlink skipping, and format filtering.
        let discoveredItems: [DocumentItem]
        var folders = Set<String>()
        var unlisted = Set<String>()
        switch LibraryFileSystem.scanLibrary(library, folders: &folders, unlisted: &unlisted) {
        case .success(let items):
            if let filterDiscoveredItemsForTesting {
                discoveredItems = filterDiscoveredItemsForTesting(items)
            } else {
                discoveredItems = items
            }
        case .failure(let error):
            return .failure(error)
        }

        afterDiscoveryForTesting?()

        // Confirm the root directory was not replaced, retargeted, or removed during discovery
        // before opening or hashing any discovered items.
        if case .failure(let error) = Self.verifyRootIdentityUnchanged(
            canonicalRoot: canonicalRoot,
            libraryRootURL: library.rootURL,
            expectedIdentity: pinnedRoot.identity,
            reportedRootPath: library.rootPath
        ) {
            return .failure(error)
        }

        var documents: [DocumentID: DocumentSnapshot] = [:]
        var cloudDocuments: [DocumentID: DocumentItem] = [:]
        var unavailableDocuments: [DocumentID: DocumentItem] = [:]
        documents.reserveCapacity(discoveredItems.count)

        for item in discoveredItems {
            if Task.isCancelled {
                return .failure(.cancelled)
            }

            if item.isCloudOnly {
                cloudDocuments[item.id] = item
                continue
            }
            beforeOpenFileForTesting?(item.relativePath)

            let fileURL = canonicalRoot.appendingPathComponent(item.relativePath, isDirectory: false)
            // Availability can change during discovery, open, or hashing. Only a confirmed
            // provider transition is recoverable. Preserve ordinary permission and I/O failures.
            func availability() -> ICloudMetadata {
                let status = ICloudDrive.current.metadata(at: fileURL)
                if status.availability == .missing, library.rootIdentity != nil {
                    return ICloudDrive.current.metadata(in: library, relativePath: item.relativePath)
                }
                return status
            }
            func deferContent(_ status: ICloudMetadata) -> Bool {
                if status.needsDownload {
                    cloudDocuments[item.id] = item.cloudListing
                } else if status.availability == .unavailable {
                    unavailableDocuments[item.id] = item
                } else {
                    return false
                }
                return true
            }

            let metadata = availability()
            if deferContent(metadata) { continue }
            let openedFile: OpenedRegularFile
            switch openRegularFile(
                relativePath: item.relativePath,
                underRootFD: rootFD,
                fullPathForError: fileURL.path
            ) {
            case .opened(let file):
                openedFile = file
            case .vanishedOrNonRegular:
                _ = deferContent(availability())
                continue
            case .unreadable(let path):
                let latest = availability()
                if deferContent(latest) || latest.availability == .missing { continue }
                return .failure(.unreadable(path))
            }

            defer { _ = Darwin.close(openedFile.fd) }

            if deferContent(metadata.checkingDataless(openedFile.info.st_flags & UInt32(SF_DATALESS) != 0)) { continue }
            guard metadata.isLocal else {
                return .failure(.unreadable(fileURL.path))
            }

            do {
                var document = try scanDocument(item, from: openedFile, reusing: discoveryCache)
                document.isUbiquitous = metadata.isUbiquitous
                documents[item.id] = document
            } catch LibraryScanError.cancelled {
                return .failure(.cancelled)
            } catch {
                if deferContent(availability()) { continue }
                // Fail the scan on non-transient per-file permission/I/O errors so partial results
                // are never reconciled as deletions against either a live snapshot or cold-start baseline.
                return .failure(.unreadable(fileURL.path))
            }
        }

        if Task.isCancelled {
            return .failure(.cancelled)
        }

        // Guard against the root disappearing, unmounting, turning into a symlink, or being
        // replaced by a different directory mid-scan before publishing any snapshot.
        if case .failure(let error) = Self.verifyRootIdentityUnchanged(
            canonicalRoot: canonicalRoot,
            libraryRootURL: library.rootURL,
            expectedIdentity: pinnedRoot.identity,
            reportedRootPath: library.rootPath
        ) {
            return .failure(error)
        }

        var snapshot = LibrarySnapshot(
            libraryID: library.id,
            rootPath: canonicalRoot.path,
            capturedAt: Date(),
            scanStartedAt: scanStartedAt,
            documents: documents,
            scannedRootIdentity: pinnedRoot.identity
        )
        snapshot.cloudDocuments = cloudDocuments
        snapshot.unavailableDocuments = unavailableDocuments
        snapshot.unlistedFolders = unlisted
        for path in folders {
            snapshot.folderIdentities[path] = CloudFileIdentity(rootFD: rootFD, path: path, directory: true)
        }
        for id in cloudDocuments.keys {
            snapshot.pendingPaths[id.relativePath] = LibraryBaseline.PendingEntry(identity: CloudFileIdentity(rootFD: rootFD, path: id.relativePath))
        }
        for id in unavailableDocuments.keys {
            snapshot.pendingPaths[id.relativePath] = LibraryBaseline.PendingEntry()
        }
        snapshot.isICloudDrive = ICloudDrive.current.metadata(at: canonicalRoot).isUbiquitous
        snapshot.folders = folders
        snapshot.scannedExclusions = library.exclusions
        return .success(snapshot)
    }

    private func replacement(
        in previous: LibrarySnapshot, path: String, library: LibraryRecord,
        root: OpenedRootDirectory, canonicalRoot: URL
    ) -> LibrarySnapshot? {
        let id = DocumentID(libraryID: library.id, relativePath: path)
        let local = ICloudMetadata(isUbiquitous: false, availability: .local)
        // Other clients can change a network share without a local watcher event.
        guard isLocalVolume(root.fd), previous.libraryID == library.id, previous.rootPath == canonicalRoot.path,
              previous.scannedRootIdentity == root.identity, previous.scannedExclusions == library.exclusions,
              library.rootIdentity == nil || library.rootIdentity?.filesystemIdentity == root.identity,
              !previous.isICloudDrive, previous.pendingPaths.isEmpty, previous.unlistedFolders.isEmpty,
              let old = previous.documents[id], !old.isUbiquitous, old.item.relativePath == path,
              ICloudDrive.current.metadata(at: canonicalRoot) == local else { return nil }

        func verifiedPath(matching identity: FilesystemIdentity? = nil) -> Bool {
            // Recreate URLs on each pass so Finder visibility is read again after hashing.
            let url = canonicalRoot.appendingPathComponent(path, isDirectory: false)
            var info = stat()
            guard fstatat(root.fd, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
                  identity == nil || DocumentFileStat(info, writeGeneration: nil).identity == identity,
                  ICloudDrive.current.metadata(at: url) == local,
                  (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) == false else { return false }
            var ancestor = ""
            for component in LibraryFileSystem.pathComponents(path).dropLast() {
                ancestor = ancestor.isEmpty ? component : ancestor + "/" + component
                let folder = canonicalRoot.appendingPathComponent(ancestor, isDirectory: true)
                guard let prior = previous.folderIdentities[ancestor],
                      CloudFileIdentity(rootFD: root.fd, path: ancestor, directory: true) == prior,
                      let values = try? folder.resourceValues(forKeys: [.isHiddenKey, .isPackageKey]),
                      values.isHidden == false, values.isPackage == false,
                      ICloudDrive.current.metadata(at: folder) == local else { return false }
            }
            return true
        }

        guard verifiedPath() else { return nil }
        beforeOpenFileForTesting?(path)
        let fullPath = canonicalRoot.appendingPathComponent(path, isDirectory: false).path
        guard case .opened(let file) = openRegularFile(relativePath: path, underRootFD: root.fd, fullPathForError: fullPath) else { return nil }
        defer { Darwin.close(file.fd) }
        let identity = DocumentFileStat(file.info, writeGeneration: nil).identity
        guard file.info.st_flags & UInt32(SF_DATALESS) == 0, file.info.st_nlink == 1,
              let rootPath = DocumentPathUtilities.realPathForFD(root.fd),
              let filePath = DocumentPathUtilities.realPathForFD(file.fd),
              DocumentPathUtilities.relativePath(fromRootRealPath: rootPath, toFileRealPath: filePath) == path,
              !previous.documents.values.contains(where: { $0.id != id && $0.filesystemIdentity == identity })
        else { return nil }

        guard let document = try? scanDocument(old.item, from: file, reusing: nil),
              !Task.isCancelled, verifiedPath(matching: identity),
              DocumentFileStat.read(file.fd, generation: readWriteGeneration)?.matches(document) == true,
              ICloudDrive.current.metadata(at: canonicalRoot) == local,
              case .success = Self.verifyRootIdentityUnchanged(canonicalRoot: canonicalRoot, libraryRootURL: library.rootURL,
                                                               expectedIdentity: root.identity, reportedRootPath: library.rootPath)
        else { return nil }

        var documents = previous.documents
        documents[id] = document
        // The rest of the inventory still predates any moves since discovery.
        var snapshot = LibrarySnapshot(
            libraryID: library.id, rootPath: previous.rootPath, capturedAt: Date(),
            scanStartedAt: previous.scanStartedAt, documents: documents, scannedRootIdentity: root.identity
        )
        snapshot.folders = previous.folders
        snapshot.folderIdentities = previous.folderIdentities
        snapshot.scannedExclusions = previous.scannedExclusions
        return snapshot
    }

    private struct OpenedRootDirectory {
        let fd: Int32
        let identity: FilesystemIdentity
    }

    private static func openPinnedRootDirectory(
        at canonicalRoot: URL,
        reportedRootPath: String
    ) -> Result<OpenedRootDirectory, LibraryScanError> {
        let fd = Darwin.open(canonicalRoot.path, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT || err == ELOOP {
                return .failure(.folderUnavailable(reportedRootPath))
            }
            if err == ENOTDIR {
                // On Darwin, open(..., O_DIRECTORY | O_NOFOLLOW) on a symlink can report ENOTDIR
                // rather than ELOOP; classify a symlink (swapped or broken) as folderUnavailable.
                var st = stat()
                if Darwin.lstat(canonicalRoot.path, &st) == 0,
                   (st.st_mode & S_IFMT) == S_IFLNK {
                    return .failure(.folderUnavailable(reportedRootPath))
                }
                return .failure(.notADirectory(reportedRootPath))
            }
            return .failure(.unreadable(reportedRootPath))
        }

        var st = stat()
        if Darwin.fstat(fd, &st) != 0 {
            let err = errno
            _ = Darwin.close(fd)
            if err == ENOENT {
                return .failure(.folderUnavailable(reportedRootPath))
            }
            return .failure(.unreadable(reportedRootPath))
        }

        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(fd)
            return .failure(.notADirectory(reportedRootPath))
        }

        let identity = FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
        return .success(OpenedRootDirectory(fd: fd, identity: identity))
    }

    /// Re-opens `canonicalRoot` with `O_NOFOLLOW` and confirms both that `libraryRootURL` still
    /// canonicalizes to `canonicalRoot` and that its on-disk `(dev, ino)` directory identity matches
    /// `expectedIdentity`.
    private static func verifyRootIdentityUnchanged(
        canonicalRoot: URL,
        libraryRootURL: URL,
        expectedIdentity: FilesystemIdentity,
        reportedRootPath: String
    ) -> Result<Void, LibraryScanError> {
        let currentCanonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraryRootURL)
        guard currentCanonicalRoot.path == canonicalRoot.path else {
            return .failure(.folderUnavailable(reportedRootPath))
        }

        switch openPinnedRootDirectory(at: canonicalRoot, reportedRootPath: reportedRootPath) {
        case .failure(let error):
            return .failure(error)
        case .success(let reopened):
            defer { _ = Darwin.close(reopened.fd) }
            guard reopened.identity == expectedIdentity else {
                return .failure(.folderUnavailable(reportedRootPath))
            }
            return .success(())
        }
    }

    private struct OpenedRegularFile {
        let fd: Int32
        let info: stat
    }

    private enum OpenRegularFileResult {
        case opened(OpenedRegularFile)
        case vanishedOrNonRegular
        case unreadable(String)
    }

    private func scanDocument(
        _ item: DocumentItem,
        from file: OpenedRegularFile,
        reusing cache: RevisionCache?
    ) throws -> DocumentSnapshot {
        if let saved = cache?.unchangedLiveDocument(for: item.id, matching: file.info) {
            return saved
        }
        var before = DocumentFileStat(file.info, writeGeneration: readWriteGeneration(file.fd))
        if let cached = cache?.launchRevision(for: item.id, matching: before) {
            return Self.snapshot(item, revision: cached, stat: before, stable: true)
        }

        func hash() throws -> String {
            try beforeHashForTesting?(item.relativePath)
            return try DocumentRevisionHasher.sha256Hex(fileDescriptor: file.fd, chunkSize: chunkSize)
        }

        var revision = try hash()
        var after = DocumentFileStat.read(file.fd, generation: readWriteGeneration)
        if let changed = after, changed != before {
            // Retry one racing write. Never reuse a digest from an unstable read.
            guard Darwin.lseek(file.fd, 0, SEEK_SET) == 0 else { throw LibraryScanError.unreadable(item.relativePath) }
            before = changed
            revision = try hash()
            after = DocumentFileStat.read(file.fd, generation: readWriteGeneration)
        }
        return Self.snapshot(item, revision: revision, stat: after ?? before, stable: after == before)
    }

    private static func snapshot(
        _ item: DocumentItem, revision: String, stat: DocumentFileStat, stable: Bool
    ) -> DocumentSnapshot {
        let updated = DocumentItem(
            id: item.id,
            title: item.title,
            fileName: item.fileName,
            relativePath: item.relativePath,
            directoryPath: item.directoryPath,
            format: item.format,
            fileSize: stat.fileSize,
            modifiedAt: stat.version.modifiedAt
        )
        var document = DocumentSnapshot(item: updated, revision: revision, filesystemIdentity: stat.identity)
        if stable { document.fileVersion = stat.version }
        return document
    }

    /// Walks `relativePath` component-by-component from `rootFD` using `openat` + `O_NOFOLLOW`
    /// so neither intermediate directories nor the leaf file can follow a symlink or block on a FIFO.
    private func openRegularFile(
        relativePath: String,
        underRootFD rootFD: Int32,
        fullPathForError: String
    ) -> OpenRegularFileResult {
        let components = relativePath.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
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

        return .opened(OpenedRegularFile(fd: fileFD, info: st))
    }
}
