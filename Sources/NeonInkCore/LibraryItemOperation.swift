import Darwin
import Foundation

public enum ItemOperationError: LocalizedError {
    case notDownloaded(String), itemUnavailable(String), restrictedCopy, noReceipt, invalid, changed, occupied, unavailable, unsafe, partial(String)
    public var errorDescription: String? {
        switch self {
        case .notDownloaded(let name): "Download “\(name)” in Finder, then try again."
        case .itemUnavailable(let name): "Can’t access “\(name)”. Check its location and permissions in Finder."
        case .restrictedCopy: "A locked item or read-only folder prevents copying. Check permissions in Finder."
        case .noReceipt: "The item is in Trash. Use Finder to restore it."
        case .invalid: "Choose a visible name in this library. Keep the file extension and choose a folder outside the source."
        case .changed: "The library or item changed. Refresh and try again."
        case .occupied: "That name is already in use. Choose another name."
        case .unavailable: "Couldn’t move the item. Check folder permissions and Trash availability."
        case .unsafe: "This item contains a link, package, excluded path or unsupported file. Use Finder to inspect it."
        case .partial(let path): "Copy stopped. An incomplete copy may remain at \(path)."
        }
    }
}

public struct LibraryItemPlan: Sendable {
    public enum Action: Sendable { case move, copy, trash }
    public let action: Action
    public let source: String
    public let destination: String?
    public let library: LibraryRecord
    public var paths: [String] { entries.keys.sorted() }
    public var mapping: [String: String] {
        guard let destination else { return [:] }
        return Dictionary(uniqueKeysWithValues: paths.map { ($0, destination + $0.itemSuffix(after: source)) })
    }

    private struct Entry: Equatable, Sendable {
        let inode: UInt64
        let mode: mode_t
        let size: off_t
        let seconds: Int
        let nanos: Int
        var folder: Bool { mode & S_IFMT == S_IFDIR }
    }

    private let liveRoot: FilesystemIdentity
    private let entries: [String: Entry]
    private let parentIdentity: LibraryRootIdentity?
    public var isFolder: Bool { entries[source]?.folder == true }

    public func matchesSnapshot(_ snapshot: LibrarySnapshot) -> Bool {
        guard snapshot.libraryID == library.id, snapshot.scannedRootIdentity == liveRoot else { return false }
        for (id, document) in snapshot.documents where id.relativePath == source || Self.isDescendant(id.relativePath, of: source, caseSensitive: true) {
            guard let entry = entries[id.relativePath], entry.inode == document.filesystemIdentity?.fileNumber else { return false }
        }
        return isFolder || snapshot.documents[DocumentID(libraryID: library.id, relativePath: source)] != nil
    }

    private static func validate(_ path: String) throws {
        guard !path.unicodeScalars.contains(":"), !path.unicodeScalars.contains("\\"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              path.itemComponents.allSatisfy({
                  !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255
              }) else { throw ItemOperationError.invalid }
    }

    private static func root(_ library: LibraryRecord) throws -> PinnedFileAccess.PinnedRoot {
        guard let identity = library.rootIdentity else { throw ItemOperationError.changed }
        return try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: identity)
    }

    private static func directory(_ path: String, root: PinnedFileAccess.PinnedRoot) throws -> Int32 {
        let fd = LocalFileAccess.openat(root.fd, path.isEmpty ? "." : path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw ItemOperationError.changed }
        let expected = root.realPath + (path.isEmpty ? "" : "/" + path)
        guard PinnedFileAccess.realPathForFD(fd) == expected else {
            close(fd)
            throw ItemOperationError.changed
        }
        return fd
    }

    package static func isDescendant(_ destination: String, of source: String, caseSensitive: Bool) -> Bool {
        let parent = source.itemComponents
        let child = destination.itemComponents
        return child.count > parent.count && child.starts(with: parent) { lhs, rhs in
            caseSensitive ? lhs == rhs : lhs.lowercased() == rhs.lowercased()
        }
    }

