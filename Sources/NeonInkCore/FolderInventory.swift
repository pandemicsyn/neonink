import Darwin
import Foundation

/// A shallow sample for the selected folder only. Nil count means the scan was incomplete.
package struct FolderInventory: Sendable {
    package let names: [String]
    package let count: Int?
}

package extension WikiLibrary {
    private func withFolder<T>(listing: Bool = true, _ body: (Int32, String, Bool) -> T?) -> T? {
        try? ICloudDrive.withoutMaterializing { accessFolder(listing: listing, body) }
    }

    private func accessFolder<T>(listing: Bool, _ body: (Int32, String, Bool) -> T?) -> T? {
        let path = source.relativePath
        guard source.libraryID == library.id, let identity = library.rootIdentity,
              let root = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: identity) else { return nil }
        defer { root.close() }
        if path.isEmpty { return body(root.fd, root.realPath, root.isCaseSensitiveVolume) }
        guard (try? DocumentWritePathGuard.validateComponents(path: path)) != nil,
              !PinnedFileAccess.isPathExcluded(relativePath: path, exclusions: library.exclusions,
                                               isCaseSensitiveVolume: root.isCaseSensitiveVolume, isDirectory: true),
              !DocumentPathUtilities.hasPackageAncestorOnDisk(realRelativePath: path, pinnedRootRealPath: root.realPath, includeLeaf: true) else { return nil }
        let fd = openat(root.fd, path, (listing ? O_RDONLY : O_SEARCH) | O_DIRECTORY | O_NOFOLLOW_ANY | O_RESOLVE_BENEATH | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        guard let real = DocumentPathUtilities.realPathForFD(fd), real == root.realPath + "/" + path else { return nil }
        return body(fd, real, root.isCaseSensitiveVolume)
    }

    func folderURL() -> URL? {
        if source.relativePath.isEmpty {
            // Finder can reveal the directory even if opening it for enumeration would fail.
            return try? ICloudDrive.withoutMaterializing {
                guard source.libraryID == library.id, let identity = library.rootIdentity else { return nil }
                guard let root = PinnedFileAccess.authorizedCanonicalRootComponents(for: library.rootPath) else { return nil }
                let fd = Darwin.open(root.canonicalPath, O_SEARCH | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
                guard fd >= 0 else { return nil }
                defer { close(fd) }
                guard PinnedRootIdentityGuard.matchesBoundRootIdentity(identity, pinnedRootFD: fd),
                      DocumentPathUtilities.realPathForFD(fd) == root.canonicalPath else { return nil }
                return URL(fileURLWithPath: root.canonicalPath, isDirectory: true)
            }
        }
        return withFolder(listing: false) { _, real, _ in URL(fileURLWithPath: real, isDirectory: true) }
    }

    func attachmentURL(named name: String) -> URL? {
        guard !name.isEmpty, name.unicodeScalars.first != ".", !name.unicodeScalars.contains("/"),
              DocumentFormat.from(fileExtension: (name as NSString).pathExtension) == nil else { return nil }
        let path = source.relativePath.isEmpty ? name : source.relativePath + "/" + name
        guard let url = file(path)?.url, (try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) == false else { return nil }
        return url
    }

    /// The document monitor may coalesce changes that affect only attachments.
    @concurrent
    func observeFolder(_ update: @MainActor @Sendable (FolderInventory?) -> Void) async {
        @MainActor func publish(_ inventory: FolderInventory?) {
            guard !Task.isCancelled else { return }
            update(inventory)
        }

        var unavailable = false
        while !Task.isCancelled {
            guard let fd = withFolder({ fd, _, _ in dup(fd) }), fd >= 0 else {
                if !unavailable { await publish(nil) }
                unavailable = true
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                continue
            }
            let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let watcher = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke, .attrib], queue: .global(qos: .utility)
            )
            // Sample only after registration so a replacement can't slip between listing and watching.
            watcher.setRegistrationHandler { continuation.yield(()) }
            watcher.setEventHandler { continuation.yield(()) }
            watcher.setCancelHandler { close(fd) }
            watcher.resume()
            defer { watcher.cancel(); continuation.finish() }
            var initial = true
            for await _ in events {
                if !initial {
                    do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                }
                // Reopen through the pinned root. A different directory needs its own watcher.
                guard let inventory = folderInventory(watchedFD: fd) else {
                    // Rebind immediately on a change. Back off if even a fresh listing fails.
                    if initial {
                        if !unavailable { await publish(nil) }
                        unavailable = true
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    }
                    break
                }
                initial = false
                unavailable = false
                await publish(inventory)
            }
        }
    }

    func folderInventory() -> FolderInventory? {
        folderInventory(watchedFD: nil)
    }

    private func folderInventory(watchedFD: Int32?) -> FolderInventory? {
        withFolder { fd, _, isCaseSensitive in
            if let watchedFD {
                var watched = stat()
                var current = stat()
                guard fstat(watchedFD, &watched) == 0, fstat(fd, &current) == 0,
                      watched.st_dev == current.st_dev, watched.st_ino == current.st_ino else { return nil }
            }
            let copy = dup(fd)
            guard copy >= 0 else { return nil }
            guard let stream = fdopendir(copy) else { close(copy); return nil }
            defer { closedir(stream) }
            var names = [String]()
            var count = 0
            let exclusions = LibraryFileSystem.normalizedExclusions(library.exclusions)
            var complete = true
            for _ in 0..<256 {
                if Task.isCancelled { return nil }
                errno = 0
                guard let entry = readdir(stream) else {
                    return FolderInventory(names: names.sorted(), count: complete && errno == 0 ? count : nil)
                }
                guard entry.pointee.d_type == DT_REG || entry.pointee.d_type == DT_UNKNOWN else { continue }
                let name = withUnsafeBytes(of: entry.pointee.d_name) {
                    String(bytes: $0.prefix(Int(entry.pointee.d_namlen)), encoding: .utf8)
                }
                guard let name, name.unicodeScalars.first != ".",
                      DocumentFormat.from(fileExtension: (name as NSString).pathExtension) == nil else { continue }
                let path = source.relativePath.isEmpty ? name : source.relativePath + "/" + name
                if PinnedFileAccess.isPathExcluded(relativePath: path, normalizedExclusions: exclusions, isCaseSensitiveVolume: isCaseSensitive) { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { complete = false; continue }
                guard info.st_mode & S_IFMT == S_IFREG, info.st_flags & UInt32(UF_HIDDEN) == 0 else { continue }
                guard attachmentURL(named: name) != nil else { complete = false; continue }
                count += 1
                if names.count < 8 { names.append(name) }
            }
            return FolderInventory(names: names.sorted(), count: nil)
        }
    }
}
