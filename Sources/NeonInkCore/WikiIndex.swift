import Darwin
import Foundation

/// Immutable inventory for navigation, backlinks and move previews.
public struct WikiIndex: Sendable {
    package fileprivate(set) var isComplete = true

    fileprivate static var incomplete: Self {
        var result = Self(paths: [String]())
        result.isComplete = false
        return result
    }

    private var names: [String: [String]] = [:]

    public init(paths: some Sequence<String>, aliases: [String: [String]] = [:]) {
        for path in paths {
            let name = (path as NSString).lastPathComponent
            names[name.lowercased(), default: []].append(path)
            if DocumentFormat.from(fileExtension: (name as NSString).pathExtension) == .markdown {
                names[(name as NSString).deletingPathExtension.lowercased(), default: []].append(path)
                for alias in aliases[path] ?? [] { names[alias.lowercased(), default: []].append(path) }
            }
        }
    }

    public func targets(_ link: WikiLink, from source: String, indexedAliases: [String: [String]] = [:]) -> [String] {
        let path = link.path
        if path.isEmpty { return [source] }
        guard !path.unicodeScalars.contains(":"), !path.unicodeScalars.contains("\\"), !path.utf8.starts(with: "//".utf8), !path.contains("\0") else { return [] }
        // A leading combining mark can join the slash into one Swift Character.
        let relative = path.utf8.starts(with: "./".utf8) || path.utf8.starts(with: "../".utf8)
        let exact = relative || path.unicodeScalars.first == "/"
        var components = relative ? source.unicodeScalars.split(separator: "/").dropLast().map { String($0) } : []
        for segment in path.unicodeScalars.split(separator: "/") {
            let part = String(segment)
            if part == "." { continue }
            if part == ".." {
                guard relative, components.popLast() != nil else { return [] }
            } else { components.append(part) }
        }
        guard let name = components.last else { return [] }
        let query = components.joined(separator: "/").lowercased()
        // An attachment embed names a file, never a Markdown stem or alias.
        let attachment = link.isAttachmentEmbed
        var matches = names[name.lowercased(), default: []].filter { candidate in
            if attachment, DocumentFormat.from(fileExtension: (candidate as NSString).pathExtension) != nil { return false }
            if !exact, components.count == 1 { return true }
            let full = candidate.lowercased()
            let stem = (full as NSString).deletingPathExtension
            return full == query || stem == query || (!exact && (full.hasSuffix("/" + query) || stem.hasSuffix("/" + query)))
        }
        if components.count > 1 {
            let rooted = matches.filter { path in
                let full = path.lowercased()
                return full == query || (full as NSString).deletingPathExtension == query
            }
            if !rooted.isEmpty { matches = rooted }
        }
        if !attachment, !exact, components.count == 1 {
            for (path, aliases) in indexedAliases where aliases.contains(where: { $0.lowercased() == query }) {
                let leaf = (path as NSString).lastPathComponent.lowercased()
                if names[leaf]?.contains(path) == true { matches.append(path) }
            }
        }
        return Set(matches).sorted()
    }
}

public struct WikiLibrary: Sendable, Equatable {
    public let library: LibraryRecord
    public let source: DocumentID

    public init(library: LibraryRecord, source: DocumentID) {
        self.library = library
        self.source = source
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.source == rhs.source && lhs.library.id == rhs.library.id &&
            lhs.library.rootPath == rhs.library.rootPath && lhs.library.rootIdentity == rhs.library.rootIdentity &&
            lhs.library.exclusions == rhs.library.exclusions
    }

    /// Only needed for attachments. Ordinary notes use the existing scan.
    /// For one-off navigation retain only matching filenames. Image previews
    /// share the complete attachment inventory across embeds.
    public func attachmentIndex(matching link: WikiLink? = nil) -> WikiIndex {
        fileIndex(matching: link, notes: false)
    }