    public init(library: LibraryRecord, source: String, action: Action, destination: String? = nil) throws {
        try Self.validate(source)
        let root = try Self.root(library)
        defer { root.close() }
        guard let live = PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: root.fd) else { throw ItemOperationError.changed }
        liveRoot = live.filesystemIdentity
        self.library = library
        self.source = source
        self.action = action
        self.destination = destination
        guard (action == .trash) == (destination == nil) else { throw ItemOperationError.invalid }
        if let destination {
            try Self.validate(destination)
            guard !Self.isDescendant(destination, of: source, caseSensitive: root.isCaseSensitiveVolume) else { throw ItemOperationError.invalid }
            let parent = try Self.directory(destination.parentPath, root: root)
            defer { close(parent) }
            parentIdentity = PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: parent)
            var info = stat()
            if fstatat(parent, destination.itemName, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                var original = stat()
                guard action == .move, destination != source, destination.parentPath == source.parentPath,
                      destination.lowercased() == source.lowercased(),
                      fstatat(parent, source.itemName, &original, AT_SYMLINK_NOFOLLOW) == 0,
                      original.st_ino == info.st_ino else { throw ItemOperationError.occupied }
            } else if errno != ENOENT {
                throw ItemOperationError.unavailable
            } else if LocalFileAccess.hasPlaceholder(in: parent, named: destination.itemName) {
                throw ItemOperationError.occupied
            }
        } else { parentIdentity = nil }

        var found = [String: Entry]()
        func visit(_ path: String, parent: Int32) throws {
            // Descendants come directly from readdir, including Finder's Icon CR.
            // Preserve legal on-disk names in Trash without interpreting them as input.
            if path != source, action != .trash {
                do { try Self.validate(path) } catch { throw ItemOperationError.unsafe }
            }
            var info = stat()
            guard fstatat(parent, path.itemName, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  UInt64(bitPattern: Int64(info.st_dev)) == live.systemNumber else { throw ItemOperationError.changed }
            let entry = Entry(inode: info.st_ino, mode: info.st_mode, size: info.st_size,
                              seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec)
            guard entry.folder || (entry.mode & S_IFMT == S_IFREG && info.st_nlink == 1) else { throw ItemOperationError.unsafe }
            // COPYFILE_STAT preserves restrictive flags and modes. A locked
            // staged item or unwritable directory cannot be renamed into place.
            if action == .copy {
                let restricted = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
                guard info.st_flags & restricted == 0, !entry.folder || entry.mode & S_IWUSR != 0 else {
                    throw ItemOperationError.restrictedCopy
                }
            }
            let targets = [path] + (destination.map { [$0 + path.itemSuffix(after: source)] } ?? [])
            let finderMetadata = path != source && !entry.folder && path.itemName == ".DS_Store"
            if !finderMetadata && (action != .trash || path == source) {
                guard info.st_flags & UInt32(UF_HIDDEN) == 0,
                      !entry.folder || !PinnedFileAccess.isPackageDirectory(atRealPath: root.realPath + "/" + path), targets.allSatisfy({ target in
                          !target.itemComponents.contains(where: { $0.unicodeScalars.first == "." }) &&
                              !PinnedFileAccess.hasPackageAncestorComponent(target.itemComponents, includeLeaf: entry.folder) &&
                              !PinnedFileAccess.isPathExcluded(relativePath: target, exclusions: library.exclusions,
                                                               isCaseSensitiveVolume: root.isCaseSensitiveVolume, isDirectory: entry.folder)
                      }) else { throw ItemOperationError.unsafe }
            }
            // Validate the complete source before creating a staging folder. A copy of a
            // folder must not fetch all its offloaded children or leave a partial tree.
            if action == .copy || entry.folder && info.st_flags & UInt32(SF_DATALESS) != 0 {
                let url = URL(fileURLWithPath: root.realPath + "/" + path, isDirectory: entry.folder)
                let status = ICloudDrive.current.metadata(at: url)
                if status.needsDownload { throw ItemOperationError.notDownloaded(path.itemName) }
                guard status.isLocal else { throw ItemOperationError.itemUnavailable(path.itemName) }
            }
            found[path] = entry
            guard entry.folder else { return }
            let fd = try Self.directory(path, root: root)
            guard let stream = fdopendir(fd) else { close(fd); throw ItemOperationError.unavailable }
            defer { closedir(stream) }
            while true {
                errno = 0
                guard let next = readdir(stream) else {
                    guard errno == 0 else { throw ItemOperationError.unavailable }
                    break
                }
                let name = withUnsafeBytes(of: next.pointee.d_name) { String(bytes: $0.prefix(Int(next.pointee.d_namlen)), encoding: .utf8) }
                guard let name else { throw ItemOperationError.unsafe }
                if name != ".", name != ".." { try visit(path + "/" + name, parent: fd) }
            }
        }
        let parent = try Self.directory(source.parentPath, root: root)
        defer { close(parent) }
        try ICloudDrive.withoutMaterializing {
            try visit(source, parent: parent)
        }
        if found[source]?.folder == false {
            let ext = (source as NSString).pathExtension
            guard DocumentFormat.from(fileExtension: ext) != nil,
                  destination == nil || (destination! as NSString).pathExtension.lowercased() == ext.lowercased() else { throw ItemOperationError.invalid }
        }
        entries = found
    }

    public func execute(stateURL: URL) throws -> TrashReceipt? {
        try commit(stateURL: stateURL, trashDirectory: nil)
    }

    func commit(stateURL: URL, trashDirectory: URL?, beforeMove: () throws -> Void = {}) throws -> TrashReceipt? {
        let lock = try LibraryMutationLock.acquire(root: liveRoot, stateURL: stateURL, exclusive: true, timeout: 1)
        defer { close(lock) }
        let root = try Self.root(library)
        defer { root.close() }
        let from = try Self.directory(source.parentPath, root: root)
        defer { close(from) }
        if action == .move { try beforeMove() }
        let current = try Self(library: library, source: source, action: action, destination: destination)
        guard entries == current.entries, parentIdentity == current.parentIdentity else { throw ItemOperationError.changed }
        if let destination {
            let to = try Self.directory(destination.parentPath, root: root)
            defer { close(to) }
            guard PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: to) == parentIdentity else { throw ItemOperationError.changed }
            if action == .copy {
                try copyTree(root: root, to: to, name: destination.itemName)
            } else {
                try Self.rename(from, source.itemName, to, destination.itemName)
            }
            return nil
        }
        let original = library.rootURL.appendingPathComponent(source)
        let trashed: URL
        if let trashDirectory {
            // Tests supply an isolated stand-in instead of touching the user's Trash.
            let fd = open(trashDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw ItemOperationError.unavailable }
            defer { close(fd) }
            var name = source.itemName
            do { try Self.rename(from, source.itemName, fd, name) }
            catch ItemOperationError.occupied {
                name = String(UUID().uuidString.prefix(8)) + "-" + source.itemName
                try Self.rename(from, source.itemName, fd, name)
            }
            trashed = trashDirectory.appendingPathComponent(name)
        } else {
            // Trash is a system service. Opening ~/.Trash itself requires privacy
            // privileges that are unnecessary for trashing a single item.
            let check = LocalFileAccess.openat(root.fd, source, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard check >= 0 else { throw ItemOperationError.changed }
            defer { close(check) }
            var info = stat()
            guard fstat(check, &info) == 0, info.st_ino == entries[source]?.inode,
                  PinnedFileAccess.realPathForFD(check) == root.realPath + "/" + source else { throw ItemOperationError.changed }
            var result: NSURL?
            try FileManager.default.trashItem(at: original, resultingItemURL: &result)
            guard let url = result as URL? else { throw ItemOperationError.noReceipt }
            trashed = url
        }
        return TrashReceipt(plan: self, url: trashed, parent: PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: from))
    }

    private static func rename(_ from: Int32, _ old: String, _ to: Int32, _ new: String) throws {
        guard !LocalFileAccess.hasPlaceholder(in: to, named: new) else { throw ItemOperationError.occupied }
        guard renameatx_np(from, old, to, new, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? ItemOperationError.occupied : ItemOperationError.unavailable
        }
    }

    private func copyTree(root: PinnedFileAccess.PinnedRoot, to: Int32, name: String) throws {
        let staging = ".neonink-copy-" + UUID().uuidString
        guard mkdirat(to, staging, 0o700) == 0 else { throw ItemOperationError.unavailable }
        let fd = openat(to, staging, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw ItemOperationError.unavailable }
        defer { close(fd); unlinkat(to, staging, AT_REMOVEDIR) }
        do {
            for path in paths {
                let target = "item" + path.itemSuffix(after: source)
                if entries[path]?.folder == true {
                    let parent = openat(fd, target.parentPath.isEmpty ? "." : target.parentPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                    guard parent >= 0 else { throw ItemOperationError.unavailable }
                    defer { close(parent) }
                    guard mkdirat(parent, target.itemName, 0o700) == 0 else { throw ItemOperationError.unavailable }
                    continue
                }
                let input = LocalFileAccess.openat(root.fd, path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
                guard input >= 0 else { throw ItemOperationError.changed }
                defer { close(input) }
                var info = stat()
                guard fstat(input, &info) == 0, info.st_ino == entries[path]?.inode, info.st_mode & S_IFMT == S_IFREG else { throw ItemOperationError.changed }
                try LocalFileAccess.withContents(of: input, or: ItemOperationError.itemUnavailable(path.itemName)) {
                    let output = openat(fd, target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
                    guard output >= 0 else { throw ItemOperationError.unavailable }
                    defer { close(output) }
                    guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_DATA | COPYFILE_XATTR | COPYFILE_STAT)) == 0 else {
                        throw ItemOperationError.unavailable
                    }
                }
            }
            // Apply folder permissions and Finder metadata only after writing children.
            for path in paths.reversed() where entries[path]?.folder == true {
                let input = try Self.directory(path, root: root)
                defer { close(input) }
                let output = openat(fd, "item" + path.itemSuffix(after: source), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard output >= 0 else { throw ItemOperationError.unavailable }
                defer { close(output) }
                guard fcopyfile(input, output, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_STAT)) == 0 else { throw ItemOperationError.unavailable }
            }
            let current = try Self(library: library, source: source, action: action, destination: destination)
            guard entries == current.entries, parentIdentity == current.parentIdentity else { throw ItemOperationError.changed }
            try Self.rename(fd, "item", to, name)
        } catch { throw ItemOperationError.partial((destination!.parentPath as NSString).appendingPathComponent(staging) + " (" + error.localizedDescription + ")") }
    }

    public struct TrashReceipt: Sendable {
        fileprivate let plan: LibraryItemPlan
        fileprivate let url: URL
        fileprivate let parent: LibraryRootIdentity?
        public var libraryID: UUID { plan.library.id }
        public func matches(_ library: LibraryRecord) -> Bool {
            library.id == libraryID && library.rootIdentity == plan.library.rootIdentity &&
                library.rootPath == plan.library.rootPath && library.exclusions == plan.library.exclusions
        }

        public var source: String { plan.source }
        public func restore(stateURL: URL) throws {
            let root = try LibraryItemPlan.root(plan.library)
            defer { root.close() }
            let lock = try LibraryMutationLock.acquire(root: plan.liveRoot, stateURL: stateURL, exclusive: true, timeout: 1)
            defer { close(lock) }
            let to = try LibraryItemPlan.directory(source.parentPath, root: root)
            defer { close(to) }
            guard let parent, PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: to) == parent else { throw ItemOperationError.changed }
            for (path, entry) in plan.entries {
                let item = url.path + path.itemSuffix(after: source)
                let fd = open(item, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { throw ItemOperationError.changed }
                defer { close(fd) }
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_ino == entry.inode, info.st_mode == entry.mode,
                      info.st_size == entry.size, info.st_mtimespec.tv_sec == entry.seconds,
                      info.st_mtimespec.tv_nsec == entry.nanos else { throw ItemOperationError.changed }
            }
            try LibraryItemPlan.rename(AT_FDCWD, url.path, to, source.itemName)
        }
    }
}

