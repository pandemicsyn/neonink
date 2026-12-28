import Darwin
import Foundation

/// Kernel inode identity used to detect descriptor swaps and inode recycling.
struct STLFileIdentity: Equatable, Sendable {
    let dev: dev_t
    let ino: ino_t
    let gen: UInt32

    static func captureRegularFile(fd: Int32) -> STLFileIdentity? {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return STLFileIdentity(dev: info.st_dev, ino: info.st_ino, gen: info.st_gen)
    }

    static func captureDirectory(fd: Int32) -> STLFileIdentity? {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return STLFileIdentity(dev: info.st_dev, ino: info.st_ino, gen: info.st_gen)
    }
}

/// Point-in-time descriptor identity and data write-generation stamp.
struct STLFileStamp: Equatable, Sendable {
    let identity: STLFileIdentity
    let size: Int64
    let mtimeSec, mtimeNsec: Int
    let writeGen: UInt32?

    static func capture(fd: Int32) -> STLFileStamp? {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        return STLFileStamp(
            identity: STLFileIdentity(dev: info.st_dev, ino: info.st_ino, gen: info.st_gen),
            size: Int64(info.st_size),
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec,
            writeGen: PinnedFileAccess.dataWriteGenerationCount(forFD: fd)
        )
    }

    /// Returns `true` when data is provably unchanged, `false` when provably changed,
    /// and `nil` when write generation is unavailable on the same inode and size.
    func compareData(with other: STLFileStamp) -> Bool? {
        guard identity == other.identity, size == other.size else { return false }
        if let lhs = writeGen, let rhs = other.writeGen { return lhs == rhs }
        return nil
    }
}

/// Decoded STL mesh paired with its canonical path and stable SHA-256 content revision for cache invalidation.
public struct LoadedSTLMesh: Equatable, Sendable {
    public let mesh: STLMesh
    public let fileURL: URL
    public let canonicalRelativePath: String?
    public let fileSizeBytes: Int64
    public let contentRevision: String
    let fileStamp: STLFileStamp?

    public init(mesh: STLMesh, fileURL: URL, canonicalRelativePath: String?, fileSizeBytes: Int64, contentRevision: String) {
        self.init(
            mesh: mesh,
            fileURL: fileURL,
            canonicalRelativePath: canonicalRelativePath,
            fileSizeBytes: fileSizeBytes,
            contentRevision: contentRevision,
            fileStamp: nil
        )
    }

    init(
        mesh: STLMesh,
        fileURL: URL,
        canonicalRelativePath: String?,
        fileSizeBytes: Int64,
        contentRevision: String,
        fileStamp: STLFileStamp?
    ) {
        self.mesh = mesh
        self.fileURL = fileURL
        self.canonicalRelativePath = canonicalRelativePath
        self.fileSizeBytes = fileSizeBytes
        self.contentRevision = contentRevision
        self.fileStamp = fileStamp
    }

    public static func == (lhs: LoadedSTLMesh, rhs: LoadedSTLMesh) -> Bool {
        lhs.mesh == rhs.mesh && lhs.fileURL == rhs.fileURL
            && lhs.canonicalRelativePath == rhs.canonicalRelativePath
            && lhs.fileSizeBytes == rhs.fileSizeBytes && lhs.contentRevision == rhs.contentRevision
    }
}

/// Safe, off-main STL loader for standalone user-selected URLs and library-relative files.
public enum STLMeshLoader {
    static let readChunkBytes = 64 * 1024

    struct OpenedTarget {
        let fileFD: Int32
        let fileRealPath: String
        let canonicalRelativePath: String?
        let pinnedRoot: PinnedFileAccess.PinnedRoot?
        let isCaseSensitive: Bool
        fileprivate let library: LibraryRecord?
        fileprivate let requestedPath: String
        fileprivate let label: String

        func revalidate() throws -> (fileURL: URL, relativePath: String?) {
            if let pinnedRoot, let library {
                let verified = try STLMeshLoader.verifyWithinRoot(
                    fileFD: fileFD,
                    requestedPath: requestedPath,
                    pinnedRoot: pinnedRoot,
                    library: library,
                    isCaseSensitive: isCaseSensitive
                )
                _ = try STLMeshLoader.statRegularFile(fd: fileFD, label: label)
                return (verified.fileURL, verified.relativePath)
            }
            let realPath = try STLMeshLoader.verifyStandaloneDescriptor(
                fd: fileFD,
                canonicalPath: fileRealPath,
                label: label
            )
            return (URL(fileURLWithPath: realPath, isDirectory: false), nil)
        }

