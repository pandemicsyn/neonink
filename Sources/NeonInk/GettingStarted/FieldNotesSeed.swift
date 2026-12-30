import Darwin
import FieldNotesResources
import Foundation
import NeonInkCore

enum FieldNotesSeed {
    private static let files = [
        "Exposure.html", "Night-Watch.html", "Iceland/Aurora.md", "Iceland/Lagoon.md",
        "Iceland/Lagoon.stl", "Iceland/Reykjavik.md", "Iceland/Shoot-Plan.md",
        "Iceland/Waterfalls.md", "Iceland/sky.png"
    ]
    private static let directoryFlags = O_SEARCH | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC

    static func root(for stateURL: URL) -> URL {
        stateURL.appendingPathExtension("samples").appendingPathComponent("Field Notes", isDirectory: true)
    }

    enum Failure: Error { case overlap }

    static func prepare(stateURL: URL, excluding libraries: [LibraryRecord], allowCreate: Bool = true) throws -> URL {
        let root = root(for: stateURL)
        let container = root.deletingLastPathComponent()
        guard stateURL.isFileURL, !stateURL.path.utf8.contains(0), !stateURL.pathComponents.contains(".."),
              let source = FieldNotesResources.folder,
              !overlaps(container, source) else { throw CocoaError(.fileWriteNoPermission) }
        guard !libraries.contains(where: { overlaps(container, $0.rootURL) }) else { throw Failure.overlap }

        let parent = try openWorkspace(container.deletingLastPathComponent())
        defer { close(parent) }
        let name = container.lastPathComponent
        let existing = openat(parent, name, directoryFlags)
        if existing >= 0 {
            defer { close(existing) }
            try validate(existing)
            return root
        }
        guard errno == ENOENT, allowCreate else { throw CocoaError(.fileReadNoPermission) }

        // Publish the complete library and its ownership marker together, without replacing a concurrent copy.
        let stage = ".field-notes-" + UUID().uuidString
        guard mkdirat(parent, stage, 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let temporary = openat(parent, stage, directoryFlags)
        guard temporary >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(temporary) }
        do {
            try populate(temporary, from: source)
            guard renameatx_np(parent, stage, parent, name, UInt32(RENAME_EXCL)) == 0 else {
                throw CocoaError(.fileWriteFileExists)
            }
        } catch {
            discard(temporary)
            unlinkat(parent, stage, AT_REMOVEDIR)
            throw error
        }
        return root
    }

    private static func discard(_ temporary: Int32) {
        let notes = openat(temporary, "Field Notes", directoryFlags)
        if notes >= 0 {
            let iceland = openat(notes, "Iceland", directoryFlags)
            for path in files {
                if path.hasPrefix("Iceland/") {
                    if iceland >= 0 { unlinkat(iceland, String(path.dropFirst("Iceland/".count)), 0) }
                } else {
                    unlinkat(notes, path, 0)
                }
            }
            if iceland >= 0 { close(iceland) }
            unlinkat(notes, "Iceland", AT_REMOVEDIR)
            close(notes)
            unlinkat(temporary, "Field Notes", AT_REMOVEDIR)
        }
        unlinkat(temporary, "seed-v1", 0)
    }

    private static func overlaps(_ container: URL, _ library: URL) -> Bool {
        func components(_ url: URL) -> [String] {
            var parts = url.standardizedFileURL.pathComponents.map { $0.lowercased() }
            if parts.count > 1, ["tmp", "var", "etc"].contains(parts[1]) {
                parts.insert("private", at: 1)
            }
            return parts
        }
        let destination = components(container)
        return [library, library.resolvingSymlinksInPath()].contains { url in
            let other = components(url)
            return destination.starts(with: other) || other.starts(with: destination)
        }
    }

    private static func openWorkspace(_ url: URL) throws -> Int32 {
        // Allow macOS's system aliases, but never follow a redirected workspace component.
        var parts = Array(url.pathComponents.dropFirst())
        if let first = parts.first, ["tmp", "var", "etc"].contains(first) { parts.insert("private", at: 0) }
        var fd = open("/", directoryFlags)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        for part in parts {
            var next = openat(fd, part, directoryFlags)
            if next < 0, errno == ENOENT, mkdirat(fd, part, 0o700) == 0 {
                next = openat(fd, part, directoryFlags)
            }
            close(fd)
            guard next >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            fd = next
        }
        return fd
    }

    private static func populate(_ stage: Int32, from source: URL) throws {
        guard mkdirat(stage, "Field Notes", 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let notes = openat(stage, "Field Notes", directoryFlags)
        guard notes >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { close(notes) }
        guard mkdirat(notes, "Iceland", 0o700) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let bundle = open(source.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard bundle >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        defer { close(bundle) }
        for path in files {
            let input = openat(bundle, path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
            guard input >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
            let handle = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            var info = stat()
            guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  let data = try handle.readToEnd(), !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            try write(data, to: path, in: notes)
        }
        try write(identity(stage), to: "seed-v1", in: stage)
    }

    private static func write(_ data: Data, to path: String, in directory: Int32) throws {
        let fd = openat(directory, path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try output.write(contentsOf: data)
        try output.close()
    }

    /// Bind the marker to the directories, never to editable contents or a transient mount number.
    private static func identity(_ container: Int32) throws -> Data {
        var outer = stat()
        var inner = stat()
        guard fstat(container, &outer) == 0,
              fstatat(container, "Field Notes", &inner, AT_SYMLINK_NOFOLLOW) == 0,
              inner.st_mode & S_IFMT == S_IFDIR,
              [outer, inner].allSatisfy({ $0.st_uid == geteuid() && $0.st_mode & 0o777 == 0o700 }) else {
            throw CocoaError(.fileReadNoPermission)
        }
        return Data("\(outer.st_ino):\(inner.st_ino)".utf8)
    }

    private static func validate(_ container: Int32) throws {
        let expected = try identity(container)
        // A missing note is an edit. A redirected tour path must never lead into a personal library.
        for path in ["Iceland"] + files {
            let item = openat(container, "Field Notes/" + path, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            if item >= 0 {
                close(item)
            } else if errno != ENOENT {
                throw CocoaError(.fileReadNoPermission)
            }
        }
        let fd = openat(container, "seed-v1", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let marker = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, try marker.read(upToCount: expected.count + 1) == expected else {
            throw CocoaError(.fileReadNoPermission)
        }
    }
}