private extension String {
    /// A combining mark can join the slash in a Swift Character. Split on
    /// the actual separator and keep empty components for validation.
    var itemComponents: [String] {
        unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    /// Inventory paths are built by appending names to the exact source.
    func itemSuffix(after source: String) -> String {
        String(unicodeScalars.dropFirst(source.unicodeScalars.count))
    }

    var parentPath: String { (self as NSString).deletingLastPathComponent }
    var itemName: String { (self as NSString).lastPathComponent }
}

extension EditorDraftStore {
    /// Fail closed for damaged or unreadable draft slots. Avoid decoding unrelated drafts.
    public func checkDrafts(for plan: LibraryItemPlan, snapshot: LibrarySnapshot) throws {
        try ensureDraftRecovery()
        let mapping = plan.mapping
        for path in plan.paths where DocumentFormat.from(fileExtension: (path as NSString).pathExtension) != nil {
            let id = DocumentID(libraryID: plan.library.id, relativePath: path)
            switch inspectDraftMetadata(for: id) {
            case .missing: break
            case .valid where plan.action != .trash && snapshot.documents[id] != nil: break
            default: throw DraftConflict(path: path)
            }
            if let destination = mapping[path] {
                let target = DocumentID(libraryID: plan.library.id, relativePath: destination)
                guard case .missing = inspectDraftMetadata(for: target) else { throw DraftConflict(path: destination) }
            }
        }
    }

