import Darwin
import Foundation

extension LibrarySnapshot {
    /// Patching known paths verifies individual revisions but inherits the old list of names.
    /// Both the planner and the full sync must account for the cost of rediscovering that list.
    func canSupplySearchInventory(after lastSync: Date?) -> Bool {
        !hasInheritedInventory && (lastSync.map { scanStartedAt >= $0 } ?? true)
    }
}

/// Small, in-memory evidence from the last committed inventory. Never retain the inventory itself
/// just to plan the next edit, or count all SQLite rows on the path for a single replacement.
struct SearchLibraryCoverage: Sendable {
    let root: FilesystemIdentity
    let rootPath: String
    let collectionReplacementID: UUID?
    let exclusions: [String]
    /// A discovered file can be absent from SQLite, for example if it isn't UTF-8.
    let discoveredCount: Int
    let indexedCount: Int
    var generation: LibrarySnapshot.Generation?
    let synchronizedAt = Date()

    init(library: LibraryRecord, root: FilesystemIdentity, discoveredCount: Int, indexedCount: Int,
         generation: LibrarySnapshot.Generation? = nil) {
        self.root = root
        self.rootPath = library.rootPath
        self.collectionReplacementID = library.pendingCollectionIndex
        self.exclusions = library.exclusions
        self.discoveredCount = discoveredCount
        self.indexedCount = indexedCount
        self.generation = generation
    }

    static func verifiedRoot(of library: LibraryRecord, expecting expected: FilesystemIdentity? = nil) throws -> FilesystemIdentity {
        guard let current = LibraryRootIdentity.capture(at: library.rootURL),
              library.rootIdentity?.matches(current) != false,
              expected == nil || current.filesystemIdentity == expected else {
            throw LibraryScanError.folderUnavailable(library.rootPath)
        }
        return current.filesystemIdentity
    }

    func canApply(_ delta: SearchIndexDelta, snapshot: LibrarySnapshot?, queued: Bool, limit: Int) -> Bool {
        if delta.changesMembership {
            guard !queued, let snapshot, snapshot.scanGeneration != nil, snapshot.scanStartedAt >= synchronizedAt else {
                return false
            }
        }
        if let snapshot {
            guard snapshot.documents.count == discoveredCount + delta.countChange,
                  !snapshot.isICloudDrive, snapshot.pendingPaths.isEmpty, snapshot.unlistedFolders.isEmpty else { return false }
        }
        if delta.paths.isEmpty { return snapshot != nil && delta.generation != nil }
        let reuse = !queued && snapshot?.canSupplySearchInventory(after: synchronizedAt) == true
        return Self.prefersBatch(changes: delta.paths.count, documents: discoveredCount, reuseInventory: reuse, limit: limit)
    }

    /// Discovering names on disk costs more than reusing a complete scan, even
    /// when the index can skip hashing unchanged files in both cases.
    static func prefersBatch(changes: Int, documents: Int, reuseInventory: Bool, limit: Int = .max) -> Bool {
        guard changes > 0, changes <= documents else { return false }
        if limit != .max { return changes <= limit }
        // In Release trials a full pass over a fresh inventory won by 25% changed.
        // When discovery was required, targeted updates still won at 50%.
        return changes <= documents / (reuseInventory ? 10 : 2)
    }
}

package extension SearchIndex {
    /// Enqueue can return before a worker drains the request. Only committed
    /// full syncs and rebuilds establish coverage for a new replacement.
    func hasIndexedReplacement(_ library: LibraryRecord) -> Bool {
        guard let token = library.pendingCollectionIndex, let coverage = synchronizedLibraries[library.id],
              coverage.collectionReplacementID == token, coverage.rootPath == library.rootPath,
              LibraryFileSystem.sameExclusions(coverage.exclusions, library.exclusions) else { return false }
        return (try? SearchLibraryCoverage.verifiedRoot(of: library, expecting: coverage.root)) != nil
    }
}

/// The paths covered by one transaction. A chain of scanner replacements must start
/// at the committed inventory and each subsequent patch must continue the chain.
struct SearchIndexDelta: Sendable {
    private(set) var paths: Set<String>
    let additions: Set<String>
    let removals: Set<String>
    private let predecessor: LibrarySnapshot.Generation?
    private(set) var generation: LibrarySnapshot.Generation?

    var changesMembership: Bool { !additions.isEmpty || !removals.isEmpty }
    var countChange: Int { additions.count - removals.count }

