import Darwin
import Foundation

public enum LibraryCreation: Sendable {
    case note, folder

    public func create(
        name: String, in directory: String, library: LibraryRecord, stateURL: URL,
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
            let target = try DocumentWritePathGuard.validateTargetSyntaxAndFormat(path: path)
            _ = try PinnedDocumentWriteTransaction.execute(
                library: library, target: target, plan: .create(proposedBytes: Data()),
                transformExisting: { $0 }, preview: false, stateURL: stateURL, limits: .default,
                hooks: .none, allowMissingParents: false,
                validatePinnedRoot: Self.verify, reauthorize: reauthorize
            )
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
            guard mkdirat(checked.fd, leaf, 0o755) == 0 else {
                throw DocumentWriteError.ioFailure(operation: "mkdirat", errno: errno)
            }
        }
        return path
    }

    private static func verify(_ original: LibraryRecord, _ current: LibraryRecord, _ fd: Int32) throws {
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
