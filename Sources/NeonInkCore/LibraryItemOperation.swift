import Darwin
import Foundation

public enum ItemOperationError: LocalizedError, Sendable {
    public enum InvalidReason: Equatable, Sendable {
        case emptyName
        case containsSlash
        case leadingDot
        case forbiddenCharacters
        case nameTooLong
        case insideSelf(String)
        case extensionChanged(String)
        case other
    }

    public struct UnsafeDetail: Equatable, Sendable {
        public enum Reason: Equatable, Sendable {
            case symbolicLink
            case hardLink
            case package
            case hiddenItem
            case excludedPath
            case unsupportedFile
            case unsupportedName
        }

        public let sourcePath: String
        public let offendingPath: String
        public let isSourceFolder: Bool
        public let reason: Reason

        public init(sourcePath: String, offendingPath: String, isSourceFolder: Bool, reason: Reason) {
            self.sourcePath = sourcePath
            self.offendingPath = offendingPath
            self.isSourceFolder = isSourceFolder
            self.reason = reason
        }
    }

    public struct PartialCopyDetail: Equatable, Sendable {
        public let destinationFolder: String
        public let stagingRelativePath: String
        public let stagingMayRemain: Bool
        public let underlyingDescription: String
        private let stagingURL: URL?
        private let stagingIdentity: LibraryRootIdentity?

        package init(
            destinationFolder: String,
            stagingRelativePath: String,
            stagingMayRemain: Bool,
            underlyingDescription: String,
            stagingURL: URL? = nil,
            stagingIdentity: LibraryRootIdentity? = nil
        ) {
            self.destinationFolder = destinationFolder
            self.stagingRelativePath = stagingRelativePath
            self.stagingMayRemain = stagingMayRemain
            self.underlyingDescription = underlyingDescription
            self.stagingURL = stagingURL
            self.stagingIdentity = stagingIdentity
        }

        /// Check again when the reader chooses Show in Finder. The path may have
        /// disappeared or been reused while the warning was on screen.
        package var verifiedStagingURL: URL? {
            guard stagingMayRemain, let stagingURL, let stagingIdentity else { return nil }
            let fd = open(stagingURL.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            return PinnedRootIdentityGuard.matchesBoundRootIdentity(stagingIdentity, pinnedRootFD: fd) ? stagingURL : nil
        }
    }

    case notDownloaded(String)
    case itemUnavailable(String)
    case restrictedCopy
    case noReceipt
    case invalid(InvalidReason)
    case changed
    case occupied
    case unavailable
    case unsafeItem(UnsafeDetail)
    case partial(PartialCopyDetail)

    public var errorDescription: String? {
        switch self {
        case .notDownloaded(let name): "Download “\(name)” in Finder, then try again."
        case .itemUnavailable(let name): "We can’t open “\(name)”. Check it in Finder and try again."
        case .restrictedCopy: "A locked item or read-only folder prevents copying. Check permissions in Finder."
        case .noReceipt: "Undo isn’t available here. Open the Trash in Finder to put it back."
        case .invalid(let reason):
            switch reason {
            case .emptyName: "Enter a name."
            case .containsSlash: "Leave out the slash."
            case .leadingDot: "Names can’t start with a period."
            case .forbiddenCharacters: "Remove colons, backslashes, or control characters from the name."
            case .nameTooLong: "Use a shorter name."
            case .insideSelf(let folder): "Choose a folder outside “\(folder)”."
            case .extensionChanged(let ext): "Keep the .\(ext) file extension."
            case .other: "Try a different name or folder."
            }
        case .changed: "The library or item changed. Refresh and try again."
        case .occupied: "That name is already taken. Choose another name."
        case .unavailable: "Check folder permissions and try again."
        case .unsafeItem(let detail):
            if detail.isSourceFolder {
                "Neon Ink can’t organize everything in “\(detail.sourcePath.itemName)”. Check its contents in Finder."
            } else {
                "Neon Ink can’t organize “\(detail.sourcePath.itemName)”. Check it in Finder."
            }
        case .partial(let detail):
            if detail.stagingMayRemain {
                "Copy stopped. A hidden folder in “\(detail.destinationFolder)” may contain part of the copy. Check it in Finder before trying again."
            } else {
                "Copy stopped. No partial copy was left in “\(detail.destinationFolder)”."
            }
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

        init(_ info: stat) {
            inode = info.st_ino
            mode = info.st_mode
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
        }
    }

    private let liveRoot: FilesystemIdentity
    private let entries: [String: Entry]
    let sourceParentIdentity: LibraryRootIdentity?
    let parentIdentity: LibraryRootIdentity?
    public var isFolder: Bool { entries[source]?.folder == true }

    public func matchesSnapshot(_ snapshot: LibrarySnapshot) -> Bool {
        guard snapshot.libraryID == library.id, snapshot.scannedRootIdentity == liveRoot else { return false }
        for (id, document) in snapshot.documents where id.relativePath == source || Self.isDescendant(id.relativePath, of: source, caseSensitive: true) {
            guard let entry = entries[id.relativePath], entry.inode == document.filesystemIdentity?.fileNumber else { return false }
        }
        return isFolder || snapshot.documents[DocumentID(libraryID: library.id, relativePath: source)] != nil
    }

    private static func validate(_ path: String) throws {
        if path.unicodeScalars.contains("\\") || path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            throw ItemOperationError.invalid(.forbiddenCharacters)
        }
        let components = path.itemComponents
        for component in components {
            if component.isEmpty {
                throw ItemOperationError.invalid(path.isEmpty ? .emptyName : .containsSlash)
            }
            if component == "." || component == ".." {
                throw ItemOperationError.invalid(.leadingDot)
            }
            if component.utf8.count > 255 {
                throw ItemOperationError.invalid(.nameTooLong)
            }
        }
    }