        func close() {
            _ = Darwin.close(fileFD)
            pinnedRoot?.close()
        }
    }

    /// Recognize local model links before the normal document and external URL handlers.
    public static func isLocalSTLReference(_ reference: String) -> Bool {
        guard let path = localPath(in: reference) else { return false }
        let leaf = LibraryFileSystem.pathComponents(path).last.map(decodeSegment) ?? path
        return isSTLExtension((leaf as NSString).pathExtension)
    }

    private static func decodeSegment(_ raw: String) -> String {
        raw.removingPercentEncoding ?? raw
    }

    private static func localPath(in reference: String) -> String? {
        let path = String(reference.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix { $0 != "#" && $0 != "?" })
        guard !path.isEmpty, path.utf8.count <= DocumentWritePathGuard.maxPathBytes,
              !hasControlChars(path), !path.utf8.starts(with: "//".utf8), path.unicodeScalars.last != "/",
              !path.unicodeScalars.prefix(while: { $0 != "/" }).contains(":") else { return nil }
        return path
    }

    /// Split before decoding so a percent escape cannot introduce an extra path component.
    public static func resolveRelativePath(reference: String, relativeToDocumentPath documentRelativePath: String) throws -> String {
        guard let path = localPath(in: reference) else { throw STLMeshError.invalidPath("Invalid STL reference.") }
        let isRootRelative = path.unicodeScalars.first == "/"
        var stack = isRootRelative ? [] : try baseDocumentDirectory(documentRelativePath)
        for raw in LibraryFileSystem.pathComponents(path).dropFirst(isRootRelative ? 1 : 0) {
            let segment = decodeSegment(raw)
            guard !segment.isEmpty, !hasControlChars(segment),
                  !segment.unicodeScalars.contains("/"), !segment.unicodeScalars.contains("\\") else {
                throw STLMeshError.invalidPath("Invalid path component.")
            }
            switch segment {
            case ".": continue
            case "..":
                guard !stack.isEmpty else { throw STLMeshError.pathTraversal(reference) }
                stack.removeLast()
            default: stack.append(segment)
            }
        }
        let result = stack.joined(separator: "/")
        _ = try validateRelativePath(result)
        return result
    }

    /// Loads and decodes a standalone user-selected `.stl` file off the main actor.
    ///
    /// Enforces no-symlink traversal (`O_NOFOLLOW_ANY`) and intentionally requires the opened
    /// descriptor's kernel `F_GETPATH` to match the lexically canonicalized input path (allowing
    /// only verified `/var`, `/tmp`, `/etc` -> `/private/...` system aliases, and case-insensitive
    /// matching on case-insensitive volumes). Alternate spellings such as `/System/Volumes/Data/...`
    /// firmlink paths or hard links whose `F_GETPATH` resolves to another name are rejected with
    /// `STLMeshError.pathTraversal`, and `LoadedSTLMesh.fileURL` returns the kernel-verified
    /// on-disk `F_GETPATH` spelling (normalizing case on case-insensitive volumes).
    @concurrent
    public static func load(standaloneURL: URL, limits: STLMeshLimits = .default) async throws -> LoadedSTLMesh {
        try Task.checkCancellation()
        let opened = try openValidatedStandalone(url: standaloneURL)
        defer { opened.close() }
        return try loadOpened(opened, limits: limits)
    }

    /// Loads and decodes a library-relative `.stl` file off the main actor, enforcing root identity,
    /// exclusions, package policy, symlink rejection, path traversal, and byte/triangle limits.
    @concurrent
    public static func load(relativePath: String, in library: LibraryRecord, limits: STLMeshLimits = .default) async throws -> LoadedSTLMesh {
        try Task.checkCancellation()
        let opened = try openValidatedLibrary(relativePath: relativePath, in: library)
        defer { opened.close() }
        return try loadOpened(opened, limits: limits)
    }

    /// Opens and validates an STL target using the loader's descriptor, symlink, root-identity,
    /// exclusion and package guards, closing all descriptors before returning.
    static func withValidatedTarget<T>(_ target: STLAssetWatcher.Target, _ body: (OpenedTarget) -> T?) -> T? {
        let opened: OpenedTarget? = switch target {
        case .standalone(let url): try? openValidatedStandalone(url: url)
        case .library(let library, let relativePath): try? openValidatedLibrary(relativePath: relativePath, in: library)
        }
        guard let opened else { return nil }
        defer { opened.close() }
        return body(opened)
    }

    // MARK: - Helpers