    private struct DraftConflict: LocalizedError {
        let path: String
        var errorDescription: String? { "Resolve the draft at \(path) or choose another destination." }
    }
}

public extension LibrarySnapshot {
    /// Ignore timestamps and cached hashing details, but surface atomic replacements
    /// even when the editor wrote identical bytes to a new inode.
    func hasSameItemInventory(as other: LibrarySnapshot) -> Bool {
        guard scannedRootIdentity == other.scannedRootIdentity, folders == other.folders,
              isICloudDrive == other.isICloudDrive, cloudDocuments == other.cloudDocuments,
              unavailableDocuments == other.unavailableDocuments, unlistedFolders == other.unlistedFolders,
              documents.count == other.documents.count else { return false }
        return documents.allSatisfy { id, document in
            guard let previous = other.documents[id] else { return false }
            return document.revision == previous.revision && document.filesystemIdentity == previous.filesystemIdentity
        }
    }
}

package extension LibraryItemPlan {
    var copiedFiles: (notes: Int, pages: Int, other: Int) {
        var counts = (notes: 0, pages: 0, other: 0)
        for (path, entry) in entries where !entry.folder && path.itemName != ".DS_Store" {
            switch DocumentFormat.from(fileExtension: (path as NSString).pathExtension) {
            case .markdown: counts.notes += 1
            case .html: counts.pages += 1
            case nil: counts.other += 1
            }
        }
        return counts
    }

    static func excludedFolder(_ path: String, in library: LibraryRecord, caseSensitive: Bool) -> Bool {
        PinnedFileAccess.isPathExcluded(relativePath: path, exclusions: library.exclusions,
                                        isCaseSensitiveVolume: caseSensitive, isDirectory: true)
    }
}
