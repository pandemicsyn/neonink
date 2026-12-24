import Darwin
import Foundation

/// Background readers, including agents, must never make a provider fetch file contents.
/// Callers still pin the root, enforce exclusions and verify the descriptor before reading.
enum LocalFileAccess {
    /// Opening an intermediate directory can itself cause a download. Preserve the syscall's
    /// errno for the existing path, symlink and authorization error mappings.
    static func openat(_ parent: Int32, _ path: String, _ flags: Int32) -> Int32 {
        do {
            let (fd, code) = try ICloudDrive.withoutMaterializing {
                let result = Darwin.openat(parent, path, flags)
                return (result, errno)
            }
            if fd < 0 { errno = code }
            return fd
        } catch {
            errno = EIO
            return -1
        }
    }

    /// Recheck the provider after opening. Keep the kernel policy in force through the
    /// actual read, in case the file is evicted between the check and the first byte.
    static func withContents<T>(
        of fd: Int32,
        or failure: @autoclosure () -> any Error,
        _ read: () throws -> T
    ) throws -> T {
        do {
            return try ICloudDrive.withoutMaterializing {
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_flags & UInt32(SF_DATALESS) == 0,
                      let path = DocumentPathUtilities.realPathForFD(fd),
                      ICloudDrive.current.metadata(at: URL(fileURLWithPath: path, isDirectory: false)).isLocal
                else { throw failure() }
                return try read()
            }
        } catch is ICloudDownloadError {
            throw failure()
        }
    }

    /// A legacy iCloud placeholder occupies its logical name, even though an exclusive
    /// create at that name could succeed. A similarly named local dotfile is unrelated.
    static func hasPlaceholder(in parent: Int32, named name: String) -> Bool {
        let stub = "." + name + ".icloud"
        return (try? ICloudDrive.withoutMaterializing {
            var info = stat()
            guard fstatat(parent, stub, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                return errno != ENOENT && errno != ENAMETOOLONG
            }
            guard info.st_mode & S_IFMT == S_IFREG else { return false }
            guard let directory = DocumentPathUtilities.realPathForFD(parent) else { return true }
            let url = URL(fileURLWithPath: directory, isDirectory: true).appendingPathComponent(stub, isDirectory: false)
            let status = ICloudDrive.current.metadata(at: url)
            return status.isUbiquitous || !status.isLocal
        }) ?? true
    }
}
