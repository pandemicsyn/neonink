import Darwin
import Foundation

public enum LibraryCreation: Sendable {
    case note, folder

    /// UI hints use the writer's limits. The write still validates the entire path.
    package static let maximumNameBytes = DocumentWritePathGuard.maxComponentBytes

    package static func pathIsTooLong(directory: String, leaf: String) -> Bool {
        guard !directory.isEmpty else { return false }
        let components = LibraryFileSystem.pathComponents(directory)
        return directory.utf8.count + 1 + leaf.utf8.count > DocumentWritePathGuard.maxPathBytes
            || components.count >= DocumentWritePathGuard.maxComponentCount
            || components.contains { $0.utf8.count > maximumNameBytes }
    }

    /// Distinguish a skipped parent from a rejected name after an excluded-path error.
    package static func skipsFolder(_ directory: String, in library: LibraryRecord) -> Bool {
        guard !directory.isEmpty else { return false }
        let components = LibraryFileSystem.pathComponents(directory)
        if DocumentPathUtilities.hasPackageAncestorComponent(components, includeLeaf: true) { return true }
        let caseSensitive = try? library.rootURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        return PinnedFileAccess.isPathExcluded(relativePath: directory, exclusions: library.exclusions,
                                               isCaseSensitiveVolume: caseSensitive ?? false, isDirectory: true)
    }

    public func create(
        name: String, in directory: String, library: LibraryRecord, stateURL: URL, markdown: String = "", expectedParent: FilesystemIdentity? = nil,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.unicodeScalars.contains("/"), !trimmed.unicodeScalars.contains(":") else {
            throw DocumentWriteError.invalidPath(reason: "Enter one name without / or :.")
        }
        let format = DocumentFormat.from(fileExtension: (trimmed as NSString).pathExtension)
        let leaf = self == .note && format != .markdown ? trimmed + ".md" : trimmed
        let path = directory.isEmpty ? leaf : directory + "/" + leaf
        guard library.rootIdentity != nil else { throw DocumentWriteError.libraryUnavailable(libraryID: library.id) }

        switch self {
        case .note:
            _ = try Self.writeNote(path: path, markdown: markdown, library: library, stateURL: stateURL,
                                   expectedParent: expectedParent, reauthorize: reauthorize)
        case .folder:
            let components = try DocumentWritePathGuard.validateComponents(path: path)
            let current = try reauthorize()
            let root = try DocumentWritePathGuard.openPinnedRootDirectory(for: current)
            defer { root.close() }
            let lock = try LibraryMutationLock.acquire(root: root.identity, stateURL: stateURL, exclusive: false, timeout: 1)
            defer { close(lock) }
            try Self.verify(library, current, root.fd)
            try DocumentWritePathGuard.enforceExclusions(
                relativePath: path, components: components, exclusions: current.exclusions,
                caseInsensitive: DocumentWritePathGuard.isRootCaseInsensitive(rootFD: root.fd),
                isDirectory: true
            )
            guard let parent = try DocumentWritePathGuard.walkToParentDirectory(
                rootFD: root.fd, directoryComponents: Array(components.dropLast()), relativePath: path,
                createMissing: false, stopOnMissingForPreview: false
            ) else { throw DocumentWriteError.fileNotFound(path: directory) }
            defer { parent.close() }
            if let expectedParent, parent.identity != expectedParent {
                throw DocumentWriteError.ioFailure(operation: "parent_identity", errno: ESTALE)
            }

            let final = try reauthorize()
            let fresh = try DocumentWritePathGuard.reopenAndVerifyRoot(
                for: final, expectedCanonicalRoot: root.canonicalRootURL, expectedIdentity: root.identity
            )
            defer { fresh.close() }
            try Self.verify(library, final, fresh.fd)
            guard let checked = try DocumentWritePathGuard.walkToParentDirectory(
                rootFD: fresh.fd, directoryComponents: Array(components.dropLast()), relativePath: path,
                createMissing: false, stopOnMissingForPreview: false
            ) else { throw DocumentWriteError.fileNotFound(path: directory) }
            defer { checked.close() }
            guard checked.identity == parent.identity else { throw DocumentWriteError.fileNotFound(path: directory) }
            guard !LocalFileAccess.hasPlaceholder(in: checked.fd, named: leaf) else {
                throw DocumentWriteError.ioFailure(operation: "mkdirat", errno: EEXIST)
            }
            guard mkdirat(checked.fd, leaf, 0o755) == 0 else {
                throw DocumentWriteError.ioFailure(operation: "mkdirat", errno: errno)
            }
        }
        return path
    }