    init?(_ changes: LibraryReconciliation, snapshot: LibrarySnapshot?) {
        guard changes.availabilityChanged.isEmpty else { return nil }
        let added = Set(changes.added).union(changes.renamed.values)
        let removed = Set(changes.removed).union(changes.renamed.keys)
        var dirty = changes.generations?.replacements ?? Set(changes.modified).union(changes.modificationDateChanged)
        // Swaps, chains and reuse of a vacated name need the complete inventory.
        guard added.isDisjoint(with: removed), dirty.isDisjoint(with: removed) else { return nil }
        if let snapshot {
            guard !snapshot.hasInheritedInventory || changes.isReplacement else { return nil }
            if let generations = changes.generations, snapshot.scanGeneration !== generations.current { return nil }
        }
        predecessor = changes.generations?.previous
        generation = changes.generations.map { snapshot?.inventoryGeneration ?? $0.current }
        dirty.formUnion(added)
        dirty.formUnion(removed)
        guard dirty.allSatisfy({ $0.libraryID == changes.libraryID }) else { return nil }
        paths = Set(dirty.map(\.relativePath))
        additions = Set(added.map(\.relativePath))
        removals = Set(removed.map(\.relativePath))
    }

    func follows(_ generation: LibrarySnapshot.Generation?) -> Bool {
        // Only an unbound edit can verify a row in isolation. A scanner diff
        // says nothing about unchanged names in an independent disk rebuild.
        guard let predecessor else { return !changesMembership }
        return generation === predecessor
    }

    mutating func append(_ next: Self?) -> Bool {
        guard let next, !changesMembership, !next.changesMembership, next.follows(generation) else { return false }
        paths.formUnion(next.paths)
        generation = next.generation
        return true
    }
}

/// Recheck each ordinary local file and any explicitly removed names under the
/// same pinned root before committing. Uncertain membership requires discovery.
struct SearchReplacementBatch: Sendable {
    struct NeedsDiscovery: Error {}
    struct FileChanged: Error {}

    private struct Evidence: Equatable, Sendable {
        let file: DocumentFileStat
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) throws {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_flags & UInt32(SF_DATALESS | UF_HIDDEN) == 0 else { throw NeedsDiscovery() }
            file = DocumentFileStat(info, writeGeneration: nil)
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }

        init(root: Int32, path: String) throws {
            self = try ICloudDrive.withoutMaterializing {
                var info = stat()
                guard fstatat(root, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0 else {
                    if errno == EACCES || errno == EPERM || errno == EIO { throw LibraryScanError.unreadable(path) }
                    throw NeedsDiscovery()
                }
                return try Evidence(info)
            }
        }
    }

    let delta: SearchIndexDelta
    let items: [DocumentItem]
    let documentCount: Int
    private let root: PinnedFileAccess.PinnedRoot
    private let library: LibraryRecord
    private let evidence: [String: Evidence]
    private let folders: [String: CloudFileIdentity]

    private static func visibleFolder(_ path: String, root: Int32, library: LibraryRecord) throws -> CloudFileIdentity {
        try ICloudDrive.withoutMaterializing {
            let url = library.rootURL.appendingPathComponent(path, isDirectory: true)
            guard let identity = CloudFileIdentity(rootFD: root, path: path, directory: true),
                  let values = try? url.resourceValues(forKeys: [.isHiddenKey, .isPackageKey]),
                  values.isHidden == false, values.isPackage == false,
                  ICloudDrive.current.metadata(at: url) == ICloudMetadata(isUbiquitous: false, availability: .local)
            else { throw NeedsDiscovery() }
            return identity
        }
    }

    /// Only ENOENT under verified parents proves a deletion. In particular a
    /// permission error or a newly created replacement must leave the row alone.
    private static func verifyMissing(_ path: String, root: Int32) throws {
        try ICloudDrive.withoutMaterializing {
            var info = stat()
            guard fstatat(root, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) != 0 else { throw NeedsDiscovery() }
            if errno == EACCES || errno == EPERM || errno == EIO { throw LibraryScanError.unreadable(path) }
            guard errno == ENOENT else { throw NeedsDiscovery() }
        }
    }

