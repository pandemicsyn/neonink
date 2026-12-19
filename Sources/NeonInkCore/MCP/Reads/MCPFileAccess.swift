import Darwin
import Foundation

/// Pinned, symlink-proof, exclusion-enforcing file access and directory enumeration for MCP reads.
/// Never reads app state or caches, and never exposes host filesystem paths in errors.
enum MCPFileAccess {
    struct DiscoveredFile: Equatable, Sendable {
        let relativePath: String
        let format: DocumentFormat
        let fileSize: Int64
        let modifiedAt: Date?
    }

    struct PinnedRoot {
        let fd: Int32
        let realPath: String

        func close() {
            _ = Darwin.close(fd)
        }
    }

    // MARK: - Path Validation

    /// Validates a library-relative document path and returns its components and format.
    static func validateDocumentPath(
        _ path: String,
        exclusions: [String]
    ) throws -> (components: [String], format: DocumentFormat) {
        let components = try validateRelativeComponents(path, allowTrailingSlash: false)

        if LibraryFileSystem.isPathExcluded(relativePath: path, exclusions: exclusions) {
            throw MCPReadError.excludedPath(path: path)
        }

        let fileName = components[components.count - 1]
        let ext = (fileName as NSString).pathExtension
        guard let format = DocumentFormat.from(fileExtension: ext) else {
            throw MCPReadError.unsupportedFileType(path: path)
        }

        return (components, format)
    }

    /// Validates an optional directory/path prefix filter used by discovery and search.
    static func validateOptionalPathPrefix(_ rawPrefix: String?) throws -> String? {
        guard let rawPrefix else { return nil }
        if rawPrefix.isEmpty {
            return nil
        }
        let components = try validateRelativeComponents(rawPrefix, allowTrailingSlash: true)
        return components.joined(separator: "/")
    }

    static func matchesPathPrefix(_ relativePath: String, prefix: String?) -> Bool {
        guard let prefix, !prefix.isEmpty else { return true }
        return relativePath == prefix || relativePath.hasPrefix(prefix + "/")
    }

    private static func validateRelativeComponents(
        _ path: String,
        allowTrailingSlash: Bool
    ) throws -> [String] {
        guard !path.isEmpty else {
            throw MCPReadError.invalidPath("Path must not be empty.")
        }
        if path.utf8.contains(0) {
            throw MCPReadError.invalidPath("Path contains an invalid NUL byte.")
        }
        if path.hasPrefix("/") {
            throw MCPReadError.invalidPath("Absolute paths are not allowed.")
        }

        let candidate: String
        if allowTrailingSlash && path.hasSuffix("/") {
            candidate = String(path.dropLast())
            guard !candidate.isEmpty else {
                throw MCPReadError.invalidPath("Path prefix must not be empty.")
            }
        } else {
            if path.hasSuffix("/") {
                throw MCPReadError.invalidPath("Path must refer to a file, not a directory.")
            }
            candidate = path
        }

        let components = candidate.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw MCPReadError.invalidPath("Path must not be empty.")
        }

