import Darwin
import Foundation

/// Identity of the physical placeholder, solely for tracking moves while content is absent.
/// Never use this to infer that content is unchanged or to follow a hard link.
struct CloudFileIdentity: Hashable, Codable, Sendable {
    let device: dev_t
    let inode: ino_t
    let created: Int
    let nanoseconds: Int

    var filesystemIdentity: FilesystemIdentity {
        FilesystemIdentity(systemNumber: UInt64(bitPattern: Int64(device)), fileNumber: inode)
    }

    init?(rootFD: Int32, path: String, directory: Bool = false) {
        var info = stat()
        let flags = AT_SYMLINK_NOFOLLOW_ANY | AT_RESOLVE_BENEATH
        if fstatat(rootFD, path, &info, flags) != 0 {
            guard !directory, errno == ENOENT else { return nil }
            var components = LibraryFileSystem.pathComponents(path)
            guard let leaf = components.popLast() else { return nil }
            components.append("." + leaf + ".icloud")
            guard fstatat(rootFD, components.joined(separator: "/"), &info, flags) == 0 else { return nil }
        }
        guard directory ? info.st_mode & S_IFMT == S_IFDIR : info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        created = info.st_birthtimespec.tv_sec
        nanoseconds = info.st_birthtimespec.tv_nsec
    }
}