    /// A retry can precede the monitor event for a newly restored note. Reuse
    /// the pinned traversal and retain only names that can match this link.
    public func retryNoteIndex(matching link: WikiLink) -> WikiIndex {
        fileIndex(matching: link, notes: true)
    }

    private func fileIndex(matching link: WikiLink?, notes: Bool) -> WikiIndex {
        (try? ICloudDrive.withoutMaterializing { scan(matching: link, notes: notes) }) ?? .incomplete
    }

    private func scan(matching link: WikiLink?, notes: Bool) -> WikiIndex {
        let name = link.map { ($0.path as NSString).lastPathComponent.lowercased() }
        guard let root = try? PinnedFileAccess.openPinnedRoot(for: library) else { return .incomplete }
        defer { root.close() }
        let url = URL(fileURLWithPath: root.realPath, isDirectory: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey]
        var complete = true
        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: root.fd),
              let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [.skipsPackageDescendants], errorHandler: { _, _ in
                  complete = false
                  return true
              }) else { return .incomplete }
        let depth = url.pathComponents.count
        var paths: [String] = []
        let exclusions = LibraryFileSystem.normalizedExclusions(library.exclusions)
        for case let file as URL in files {
            if Task.isCancelled { return .incomplete }
            guard let info = try? file.resourceValues(forKeys: keys) else {
                complete = false
                files.skipDescendants()
                continue
            }
            let placeholder = info.isRegularFile == true ? ICloudDrive.logicalName(forPlaceholder: file.lastPathComponent) : nil
            if placeholder == nil, info.isHidden == true || file.lastPathComponent.hasPrefix(".") {
                if info.isDirectory == true { files.skipDescendants() }
                continue
            }
            let leaf = placeholder ?? file.lastPathComponent
            if let name, info.isRegularFile == true, leaf.lowercased() != name,
               !notes || (leaf as NSString).deletingPathExtension.lowercased() != name { continue }
            let path = (file.pathComponents.dropFirst(depth).dropLast() + [leaf]).joined(separator: "/")
            guard info.isSymbolicLink != true,
                  !PinnedFileAccess.isPathExcluded(relativePath: path, normalizedExclusions: exclusions, isCaseSensitiveVolume: root.isCaseSensitiveVolume, isDirectory: info.isDirectory == true) else {
                if info.isDirectory == true { files.skipDescendants() }
                continue
            }
            guard info.isRegularFile == true, (DocumentFormat.from(fileExtension: (leaf as NSString).pathExtension) != nil) == notes else { continue }
            if placeholder != nil, !ICloudDrive.current.metadata(at: file).isUbiquitous { continue }
            paths.append(path)
        }
        var index = WikiIndex(paths: paths)
        index.isComplete = complete
        return index
    }

    /// Validate the actual descriptor before displaying data or offering Finder actions.
    public func file(_ path: String, readLimit: Int? = nil) -> (url: URL, data: Data?)? {
        guard let asset = openLocalAsset(path) else { return nil }
        guard let readLimit else { return (asset.url, nil) }
        guard asset.length > 0, asset.length <= readLimit,
              let bytes = try? asset.read(0..<asset.length) else { return nil }
        return (asset.url, bytes)
    }

    /// Share the pinned attachment reader with HTML without granting WebKit
    /// filesystem access or requiring a whole media file to be read at once.
    package func openLocalAsset(_ path: String) -> LocalAsset? {
        guard let path = canonicalPath(path), availability(path) == .local else { return nil }
        return try? ICloudDrive.withoutMaterializing { localFile(path) }
    }

    private var scopedLibrary: LibraryRecord {
        var scope = library
        if scope.rootIdentity == nil { scope.rootIdentity = LibraryRootIdentity.captureInitialIdentity(for: library) }
        return scope
    }

    package func canonicalPath(_ path: String) -> String? {
        guard source.libraryID == library.id else { return nil }
        return ICloudDrive.current.canonicalRelativePath(in: scopedLibrary, relativePath: path)
    }

    package func availability(_ path: String) -> ICloudAvailability {
        guard source.libraryID == library.id else { return .inaccessible }
        let metadata = ICloudDrive.current.metadata(in: scopedLibrary, relativePath: path)
        if !metadata.isUbiquitous, [.cloudOnly, .downloading].contains(metadata.availability) { return .unavailable }
        return metadata.availability
    }

    /// Only distinguish a directory from a denied file after scoped lookup failed.
    package func isDirectory(_ path: String) -> Bool {
        (try? ICloudDrive.withoutMaterializing {
            guard source.libraryID == library.id, !path.utf8.contains(0),
                  let root = try? PinnedFileAccess.openPinnedRoot(for: library) else { return false }
            defer { root.close() }
            guard !PinnedFileAccess.isPathExcluded(relativePath: path, exclusions: library.exclusions,
                                                   isCaseSensitiveVolume: root.isCaseSensitiveVolume, isDirectory: true) else { return false }
            var info = stat()
            return PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: root.fd)
                && fstatat(root.fd, path, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0
                && info.st_mode & S_IFMT == S_IFDIR
        }) == true
    }

    private func localFile(_ path: String) -> LocalAsset? {
        guard source.libraryID == library.id, !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"),
              !SearchExclusions.isExcluded(relativePath: path, in: library),
              let root = try? PinnedFileAccess.openPinnedRoot(for: library) else { return nil }
        defer { root.close() }
        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: root.fd) else { return nil }
        guard !PinnedFileAccess.isPathExcluded(relativePath: path, exclusions: library.exclusions, isCaseSensitiveVolume: root.isCaseSensitiveVolume) else { return nil }
        var metadata = stat()
        guard fstatat(root.fd, path, &metadata, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0,
              metadata.st_flags & UInt32(SF_DATALESS) == 0, metadata.st_mode & S_IFMT == S_IFREG else { return nil }
        let fd = Darwin.openat(root.fd, path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(SF_DATALESS) == 0,
              info.st_ino == metadata.st_ino, info.st_dev == metadata.st_dev, info.st_size >= 0,
              let real = DocumentPathUtilities.realPathForFD(fd), real == root.realPath + "/" + path,
              !DocumentPathUtilities.hasPackageAncestorOnDisk(realRelativePath: path, pinnedRootRealPath: root.realPath, includeLeaf: false) else { return nil }
        return LocalAsset(url: URL(fileURLWithPath: real), length: Int(info.st_size), handle: handle)
    }
}