        for component in components {
            if component.isEmpty {
                throw MCPReadError.invalidPath("Path contains an empty path segment.")
            }
            if component == "." || component == ".." {
                throw MCPReadError.invalidPath("Relative traversal segments ('.' or '..') are not allowed.")
            }
        }
        return components
    }

    // MARK: - Pinned Root & Safe File Reads

    static func openPinnedRoot(for library: LibraryRecord) throws -> PinnedRoot {
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        let fd = Darwin.open(canonicalRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            throw MCPReadError.libraryUnavailable(libraryID: library.id)
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(fd)
            throw MCPReadError.libraryUnavailable(libraryID: library.id)
        }

        let realPath = realPathForFD(fd) ?? canonicalRoot.path
        return PinnedRoot(fd: fd, realPath: realPath)
    }

    static func readRaw(
        library: LibraryRecord,
        path: String,
        maxBytes: Int
    ) throws -> MCPRawDocument {
        let (components, format) = try validateDocumentPath(path, exclusions: library.exclusions)
        let pinnedRoot = try openPinnedRoot(for: library)
        defer { pinnedRoot.close() }

        return try readRawUnderPinnedRoot(
            pinnedRoot: pinnedRoot,
            library: library,
            path: path,
            components: components,
            format: format,
            maxBytes: maxBytes
        )
    }

    static func readRawUnderPinnedRoot(
        pinnedRoot: PinnedRoot,
        library: LibraryRecord,
        path: String,
        components: [String],
        format: DocumentFormat,
        maxBytes: Int
    ) throws -> MCPRawDocument {
        let opened = try openRegularFile(
            components: components,
            relativePath: path,
            underRootFD: pinnedRoot.fd
        )
        defer { _ = Darwin.close(opened.fd) }

        // On case-insensitive filesystems (e.g., APFS), confirm the real on-disk relative casing
        // does not bypass case-sensitive exclusion rules or hidden-path rules.
        if let realFilePath = realPathForFD(opened.fd),
           let realRelPath = relativePath(fromRootRealPath: pinnedRoot.realPath, toFileRealPath: realFilePath) {
            if LibraryFileSystem.isPathExcluded(relativePath: realRelPath, exclusions: library.exclusions) {
                throw MCPReadError.excludedPath(path: path)
            }
        }

        if opened.fileSize > Int64(maxBytes) {
            throw MCPReadError.fileTooLarge(
                path: path,
                actualBytes: opened.fileSize,
                maxBytes: maxBytes
            )
        }

        let data = try readAllBytes(from: opened.fd, path: path, maxBytes: maxBytes)
        let revision = DocumentRevisionHasher.sha256Hex(data: data)

        return MCPRawDocument(
            libraryID: library.id,
            path: path,
            revision: revision,
            format: format,
            data: data,
            modifiedAt: opened.modifiedAt
        )
    }

    static func hashFileUnderPinnedRoot(
        pinnedRoot: PinnedRoot,
        library: LibraryRecord,
        path: String
    ) throws -> String {
        let (components, _) = try validateDocumentPath(path, exclusions: library.exclusions)
        let opened = try openRegularFile(
            components: components,
            relativePath: path,
            underRootFD: pinnedRoot.fd
        )
        defer { _ = Darwin.close(opened.fd) }

        if let realFilePath = realPathForFD(opened.fd),
           let realRelPath = relativePath(fromRootRealPath: pinnedRoot.realPath, toFileRealPath: realFilePath) {
            if LibraryFileSystem.isPathExcluded(relativePath: realRelPath, exclusions: library.exclusions) {
                throw MCPReadError.excludedPath(path: path)
            }
        }

        do {
            return try DocumentRevisionHasher.sha256Hex(fileDescriptor: opened.fd)
        } catch {
            throw MCPReadError.unreadableDocument(path: path)
        }
    }

    // MARK: - Pinned Directory Enumeration

    /// Recursively enumerates valid, non-excluded, non-symlink regular Markdown and HTML files
    /// directly under `pinnedRoot`, without following any symlinks or reading app caches.
    static func discoverDocuments(
        under pinnedRoot: PinnedRoot,
        exclusions: [String],
        pathPrefix: String? = nil,
        formatFilter: DocumentFormat? = nil
    ) -> [DiscoveredFile] {
        let normalizedExclusions = LibraryFileSystem.normalizedExclusions(exclusions)
        var discovered: [DiscoveredFile] = []

        func walk(directoryFD: Int32, relativeDir: String) {
            let dupFD = Darwin.fcntl(directoryFD, F_DUPFD_CLOEXEC, 0)
            guard dupFD >= 0 else { return }

            guard let dirStream = Darwin.fdopendir(dupFD) else {
                _ = Darwin.close(dupFD)
                return
            }
            defer { _ = Darwin.closedir(dirStream) }

            while let entryPtr = Darwin.readdir(dirStream) {
                let name = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr -> String in
                    let capacity = MemoryLayout.size(ofValue: entryPtr.pointee.d_name)
                    return ptr.withMemoryRebound(to: CChar.self, capacity: capacity) {
                        String(cString: $0)
                    }
                }

                // Skip `.` / `..` and all hidden files/directories (leading `.`).
                if name.isEmpty || name.hasPrefix(".") {
                    continue
                }

                let relPath = relativeDir.isEmpty ? name : "\(relativeDir)/\(name)"

                // Fast symlink check using d_type when available.
                let dType = Int32(entryPtr.pointee.d_type)
                if dType == DT_LNK || dType == DT_FIFO || dType == DT_SOCK || dType == DT_CHR || dType == DT_BLK {
                    continue
                }

                var st = stat()
                guard Darwin.fstatat(directoryFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                    continue
                }

                let fileType = st.st_mode & S_IFMT
                if fileType == S_IFLNK {
                    continue
                }

                if fileType == S_IFDIR {
                    if LibraryFileSystem.isPathExcluded(
                        relativePath: relPath,
                        normalizedExclusions: normalizedExclusions,
                        isDirectory: true
                    ) {
                        continue
                    }

                    // Prune subtrees that cannot possibly match `pathPrefix`.
                    if let pathPrefix, !pathPrefix.isEmpty {
                        let isAncestorOfPrefix = pathPrefix == relPath || pathPrefix.hasPrefix(relPath + "/")
                        let isDescendantOfPrefix = relPath.hasPrefix(pathPrefix + "/")
                        if !isAncestorOfPrefix && !isDescendantOfPrefix {
                            continue
                        }
                    }

                    let childFD = Darwin.openat(
                        directoryFD,
                        name,
                        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
                    )
                    guard childFD >= 0 else { continue }
                    defer { _ = Darwin.close(childFD) }
                    walk(directoryFD: childFD, relativeDir: relPath)
                    continue
                }

                guard fileType == S_IFREG else {
                    continue
                }

                guard matchesPathPrefix(relPath, prefix: pathPrefix) else {
                    continue
                }

                if LibraryFileSystem.isPathExcluded(
                    relativePath: relPath,
                    normalizedExclusions: normalizedExclusions,
                    isDirectory: false
                ) {
                    continue
                }

                let ext = (name as NSString).pathExtension
                guard let format = DocumentFormat.from(fileExtension: ext) else {
                    continue
                }

                if let formatFilter, format != formatFilter {
                    continue
                }

                let mtime = modificationDate(from: st)
                discovered.append(
                    DiscoveredFile(
                        relativePath: relPath,
                        format: format,
                        fileSize: Int64(st.st_size),
                        modifiedAt: mtime
                    )
                )
            }
        }

        walk(directoryFD: pinnedRoot.fd, relativeDir: "")
        discovered.sort { $0.relativePath < $1.relativePath }
        return discovered
    }

    // MARK: - Low-Level POSIX Helpers

    private struct OpenedFile {
        let fd: Int32
        let fileSize: Int64
        let modifiedAt: Date?
    }

    private static func openRegularFile(
        components: [String],
        relativePath: String,
        underRootFD rootFD: Int32
    ) throws -> OpenedFile {
        var currentDirFD = rootFD
        var ownsCurrentDirFD = false

        for dirComponent in components.dropLast() {
            let nextDirFD = Darwin.openat(
                currentDirFD,
                dirComponent,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            let openErr = nextDirFD < 0 ? errno : 0
            if nextDirFD < 0 {
                // Distinguish symlinked intermediate directory from non-existent/non-directory.
                var lst = stat()
                let isSymlink = Darwin.fstatat(currentDirFD, dirComponent, &lst, AT_SYMLINK_NOFOLLOW) == 0
                    && (lst.st_mode & S_IFMT) == S_IFLNK
                if ownsCurrentDirFD {
                    _ = Darwin.close(currentDirFD)
                }
                if isSymlink || openErr == ELOOP {
                    throw MCPReadError.symlinkNotAllowed(path: relativePath)
                }
                if openErr == ENOENT || openErr == ENOTDIR {
                    throw MCPReadError.documentNotFound(path: relativePath)
                }
                throw MCPReadError.unreadableDocument(path: relativePath)
            }
            if ownsCurrentDirFD {
                _ = Darwin.close(currentDirFD)
            }
            currentDirFD = nextDirFD
            ownsCurrentDirFD = true
        }

        let fileName = components[components.count - 1]
        let fileFD = Darwin.openat(
            currentDirFD,
            fileName,
            O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        )
        let openErr = fileFD < 0 ? errno : 0
        if fileFD < 0 {
            var lst = stat()
            let statOK = Darwin.fstatat(currentDirFD, fileName, &lst, AT_SYMLINK_NOFOLLOW) == 0
            if ownsCurrentDirFD {
                _ = Darwin.close(currentDirFD)
            }
            if openErr == ELOOP || (statOK && (lst.st_mode & S_IFMT) == S_IFLNK) {
                throw MCPReadError.symlinkNotAllowed(path: relativePath)
            }
            if openErr == ENOENT {
                throw MCPReadError.documentNotFound(path: relativePath)
            }
            if openErr == EISDIR || openErr == ENXIO || (statOK && (lst.st_mode & S_IFMT) != S_IFREG) {
                throw MCPReadError.notRegularFile(path: relativePath)
            }
            throw MCPReadError.unreadableDocument(path: relativePath)
        }
        if ownsCurrentDirFD {
            _ = Darwin.close(currentDirFD)
        }

        var st = stat()
        if Darwin.fstat(fileFD, &st) != 0 {
            let err = errno
            _ = Darwin.close(fileFD)
            if err == ENOENT {
                throw MCPReadError.documentNotFound(path: relativePath)
            }
            throw MCPReadError.unreadableDocument(path: relativePath)
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fileFD)
            throw MCPReadError.notRegularFile(path: relativePath)
        }

        return OpenedFile(
            fd: fileFD,
            fileSize: Int64(st.st_size),
            modifiedAt: modificationDate(from: st)
        )
    }

    private static func readAllBytes(from fd: Int32, path: String, maxBytes: Int) throws -> Data {
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var data = Data()

        while true {
            let outcome = buffer.withUnsafeMutableBytes { rawBuffer -> (bytesRead: Int, err: Int32) in
                guard let base = rawBuffer.baseAddress else { return (0, 0) }
                while true {
                    let count = Darwin.read(fd, base, rawBuffer.count)
                    if count < 0 {
                        let err = errno
                        if err == EINTR {
                            continue
                        }
                        return (-1, err)
                    }
                    return (count, 0)
                }
            }

            if outcome.bytesRead < 0 {
                throw MCPReadError.unreadableDocument(path: path)
            }
            if outcome.bytesRead == 0 {
                break
            }

            let nextCount = data.count + outcome.bytesRead
            if nextCount > maxBytes {
                throw MCPReadError.fileTooLarge(
                    path: path,
                    actualBytes: Int64(nextCount),
                    maxBytes: maxBytes
                )
            }
            data.append(buffer, count: outcome.bytesRead)
        }

        return data
    }

    private static func realPathForFD(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let baseAddress = ptr.baseAddress else { return -1 }
            return Darwin.fcntl(fd, F_GETPATH, baseAddress)
        }
        guard result != -1 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr -> String? in
            guard let baseAddress = ptr.baseAddress else { return nil }
            return String(cString: baseAddress)
        }
    }

    private static func relativePath(fromRootRealPath root: String, toFileRealPath file: String) -> String? {
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard file.hasPrefix(prefix) else { return nil }
        let rel = String(file.dropFirst(prefix.count))
        return rel.isEmpty ? nil : rel
    }

    private static func modificationDate(from st: stat) -> Date {
        let sec = TimeInterval(st.st_mtimespec.tv_sec)
        let nsec = TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        return Date(timeIntervalSince1970: sec + nsec)
    }
}
