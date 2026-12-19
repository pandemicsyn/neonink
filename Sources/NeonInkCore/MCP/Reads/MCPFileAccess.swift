import Darwin
import Foundation

/// Pinned, symlink-proof, exclusion-enforcing file access and directory enumeration for MCP reads.
/// Never reads app state or caches, and never exposes host filesystem paths in errors.
enum MCPFileAccess {
    struct TestHooks: Sendable {
        var afterOpenDirectory: (@Sendable (String) -> Void)?
        var afterOpenFile: (@Sendable (String) -> Void)?
        var realPathForFD: (@Sendable (Int32) -> String?)?

        init(
            afterOpenDirectory: (@Sendable (String) -> Void)? = nil,
            afterOpenFile: (@Sendable (String) -> Void)? = nil,
            realPathForFD: (@Sendable (Int32) -> String?)? = nil
        ) {
            self.afterOpenDirectory = afterOpenDirectory
            self.afterOpenFile = afterOpenFile
            self.realPathForFD = realPathForFD
        }
    }

    struct DiscoveredFile: Equatable, Sendable {
        let relativePath: String
        let format: DocumentFormat
        let fileSize: Int64
        let modifiedAt: Date?
    }

    struct PinnedRoot {
        let libraryID: UUID
        let fd: Int32
        let realPath: String
        let isCaseSensitiveVolume: Bool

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

    static func isPathExcluded(
        relativePath: String,
        exclusions: [String],
        isCaseSensitiveVolume: Bool,
        isDirectory: Bool = false
    ) -> Bool {
        let normalized = LibraryFileSystem.normalizedExclusions(exclusions)
        return isPathExcluded(
            relativePath: relativePath,
            normalizedExclusions: normalized,
            isCaseSensitiveVolume: isCaseSensitiveVolume,
            isDirectory: isDirectory
        )
    }

