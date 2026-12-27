import Darwin
import Foundation

/// Small, in-memory evidence from the last committed inventory. Never retain the inventory itself
/// just to plan the next edit, or count all SQLite rows on the path for a single replacement.
struct SearchLibraryCoverage: Sendable {
    let root: FilesystemIdentity
    let rootPath: String
    let exclusions: [String]
    let documentCount: Int
    var synchronizedAt = Date()

    init(library: LibraryRecord, root: FilesystemIdentity, documentCount: Int) {
        self.root = root
        self.rootPath = library.rootPath
        self.exclusions = library.exclusions
        self.documentCount = documentCount
    }

    static func verifiedRoot(of library: LibraryRecord, expecting expected: FilesystemIdentity? = nil) throws -> FilesystemIdentity {
        guard let current = LibraryRootIdentity.capture(at: library.rootURL),
              library.rootIdentity?.matches(current) != false,
              expected == nil || current.filesystemIdentity == expected else {
            throw LibraryScanError.folderUnavailable(library.rootPath)
        }
        return current.filesystemIdentity
    }

    /// A fresh full pass can skip hashing unchanged notes. Without a usable snapshot,
    /// discovery must read them all. In either case, account for the fraction changed.
    static func prefersBatch(changes: Int, documents: Int, hasSnapshot: Bool, limit: Int = .max) -> Bool {
        guard changes > 0, changes <= documents else { return false }
        if limit != .max { return changes <= limit }
        return changes <= documents / (hasSnapshot ? 10 : 4)
    }
}

/// No membership changes are allowed in a replacement transaction. If a candidate stopped
/// being an ordinary, visible local file, roll back and let discovery determine membership.
struct SearchReplacementBatch: Sendable {
    struct NeedsDiscovery: Error {}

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

    init(paths: Set<String>, library: LibraryRecord, root: PinnedFileAccess.PinnedRoot,
         coverage: SearchLibraryCoverage, snapshot: LibrarySnapshot?) throws {
        var volume = statfs()
        guard fstatfs(root.fd, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              ICloudDrive.current.metadata(at: library.rootURL) == ICloudMetadata(isUbiquitous: false, availability: .local)
        else { throw NeedsDiscovery() }
        var evidence: [String: Evidence] = [:]
        var folders: [String: CloudFileIdentity] = [:]
        var items: [DocumentItem] = []
        for path in paths.sorted() {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            let id = DocumentID(libraryID: library.id, relativePath: path)
            if let snapshot {
                guard let scanned = snapshot.documents[id], scanned.id == id, scanned.item.relativePath == path,
                      !scanned.isUbiquitous, !scanned.item.isCloudOnly else { throw NeedsDiscovery() }
            }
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
            let current = try Evidence(root: root.fd, path: path)
            guard current.file.identity.systemNumber == coverage.root.systemNumber else { throw NeedsDiscovery() }
            evidence[path] = current
            let stem = (id.fileName as NSString).deletingPathExtension
            items.append(DocumentItem(
                id: id, title: stem.isEmpty ? id.fileName : stem, fileName: id.fileName,
                relativePath: path, directoryPath: id.directoryPath, format: format,
                fileSize: current.file.fileSize, modifiedAt: current.file.version.modifiedAt
            ))
        }
        self.items = items
        self.evidence = evidence
        self.folders = folders
        self.documentCount = coverage.documentCount
        self.root = root
        self.library = library
    }

    func withFile<T>(at path: String, read: (FileHandle) throws -> T) throws -> T {
        do {
            let file = try PinnedFileAccess.openDocument(pinnedRoot: root, library: library, path: path, hooks: .init())
            defer { Darwin.close(file.fd) }
            func verify() throws {
                var info = stat()
                guard Darwin.fstat(file.fd, &info) == 0, try Evidence(info) == evidence[path],
                      try PinnedFileAccess.verifyOpenedFileWithinRoot(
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

    /// A later worker can overlap an atomic save of a file prepared by an earlier worker.
    func verifyBeforeCommit() throws {
        for (path, expected) in folders {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            guard try Self.visibleFolder(path, root: root.fd, library: library) == expected else { throw NeedsDiscovery() }
        }
        for (path, expected) in evidence {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            guard try Evidence(root: root.fd, path: path) == expected else { throw NeedsDiscovery() }
        }
    }
}
