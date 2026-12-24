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

    let logicalURL: URL
    let physicalURL: URL
    let parent: Identity
    let file: Identity
    var placeholder: Bool { physicalURL != logicalURL }

    func installed(from previous: Self) -> Bool {
        previous.placeholder && !placeholder && parent == previous.parent && logicalURL == previous.logicalURL
    }

    init(library: LibraryRecord, path: String) throws {
        let components = LibraryFileSystem.pathComponents(path)
        guard let identity = library.rootIdentity, let name = components.last,
              !path.utf8.contains(0), !components.contains(where: { $0.isEmpty || $0.unicodeScalars.first == "." }),
              !PinnedFileAccess.hasPackageAncestorComponent(components, includeLeaf: false)
        else { throw ICloudDownloadError.inaccessible }
        guard let root = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: identity)
        else { throw ICloudDownloadError.unavailable }
        defer { root.close() }
        guard !PinnedFileAccess.isPathExcluded(relativePath: path, exclusions: library.exclusions,
                                               isCaseSensitiveVolume: root.isCaseSensitiveVolume)
        else { throw ICloudDownloadError.inaccessible }

        var directory = root.fd
        defer { if directory != root.fd { close(directory) } }
        var base = root.realPath == "/" ? "" : root.realPath
        var info = stat()
        for component in components.dropLast() {
            let fd = openat(directory, component, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.lookupError(errno) }
            if directory != root.fd { close(directory) }
            directory = fd
            base += "/" + component
            guard fstat(directory, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) == 0,
                  PinnedFileAccess.realPathForFD(directory) == base,
                  !DocumentPathUtilities.isPackageDirectory(atRealPath: base)
            else { throw ICloudDownloadError.inaccessible }
        }
        guard fstat(directory, &info) == 0 else { throw ICloudDownloadError.inaccessible }
        parent = Identity(info)
        logicalURL = URL(fileURLWithPath: base + "/" + name, isDirectory: false)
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
        let fd = openat(directory, leaf, O_EVTONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Self.lookupError(errno) }
        defer { close(fd) }
        let physicalPath = base + "/" + leaf
        guard fstat(fd, &info) == 0, Identity(info) == file,
              PinnedFileAccess.realPathForFD(fd) == physicalPath,
              PinnedFileAccess.realPathForFD(root.fd) == root.realPath
        else { throw ICloudDownloadError.inaccessible }
        physicalURL = URL(fileURLWithPath: physicalPath, isDirectory: false)
    }

    private static func lookupError(_ code: Int32) -> ICloudDownloadError {
        switch code {
        case ENOENT: .missing
        case EACCES, EPERM, ELOOP, ENOTDIR: .inaccessible
        default: .unavailable
        }
    }
}