    static func isPathExcluded(
        relativePath: String,
        normalizedExclusions: [String],
        isCaseSensitiveVolume: Bool,
        isDirectory: Bool = false
    ) -> Bool {
        if LibraryFileSystem.isPathExcluded(
            relativePath: relativePath,
            normalizedExclusions: normalizedExclusions,
            isDirectory: isDirectory
        ) {
            return true
        }
        if !isCaseSensitiveVolume {
            let loweredPath = relativePath.lowercased()
            let loweredExclusions = normalizedExclusions.map { $0.lowercased() }
            if LibraryFileSystem.isPathExcluded(
                relativePath: loweredPath,
                normalizedExclusions: loweredExclusions,
                isDirectory: isDirectory
            ) {
                return true
            }
        }
        return false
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

    // MARK: - Pinned Root (No Unexpected Symlink Resolution)

    /// Opens the authorized library root without following symlinks at the leaf or any ancestor,
    /// accounting only for verified macOS top-level system aliases (`/var` -> `/private/var`,
    /// `/tmp` -> `/private/tmp`, `/etc` -> `/private/etc`).
    /// Fails closed if any component was swapped for a symlink or the pinned descriptor's real
    /// path does not match the authorized root.
    static func openPinnedRoot(
        for library: LibraryRecord,
        hooks: TestHooks = TestHooks()
    ) throws -> PinnedRoot {
        guard let (expectedCanonicalPath, components) = authorizedCanonicalRootComponents(for: library.rootPath) else {
            throw MCPReadError.libraryUnavailable(libraryID: library.id)
        }

        let rootSlashFD = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if rootSlashFD < 0 {
            throw MCPReadError.libraryUnavailable(libraryID: library.id)
        }

        var currentFD = rootSlashFD

        if !components.isEmpty {
            let lastIndex = components.count - 1
            for (index, component) in components.enumerated() {
                let isLeaf = index == lastIndex
                let flags: Int32 = isLeaf
                    ? (O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    : (O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                let nextFD = Darwin.openat(currentFD, component, flags)
                _ = Darwin.close(currentFD)
                if nextFD < 0 {
                    throw MCPReadError.libraryUnavailable(libraryID: library.id)
                }
                currentFD = nextFD
            }
        }

        var st = stat()
        guard Darwin.fstat(currentFD, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            _ = Darwin.close(currentFD)
            throw MCPReadError.libraryUnavailable(libraryID: library.id)
        }

        // Fail closed if the kernel cannot report the real path of the pinned root descriptor.
        guard let realPath = resolveRealPath(forFD: currentFD, hooks: hooks) else {
            _ = Darwin.close(currentFD)
            throw MCPReadError.libraryUnavailable(libraryID: library.id)
        }

        let isCaseSensitive = volumeIsCaseSensitive(atPath: realPath)
        guard pathsMatch(realPath, expectedCanonicalPath, isCaseSensitive: isCaseSensitive) else {
            _ = Darwin.close(currentFD)
            throw MCPReadError.libraryUnavailable(libraryID: library.id)
        }

        return PinnedRoot(
            libraryID: library.id,
            fd: currentFD,
            realPath: realPath,
            isCaseSensitiveVolume: isCaseSensitive
        )
    }

    /// Parses the authorized absolute root path without following user symlinks, rewriting only
    /// verified macOS top-level system aliases (`/var`, `/tmp`, `/etc` -> `/private/...`).
    static func authorizedCanonicalRootComponents(
        for rawRootPath: String
    ) -> (canonicalPath: String, components: [String])? {
        guard !rawRootPath.isEmpty,
              !rawRootPath.utf8.contains(0),
              rawRootPath.hasPrefix("/") else {
            return nil
        }

        var components: [String] = []
        for segmentSub in rawRootPath.split(separator: "/", omittingEmptySubsequences: true) {
            let segment = String(segmentSub)
            if segment == "." {
                continue
            }
            if segment == ".." {
                return nil
            }
            components.append(segment)
        }

        // Account for legitimate macOS SIP-protected top-level aliases (/var, /tmp, /etc -> /private/...).
        if let first = components.first,
           first == "var" || first == "tmp" || first == "etc",
           isVerifiedMacOSSystemAlias(first) {
            components.insert("private", at: 0)
        }

        let canonicalPath = components.isEmpty ? "/" : "/" + components.joined(separator: "/")
        return (canonicalPath, components)
    }

    private static func isVerifiedMacOSSystemAlias(_ topLevelName: String) -> Bool {
        let aliasPath = "/" + topLevelName
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = buffer.withUnsafeMutableBufferPointer { ptr -> Int in
            guard let base = ptr.baseAddress else { return -1 }
            return Darwin.readlink(aliasPath, base, ptr.count - 1)
        }
        guard count > 0 else { return false }
        buffer[count] = 0
        let target = buffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }
        return target == "private/\(topLevelName)" || target == "/private/\(topLevelName)"
    }

    private static func volumeIsCaseSensitive(atPath path: String) -> Bool {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let values = try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        // Default to false (case-insensitive) if unknown so exclusion checks err on the stricter side.
        return values?.volumeSupportsCaseSensitiveNames ?? false
    }

    // MARK: - Safe File Reads & Hashing

    static func readRaw(
        library: LibraryRecord,
        path: String,
        maxBytes: Int,
        hooks: TestHooks = TestHooks()
    ) throws -> MCPRawDocument {
        let (components, format) = try validateDocumentPath(path, exclusions: library.exclusions)
        let pinnedRoot = try openPinnedRoot(for: library, hooks: hooks)
        defer { pinnedRoot.close() }

        return try readRawUnderPinnedRoot(
            pinnedRoot: pinnedRoot,
            library: library,
            path: path,
            components: components,
            format: format,
            maxBytes: maxBytes,
            hooks: hooks
        )
    }

    static func readRawUnderPinnedRoot(
        pinnedRoot: PinnedRoot,
        library: LibraryRecord,
        path: String,
        components: [String],
        format: DocumentFormat,
        maxBytes: Int,
        hooks: TestHooks = TestHooks()
    ) throws -> MCPRawDocument {
        if isPathExcluded(
            relativePath: path,
            exclusions: library.exclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: false
        ) {
            throw MCPReadError.excludedPath(path: path)
        }

        let opened = try openRegularFile(
            components: components,
            relativePath: path,
            underRootFD: pinnedRoot.fd
        )
        defer { _ = Darwin.close(opened.fd) }

        hooks.afterOpenFile?(path)

        // Fail closed before reading if the root moved, F_GETPATH fails, the descriptor escaped
        // the root, or its real path is excluded / aliased / unsupported.
        try verifyOpenedFileWithinRoot(
            fd: opened.fd,
            requestedPath: path,
            pinnedRoot: pinnedRoot,
            exclusions: library.exclusions,
            hooks: hooks
        )

        if opened.fileSize > Int64(maxBytes) {
            throw MCPReadError.fileTooLarge(
                path: path,
                actualBytes: opened.fileSize,
                maxBytes: maxBytes
            )
        }

        let data = try readAllBytes(from: opened.fd, path: path, maxBytes: maxBytes)

        // Re-verify descriptor containment after reading before returning bytes.
        try verifyOpenedFileWithinRoot(
            fd: opened.fd,
            requestedPath: path,
            pinnedRoot: pinnedRoot,
            exclusions: library.exclusions,
            hooks: hooks
        )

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
        path: String,
        hooks: TestHooks = TestHooks()
    ) throws -> String {
        let (components, _) = try validateDocumentPath(path, exclusions: library.exclusions)
        if isPathExcluded(
            relativePath: path,
            exclusions: library.exclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: false
        ) {
            throw MCPReadError.excludedPath(path: path)
        }

        let opened = try openRegularFile(
            components: components,
            relativePath: path,
            underRootFD: pinnedRoot.fd
        )
        defer { _ = Darwin.close(opened.fd) }

        hooks.afterOpenFile?(path)

        try verifyOpenedFileWithinRoot(
            fd: opened.fd,
            requestedPath: path,
            pinnedRoot: pinnedRoot,
            exclusions: library.exclusions,
            hooks: hooks
        )

        let digest: String
        do {
            digest = try DocumentRevisionHasher.sha256Hex(fileDescriptor: opened.fd)
        } catch {
            throw MCPReadError.unreadableDocument(path: path)
        }

        try verifyOpenedFileWithinRoot(
            fd: opened.fd,
            requestedPath: path,
            pinnedRoot: pinnedRoot,
            exclusions: library.exclusions,
            hooks: hooks
        )

        return digest
    }

    // MARK: - Fail-Closed Containment Verification

    static func verifyPinnedRootUnchanged(
        _ pinnedRoot: PinnedRoot,
        hooks: TestHooks = TestHooks()
    ) throws {
        guard let currentRootRealPath = resolveRealPath(forFD: pinnedRoot.fd, hooks: hooks),
              pathsMatch(currentRootRealPath, pinnedRoot.realPath, isCaseSensitive: pinnedRoot.isCaseSensitiveVolume) else {
            throw MCPReadError.libraryUnavailable(libraryID: pinnedRoot.libraryID)
        }
    }

    private static func verifyOpenedFileWithinRoot(
        fd: Int32,
        requestedPath: String,
        pinnedRoot: PinnedRoot,
        exclusions: [String],
        hooks: TestHooks
    ) throws {
        try verifyPinnedRootUnchanged(pinnedRoot, hooks: hooks)

        guard let realFilePath = resolveRealPath(forFD: fd, hooks: hooks) else {
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }

        guard let realRelPath = relativePath(
            fromRootRealPath: pinnedRoot.realPath,
            toFileRealPath: realFilePath,
            isCaseSensitive: pinnedRoot.isCaseSensitiveVolume
        ) else {
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }

        if isPathExcluded(
            relativePath: realRelPath,
            exclusions: exclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: false
        ) {
            throw MCPReadError.excludedPath(path: requestedPath)
        }

        let realExt = (realRelPath as NSString).pathExtension
        guard DocumentFormat.from(fileExtension: realExt) != nil else {
            throw MCPReadError.unsupportedFileType(path: requestedPath)
        }

        guard pathsMatch(realRelPath, requestedPath, isCaseSensitive: pinnedRoot.isCaseSensitiveVolume) else {
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }
    }

    private static func verifyDirectoryDescriptorWithinRoot(
        fd: Int32,
        expectedRelativeDir: String,
        pinnedRoot: PinnedRoot,
        normalizedExclusions: [String],
        hooks: TestHooks
    ) throws -> Bool {
        try verifyPinnedRootUnchanged(pinnedRoot, hooks: hooks)

        guard let realDirPath = resolveRealPath(forFD: fd, hooks: hooks) else {
            return false
        }

        if expectedRelativeDir.isEmpty {
            guard pathsMatch(realDirPath, pinnedRoot.realPath, isCaseSensitive: pinnedRoot.isCaseSensitiveVolume) else {
                throw MCPReadError.libraryUnavailable(libraryID: pinnedRoot.libraryID)
            }
            return true
        }

        guard let realRelDir = relativePath(
            fromRootRealPath: pinnedRoot.realPath,
            toFileRealPath: realDirPath,
            isCaseSensitive: pinnedRoot.isCaseSensitiveVolume
        ) else {
            return false
        }

        if isPathExcluded(
            relativePath: realRelDir,
            normalizedExclusions: normalizedExclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: true
        ) {
            return false
        }

        return pathsMatch(realRelDir, expectedRelativeDir, isCaseSensitive: pinnedRoot.isCaseSensitiveVolume)
    }

    // MARK: - Pinned Directory Enumeration

    /// Recursively enumerates valid, non-excluded, non-symlink regular Markdown and HTML files
    /// directly under `pinnedRoot`, failing closed if the root moves or any opened directory
    /// descriptor moves outside the authorized root or into an excluded path.
    static func discoverDocuments(
        under pinnedRoot: PinnedRoot,
        exclusions: [String],
        pathPrefix: String? = nil,
        formatFilter: DocumentFormat? = nil,
        hooks: TestHooks = TestHooks()
    ) throws -> [DiscoveredFile] {
        try verifyPinnedRootUnchanged(pinnedRoot, hooks: hooks)

        let normalizedExclusions = LibraryFileSystem.normalizedExclusions(exclusions)
        var discovered: [DiscoveredFile] = []

        func walk(directoryFD: Int32, relativeDir: String) throws {
            guard try verifyDirectoryDescriptorWithinRoot(
                fd: directoryFD,
                expectedRelativeDir: relativeDir,
                pinnedRoot: pinnedRoot,
                normalizedExclusions: normalizedExclusions,
                hooks: hooks
            ) else {
                return
            }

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

                // Fast symlink / special file check using d_type when available.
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
                    if isPathExcluded(
                        relativePath: relPath,
                        normalizedExclusions: normalizedExclusions,
                        isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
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

                    var childStat = stat()
                    guard Darwin.fstat(childFD, &childStat) == 0,
                          (childStat.st_mode & S_IFMT) == S_IFDIR else {
                        continue
                    }

                    hooks.afterOpenDirectory?(relPath)

                    guard try verifyDirectoryDescriptorWithinRoot(
                        fd: childFD,
                        expectedRelativeDir: relPath,
                        pinnedRoot: pinnedRoot,
                        normalizedExclusions: normalizedExclusions,
                        hooks: hooks
                    ) else {
                        continue
                    }

                    try walk(directoryFD: childFD, relativeDir: relPath)
                    continue
                }

                guard fileType == S_IFREG else {
                    continue
                }

                guard matchesPathPrefix(relPath, prefix: pathPrefix) else {
                    continue
                }

                if isPathExcluded(
                    relativePath: relPath,
                    normalizedExclusions: normalizedExclusions,
                    isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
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

                // Confirm directory descriptor has not moved outside the root while iterating.
                guard try verifyDirectoryDescriptorWithinRoot(
                    fd: directoryFD,
                    expectedRelativeDir: relativeDir,
                    pinnedRoot: pinnedRoot,
                    normalizedExclusions: normalizedExclusions,
                    hooks: hooks
                ) else {
                    return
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

        try walk(directoryFD: pinnedRoot.fd, relativeDir: "")
        try verifyPinnedRootUnchanged(pinnedRoot, hooks: hooks)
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

    static func resolveRealPath(forFD fd: Int32, hooks: TestHooks = TestHooks()) -> String? {
        if let override = hooks.realPathForFD {
            return override(fd)
        }
        return realPathForFD(fd)
    }

    static func realPathForFD(_ fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
            guard let baseAddress = ptr.baseAddress else { return -1 }
            return Darwin.fcntl(fd, F_GETPATH, baseAddress)
        }
        guard result != -1 else { return nil }
        return buffer.withUnsafeBufferPointer { ptr -> String? in
            guard let baseAddress = ptr.baseAddress else { return nil }
            let path = String(cString: baseAddress)
            return path.isEmpty ? nil : path
        }
    }

    static func relativePath(
        fromRootRealPath root: String,
        toFileRealPath file: String,
        isCaseSensitive: Bool = true
    ) -> String? {
        let normalizedRoot = root == "/" ? "/" : (root.hasSuffix("/") ? String(root.dropLast()) : root)
        let prefix = normalizedRoot == "/" ? "/" : normalizedRoot + "/"

        if isCaseSensitive {
            guard file.hasPrefix(prefix) else { return nil }
            let rel = String(file.dropFirst(prefix.count))
            return rel.isEmpty ? nil : rel
        }

        let foldedFile = file.precomposedStringWithCanonicalMapping
        let foldedPrefix = prefix.precomposedStringWithCanonicalMapping
        guard foldedFile.count > foldedPrefix.count else { return nil }
        let splitIdx = foldedFile.index(foldedFile.startIndex, offsetBy: foldedPrefix.count)
        guard foldedFile[..<splitIdx].caseInsensitiveCompare(foldedPrefix) == .orderedSame else {
            return nil
        }
        let rel = String(foldedFile[splitIdx...])
        return rel.isEmpty ? nil : rel
    }

    private static func pathsMatch(_ lhs: String, _ rhs: String, isCaseSensitive: Bool) -> Bool {
        let normL = lhs.precomposedStringWithCanonicalMapping
        let normR = rhs.precomposedStringWithCanonicalMapping
        if isCaseSensitive {
            return normL == normR
        }
        return normL.caseInsensitiveCompare(normR) == .orderedSame
    }

    private static func modificationDate(from st: stat) -> Date {
        let sec = TimeInterval(st.st_mtimespec.tv_sec)
        let nsec = TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        return Date(timeIntervalSince1970: sec + nsec)
    }
}
