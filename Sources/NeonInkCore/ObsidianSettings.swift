import Darwin
import Foundation

enum ObsidianSettings {
    private struct Settings: Decodable {
        let strictLineBreaks: Bool
    }

    /// Called on the document read worker, once per open. A standalone grant
    /// never authorizes a lookup beside the file.
    static func dialect(in library: LibraryRecord) -> MarkdownDialect {
        guard let root = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity) else { return .init() }
        defer { root.close() }
        let directory = settingsFolder(in: root)
        guard directory >= 0 else { return .init() }
        defer { close(directory) }
        return MarkdownDialect(hardLineBreaks: !strictLineBreaks(in: directory), hidesComments: true)
    }

    /// For callers already holding the root they're about to read or write.
    static func isVault(_ root: PinnedFileAccess.PinnedRoot) -> Bool {
        let directory = settingsFolder(in: root)
        guard directory >= 0 else { return false }
        close(directory)
        return true
    }

    private static func settingsFolder(in root: PinnedFileAccess.PinnedRoot) -> Int32 {
        LocalFileAccess.openat(root.fd, ".obsidian", O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    }

    private static func strictLineBreaks(in directory: Int32) -> Bool {
        let fd = LocalFileAccess.openat(directory, "app.json", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let limit = 64 * 1024
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= limit else { return false }
        return (try? LocalFileAccess.withContents(of: fd, or: CocoaError(.fileReadUnknown)) {
            guard let data = try file.read(upToCount: limit + 1), data.count <= limit else { return false }
            return try JSONDecoder().decode(Settings.self, from: data).strictLineBreaks
        }) ?? false
    }
}
