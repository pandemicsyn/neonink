import Darwin
import Foundation

extension BearImport {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
        }

        var filesystemIdentity: FilesystemIdentity {
            FilesystemIdentity(systemNumber: UInt64(bitPattern: Int64(device)), fileNumber: UInt64(inode))
        }
    }

    /// Preserve joiners used in script and emoji sequences while still rejecting
    /// control characters and directional overrides in displayed paths.
    private static let forbidden = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\u{200C}\u{200D}"))

    package static func safe(_ path: String) -> Bool {
        let parts = LibraryFileSystem.pathComponents(path)
        return path.utf8.count <= 900 && parts.count <= 32 &&
            path.rangeOfCharacter(from: forbidden) == nil &&
            !path.unicodeScalars.contains("\\") && !path.unicodeScalars.contains(":") &&
            parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && $0.utf8.count <= 255 }
    }

    package static func folderNameIssue(_ name: String) -> FolderNameIssue? {
        let valid = name.unicodeScalars.first != "." && !name.unicodeScalars.contains("/") && safe(name)
        guard !valid else { return nil }
        if name.isEmpty { return .empty }
        var issues = [FolderNameIssue]()
        if name.unicodeScalars.first == "." { issues.append(.leadingPeriod) }
        if name.unicodeScalars.contains("/") || name.unicodeScalars.contains("\\") { issues.append(.slash) }
        if name.unicodeScalars.contains(":") { issues.append(.colon) }
        if name.rangeOfCharacter(from: forbidden) != nil { issues.append(.controlCharacters) }
        if name.utf8.count > 255 { issues.append(.tooLong(name.utf8.count)) }
        if issues.count == 1, let only = issues.first { return only }
        return .multiple
    }

    package static func verifiedStageURL(for location: StageLocation) -> URL? {
        guard let expectedIdentity = location.identity,
              location.name.hasPrefix(".bear-"),
              !location.name.contains("/"),
              !location.name.contains("\\"),
              !location.name.contains(":"),
              !location.name.contains("\0"),
              location.name != ".", location.name != ".." else { return nil }
        guard let parentHandle = try? openURL(location.parent),
              let parentStat = try? info(parentHandle),
              parentStat.st_mode & S_IFMT == S_IFDIR,
              Identity(parentStat).filesystemIdentity == location.parentIdentity else { return nil }
        defer { try? parentHandle.close() }
        var stageStat = stat()
        guard fstatat(parentHandle.fileDescriptor, location.name, &stageStat, AT_SYMLINK_NOFOLLOW) == 0,
              stageStat.st_mode & S_IFMT == S_IFDIR,
              Identity(stageStat).filesystemIdentity == expectedIdentity else { return nil }
        return location.parent.appending(path: location.name, directoryHint: .isDirectory)
    }

    static func openURL(_ url: URL) throws -> FileHandle {
        guard url.isFileURL, !url.path.contains("\0"), !url.pathComponents.contains("..") else { throw Failure.unsafePath }
        // Foundation shortens these system paths even after resolvingSymlinksInPath().
        let path = url.path
        let systemAlias = path == "/var" || path == "/tmp" || path.hasPrefix("/var/") || path.hasPrefix("/tmp/")
        let pathToOpen = systemAlias ? "/private" + path : path
        let fd = open(pathToOpen, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unsafePath }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func info(_ file: FileHandle) throws -> stat {
        var value = stat()
        guard fstat(file.fileDescriptor, &value) == 0 else { throw Failure.unsafePath }
        return value
    }

    static func parent(_ url: URL) throws -> FileHandle {
        guard safe(url.lastPathComponent), url.lastPathComponent.unicodeScalars.first != "." else { throw Failure.unsafePath }
        let handle = try openURL(url.deletingLastPathComponent())
        var value = stat()
        guard try info(handle).st_mode & S_IFMT == S_IFDIR else { throw Failure.unsafePath }
        guard fstatat(handle.fileDescriptor, url.lastPathComponent, &value, AT_SYMLINK_NOFOLLOW) == -1,
              errno == ENOENT else { throw Failure.conflict(url.lastPathComponent) }
        return handle
    }

    static func read(_ source: URL, excluding destinationParent: Identity, dates: inout [String: Dates]) throws -> [String: Data] {
        let root = try openURL(source)
        let metadata = try info(root)
        var remaining = maxBytes
        var count = 0
        var files = [String: Data]()
        func visit(_ handle: FileHandle, path: String) throws {
            try Task.checkCancellation()
            let value = try info(handle)
            count += 1
            guard count <= maxEntries else { throw SourceIssue.tooManyEntries }
            guard value.st_dev == metadata.st_dev,
                  Identity(value) != destinationParent else { throw Failure.unsafePath }
            guard path.isEmpty || safe(path) else { throw Failure.invalidEntry(path) }
            if value.st_mode & S_IFMT == S_IFDIR {
                let copy = dup(handle.fileDescriptor)
                guard let dir = fdopendir(copy) else {
                    close(copy)
                    throw SourceIssue.unreadable
                }
                defer { closedir(dir) }
                while true {
                    errno = 0
                    guard let entry = readdir(dir) else {
                        if errno != 0 { throw SourceIssue.unreadable }
                        break
                    }
                    guard let name = withUnsafeBytes(of: entry.pointee.d_name, {
                        String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
                    }) else { throw SourceIssue.unreadable }
                    if name == "." || name == ".." || name == "Icon\r" { continue }
                    let fd = openat(handle.fileDescriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard fd >= 0 else { throw Failure.unsafePath }
                    let child = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                    defer { try? child.close() }
                    try visit(child, path: path.isEmpty ? name : path + "/" + name)
                }
            } else {
                let isBackupFile = path == source.lastPathComponent && source.pathExtension.lowercased() == "bear2bk"
                let singleLimit = isBackupFile ? maxBytes : maxFile
                guard value.st_mode & S_IFMT == S_IFREG, value.st_nlink == 1,
                      let size = Int(exactly: value.st_size), size >= 0, files[path] == nil else { throw SourceIssue.unreadable }
                if size > singleLimit {
                    throw isBackupFile ? SourceIssue.exportTooLarge : SourceIssue.fileTooLarge(path)
                }
                if size > remaining {
                    throw SourceIssue.exportTooLarge
                }
                let data = try handle.read(upToCount: size + 1) ?? Data()
                guard data.count == size else { throw SourceIssue.unreadable }
                remaining -= data.count
                files[path] = data
                dates[path] = Dates(creation: Date(timeIntervalSince1970: Double(value.st_birthtimespec.tv_sec)), modified: Date(timeIntervalSince1970: Double(value.st_mtimespec.tv_sec)))
            }
        }
        let directory = metadata.st_mode & S_IFMT == S_IFDIR
        try visit(root, path: directory && source.pathExtension.lowercased() != "textbundle" ? "" : source.lastPathComponent)
        if !directory, source.pathExtension.lowercased() == "bear2bk", let bytes = files[source.lastPathComponent] {
            return try BearZIP(bytes: bytes).files()
        }
        return files
    }
}

extension BearImport.Preview {
    public func commit() throws {
        _ = try publish(beforeRename: {})
    }

    package func publish(beforeRename: () throws -> Void) throws -> FilesystemIdentity {
        do {
            return try publishWithStageTracking(beforeRename: beforeRename)
        } catch let failure as BearImport.CleanupFailure {
            throw BearImport.Failure.cleanup(failure.stage.name)
        }
    }

    package func publishWithStageTracking(beforeRename: () throws -> Void) throws -> FilesystemIdentity {
        guard notes.contains(where: { $0.outputPath != nil }) else { throw BearImport.Failure.emptySelection }
        let folder = try BearImport.parent(destination)
        let fd = folder.fileDescriptor
        defer { try? folder.close() }
        guard try BearImport.Identity(BearImport.info(folder)) == parentID else { throw BearImport.Failure.unsafePath }
        let stage = ".bear-" + UUID().uuidString
        var created = [(String, BearImport.Identity, Int32)]()
        var directories = [String: BearImport.Identity]()
        func openDirectory(_ path: String) throws -> FileHandle {
            let child = openat(fd, path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard child >= 0 else { throw BearImport.Failure.unsafePath }
            let handle = FileHandle(fileDescriptor: child, closeOnDealloc: true)
            guard try BearImport.Identity(BearImport.info(handle)) == directories[path] else { throw BearImport.Failure.unsafePath }
            return handle
        }
        func record(_ path: String, directory: Bool) throws {
            var value = stat()
            guard fstatat(fd, path, &value, AT_SYMLINK_NOFOLLOW_ANY) == 0, value.st_dev == parentID.device,
                  value.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else { throw BearImport.Failure.unsafePath }
            if directory { directories[path] = .init(value) }
            created.append((path, .init(value), directory ? AT_REMOVEDIR : 0))
        }
        guard mkdirat(fd, stage, 0o700) == 0 else { throw BearImport.Failure.write }
        do {
            try record(stage, directory: true)
            for path in paths {
                try Task.checkCancellation()
                var prefix = stage
                for part in LibraryFileSystem.pathComponents(path).dropLast() {
                    let previous = prefix
                    prefix += "/" + part
                    if directories[prefix] == nil {
                        let parent = try openDirectory(previous)
                        defer { try? parent.close() }
                        guard mkdirat(parent.fileDescriptor, part, 0o700) == 0 else { throw BearImport.Failure.write }
                        try record(prefix, directory: true)
                    }
                }
                let name = stage + "/" + path
                let parent = try openDirectory(prefix)
                defer { try? parent.close() }
                let file = openat(parent.fileDescriptor, (path as NSString).lastPathComponent, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY, 0o600)
                guard file >= 0 else { throw BearImport.Failure.write }
                let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
                try record(name, directory: false)
                try handle.write(contentsOf: payload[path]!)
                if let dates = timestamps[path] {
                    if let creation = dates.creation {
                        var attrs = attrlist()
                        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
                        attrs.commonattr = attrgroup_t(ATTR_CMN_CRTIME)
                        var time = timespec(tv_sec: Int(creation.timeIntervalSince1970), tv_nsec: 0)
                        guard fsetattrlist(file, &attrs, &time, MemoryLayout<timespec>.size, 0) == 0 else { throw BearImport.Failure.write }
                    }
                    if let modified = dates.modified {
                        let time = timeval(tv_sec: Int(modified.timeIntervalSince1970), tv_usec: 0)
                        guard futimes(file, [time, time]) == 0 else { throw BearImport.Failure.write }
                    }
                }
                try handle.close()
            }
            guard let root = directories[stage] else { throw BearImport.Failure.unsafePath }
            try beforeRename()
            for (path, id, _) in created {
                var value = stat()
                guard fstatat(fd, path, &value, AT_SYMLINK_NOFOLLOW_ANY) == 0, BearImport.Identity(value) == id else {
                    throw BearImport.Failure.unsafePath
                }
            }
            try Task.checkCancellation()
            guard try BearImport.Identity(BearImport.info(BearImport.parent(destination))) == parentID,
                  renameatx_np(fd, stage, fd, destination.lastPathComponent, UInt32(RENAME_EXCL)) == 0 else {
                throw BearImport.Failure.write
            }
            return FilesystemIdentity(systemNumber: UInt64(bitPattern: Int64(root.device)), fileNumber: UInt64(root.inode))
        } catch {
            var failed = created.isEmpty
            for (path, id, flags) in created.reversed() {
                var value = stat()
                let directory = (path as NSString).deletingLastPathComponent
                guard let parent = directory.isEmpty ? folder : try? openDirectory(directory) else { failed = true; continue }
                defer { if !directory.isEmpty { try? parent.close() } }
                let leaf = (path as NSString).lastPathComponent
                if fstatat(parent.fileDescriptor, leaf, &value, AT_SYMLINK_NOFOLLOW) != 0 || BearImport.Identity(value) != id ||
                    unlinkat(parent.fileDescriptor, leaf, flags) != 0 { failed = true }
            }
            if failed {
                throw BearImport.CleanupFailure(stage: .init(
                    parent: destination.deletingLastPathComponent(),
                    parentIdentity: parentID.filesystemIdentity,
                    name: stage,
                    identity: directories[stage]?.filesystemIdentity
                ))
            }
            throw error
        }
    }
}

package extension PersistenceStore {
    private func bearRecordName(_ id: UUID) -> String { "Bear-\(id.uuidString).json" }

    @concurrent func saveBearRecord(_ paths: [String: String], libraryID: UUID) async throws {
        guard !paths.isEmpty else { return }
        let base = fileURL.deletingLastPathComponent()
        guard let fd = try AppStateFileStorage.openBaseDirectory(at: base, createIfMissing: false) else {
            throw CocoaError(.fileNoSuchFile)
        }
        defer { close(fd) }
        let name = bearRecordName(libraryID)
        try AppStateFileStorage.writeAtomically(data: JSONEncoder().encode(paths), inDirectoryFD: fd,
                                                targetName: name, targetPath: base.appending(path: name).path,
                                                noClobber: false, operation: "save Bear import record")
    }

    @concurrent func removeBearRecord(libraryID: UUID) async {
        guard let fd = try? AppStateFileStorage.openBaseDirectory(at: fileURL.deletingLastPathComponent(), createIfMissing: false) else { return }
        defer { close(fd) }
        AppStateFileStorage.unlinkRegularFile(named: bearRecordName(libraryID), inDirectoryFD: fd)
    }
}