    private static func loadOpened(_ opened: OpenedTarget, limits: STLMeshLimits) throws -> LoadedSTLMesh {
        let stampBefore = STLFileStamp.capture(fd: opened.fileFD)
        let data = try LocalFileAccess.withContents(of: opened.fileFD, or: STLMeshError.ioFailure("The model isn’t available on this Mac.")) {
            try readBoundedData(fromFD: opened.fileFD, label: opened.label, maxBytes: limits.maxFileBytes)
        }
        let stampAfter = STLFileStamp.capture(fd: opened.fileFD)
        let verified = try opened.revalidate()
        let stamp = (stampBefore != nil && stampBefore == stampAfter && stampBefore?.size == Int64(data.count)) ? stampBefore : nil
        return LoadedSTLMesh(
            mesh: try STLMeshDecoder.decode(data, limits: limits),
            fileURL: verified.fileURL,
            canonicalRelativePath: verified.relativePath,
            fileSizeBytes: Int64(data.count),
            contentRevision: DocumentRevisionHasher.sha256Hex(data: data),
            fileStamp: stamp
        )
    }

    private static func openValidatedStandalone(url: URL) throws -> OpenedTarget {
        guard url.isFileURL, ["", "localhost"].contains(url.host?.lowercased() ?? "") else {
            throw STLMeshError.invalidPath("Choose a local file.")
        }
        let rawPath = url.path
        guard !rawPath.isEmpty, rawPath.utf8.count <= DocumentWritePathGuard.maxPathBytes,
              !hasControlChars(rawPath), !rawPath.hasSuffix("/") else {
            throw STLMeshError.invalidPath("Invalid standalone STL path.")
        }
        guard let (canonicalPath, _) = PinnedFileAccess.authorizedCanonicalRootComponents(for: rawPath) else {
            throw STLMeshError.pathTraversal(url.lastPathComponent)
        }
        let fileName = (rawPath as NSString).lastPathComponent
        guard isSTLExtension((fileName as NSString).pathExtension) else {
            throw STLMeshError.unsupportedFileType(fileName)
        }

        let fd = try openModel(canonicalPath, label: fileName)
        var keepOpen = false
        defer { if !keepOpen { _ = Darwin.close(fd) } }
        let realPath = try verifyStandaloneDescriptor(fd: fd, canonicalPath: canonicalPath, label: fileName)
        try clearNonBlockingFlag(on: fd)
        let isCaseSensitive = Darwin.fpathconf(fd, _PC_CASE_SENSITIVE) == 1
        keepOpen = true
        return OpenedTarget(
            fileFD: fd,
            fileRealPath: realPath,
            canonicalRelativePath: nil,
            pinnedRoot: nil,
            isCaseSensitive: isCaseSensitive,
            library: nil,
            requestedPath: realPath,
            label: fileName
        )
    }

    static func openValidatedRoot(relativePath: String, in library: LibraryRecord) throws -> (PinnedFileAccess.PinnedRoot, Bool) {
        let components = try validateRelativePath(relativePath)

        let pinnedRoot: PinnedFileAccess.PinnedRoot
        do { pinnedRoot = try PinnedFileAccess.openPinnedRoot(for: library) }
        catch { throw STLMeshError.libraryUnavailable(libraryID: library.id) }
        var keepRoot = false
        defer { if !keepRoot { pinnedRoot.close() } }

        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: pinnedRoot.fd) else {
            throw STLMeshError.rootIdentityMismatch(libraryID: library.id)
        }
        let isCaseSensitive = pinnedRoot.isCaseSensitiveVolume && !DocumentWritePathGuard.isRootCaseInsensitive(rootFD: pinnedRoot.fd)
        try enforceExclusions(relativePath: relativePath, components: components, exclusions: library.exclusions, isCaseSensitive: isCaseSensitive)

