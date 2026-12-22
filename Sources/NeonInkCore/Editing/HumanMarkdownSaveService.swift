import Foundation

/// Safe, atomic, revision-checked save service for human Markdown edits in Neon Ink.
///
/// Uses the shared neutral `PinnedDocumentWriteTransaction` for pinned-descriptor root/parent
/// verification, atomic staging/fsync/rename, canonical on-disk filename preservation, and the
/// outside-library `DocumentWriteFileLock` (derived from `stateURL`) so human saves and MCP agent
/// writes strictly serialize on the exact same document lock without routing human saves through
/// `MCPWriteService`.
///
/// Save contract:
/// - Existing Markdown files only (never creates new files, directories, or follows symlinks; rejects HTML and non-Markdown files).
/// - Requires an explicit 64-character lowercase SHA-256 `expectedRevision` matching the current bytes on disk;
///   conflicts rather than overwriting newer human, agent, or external edits.
/// - Writes the exact requested valid UTF-8 `data` bytes verbatim, preserving UTF-8 BOM, CRLF/LF/CR/mixed line endings,
///   and trailing newline choices without normalization.
/// - No partial previews (`preview` is always `false`).
/// - Rechecks library registration/authorization, current root identity, and exclusions via `reauthorize`
///   before locking, under lock, and immediately before atomic commit.
/// - Works for private libraries independent of MCP grants and never enqueues human saves into `MCPReviewQueue`.
/// - Returns the committed file's exact `(st_dev, st_ino)` in `DocumentWriteResult.filesystemIdentity`,
///   captured directly from the open descriptor inside the lock so a subsequent competing save cannot
///   substitute another file's identity.
public enum HumanMarkdownSaveService {
    /// Atomically saves `data` to an existing Markdown document using `DocumentWriteLimits.default`.
    public static func save(
        library: LibraryRecord,
        path: String,
        expectedRevision: String,
        data: Data,
        stateURL: URL,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> DocumentWriteResult {
        try save(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            data: data,
            stateURL: stateURL,
            limits: .default,
            reauthorize: reauthorize
        )
    }

    /// Atomically saves `data` to an existing Markdown document with explicit `limits`.
    public static func save(
        library: LibraryRecord,
        path: String,
        expectedRevision: String,
        data: Data,
        stateURL: URL,
        limits: DocumentWriteLimits,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> DocumentWriteResult {
        try saveInternal(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            data: data,
            stateURL: stateURL,
            limits: limits,
            hooks: .none,
            reauthorize: reauthorize
        )
    }

    static func saveInternal(
        library: LibraryRecord,
        path: String,
        expectedRevision: String,
        data: Data,
        stateURL: URL,
        limits: DocumentWriteLimits,
        hooks: DocumentWriteHooks,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> DocumentWriteResult {
        // 1. Pure in-memory request validation (zero library metadata or filesystem touches).
        if data.count > limits.maxInputBytes {
            throw DocumentWriteError.inputTooLarge(actualBytes: data.count, limitBytes: limits.maxInputBytes)
        }

        guard UTF8Validation.isValid(data) else {
            throw DocumentWriteError.invalidOperation(reason: "Markdown payload must be valid UTF-8.")
        }

        let target = try DocumentWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        guard target.format == .markdown else {
            throw DocumentWriteError.invalidOperation(reason: "Human Markdown save only supports Markdown files.")
        }

        guard DocumentRevisionHasher.isValidRevision(expectedRevision) else {
            throw DocumentWriteError.invalidOperation(
                reason: "expectedRevision must be a 64-character lowercase SHA-256 hex digest."
            )
        }

        // 2. Execute through the shared neutral pinned-descriptor, lock-serialized atomic transaction.
        return try PinnedDocumentWriteTransaction.execute(
            library: library,
            target: target,
            plan: .replaceExisting(
                expectedRevision: expectedRevision,
                operation: .replaceDocument,
                inputByteCount: data.count
            ),
            transformExisting: { _ in data },
            preview: false,
            stateURL: stateURL,
            limits: limits,
            hooks: hooks,
            validatePinnedRoot: { callerLibrary, authorizedLibrary, rootFD in
                try PinnedRootIdentityGuard.verifyBoundRootIdentity(
                    callerLibrary: callerLibrary,
                    authorizedLibrary: authorizedLibrary,
                    pinnedRootFD: rootFD,
                    expectedLibraryID: callerLibrary.id
                )
            },
            reauthorize: reauthorize
        )
    }
}
