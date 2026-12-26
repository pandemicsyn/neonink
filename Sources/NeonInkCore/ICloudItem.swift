import Darwin
import Foundation

/// Metadata-only identity of a single library file. Never open a content descriptor.
struct ICloudItem: Equatable {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }
    }

    private let caseSensitive: Bool
    let relativePath: String
    let logicalURL: URL
    let physicalURL: URL
    let parent: Identity
    let file: Identity
    var placeholder: Bool { physicalURL != logicalURL }

    func installed(from previous: Self) -> Bool {
        previous.placeholder && !placeholder && parent == previous.parent
            && Self.matches(relativePath, previous.relativePath, sensitive: caseSensitive || previous.caseSensitive)
    }

    init(library: LibraryRecord, path: String) throws {
        let components = LibraryFileSystem.pathComponents(path)
        guard let identity = library.rootIdentity, let name = components.last,
              !path.utf8.contains(0), !components.contains(where: { $0.isEmpty || $0.unicodeScalars.first == "." }),
              !DocumentPathUtilities.hasPackageAncestorComponent(components, includeLeaf: false)
        else { throw ICloudDownloadError.inaccessible }
        guard let root = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: identity)
        else { throw ICloudDownloadError.unavailable }
        defer { root.close() }
        caseSensitive = root.isCaseSensitiveVolume
        guard !PinnedFileAccess.isPathExcluded(relativePath: path, exclusions: library.exclusions,
                                               isCaseSensitiveVolume: root.isCaseSensitiveVolume)
        else { throw ICloudDownloadError.inaccessible }

        var directory = root.fd
        defer { if directory != root.fd { close(directory) } }
        var base = root.realPath == "/" ? "" : root.realPath
        var resolved = [String]()
        var info = stat()
        for component in components.dropLast() {
            let fd = openat(directory, component, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.lookupError(errno) }
            if directory != root.fd { close(directory) }
            directory = fd
            guard fstat(directory, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) == 0,
                  let real = DocumentPathUtilities.realPathForFD(directory),
                  let actual = LibraryFileSystem.pathSuffix(real, afterFolderPrefix: base + "/").map(String.init),
                  Self.matches(actual, component, sensitive: root.isCaseSensitiveVolume),
                  !DocumentPathUtilities.isPackageDirectory(atRealPath: real)
            else { throw ICloudDownloadError.inaccessible }
            base = real
            resolved.append(actual)
            guard !PinnedFileAccess.isPathExcluded(relativePath: resolved.joined(separator: "/"), exclusions: library.exclusions,
                                                   isCaseSensitiveVolume: root.isCaseSensitiveVolume, isDirectory: true)
            else { throw ICloudDownloadError.inaccessible }
        }
        guard fstat(directory, &info) == 0 else { throw ICloudDownloadError.inaccessible }
        parent = Identity(info)
        var leaf = name
        if fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            guard errno == ENOENT else { throw Self.lookupError(errno) }
            leaf = "." + name + ".icloud"
            if fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw Self.lookupError(errno) }
                // Installation may have completed between the two lookups.
                leaf = name
                guard fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.lookupError(errno) }
            }
        }
        guard info.st_mode & S_IFMT == S_IFREG, leaf != name || info.st_flags & UInt32(UF_HIDDEN) == 0
        else { throw ICloudDownloadError.inaccessible }
        file = Identity(info)
        let actual = try Self.diskName(in: directory, leaf: leaf)
        guard Self.matches(actual, leaf, sensitive: root.isCaseSensitiveVolume),
              let logical = leaf == name ? actual : ICloudDrive.logicalName(forPlaceholder: actual)
        else { throw ICloudDownloadError.inaccessible }
        relativePath = (resolved + [logical]).joined(separator: "/")
        let physical = (resolved + [actual]).joined(separator: "/")
        guard !PinnedFileAccess.isPathExcluded(relativePath: relativePath, exclusions: library.exclusions,
                                               isCaseSensitiveVolume: root.isCaseSensitiveVolume)
        else { throw ICloudDownloadError.inaccessible }
        logicalURL = URL(fileURLWithPath: base + "/" + logical, isDirectory: false)
        physicalURL = URL(fileURLWithPath: base + "/" + actual, isDirectory: false)
        // Finder aliases are regular files. Never hand one to a consumer that might resolve it.
        let alias = try? physicalURL.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile
        guard faccessat(directory, actual, R_OK, AT_SYMLINK_NOFOLLOW) == 0,
              fstatat(root.fd, physical, &info, AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH) == 0
        else { throw Self.lookupError(errno) }
        guard alias == false, info.st_mode & S_IFMT == S_IFREG else { throw ICloudDownloadError.inaccessible }
        guard Identity(info) == file, DocumentPathUtilities.realPathForFD(root.fd) == root.realPath
        else { throw ICloudDownloadError.unavailable }
    }

    private static func matches(_ actual: String, _ requested: String, sensitive: Bool) -> Bool {
        actual == requested || (!sensitive && actual.caseInsensitiveCompare(requested) == .orderedSame)
    }

    /// Ask the filesystem for the entry name without opening a dataless leaf, even for events.
    /// ATTR_CMN_NAME returns a length word followed by an offset relative to the reference itself.
    private static func diskName(in directory: Int32, leaf: String) throws -> String {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN) + 16)
        guard getattrlistat(directory, leaf, &attrs, &bytes, bytes.count, UInt(FSOPT_NOFOLLOW)) == 0
        else { throw lookupError(errno) }
        return try bytes.withUnsafeBytes { buffer in
            let length = Int(buffer.loadUnaligned(as: UInt32.self))
            let offset = MemoryLayout<UInt32>.size
            let ref = buffer.loadUnaligned(fromByteOffset: offset, as: attrreference_t.self)
            let start = offset + Int(ref.attr_dataoffset)
            let end = start + Int(ref.attr_length)
            guard start >= offset + MemoryLayout<attrreference_t>.size, end > start + 1,
                  end <= length, length <= buffer.count, buffer[end - 1] == 0,
                  let name = String(bytes: buffer[start..<(end - 1)], encoding: .utf8)
            else { throw ICloudDownloadError.unavailable }
            return name
        }
    }

    private static func lookupError(_ code: Int32) -> ICloudDownloadError {
        switch code {
        case ENOENT: .missing
        case EACCES, EPERM, ELOOP, ENOTDIR: .inaccessible
        default: .unavailable
        }
    }
}