        keepRoot = true
        return (pinnedRoot, isCaseSensitive)
    }

    private static func openValidatedLibrary(relativePath: String, in library: LibraryRecord) throws -> OpenedTarget {
        let (pinnedRoot, isCaseSensitive) = try openValidatedRoot(relativePath: relativePath, in: library)
        var keepRoot = false
        defer { if !keepRoot { pinnedRoot.close() } }
        let fileFD = try openModel(relativePath, under: pinnedRoot.fd, label: relativePath)
        var keepFile = false
        defer { if !keepFile { _ = Darwin.close(fileFD) } }
        let verified = try verifyWithinRoot(
            fileFD: fileFD,
            requestedPath: relativePath,
            pinnedRoot: pinnedRoot,
            library: library,
            isCaseSensitive: isCaseSensitive
        )
        _ = try statRegularFile(fd: fileFD, label: relativePath)
        try clearNonBlockingFlag(on: fileFD)
        keepRoot = true
        keepFile = true
        return OpenedTarget(
            fileFD: fileFD,
            fileRealPath: verified.fileURL.path,
            canonicalRelativePath: verified.relativePath,
            pinnedRoot: pinnedRoot,
            isCaseSensitive: isCaseSensitive,
            library: library,
            requestedPath: relativePath,
            label: relativePath
        )
    }

    /// Intentionally strict standalone descriptor verification: requires `F_GETPATH` to match the
    /// canonicalized request path so symlink, firmlink, or hard-link indirection cannot pass
    /// validation, and returns the kernel-verified on-disk path spelling for `LoadedSTLMesh.fileURL`
    /// and subsequent `STLAssetWatcher` revalidation.
    private static func verifyStandaloneDescriptor(fd: Int32, canonicalPath: String, label: String) throws -> String {
        _ = try statRegularFile(fd: fd, label: label)
        guard let realPath = DocumentPathUtilities.realPathForFD(fd) else {
            throw STLMeshError.ioFailure("Could not verify canonical file path.")
        }
        let isCaseSensitive = Darwin.fpathconf(fd, _PC_CASE_SENSITIVE) == 1
        guard DocumentWritePathGuard.pathsMatch(realPath, canonicalPath, isCaseSensitive: isCaseSensitive) else {
            throw STLMeshError.pathTraversal(label)
        }
        guard isSTLExtension((realPath as NSString).pathExtension) else { throw STLMeshError.unsupportedFileType(label) }
        return realPath
    }

    private static func statRegularFile(fd: Int32, label: String) throws -> stat {
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            let code = errno
            throw STLMeshError.ioFailure(String(cString: strerror(code)))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw STLMeshError.notRegularFile(label) }
        return info
    }

    /// Refuse symlinks at every level, including ancestor directories, on both standalone
    /// and library loads so subsequent refreshes never follow symlinks. O_NONBLOCK lets us
    /// reject a FIFO by descriptor without waiting for a writer.
    private static func openModel(_ path: String, under directory: Int32 = AT_FDCWD, label: String) throws -> Int32 {
        var flags: Int32 = O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC
        if directory != AT_FDCWD { flags |= O_RESOLVE_BENEATH }
        let fd = LocalFileAccess.openat(directory, path, flags)
        guard fd < 0 else { return fd }
        let code = errno
        switch code {
        case ELOOP: throw STLMeshError.symlinkNotAllowed(label)
        case ENOENT: throw STLMeshError.fileNotFound(label)
        case EXDEV: throw STLMeshError.pathTraversal(label)
        case EISDIR, ENOTDIR, ENXIO, EOPNOTSUPP: throw STLMeshError.notRegularFile(label)
        default: throw STLMeshError.ioFailure(String(cString: strerror(code)))
        }
    }

    private static func verifyWithinRoot(
        fileFD: Int32,
        requestedPath: String,
        pinnedRoot: PinnedFileAccess.PinnedRoot,
        library: LibraryRecord,
        isCaseSensitive: Bool
    ) throws -> (relativePath: String, fileURL: URL) {
        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: pinnedRoot.fd),
              let currentRoot = DocumentPathUtilities.realPathForFD(pinnedRoot.fd),
              DocumentWritePathGuard.pathsMatch(currentRoot, pinnedRoot.realPath, isCaseSensitive: isCaseSensitive) else {
            throw STLMeshError.rootIdentityMismatch(libraryID: library.id)
        }
        guard let realFile = DocumentPathUtilities.realPathForFD(fileFD) else {
            throw STLMeshError.ioFailure("Could not verify canonical file path.")
        }
        guard let rel = DocumentPathUtilities.relativePath(fromRootRealPath: pinnedRoot.realPath, toFileRealPath: realFile, isCaseSensitive: isCaseSensitive),
              DocumentWritePathGuard.pathsMatch(rel, requestedPath, isCaseSensitive: isCaseSensitive) else {
            throw STLMeshError.pathTraversal(requestedPath)
        }
        let comps = LibraryFileSystem.pathComponents(rel)
        try enforceExclusions(relativePath: rel, components: comps, exclusions: library.exclusions, isCaseSensitive: isCaseSensitive)
        if DocumentPathUtilities.hasPackageAncestorOnDisk(realRelativePath: rel, pinnedRootRealPath: pinnedRoot.realPath, includeLeaf: false) {
            throw STLMeshError.excludedPath(rel)
        }
        guard isSTLExtension((rel as NSString).pathExtension) else { throw STLMeshError.unsupportedFileType(rel) }
        return (rel, URL(fileURLWithPath: realFile, isDirectory: false))
    }

    static func readBoundedData(
        fromFD fd: Int32,
        label: String,
        maxBytes: Int,
        afterReadChunk: () throws -> Void = {}
    ) throws -> Data {
        let info = try statRegularFile(fd: fd, label: label)
        if info.st_size > Int64(maxBytes) {
            throw STLMeshError.fileTooLarge(actualBytes: info.st_size, limitBytes: maxBytes)
        }
        try clearNonBlockingFlag(on: fd)

        var data = Data(capacity: min(Int(max(0, info.st_size)), maxBytes))
        var buffer = [UInt8](repeating: 0, count: readChunkBytes)
        while true {
            try Task.checkCancellation()
            let count = Darwin.read(fd, &buffer, readChunkBytes)
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw STLMeshError.ioFailure(String(cString: strerror(code)))
            }
            if count == 0 { return data }
            if count > maxBytes - data.count {
                throw STLMeshError.fileTooLarge(actualBytes: Int64(data.count) + Int64(count), limitBytes: maxBytes)
            }
            data.append(buffer, count: count)
            try afterReadChunk()
        }
    }

    private static func clearNonBlockingFlag(on fd: Int32) throws {
        let flags = Darwin.fcntl(fd, F_GETFL)
        guard flags >= 0 else {
            let code = errno
            throw STLMeshError.ioFailure(String(cString: strerror(code)))
        }
        if (flags & O_NONBLOCK) != 0, Darwin.fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) != 0 {
            let code = errno
            throw STLMeshError.ioFailure(String(cString: strerror(code)))
        }
    }

    private static func validateRelativePath(_ path: String) throws -> [String] {
        guard !path.isEmpty, path.utf8.count <= DocumentWritePathGuard.maxPathBytes,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !hasControlChars(path), !path.unicodeScalars.contains("\\"), path.unicodeScalars.first != "/", path.unicodeScalars.last != "/" else {
            throw STLMeshError.invalidPath("Invalid relative STL path.")
        }
        let comps = LibraryFileSystem.pathComponents(path)
        guard !comps.isEmpty, comps.count <= DocumentWritePathGuard.maxComponentCount else {
            throw STLMeshError.invalidPath("Path exceeds allowed depth.")
        }
        for comp in comps {
            if comp == ".." { throw STLMeshError.pathTraversal(path) }
            if comp.isEmpty || comp == "." || comp.utf8.count > DocumentWritePathGuard.maxComponentBytes {
                throw STLMeshError.invalidPath("Invalid path component.")
            }
        }
        if comps.contains(where: { $0.unicodeScalars.first == "." }) || DocumentPathUtilities.hasPackageAncestorComponent(comps, includeLeaf: false) {
            throw STLMeshError.excludedPath(path)
        }
        guard isSTLExtension((comps[comps.count - 1] as NSString).pathExtension) else {
            throw STLMeshError.unsupportedFileType(path)
        }
        return comps
    }

    private static func baseDocumentDirectory(_ docPath: String) throws -> [String] {
        guard !docPath.isEmpty else { return [] }
        guard !hasControlChars(docPath), !docPath.unicodeScalars.contains("\\"), docPath.unicodeScalars.first != "/", docPath.unicodeScalars.last != "/" else {
            throw STLMeshError.invalidPath("Invalid base document path.")
        }
        let comps = LibraryFileSystem.pathComponents(docPath)
        for comp in comps {
            if comp == ".." { throw STLMeshError.pathTraversal(docPath) }
            if comp.isEmpty || comp == "." { throw STLMeshError.invalidPath("Invalid base document path.") }
        }
        return Array(comps.dropLast())
    }

    static func enforceExclusions(relativePath: String, components: [String], exclusions: [String], isCaseSensitive: Bool) throws {
        do {
            try DocumentWritePathGuard.enforceExclusions(relativePath: relativePath, components: components, exclusions: exclusions, caseInsensitive: !isCaseSensitive)
        } catch {
            throw STLMeshError.excludedPath(relativePath)
        }
    }

    private static func isSTLExtension(_ ext: String) -> Bool { ext.lowercased() == "stl" }
    private static func hasControlChars(_ s: String) -> Bool { s.unicodeScalars.contains { $0.value <= 0x1F || $0.value == 0x7F } }
}
