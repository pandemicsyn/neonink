import Darwin
import Foundation

/// Decoded STL mesh paired with its canonical path and stable SHA-256 content revision for cache invalidation.
public struct LoadedSTLMesh: Equatable, Sendable {
    public let mesh: STLMesh
    public let fileURL: URL
    public let canonicalRelativePath: String?
    public let fileSizeBytes: Int64
    public let contentRevision: String

    public init(mesh: STLMesh, fileURL: URL, canonicalRelativePath: String?, fileSizeBytes: Int64, contentRevision: String) {
        self.mesh = mesh
        self.fileURL = fileURL
        self.canonicalRelativePath = canonicalRelativePath
        self.fileSizeBytes = fileSizeBytes
        self.contentRevision = contentRevision
    }
}

/// Safe, off-main STL loader for standalone user-selected URLs and library-relative files.
public enum STLMeshLoader {
    static let readChunkBytes = 64 * 1024

    /// Recognize local model links before the normal document and external URL handlers.
    public static func isLocalSTLReference(_ reference: String) -> Bool {
        guard let path = localPath(in: reference) else { return false }
        let leaf = path.split(separator: "/", omittingEmptySubsequences: false).last.map(decodeSegment) ?? path
        return isSTLExtension((leaf as NSString).pathExtension)
    }

    private static func decodeSegment(_ raw: Substring) -> String {
        raw.removingPercentEncoding ?? String(raw)
    }

    private static func localPath(in reference: String) -> String? {
        let path = String(reference.trimmingCharacters(in: .whitespacesAndNewlines).prefix { $0 != "#" && $0 != "?" })
        guard !path.isEmpty, path.utf8.count <= MCPWritePathGuard.maxPathBytes,
              !hasControlChars(path), !path.hasPrefix("//"), !path.hasSuffix("/"),
              !path.prefix(while: { $0 != "/" }).contains(":") else { return nil }
        return path
    }

