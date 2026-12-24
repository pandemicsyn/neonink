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

    private struct Observation {
        let path: String
        let name: String
        let version: Version?
    }

    private let drive = ICloudDrive.current
    private let document: URL
    private let root: URL
    private let onChange: @MainActor @Sendable (LivePreviewImageMonitor, [String]) -> Void
    private var watcher: FSEventsWatcher?
    private var files: [String: Observation] = [:]

    init(document: URL, root: URL, onChange: @escaping @MainActor @Sendable (LivePreviewImageMonitor, [String]) -> Void) {
        self.document = document
        self.root = root
        self.onChange = onChange
    }

    /// Register before decoding. A replacement during a load invalidates the
    /// outstanding request as well as any previously cached result.
    func observe(_ path: String, line: String, forgetting oldLine: String?) {
        if let oldLine { files.removeValue(forKey: oldLine) }
        guard !Task.isCancelled, !path.contains("://"), !path.hasPrefix("data:"), !path.hasPrefix("javascript:") else { return }
        if watcher == nil {
            watcher = FSEventsWatcher(rootPath: root.path, libraryID: UUID()) { [weak self] events in
                Task { await self?.changed(events) }
            }
        }
        if let link = WikiLink.decode(path) {
            files[line] = Observation(path: path, name: (link.path as NSString).lastPathComponent.lowercased(), version: nil)
            return
        }
        let decoded = path.removingPercentEncoding ?? path
        let file = decoded.unicodeScalars.prefix { $0 != "#" && $0 != "?" }
        let name = (String(file) as NSString).lastPathComponent.lowercased()
        files[line] = Observation(path: path, name: name, version: version(of: path))
    }

    private func version(of path: String) -> Version? {
        guard let url = LibraryFileSystem.resolveLocalAssetURL(source: path, relativeTo: document, in: root) else { return nil }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Version(name: url.lastPathComponent.lowercased(), availability: drive.metadata(at: url).availability, device: info.st_dev, inode: info.st_ino,
                       size: info.st_size, modified: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }

    private func changed(_ events: [RawFileSystemEvent]) async {
        var names: Set<String> = []
        // Parent moves, dropped events and symlink changes can affect multiple paths.
        var all = false
        for event in events {
            guard event.flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0,
                  event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) == 0 else {
                all = true
                break
            }
            let name = (event.path as NSString).lastPathComponent
            names.insert((ICloudDrive.logicalName(forPlaceholder: name) ?? name).lowercased())
        }
        var invalid: [String] = []
        for (line, file) in files {
            guard all || names.contains(file.name) || file.version.map({ names.contains($0.name) }) == true,
                  WikiLink.decode(file.path) != nil || version(of: file.path) != file.version else { continue }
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