    /// Keep the new file's identity so naming it can't rename a replacement at the same path.
    package static func writeNote(
        path: String, markdown: String, library: LibraryRecord, stateURL: URL,
        expectedParent: FilesystemIdentity?, reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> DocumentWriteResult {
        let target = try DocumentWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        guard target.format == .markdown else { throw DocumentWriteError.invalidFileType(path: path) }
        return try PinnedDocumentWriteTransaction.execute(
            library: library, target: target, plan: .create(proposedBytes: Data(markdown.utf8)),
            transformExisting: { $0 }, preview: false, stateURL: stateURL, limits: .default,
            hooks: .none, allowMissingParents: false, expectedParent: expectedParent,
            validatePinnedRoot: verify, reauthorize: reauthorize
        )
    }

    /// Probe the actual directory without following links, creating parents or publishing a file.
    public static func existingNames(in directory: String, library: LibraryRecord, probeOnly: Bool = false) throws -> (identity: FilesystemIdentity, names: Set<String>) {
        let path = directory.isEmpty ? "Note.md" : directory + "/Note.md"
        let target = try DocumentWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        let root = try DocumentWritePathGuard.openPinnedRootDirectory(for: library)
        defer { root.close() }
        try verify(library, library, root.fd)
        guard let parent = try DocumentWritePathGuard.walkToParentDirectory(
            rootFD: root.fd, target: target, createMissing: false, stopOnMissingForPreview: false
        ) else { throw DocumentWriteError.fileNotFound(path: directory) }
        defer { parent.close() }
        guard faccessat(parent.fd, ".", W_OK | X_OK, 0) == 0 else {
            throw DocumentWriteError.ioFailure(operation: "faccessat", errno: errno)
        }
        if probeOnly { return (parent.identity, []) }
        let fd = dup(parent.fd)
        guard fd >= 0, let stream = fdopendir(fd) else {
            let code = errno
            if fd >= 0 { close(fd) }
            throw DocumentWriteError.ioFailure(operation: "fdopendir", errno: code)
        }
        defer { closedir(stream) }
        return (parent.identity, try readNames(parentFD: parent.fd) { readdir(stream) })
    }

    static func readNames(parentFD: Int32, next: () -> UnsafeMutablePointer<dirent>?) throws -> Set<String> {
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = next() else {
                guard errno == 0 else { throw DocumentWriteError.ioFailure(operation: "readdir", errno: errno) }
                return names
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { raw in
                String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            }
            names.insert(name.lowercased())
            if let logical = ICloudDrive.logicalName(forPlaceholder: name),
               LocalFileAccess.hasPlaceholder(in: parentFD, named: logical) {
                names.insert(logical.lowercased())
            }
        }
    }

    static func verify(_ original: LibraryRecord, _ current: LibraryRecord, _ fd: Int32) throws {
        guard original.id == current.id, original.rootPath == current.rootPath,
              original.exclusions == current.exclusions, current.rootIdentity != nil,
              (try? current.rootURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isPackageKey])).map({
                  $0.isSymbolicLink == false && $0.isPackage != true
              }) == true else { throw DocumentWriteError.rootIdentityChanged(libraryID: original.id) }
        try PinnedRootIdentityGuard.verifyBoundRootIdentity(
            callerLibrary: original, authorizedLibrary: current, pinnedRootFD: fd, expectedLibraryID: original.id
        )
    }
}
