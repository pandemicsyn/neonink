import Darwin
import Foundation
import os

/// Asynchronous, off-main-thread library scanner that reuses `LibraryFileSystem.scanLibrary`,
/// `LibraryRecord.exclusions`, and bounded-memory streaming SHA-256 hashing.
public struct LibrarySnapshotScanner: Sendable {
    public let chunkSize: Int
    let beforeOpenRootForTesting: (@Sendable () -> Void)?
    let afterDiscoveryForTesting: (@Sendable () -> Void)?
    let beforeOpenFileForTesting: (@Sendable (String) -> Void)?
    let filterDiscoveredItemsForTesting: (@Sendable ([DocumentItem]) -> [DocumentItem])?
    let beforeHashForTesting: (@Sendable (String) throws -> Void)?
    private let isLocalVolume: @Sendable (statfs) -> Bool
    private let fileIDStatus: @Sendable (fsid_t, UInt64) -> Int32
    private let discoveryDevice: @Sendable (FilesystemIdentity) -> UInt64
    private let descriptorBudget: DescriptorBudget
    let readWriteGeneration: @Sendable (Int32) -> UInt32?

    private static func lookupFileID(_ volume: fsid_t, _ inode: UInt64) -> Int32 {
        var volume = volume
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(MAXPATHLEN)) { path in
            fsgetpath(path.baseAddress, path.count, &volume, inode) == -1 ? errno : 0
        }
    }

    /// All libraries share the process's descriptors. Reserve before opening any
    /// leaves, leaving at least half the free slots for discovery, saves and other I/O.
    final class DescriptorBudget: Sendable {
        static let shared = DescriptorBudget {
            var limit = rlimit()
            guard getrlimit(RLIMIT_NOFILE, &limit) == 0,
                  let open = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count else { return 0 }
            return min(Int(clamping: limit.rlim_cur), Int(getdtablesize())) - open
        }

        private let available: @Sendable () -> Int
        private let reserved = OSAllocatedUnfairLock(initialState: 0)

        init(available: @escaping @Sendable () -> Int) {
            self.available = available
        }

        fileprivate func reserve(_ count: Int) -> Bool {
            // Count reservations even if some of their leaves are already open.
            // A scan may have reserved its full batch but opened no leaves yet.
            let capacity = available() / 2
            return reserved.withLock { used in
                guard count <= capacity - used else { return false }
                used += count
                return true
            }
        }

        fileprivate func release(_ count: Int) {
            reserved.withLock { $0 -= count }
        }
    }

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
        isLocalVolume: @escaping @Sendable (statfs) -> Bool = { $0.f_flags & UInt32(MNT_LOCAL) != 0 },
        fileIDStatus: @escaping @Sendable (fsid_t, UInt64) -> Int32 = LibrarySnapshotScanner.lookupFileID,
        discoveryDevice: @escaping @Sendable (FilesystemIdentity) -> UInt64 = { $0.systemNumber },
        descriptorBudget: DescriptorBudget = .shared,
        readWriteGeneration: @escaping @Sendable (Int32) -> UInt32? = PinnedFileAccess.dataWriteGenerationCount
    ) {
        self.chunkSize = max(1024, chunkSize)
        self.beforeOpenRootForTesting = beforeOpenRootForTesting
        self.afterDiscoveryForTesting = afterDiscoveryForTesting
        self.beforeOpenFileForTesting = beforeOpenFileForTesting
        self.filterDiscoveredItemsForTesting = filterDiscoveredItemsForTesting
        self.beforeHashForTesting = beforeHashForTesting
        self.isLocalVolume = isLocalVolume
        self.fileIDStatus = fileIDStatus
        self.discoveryDevice = discoveryDevice
        self.descriptorBudget = descriptorBudget
        self.readWriteGeneration = readWriteGeneration
    }

    enum RevisionCache: Sendable {
        case coldStart(LibraryBaseline)
        case replacement(LibrarySnapshot, paths: Set<String>)
        case live(LibrarySnapshot, dirtyPaths: Set<String>)

        static func replacement(_ previous: LibrarySnapshot, path: String) -> Self {
            .replacement(previous, paths: [path])
        }

        func revision(for id: DocumentID, matching file: DocumentFileStat) -> String? {
            // A restored mtime can hide an in-place edit even before its event arrives.
            guard file.version.hasWriteGeneration else { return nil }
            let metadata: DocumentRevisionMetadata?
            switch self {
            case .live(let previous, let dirtyPaths):
                guard !dirtyPaths.contains(id.relativePath) else { return nil }
                metadata = previous.documents[id]?.metadata
            case .coldStart(let baseline):
                guard baseline.libraryID == id.libraryID else { return nil }
                metadata = baseline.documents[id]
            case .replacement:
                return nil
            }
            guard let saved = metadata, saved.documentID == id,
                  saved.filesystemIdentity == file.identity, saved.fileSize == file.fileSize,
                  saved.modifiedAt == file.version.modifiedAt, saved.fileVersion == file.version,
                  DocumentRevisionHasher.isValidRevision(saved.revision) else { return nil }
            return saved.revision
        }
    }

    /// Only this scanner can issue evidence, and a snapshot never exposes the
    /// evidence itself for reuse on a different inventory.
    struct VerifiedScan: Sendable {
        // A silent echo confirms the same inventory. Give its result a unique
        // token without advancing past the last snapshot delivered to consumers.
        let generation = LibrarySnapshot.Generation()
        var inventoryGeneration: LibrarySnapshot.Generation
        let identityCounts: [FilesystemIdentity: Int]
        let predecessor: LibrarySnapshot.Generation?
        let publishedPredecessor: LibrarySnapshot.Generation?
        let replacementIDs: Set<DocumentID>

        fileprivate init(
            identityCounts: [FilesystemIdentity: Int], previous: LibrarySnapshot? = nil,
            replacementIDs: Set<DocumentID> = [], unchanged: Bool = false
        ) {
            self.identityCounts = identityCounts
            predecessor = previous?.scanGeneration
            publishedPredecessor = previous?.inventoryGeneration
            self.replacementIDs = replacementIDs
            if unchanged, let publishedPredecessor {
                inventoryGeneration = publishedPredecessor
            } else {
                inventoryGeneration = generation
            }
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
        for library: LibraryRecord, reusing cache: RevisionCache?, requiringRoot: LibraryRootIdentity? = nil
    ) async -> Result<LibrarySnapshot, LibraryScanError> {
        await scanAttempt(for: library, reusing: cache, requiringRoot: requiringRoot).result
    }

    /// A read can fail well past the first block of a file that opened successfully.
    /// Retain only the failed request, never its bytes or an open descriptor.
    struct FailedRead: Sendable {
        let file: DocumentFileStat
        let offset: off_t

        /// Cover one failed hash chunk even for a custom chunk size. Keep the
        /// buffer bounded and never reread the prefix or compute a digest here.
        func retry(on fd: Int32, chunkSize: Int) throws {
            var buffer = [UInt8](repeating: 0, count: min(chunkSize, DocumentRevisionHasher.defaultChunkSize))
            var done = 0
            while done < chunkSize {
                try Task.checkCancellation()
                let amount = min(buffer.count, chunkSize - done)
                let read = Darwin.pread(fd, &buffer, amount, offset + off_t(done))
                if read < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
                }
                if read == 0 { return }
                done += read
            }
        }
    }

    /// Only a confirmed, persistent failure can postpone discovery. A vanished
    /// file, a new placeholder or a changed root all need a fresh inventory.
    @concurrent
    func stillUnreadable(at path: String, in library: LibraryRecord, failedRead: FailedRead?) async -> Bool {
        (try? ICloudDrive.withoutMaterializing {
            let url = URL(fileURLWithPath: path, isDirectory: false)
            guard !Task.isCancelled, let identity = library.rootIdentity,
                  let relative = LibraryFileSystem.relativePath(from: library.rootURL, to: url), !relative.isEmpty,
                  let root = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: identity) else { return false }
            defer { root.close() }

            func blocked(_ code: Int32) -> Bool { code == EACCES || code == EPERM || code == EIO }

            // Discovery prunes an offloaded folder before it reaches the denied leaf.
            enum Target { case blocked, changed, local }
            let base = URL(fileURLWithPath: root.realPath, isDirectory: true)
            func target() -> Target {
                guard ICloudDrive.current.metadata(at: base).isLocal else { return .changed }
                var candidate = ""
                for component in LibraryFileSystem.pathComponents(relative) {
                    guard !Task.isCancelled else { return .changed }
                    candidate = candidate.isEmpty ? component : candidate + "/" + component
                    var info = stat()
                    guard fstatat(root.fd, candidate, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0 else {
                        return blocked(errno) ? .blocked : .changed
                    }
                    guard info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { return .changed }
                    let directory = info.st_mode & S_IFMT == S_IFDIR
                    guard directory || (candidate == relative && info.st_mode & S_IFMT == S_IFREG) else { return .changed }
                    if candidate == relative, let failedRead, DocumentFileStat(info, writeGeneration: nil) != failedRead.file {
                        return .changed
                    }
                    let status = ICloudDrive.current.metadata(at: base.appendingPathComponent(candidate, isDirectory: directory))
                    if !directory, status.availability == .inaccessible { return .blocked }
                    guard status.isLocal else { return .changed }
                }
                return .local
            }

            switch target() {
            case .blocked: return true
            case .changed: return false
            case .local: break
            }
            let fd = Darwin.openat(root.fd, relative, O_RDONLY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return blocked(errno) }
            defer { Darwin.close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0 else { return blocked(errno) }
            guard let failedRead, !Task.isCancelled, opened.st_mode & S_IFMT == S_IFREG,
                  opened.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0,
                  DocumentFileStat(opened, writeGeneration: nil) == failedRead.file else { return false }

            do {
                try LocalFileAccess.withContents(of: fd, or: POSIXError(.EIO)) {
                    try Task.checkCancellation()
                    try beforeHashForTesting?(relative)
                    try failedRead.retry(on: fd, chunkSize: chunkSize)
                }
                return false
            } catch {
                let failure = error as NSError
                guard !Task.isCancelled, failure.domain == NSPOSIXErrorDomain, blocked(Int32(clamping: failure.code)),
                      let live = LibraryRootIdentity.capture(at: library.rootURL), identity.matches(live) else { return false }
                // A provider can evict a file even between opening it and reading.
                return target() == .local
            }
        }) ?? false
    }

    typealias ScanAttempt = (result: Result<LibrarySnapshot, LibraryScanError>, failedRead: FailedRead?)

    func scanAttempt(
        for library: LibraryRecord, reusing cache: RevisionCache?, requiringRoot: LibraryRootIdentity?
    ) async -> ScanAttempt {
        guard !Task.isCancelled else { return (.failure(.cancelled), nil) }
        let drive = ICloudDrive.current
        let worker = Task.detached(priority: .utility) { () -> ScanAttempt in
            ICloudDrive.$current.withValue(drive) {
                var failedRead: FailedRead?
                let result = (try? ICloudDrive.withoutMaterializing {
                    performBlockingScan(library: library, cache: cache, requiringRoot: requiringRoot, failedRead: &failedRead)
                }) ?? .failure(.unreadable(library.rootPath))
                return (result, failedRead)
            }
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func performBlockingScan(
        library: LibraryRecord, cache: RevisionCache?, requiringRoot: LibraryRootIdentity?, failedRead: inout FailedRead?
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

        // A monitor must never discover or hash an unrelated replacement, even
        // if a root swap raced the path check before open. Standalone discovery
        // can still inspect a proposed folder for the app's reconnect guard.
        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(requiringRoot, pinnedRootFD: rootFD) else {
            return .failure(.folderUnavailable(library.rootPath))
        }

        let discoveryCache: RevisionCache?
        switch cache {
        case .replacement(let previous, let paths), .live(let previous, let paths):
            // A moved root can retain its inode while leaving the watched path.
            let sameScope = previous.libraryID == library.id && previous.rootPath == canonicalRoot.path &&
                previous.scannedRootIdentity == pinnedRoot.identity && LibraryFileSystem.sameExclusions(previous.scannedExclusions, library.exclusions) &&
                PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: rootFD)
            if sameScope, case .replacement = cache {
                do {
                    if let updated = try replacements(in: previous, paths: paths, library: library, root: pinnedRoot, canonicalRoot: canonicalRoot) {
                        return Task.isCancelled ? .failure(.cancelled) : .success(updated)
                    }
                } catch LibraryScanError.cancelled {
                    return .failure(.cancelled)
                } catch {
                    // Discovery distinguishes a racing eviction from a persistent read error.
                }
                guard !Task.isCancelled else { return .failure(.cancelled) }
            }
            discoveryCache = sameScope ? .live(previous, dirtyPaths: paths) : nil
        default:
            discoveryCache = cache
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
        var identityCounts: [FilesystemIdentity: Int] = [:]
        var allLocalAndStable = true
        // A nested mount can be remote even when the root itself is local.
        func onRootDevice(_ identity: FilesystemIdentity?) -> Bool {
            identity.map(discoveryDevice) == pinnedRoot.identity.systemNumber
        }
        var cloudDocuments: [DocumentID: DocumentItem] = [:]
        var unavailableDocuments: [DocumentID: DocumentItem] = [:]
        documents.reserveCapacity(discoveredItems.count)
        identityCounts.reserveCapacity(discoveredItems.count)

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
                if let identity = document.filesystemIdentity {
                    identityCounts[identity, default: 0] += 1
                }
                if metadata.isUbiquitous || document.fileVersion == nil || !onRootDevice(document.filesystemIdentity) {
                    allLocalAndStable = false
                }
            } catch LibraryScanError.cancelled {
                return .failure(.cancelled)
            } catch {
                if deferContent(availability()) { continue }
                let offset = Darwin.lseek(openedFile.fd, 0, SEEK_CUR)
                if offset >= 0 {
                    failedRead = FailedRead(file: DocumentFileStat(openedFile.info, writeGeneration: nil), offset: offset)
                }
                // Fail the scan on non-transient per-file permission/I/O errors so partial results
                // are never reconciled as deletions against either a live snapshot or cold-start baseline.
                return .failure(.unreadable(fileURL.path))
            }
        }

        var folderIdentities: [String: CloudFileIdentity] = [:]
        for path in folders {
            guard !Task.isCancelled else { return .failure(.cancelled) }
            let identity = CloudFileIdentity(rootFD: rootFD, path: path, directory: true)
            folderIdentities[path] = identity
            if !onRootDevice(identity?.filesystemIdentity) { allLocalAndStable = false }
        }
        var pendingPaths: [String: LibraryBaseline.PendingEntry] = [:]
        for id in cloudDocuments.keys {
            guard !Task.isCancelled else { return .failure(.cancelled) }
            pendingPaths[id.relativePath] = LibraryBaseline.PendingEntry(identity: CloudFileIdentity(rootFD: rootFD, path: id.relativePath))
        }
        for id in unavailableDocuments.keys {
            pendingPaths[id.relativePath] = LibraryBaseline.PendingEntry()
        }
        let rootStatus = ICloudDrive.current.metadata(at: canonicalRoot)
        guard !Task.isCancelled else { return .failure(.cancelled) }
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
        snapshot.folderIdentities = folderIdentities
        snapshot.pendingPaths = pendingPaths
        snapshot.isICloudDrive = rootStatus.isUbiquitous
        snapshot.folders = folders
        snapshot.scannedExclusions = library.exclusions
        if rootStatus.isLocal, !snapshot.isICloudDrive, allLocalAndStable, pendingPaths.isEmpty, unlisted.isEmpty {
            snapshot.finishScan(VerifiedScan(identityCounts: identityCounts))
        }
        return .success(snapshot)
    }

    private func replacements(
        in previous: LibrarySnapshot, paths: Set<String>, library: LibraryRecord,
        root: OpenedRootDirectory, canonicalRoot: URL
    ) throws -> LibrarySnapshot? {
        let local = ICloudMetadata(isUbiquitous: false, availability: .local)
        var volume = statfs()
        // Only a complete, local discovery supplies an identity table. A network
        // share can change without a local watcher event.
        guard let priorCounts = previous.identityCounts,
              !paths.isEmpty, paths.count <= previous.documents.count,
              fstatfs(root.fd, &volume) == 0, isLocalVolume(volume), ICloudDrive.current.metadata(at: canonicalRoot) == local,
              let rootPath = DocumentPathUtilities.realPathForFD(root.fd) else { return nil }

        func canReplace(_ prior: FilesystemIdentity, with identity: FilesystemIdentity) -> Bool {
            guard identity.systemNumber == root.identity.systemNumber, prior.systemNumber == identity.systemNumber else { return false }
            if identity == prior { return true }
            // A new occupant at A can hide a move from A to an unreported B.
            // Only ENOENT proves the prior inode is gone. Any surviving name
            // (including a hard link) or uncertain lookup requires discovery.
            return priorCounts[identity] == nil && fileIDStatus(volume.f_fsid, prior.fileNumber) == ENOENT
        }

        func isRegularFile(_ path: String, matching identity: FilesystemIdentity? = nil) -> Bool {
            var info = stat()
            guard fstatat(root.fd, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { return false }
            return identity == nil || DocumentFileStat(info, writeGeneration: nil).identity == identity
        }

        let exclusions = LibraryFileSystem.normalizedExclusions(library.exclusions)
        var verifiedFolders = Set<String>()
        func verifiedPath(_ path: String) -> Bool {
            // Recreate URLs on each pass so Finder visibility is read again after hashing.
            let url = canonicalRoot.appendingPathComponent(path, isDirectory: false)
            guard isRegularFile(path), ICloudDrive.current.metadata(at: url) == local,
                  (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) == false else { return false }
            var ancestor = ""
            for component in LibraryFileSystem.pathComponents(path).dropLast() {
                ancestor = ancestor.isEmpty ? component : ancestor + "/" + component
                guard verifiedFolders.insert(ancestor).inserted else { continue }
                let folder = canonicalRoot.appendingPathComponent(ancestor, isDirectory: true)
                guard let prior = previous.folderIdentities[ancestor],
                      CloudFileIdentity(rootFD: root.fd, path: ancestor, directory: true) == prior,
                      let values = try? folder.resourceValues(forKeys: [.isHiddenKey, .isPackageKey]),
                      values.isHidden == false, values.isPackage == false,
                      ICloudDrive.current.metadata(at: folder) == local else { return false }
            }
            return true
        }

        func hasExpectedName(_ fd: Int32, _ path: String) -> Bool {
            guard let filePath = DocumentPathUtilities.realPathForFD(fd) else { return false }
            return DocumentPathUtilities.relativePath(fromRootRealPath: rootPath, toFileRealPath: filePath) == path
        }

        // Keep every leaf pinned through the final check. No file is opened twice
        // on the verified route, even when a later hash takes a long time.
        guard descriptorBudget.reserve(paths.count) else { return nil }
        defer { descriptorBudget.release(paths.count) }
        var files: [DocumentID: OpenedRegularFile] = [:]
        defer { for file in files.values { Darwin.close(file.fd) } }
        var identities = Set<FilesystemIdentity>()
        for reported in paths {
            let candidate = DocumentID(libraryID: library.id, relativePath: reported)
            guard !Task.isCancelled, let old = previous.documents[candidate], old.item.relativePath == reported,
                  let prior = old.filesystemIdentity, priorCounts[prior] == 1 else { return nil }
            // Swift equates NFC and NFD. SQLite keys must keep discovery's exact bytes.
            let id = old.item.id
            let path = id.relativePath
            guard !LibraryFileSystem.isPathExcluded(relativePath: path, normalizedExclusions: exclusions),
                  verifiedPath(path) else { return nil }
            beforeOpenFileForTesting?(path)
            let fullPath = canonicalRoot.appendingPathComponent(path, isDirectory: false).path
            guard case .opened(let file) = openRegularFile(relativePath: path, underRootFD: root.fd, fullPathForError: fullPath) else { return nil }
            files[id] = file
            let identity = DocumentFileStat(file.info, writeGeneration: nil).identity
            // Check the original table even if another candidate vacates that inode.
            // Swaps, rename chains and any ambiguous identity require discovery.
            guard canReplace(prior, with: identity), identities.insert(identity).inserted, file.info.st_nlink == 1,
                  file.info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { return nil }
        }

        // Make at most one copy of each table for the entire batch. A watcher
        // echo with identical records can share both tables with its predecessor.
        var documents = previous.documents
        var identityCounts = priorCounts
        var unchanged = true
        for (id, file) in files {
            guard !Task.isCancelled, let old = previous.documents[id], let prior = old.filesystemIdentity,
                  hasExpectedName(file.fd, id.relativePath) else { return nil }
            let document = try scanDocument(old.item, from: file, reusing: nil)
            guard let identity = document.filesystemIdentity, document.fileVersion?.hasWriteGeneration == true else { return nil }
            if prior != identity {
                identityCounts[prior] = nil
                identityCounts[identity] = 1
            }
            if old != document {
                documents[id] = document
                unchanged = false
            }
        }

        let replacementIDs = Set(files.keys)
        verifiedFolders.removeAll(keepingCapacity: true)
        for id in replacementIDs {
            guard !Task.isCancelled, verifiedPath(id.relativePath) else { return nil }
        }
        guard ICloudDrive.current.metadata(at: canonicalRoot) == local else { return nil }

        // Provider and Finder queries can be slow. After they finish, confirm
        // the ancestors even if a whole subtree returned to its original path.
        for path in verifiedFolders {
            guard !Task.isCancelled, let prior = previous.folderIdentities[path],
                  CloudFileIdentity(rootFD: root.fd, path: path, directory: true) == prior else { return nil }
        }
        // Bind each hash to the final name, identity and write generation again.
        for (id, file) in files {
            guard !Task.isCancelled, let document = documents[id],
                  let prior = previous.documents[id]?.filesystemIdentity, let identity = document.filesystemIdentity,
                  canReplace(prior, with: identity), isRegularFile(id.relativePath, matching: identity),
                  hasExpectedName(file.fd, id.relativePath),
                  DocumentFileStat.read(file.fd, generation: readWriteGeneration)?.matches(document) == true else { return nil }
        }
        guard case .success = Self.verifyRootIdentityUnchanged(canonicalRoot: canonicalRoot, libraryRootURL: library.rootURL,
                                                               expectedIdentity: root.identity, reportedRootPath: library.rootPath)
        else { return nil }

        // The rest of the inventory still predates any moves since discovery.
        var snapshot = LibrarySnapshot(
            libraryID: library.id, rootPath: previous.rootPath, capturedAt: Date(),
            scanStartedAt: previous.scanStartedAt, documents: documents, scannedRootIdentity: root.identity
        )
        snapshot.folders = previous.folders
        snapshot.folderIdentities = previous.folderIdentities
        snapshot.scannedExclusions = previous.scannedExclusions
        snapshot.finishScan(VerifiedScan(identityCounts: identityCounts, previous: previous,
                                         replacementIDs: replacementIDs, unchanged: unchanged))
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
        var before = DocumentFileStat(file.info, writeGeneration: readWriteGeneration(file.fd))
        // A write through a hard link invalidates every name for the same file.
        if file.info.st_nlink == 1, let cached = cache?.revision(for: item.id, matching: before) {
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
