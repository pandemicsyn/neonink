import Foundation

/// Safe, atomic, revision-checked save service for human Markdown edits in Neon Ink.
///
/// Reuses `MCPWriteService`'s pinned-descriptor root/parent verification, atomic staging/fsync/rename,
/// canonical on-disk filename preservation, and outside-library `MCPWriteFileLock` (derived from
/// `stateURL`) so human saves and MCP agent writes strictly serialize on the exact same document lock.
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
public enum HumanMarkdownSaveService {
    /// Atomically saves `data` to an existing Markdown document using `MCPWriteLimits.default`.
    public static func save(
        library: LibraryRecord,
        path: String,
        expectedRevision: String,
        data: Data,
        stateURL: URL,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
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
        limits: MCPWriteLimits,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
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
        limits: MCPWriteLimits,
        hooks: MCPWriteHooks,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        // 1. Pure in-memory request validation (zero library metadata or filesystem touches).
        if data.count > limits.maxInputBytes {
            throw MCPWriteError.inputTooLarge(actualBytes: data.count, limitBytes: limits.maxInputBytes)
        }

        guard String(data: data, encoding: .utf8) != nil else {
            throw MCPWriteError.invalidOperation(reason: "Markdown payload must be valid UTF-8.")
        }

        let target = try MCPWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        guard target.format == .markdown else {
            throw MCPWriteError.invalidOperation(reason: "Human Markdown save only supports Markdown files.")
        }

        guard isValidSHA256Hex(expectedRevision) else {
            throw MCPWriteError.invalidOperation(
                reason: "expectedRevision must be a 64-character lowercase SHA-256 hex digest."
            )
        }

        // 2. Execute through the shared pinned-descriptor, lock-serialized atomic mutation transaction.
        return try MCPWriteService.executeMutation(
            library: library,
            target: target,
            plan: .replaceExisting(
                expectedRevision: expectedRevision,
                mutation: .replaceExactMarkdownBytes(data: data)
            ),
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

    private static func isValidSHA256Hex(_ revision: String) -> Bool {
        let utf8 = revision.utf8
        guard utf8.count == 64 else {
            return false
        }
        for byte in utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39 // '0'...'9'
            let isLowerHex = byte >= 0x61 && byte <= 0x66 // 'a'...'f'
            guard isDigit || isLowerHex else {
                return false
            }
        }
        return true
    }
}