    init(delta: SearchIndexDelta, library: LibraryRecord, root: PinnedFileAccess.PinnedRoot,
         coverage: SearchLibraryCoverage, snapshot: LibrarySnapshot?) throws {
        var volume = statfs()
        guard fstatfs(root.fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              ICloudDrive.current.metadata(at: library.rootURL) == ICloudMetadata(isUbiquitous: false, availability: .local)
        else { throw NeedsDiscovery() }
        var evidence: [String: Evidence] = [:]
        var folders: [String: CloudFileIdentity] = [:]
        var items: [DocumentItem] = []
        for path in delta.paths.sorted() {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            let id = DocumentID(libraryID: library.id, relativePath: path)
            guard let (components, format) = try? PinnedFileAccess.validateDocumentPath(path, exclusions: library.exclusions) else {
                throw NeedsDiscovery()
            }
            var ancestor = ""
            for component in components.dropLast() {
                ancestor = ancestor.isEmpty ? component : ancestor + "/" + component
                if folders[ancestor] != nil { continue }
                let folder = try Self.visibleFolder(ancestor, root: root.fd, library: library)
                if let snapshot, snapshot.folderIdentities[ancestor] != folder { throw NeedsDiscovery() }
                folders[ancestor] = folder
            }
            if delta.removals.contains(path) {
                guard snapshot?.documents[id] == nil else { throw NeedsDiscovery() }
                try Self.verifyMissing(path, root: root.fd)
                continue
            }
            let current = try Evidence(root: root.fd, path: path)
            guard current.file.identity.systemNumber == coverage.root.systemNumber else { throw NeedsDiscovery() }
            if let snapshot {
                guard let scanned = snapshot.documents[id], scanned.id == id, scanned.item.relativePath.utf8.elementsEqual(path.utf8),
                      !scanned.isUbiquitous, !scanned.item.isCloudOnly else { throw NeedsDiscovery() }
                // A different inode is an ordinary save only when it didn't come
                // from another indexed name. A move also invalidates its source.
                if current.file.identity != scanned.filesystemIdentity {
                    guard let counts = snapshot.identityCounts, counts[current.file.identity] == nil else { throw NeedsDiscovery() }
                }
            }
            evidence[path] = current
            let stem = (id.fileName as NSString).deletingPathExtension
            items.append(DocumentItem(
                id: id, title: stem.isEmpty ? id.fileName : stem, fileName: id.fileName,
                relativePath: path, directoryPath: id.directoryPath, format: format,
                fileSize: current.file.fileSize, modifiedAt: current.file.version.modifiedAt
            ))
        }
        self.delta = delta
        self.items = items
        self.evidence = evidence
        self.folders = folders
        self.documentCount = coverage.indexedCount + delta.countChange
        self.root = root
        self.library = library
    }

    func withFile<T>(at path: String, read: (FileHandle) throws -> T) throws -> T {
        do {
            let file = try PinnedFileAccess.openDocument(pinnedRoot: root, library: library, path: path, hooks: .init())
            defer { Darwin.close(file.fd) }
            func verify() throws {
                var info = stat()
                guard Darwin.fstat(file.fd, &info) == 0, (try? Evidence(info)) == evidence[path] else { throw FileChanged() }
                guard try PinnedFileAccess.verifyOpenedFileWithinRoot(
                    fd: file.fd, requestedPath: path, pinnedRoot: root, exclusions: library.exclusions, hooks: .init()
                ) == path else { throw NeedsDiscovery() }
            }
            try verify()
            let url = library.rootURL.appendingPathComponent(path, isDirectory: false)
            guard ICloudDrive.current.metadata(at: url) == ICloudMetadata(isUbiquitous: false, availability: .local),
                  (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) == false else { throw NeedsDiscovery() }
            let result = try LocalFileAccess.withContents(of: file.fd, or: NeedsDiscovery()) {
                try read(FileHandle(fileDescriptor: file.fd, closeOnDealloc: false))
            }
            try verify()
            return result
        } catch DocumentReadError.unreadableDocument {
            throw LibraryScanError.unreadable(path)
        } catch DocumentReadError.libraryUnavailable {
            throw LibraryScanError.folderUnavailable(library.rootPath)
        } catch is DocumentReadError {
            throw NeedsDiscovery()
        }
    }

    func verifyRetry(of previous: Self, snapshot: LibrarySnapshot?) throws {
        guard folders == previous.folders else { throw NeedsDiscovery() }
        if snapshot == nil {
            // Without a scanner identity table a new inode might be a sibling move.
            for (path, current) in evidence where current.file.identity != previous.evidence[path]?.file.identity {
                throw NeedsDiscovery()
            }
        }
    }

    /// A later worker can overlap an atomic save of a file prepared by an earlier worker.
    func verifyBeforeCommit() throws {
        for (path, expected) in folders {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            guard try Self.visibleFolder(path, root: root.fd, library: library) == expected else { throw NeedsDiscovery() }
        }
        for path in delta.removals {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            try Self.verifyMissing(path, root: root.fd)
        }
        for (path, expected) in evidence {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            guard try Evidence(root: root.fd, path: path) == expected else { throw FileChanged() }
        }
    }
}