    private static func root(_ library: LibraryRecord) throws -> PinnedFileAccess.PinnedRoot {
        guard let identity = library.rootIdentity else { throw ItemOperationError.changed }
        return try PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: identity)
    }

    private static func directory(_ path: String, root: PinnedFileAccess.PinnedRoot) throws -> Int32 {
        let fd = LocalFileAccess.openat(root.fd, path.isEmpty ? "." : path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw ItemOperationError.changed }
        let expected = root.realPath + (path.isEmpty ? "" : "/" + path)
        guard DocumentPathUtilities.realPathForFD(fd) == expected else {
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
        try self.init(library: library, source: source, action: action, destination: destination, requireDocument: false)
    }

    init(library: LibraryRecord, source: String, action: Action, destination: String?, requireDocument: Bool) throws {
        try Self.validate(source)
        let root = try Self.root(library)
        defer { root.close() }
        guard let live = PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: root.fd) else { throw ItemOperationError.changed }
        liveRoot = live.filesystemIdentity
        self.library = library
        self.source = source
        self.action = action
        self.destination = destination
        guard (action == .trash) == (destination == nil) else { throw ItemOperationError.invalid(.other) }
        if let destination {
            try Self.validate(destination)
            // Finder stores slashes as colons in existing names, including parent folders.
            if destination.itemName.unicodeScalars.contains(":") {
                throw ItemOperationError.invalid(.forbiddenCharacters)
            }
            guard !Self.isDescendant(destination, of: source, caseSensitive: root.isCaseSensitiveVolume) else {
                throw ItemOperationError.invalid(.insideSelf(source.itemName))
            }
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
                do { try Self.validate(path) } catch {
                    throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: path, isSourceFolder: true, reason: .unsupportedName))
                }
            }
            var info = stat()
            guard fstatat(parent, path.itemName, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  UInt64(bitPattern: Int64(info.st_dev)) == live.systemNumber else { throw ItemOperationError.changed }
            let entry = Entry(info)
            if requireDocument, entry.folder { throw ItemOperationError.invalid(.other) }
            let isSourceFolder = path == source ? entry.folder : (found[source]?.folder ?? false)
            guard entry.folder || (entry.mode & S_IFMT == S_IFREG && info.st_nlink == 1) else {
                let reason: ItemOperationError.UnsafeDetail.Reason = if entry.mode & S_IFMT == S_IFLNK {
                    .symbolicLink
                } else if entry.mode & S_IFMT == S_IFREG, info.st_nlink > 1 {
                    .hardLink
                } else {
                    .unsupportedFile
                }
                throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: path, isSourceFolder: isSourceFolder, reason: reason))
            }
            // COPYFILE_STAT preserves restrictive flags and modes. A locked
            // staged item or unwritable directory cannot be renamed into place.
            if action == .copy {
                let restricted = UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND)
                guard info.st_flags & restricted == 0, !entry.folder || entry.mode & S_IWUSR != 0 else {
                    throw ItemOperationError.restrictedCopy
                }
            }
            let mappedDestination = destination.map { $0 + path.itemSuffix(after: source) }
            let targets = [path] + (mappedDestination.map { [$0] } ?? [])
            let finderMetadata = path != source && !entry.folder && path.itemName == ".DS_Store"
            if !finderMetadata && (action != .trash || path == source) {
                if info.st_flags & UInt32(UF_HIDDEN) != 0 {
                    throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: path, isSourceFolder: isSourceFolder, reason: .hiddenItem))
                }
                if entry.folder, DocumentPathUtilities.isPackageDirectory(atRealPath: root.realPath + "/" + path) {
                    throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: path, isSourceFolder: isSourceFolder, reason: .package))
                }
                for target in targets {
                    if target.itemComponents.contains(where: { $0.unicodeScalars.first == "." }) {
                        if path == source, target == mappedDestination, !path.itemComponents.contains(where: { $0.unicodeScalars.first == "." }) {
                            throw ItemOperationError.invalid(.leadingDot)
                        }
                        throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: target, isSourceFolder: isSourceFolder, reason: .hiddenItem))
                    }
                    if DocumentPathUtilities.hasPackageAncestorComponent(target.itemComponents, includeLeaf: entry.folder) {
                        throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: target, isSourceFolder: isSourceFolder, reason: .package))
                    }
                    if PinnedFileAccess.isPathExcluded(relativePath: target, exclusions: library.exclusions,
                                                       isCaseSensitiveVolume: root.isCaseSensitiveVolume, isDirectory: entry.folder) {
                        throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: target, isSourceFolder: isSourceFolder, reason: .excludedPath))
                    }
                }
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
                guard let name else {
                    throw ItemOperationError.unsafeItem(.init(sourcePath: source, offendingPath: path, isSourceFolder: true, reason: .unsupportedName))
                }
                if name != ".", name != ".." { try visit(path + "/" + name, parent: fd) }
            }
        }
        let parent = try Self.directory(source.parentPath, root: root)
        defer { close(parent) }
        sourceParentIdentity = PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: parent)
        try ICloudDrive.withoutMaterializing {
            try visit(source, parent: parent)
        }
        if found[source]?.folder == false {
            let ext = (source as NSString).pathExtension
            guard DocumentFormat.from(fileExtension: ext) != nil else { throw ItemOperationError.invalid(.other) }
            if let destination, (destination as NSString).pathExtension.lowercased() != ext.lowercased() {
                throw ItemOperationError.invalid(.extensionChanged(ext))
            }
        }
        entries = found
    }

    public func execute(stateURL: URL) throws -> TrashReceipt? {
        try commit(stateURL: stateURL, trashDirectory: nil)
    }

    func commit(
        stateURL: URL,
        trashDirectory: URL?,
        beforeMove: () throws -> Void = {},
        didMove: () -> Void = {},
        beforeCopyStep: (String) throws -> Void = { _ in },
        afterCopyFile: (String) throws -> Void = { _ in }
    ) throws -> TrashReceipt? {
        let lock = try LibraryMutationLock.acquire(root: liveRoot, stateURL: stateURL, exclusive: true, timeout: 1)
        defer { close(lock) }
        let root = try Self.root(library)
        defer { root.close() }
        if action == .move { try beforeMove() }
        let current = try Self(library: library, source: source, action: action, destination: destination, requireDocument: !isFolder)
        guard entries == current.entries, sourceParentIdentity == current.sourceParentIdentity,
              parentIdentity == current.parentIdentity else { throw ItemOperationError.changed }
        let from = try Self.directory(source.parentPath, root: root)
        defer { close(from) }
        guard PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: from) == sourceParentIdentity else { throw ItemOperationError.changed }
        if let destination {
            let to = try Self.directory(destination.parentPath, root: root)
            defer { close(to) }
            guard PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: to) == parentIdentity else { throw ItemOperationError.changed }
            if action == .copy {
                try copyTree(root: root, to: to, destination: destination, beforeCopyStep: beforeCopyStep, afterCopyFile: afterCopyFile)
            } else {
                var live = stat()
                guard fstatat(from, source.itemName, &live, AT_SYMLINK_NOFOLLOW) == 0, Entry(live) == entries[source],
                      isFolder || live.st_nlink == 1 else {
                    throw ItemOperationError.changed
                }
                try Self.rename(from, source.itemName, to, destination.itemName)
                didMove()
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
                  DocumentPathUtilities.realPathForFD(check) == root.realPath + "/" + source else { throw ItemOperationError.changed }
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

    private func copyTree(
        root: PinnedFileAccess.PinnedRoot,
        to: Int32,
        destination: String,
        beforeCopyStep: (String) throws -> Void,
        afterCopyFile: (String) throws -> Void
    ) throws {
        let staging = ".neonink-copy-" + UUID().uuidString
        guard mkdirat(to, staging, 0o700) == 0 else { throw ItemOperationError.unavailable }
        let fd = openat(to, staging, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else {
            unlinkat(to, staging, AT_REMOVEDIR)
            throw ItemOperationError.unavailable
        }
        defer { close(fd) }
        do {
            for path in paths {
                try beforeCopyStep(path)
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
                try afterCopyFile(path)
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
            try Self.rename(fd, "item", to, destination.itemName)
            unlinkat(to, staging, AT_REMOVEDIR)
        } catch {
            let removed = unlinkat(to, staging, AT_REMOVEDIR) == 0
            let parent = destination.parentPath
            let stagingRelative = parent.isEmpty ? staging : parent + "/" + staging
            let destinationFolder = parent.isEmpty ? library.displayName : parent
            throw ItemOperationError.partial(.init(
                destinationFolder: destinationFolder,
                stagingRelativePath: stagingRelative,
                stagingMayRemain: !removed,
                underlyingDescription: error.localizedDescription,
                stagingURL: URL(fileURLWithPath: root.realPath).appendingPathComponent(stagingRelative),
                stagingIdentity: removed ? nil : PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: fd)
            ))
        }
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
        var errorDescription: String? { "Resolve unsaved changes at \(path) or choose another destination." }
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
