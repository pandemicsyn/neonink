import CoreServices
import Darwin
import Foundation
import NeonInkCore

/// Only open a stream for a document that has requested a local thumbnail.
/// The library's document monitor intentionally filters out non-document files.
/// Keep watching the path even when resolution or decoding failed.
actor LivePreviewImageMonitor {
    private struct Version: Equatable {
        let name: String
        let availability: ICloudAvailability
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let modified: Int
        let nanoseconds: Int
    }

    private enum State: Equatable {
        case local(Version)
        case unavailable(ICloudAvailability?)

        var name: String? {
            if case .local(let version) = self { return version.name }
            return nil
        }
    }

    private struct Observation {
        let path: String
        let name: String
        let version: State?
    }

    private let drive = ICloudDrive.current
    private let document: URL
    private let root: URL
    private let wiki: WikiLibrary?
    private let watch: Bool
    private let onChange: @MainActor @Sendable (LivePreviewImageMonitor, [String]) -> Void
    private var watcher: FSEventsWatcher?
    var observationCount: Int { files.count }
    var isWatching: Bool { watcher != nil }
    private var files: [String: Observation] = [:]

    init(document: URL, root: URL, wiki: WikiLibrary? = nil, watch: Bool = true, onChange: @escaping @MainActor @Sendable (LivePreviewImageMonitor, [String]) -> Void) {
        self.document = document
        self.root = root
        self.wiki = wiki
        self.watch = watch
        self.onChange = onChange
    }

    func forget(_ line: String) { files[line] = nil }

    /// Register before decoding. A replacement during a load invalidates the
    /// outstanding request as well as any previously cached result.
    func observe(_ path: String, line: String) {
        guard !Task.isCancelled, !path.contains("://"), !path.hasPrefix("data:"), !path.hasPrefix("javascript:") else { return }
        let link = WikiLink.decode(path)
        let file = link?.path ?? MarkdownAttachment.decodedPath(path)
        guard !file.isEmpty, !file.utf8.contains(0) else { return }
        if watch, watcher == nil {
            watcher = FSEventsWatcher(rootPath: root.path, libraryID: UUID()) { [weak self] events in
                Task { await self?.changed(events) }
            }
        }
        let name = (file as NSString).lastPathComponent.lowercased()
        files[line] = Observation(path: path, name: name, version: link == nil ? version(of: path) : nil)
    }

    private func version(of path: String) -> State {
        var info = stat()
        guard let url = LibraryFileSystem.resolveLocalAssetURL(source: path, relativeTo: document, in: root),
              lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            // Legacy iCloud stubs have no regular file at the logical path.
            // Compare scoped availability even when only a directory event arrives.
            guard let wiki, let relative = MarkdownAttachment.path(path, from: wiki.source.relativePath, image: true) else {
                return .unavailable(nil)
            }
            return .unavailable(ICloudDrive.$current.withValue(drive) { wiki.availability(relative) })
        }
        return .local(Version(name: url.lastPathComponent.lowercased(), availability: drive.metadata(at: url).availability, device: info.st_dev, inode: info.st_ino,
                              size: info.st_size, modified: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec))
    }

    func changed(_ events: [RawFileSystemEvent]) async {
        var names: Set<String> = []
        // Parent moves, dropped events and symlink changes can affect multiple paths.
        var all = false
        for event in events {
            if event.flags == UInt32(kFSEventStreamEventFlagHistoryDone) { continue }
            guard event.isFileOnly, !event.requiresRescan else {
                all = true
                break
            }
            let name = (event.path as NSString).lastPathComponent
            names.insert((ICloudDrive.logicalName(forPlaceholder: name) ?? name).lowercased())
        }
        var invalid: [String] = []
        for (line, file) in files {
            guard all || names.contains(file.name) || file.version?.name.map(names.contains) == true,
                  file.version == nil || version(of: file.path) != file.version else { continue }
            invalid.append(line)
        }
        // Even an unwatched addition can affect a future short-name lookup.
        guard !invalid.isEmpty || all || events.contains(where: {
            $0.flags & UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed) != 0
        }) else { return }
        for line in invalid { files.removeValue(forKey: line) }
        await onChange(self, invalid)
    }
}