    /// Split before decoding so a percent escape cannot introduce an extra path component.
    public static func resolveRelativePath(reference: String, relativeToDocumentPath documentRelativePath: String) throws -> String {
        guard let path = localPath(in: reference) else { throw STLMeshError.invalidPath("Invalid STL reference.") }
        var stack = path.hasPrefix("/") ? [] : try baseDocumentDirectory(documentRelativePath)
        let relative = path.hasPrefix("/") ? path.dropFirst() : path[...]
        for raw in relative.split(separator: "/", omittingEmptySubsequences: false) {
            let segment = decodeSegment(raw)
            guard !segment.isEmpty, !hasControlChars(segment),
                  !segment.contains("/"), !segment.contains("\\") else {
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
    @concurrent
    public static func load(standaloneURL: URL, limits: STLMeshLimits = .default) async throws -> LoadedSTLMesh {
        try Task.checkCancellation()
        guard standaloneURL.isFileURL, ["", "localhost"].contains(standaloneURL.host?.lowercased() ?? "") else {
            throw STLMeshError.invalidPath("Choose a local file.")
        }
        let rawPath = standaloneURL.path
        guard !rawPath.isEmpty, rawPath.utf8.count <= MCPWritePathGuard.maxPathBytes,
              !hasControlChars(rawPath), !rawPath.hasSuffix("/") else {
            throw STLMeshError.invalidPath("Invalid standalone STL path.")
        }
        guard let (canonicalPath, _) = MCPFileAccess.authorizedCanonicalRootComponents(for: rawPath) else {
            throw STLMeshError.pathTraversal(standaloneURL.lastPathComponent)
        }
        let fileName = (rawPath as NSString).lastPathComponent
        guard isSTLExtension((fileName as NSString).pathExtension) else {
            throw STLMeshError.unsupportedFileType(fileName)
        }

        let fd = try openModel(canonicalPath, label: fileName)
        defer { _ = Darwin.close(fd) }
        let data = try readBoundedData(fromFD: fd, label: fileName, maxBytes: limits.maxFileBytes)
        let url = URL(fileURLWithPath: canonicalPath, isDirectory: false)
        return try finishLoad(data: data, fileURL: url, relativePath: nil, limits: limits)
    }

    /// Loads and decodes a library-relative `.stl` file off the main actor, enforcing root identity,
    /// exclusions, package policy, symlink rejection, path traversal, and byte/triangle limits.
    @concurrent
    public static func load(relativePath: String, in library: LibraryRecord, limits: STLMeshLimits = .default) async throws -> LoadedSTLMesh {
        try Task.checkCancellation()
        let components = try validateRelativePath(relativePath)

        let pinnedRoot: MCPFileAccess.PinnedRoot
        do { pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library) }
        catch { throw STLMeshError.libraryUnavailable(libraryID: library.id) }
        defer { pinnedRoot.close() }

        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: pinnedRoot.fd) else {
            throw STLMeshError.rootIdentityMismatch(libraryID: library.id)
        }
        let isCaseSensitive = pinnedRoot.isCaseSensitiveVolume && !MCPWritePathGuard.isRootCaseInsensitive(rootFD: pinnedRoot.fd)
        try enforceExclusions(relativePath: relativePath, components: components, exclusions: library.exclusions, isCaseSensitive: isCaseSensitive)

        let fileFD = try openModel(relativePath, under: pinnedRoot.fd, label: relativePath)
        defer { _ = Darwin.close(fileFD) }

        func verifyLocation() throws -> (relativePath: String, fileURL: URL) {
            try verifyWithinRoot(fileFD: fileFD, requestedPath: relativePath, pinnedRoot: pinnedRoot,
                                 library: library, isCaseSensitive: isCaseSensitive)
        }
        _ = try verifyLocation()
        let data = try readBoundedData(fromFD: fileFD, label: relativePath, maxBytes: limits.maxFileBytes)
        let verified = try verifyLocation()
        return try finishLoad(data: data, fileURL: verified.fileURL, relativePath: verified.relativePath, limits: limits)
    }

    // MARK: - Helpers

    private static func finishLoad(data: Data, fileURL: URL, relativePath: String?, limits: STLMeshLimits) throws -> LoadedSTLMesh {
        LoadedSTLMesh(
            mesh: try STLMeshDecoder.decode(data, limits: limits),
            fileURL: fileURL,
            canonicalRelativePath: relativePath,
            fileSizeBytes: Int64(data.count),
            contentRevision: DocumentRevisionHasher.sha256Hex(data: data)
        )
    }

    /// Refuse symlinks at every level, including ancestor directories, on both standalone
    /// and library loads so subsequent refreshes never follow symlinks. O_NONBLOCK lets us
    /// reject a FIFO by descriptor without waiting for a writer.
    private static func openModel(_ path: String, under directory: Int32 = AT_FDCWD, label: String) throws -> Int32 {
        let fd = Darwin.openat(directory, path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd < 0 else { return fd }
        let code = errno
        switch code {
        case ELOOP: throw STLMeshError.symlinkNotAllowed(label)
        case ENOENT: throw STLMeshError.fileNotFound(label)
        case EISDIR, ENOTDIR, ENXIO, EOPNOTSUPP: throw STLMeshError.notRegularFile(label)
        default: throw STLMeshError.ioFailure(String(cString: strerror(code)))
        }
    }

    private static func verifyWithinRoot(
        fileFD: Int32,
        requestedPath: String,
        pinnedRoot: MCPFileAccess.PinnedRoot,
        library: LibraryRecord,
        isCaseSensitive: Bool
    ) throws -> (relativePath: String, fileURL: URL) {
        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(library.rootIdentity, pinnedRootFD: pinnedRoot.fd),
              let currentRoot = MCPFileAccess.realPathForFD(pinnedRoot.fd),
              MCPWritePathGuard.pathsMatch(currentRoot, pinnedRoot.realPath, isCaseSensitive: isCaseSensitive) else {
            throw STLMeshError.rootIdentityMismatch(libraryID: library.id)
        }
        guard let realFile = MCPFileAccess.realPathForFD(fileFD) else {
            throw STLMeshError.ioFailure("Could not verify canonical file path.")
        }
        guard let rel = MCPFileAccess.relativePath(fromRootRealPath: pinnedRoot.realPath, toFileRealPath: realFile, isCaseSensitive: isCaseSensitive),
              MCPWritePathGuard.pathsMatch(rel, requestedPath, isCaseSensitive: isCaseSensitive) else {
            throw STLMeshError.pathTraversal(requestedPath)
        }
        let comps = rel.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        try enforceExclusions(relativePath: rel, components: comps, exclusions: library.exclusions, isCaseSensitive: isCaseSensitive)
        if MCPFileAccess.hasPackageAncestorOnDisk(realRelativePath: rel, pinnedRootRealPath: pinnedRoot.realPath, includeLeaf: false) {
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
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0 else {
            let code = errno
            throw STLMeshError.ioFailure(String(cString: strerror(code)))
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw STLMeshError.notRegularFile(label) }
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
        guard !path.isEmpty, path.utf8.count <= MCPWritePathGuard.maxPathBytes,
              !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !hasControlChars(path), !path.contains("\\"), !path.hasPrefix("/"), !path.hasSuffix("/") else {
            throw STLMeshError.invalidPath("Invalid relative STL path.")
        }
        let comps = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !comps.isEmpty, comps.count <= MCPWritePathGuard.maxComponentCount else {
            throw STLMeshError.invalidPath("Path exceeds allowed depth.")
        }
        for comp in comps {
            if comp == ".." { throw STLMeshError.pathTraversal(path) }
            if comp.isEmpty || comp == "." || comp.utf8.count > MCPWritePathGuard.maxComponentBytes {
                throw STLMeshError.invalidPath("Invalid path component.")
            }
        }
        if comps.contains(where: { $0.hasPrefix(".") }) || MCPFileAccess.hasPackageAncestorComponent(comps, includeLeaf: false) {
            throw STLMeshError.excludedPath(path)
        }
        guard isSTLExtension((comps[comps.count - 1] as NSString).pathExtension) else {
            throw STLMeshError.unsupportedFileType(path)
        }
        return comps
    }

    private static func baseDocumentDirectory(_ docPath: String) throws -> [String] {
        guard !docPath.isEmpty else { return [] }
        guard !hasControlChars(docPath), !docPath.contains("\\"), !docPath.hasPrefix("/"), !docPath.hasSuffix("/") else {
            throw STLMeshError.invalidPath("Invalid base document path.")
        }
        let comps = docPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for comp in comps {
            if comp == ".." { throw STLMeshError.pathTraversal(docPath) }
            if comp.isEmpty || comp == "." { throw STLMeshError.invalidPath("Invalid base document path.") }
        }
        return Array(comps.dropLast())
    }

    static func enforceExclusions(relativePath: String, components: [String], exclusions: [String], isCaseSensitive: Bool) throws {
        do {
            try MCPWritePathGuard.enforceExclusions(relativePath: relativePath, components: components, exclusions: exclusions, caseInsensitive: !isCaseSensitive)
        } catch {
            throw STLMeshError.excludedPath(relativePath)
        }
    }

    private static func isSTLExtension(_ ext: String) -> Bool { ext.lowercased() == "stl" }
    private static func hasControlChars(_ s: String) -> Bool { s.unicodeScalars.contains { $0.value <= 0x1F || $0.value == 0x7F } }
}