package struct LocalAsset: Sendable {
    let url: URL
    package let length: Int
    fileprivate let handle: FileHandle

    package func read(_ range: Range<Int>) throws -> Data {
        guard range.lowerBound >= 0, range.upperBound <= length else { throw CocoaError(.fileReadUnknown) }
        if range.isEmpty { return Data() }
        return try ICloudDrive.withoutMaterializing {
            var bytes = Data(count: range.count)
            try bytes.withUnsafeMutableBytes { buffer in
                guard let base = buffer.baseAddress else { throw CocoaError(.fileReadUnknown) }
                var done = 0
                while done < buffer.count {
                    try Task.checkCancellation()
                    let n = pread(handle.fileDescriptor, base.advanced(by: done), buffer.count - done, off_t(range.lowerBound + done))
                    if n < 0, errno == EINTR { continue }
                    guard n > 0 else { throw CocoaError(.fileReadUnknown) }
                    done += n
                }
            }
            return bytes
        }
    }
}

package extension LocalAsset {
    struct PhotoStamp: Equatable, Sendable {
        package let identity: FilesystemIdentity
        package let version: String
    }

    /// Read from the same descriptor as the thumbnail, even if a pathname
    /// is replaced between discovery and preview.
    var photoStamp: PhotoStamp? {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_nlink == 1, info.st_size == length else { return nil }
        let version = "\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
        return PhotoStamp(identity: FilesystemIdentity(systemNumber: UInt64(bitPattern: Int64(info.st_dev)),
                                                       fileNumber: UInt64(info.st_ino)), version: version)
    }
}
