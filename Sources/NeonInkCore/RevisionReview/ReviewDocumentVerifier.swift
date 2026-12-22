import Foundation

/// Reason why a review document could not be verified on disk.
/// Cases intentionally omit host filesystem paths to prevent path leakage in UI errors.
public enum ReviewDocumentVerificationFailure: Equatable, Hashable, Sendable {
    case cancelled
    case libraryMismatch
    case libraryUnavailable
    case invalidPath
    case excludedPath
    case unsupportedFileType
    case symlinkNotAllowed
    case notRegularFile
    case documentNotFound
    case canonicalPathMismatch
    case unreadableDocument
}

/// Outcome of verifying a library document's live bytes and canonical identity on disk.
public enum ReviewDocumentVerificationResult: Equatable, Sendable {
    case matches(revision: String, canonicalPath: String)
    case staleOnDisk(liveRevision: String, canonicalPath: String)
    case unavailable(ReviewDocumentVerificationFailure)
}

/// Pinned-root, symlink-proof, exclusion- and package-enforcing disk verifier for human
/// revision review and approval flows.
///
/// Backed by `PinnedFileAccess.openPinnedRoot` and `PinnedFileAccess.hashFileWithCanonicalPathUnderPinnedRoot`
/// with no MCP agent grant requirements.
public enum ReviewDocumentVerifier {
    /// Verifies that `documentID` inside `library` still resolves through a pinned, non-symlinked
    /// library root (allowing verified macOS top-level system aliases such as `/tmp` and `/var`)
    /// to an unexcluded, non-package, non-symlink regular Markdown or HTML document whose
    /// canonical on-disk relative path matches `documentID.relativePath`, and compares its live
    /// SHA-256 content revision against `expectedRevision`.
    public static func verify(
        documentID: DocumentID,
        in library: LibraryRecord,
        expectedRevision: String
    ) -> ReviewDocumentVerificationResult {
        if Task.isCancelled {
            return .unavailable(.cancelled)
        }

        guard documentID.libraryID == library.id else {
            return .unavailable(.libraryMismatch)
        }

        let relativePath = documentID.relativePath
        guard !relativePath.contains("\\") else {
            return .unavailable(.invalidPath)
        }

        do {
            _ = try PinnedFileAccess.validateDocumentPath(relativePath, exclusions: library.exclusions)
        } catch let readError as DocumentReadError {
            return .unavailable(mapReadError(readError))
        } catch {
            return .unavailable(.invalidPath)
        }

        let pinnedRoot: PinnedFileAccess.PinnedRoot
        do {
            pinnedRoot = try PinnedFileAccess.openPinnedRoot(for: library)
        } catch {
            return .unavailable(.libraryUnavailable)
        }
        defer { pinnedRoot.close() }

        if Task.isCancelled {
            return .unavailable(.cancelled)
        }

        guard PinnedRootIdentityGuard.matchesBoundRootIdentity(
            library.rootIdentity,
            pinnedRootFD: pinnedRoot.fd
        ) else {
            return .unavailable(.libraryUnavailable)
        }

        let hashed: (revision: String, canonicalPath: String)
        do {
            hashed = try PinnedFileAccess.hashFileWithCanonicalPathUnderPinnedRoot(
                pinnedRoot: pinnedRoot,
                library: library,
                path: relativePath
            )
        } catch let readError as DocumentReadError {
            if Task.isCancelled {
                return .unavailable(.cancelled)
            }
            return .unavailable(mapReadError(readError))
        } catch {
            if Task.isCancelled {
                return .unavailable(.cancelled)
            }
            return .unavailable(.unreadableDocument)
        }

        if Task.isCancelled {
            return .unavailable(.cancelled)
        }

        let expectedCanonicalPath = relativePath.precomposedStringWithCanonicalMapping
        guard hashed.canonicalPath == expectedCanonicalPath else {
            return .unavailable(.canonicalPathMismatch)
        }

        if hashed.revision == expectedRevision {
            return .matches(revision: hashed.revision, canonicalPath: hashed.canonicalPath)
        }
        return .staleOnDisk(liveRevision: hashed.revision, canonicalPath: hashed.canonicalPath)
    }

    private static func mapReadError(_ error: DocumentReadError) -> ReviewDocumentVerificationFailure {
        switch error {
        case .invalidPath:
            return .invalidPath
        case .excludedPath:
            return .excludedPath
        case .unsupportedFileType:
            return .unsupportedFileType
        case .symlinkNotAllowed:
            return .symlinkNotAllowed
        case .notRegularFile:
            return .notRegularFile
        case .documentNotFound:
            return .documentNotFound
        case .libraryUnavailable:
            return .libraryUnavailable
        case .unreadableDocument,
             .fileTooLarge,
             .invalidUTF8,
             .invalidSectionID,
             .staleRevision,
             .unsupportedOperation:
            return .unreadableDocument
        }
    }
}
