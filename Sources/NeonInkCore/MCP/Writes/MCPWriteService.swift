import Darwin
import Foundation

struct MCPWriteHooks: Sendable {
    var afterLockAcquired: (@Sendable () throws -> Void)?
    var beforeCommitReauthorize: (@Sendable () throws -> Void)?
    var afterTempFileWriteBeforeSync: (@Sendable () throws -> Void)?
    var beforeAtomicRename: (@Sendable () throws -> Void)?

    static let none = MCPWriteHooks()
}

enum ExistingDocumentMutation: Sendable {
    case replaceMarkdownSection(
        sectionID: String,
        content: String
    )
    case replaceHTMLDocument(content: String)
    case replaceExactMarkdownBytes(data: Data)

    var operation: MCPWriteOperation {
        switch self {
        case .replaceMarkdownSection:
            return .replaceSection
        case .replaceHTMLDocument, .replaceExactMarkdownBytes:
            return .replaceDocument
        }
    }

    var inputByteCount: Int {
        switch self {
        case .replaceMarkdownSection(_, let content),
             .replaceHTMLDocument(let content):
            return content.utf8.count
        case .replaceExactMarkdownBytes(let data):
            return data.count
        }
    }
}

enum WriteMutationPlan: Sendable {
    case create(content: String)
    case replaceExisting(expectedRevision: String, mutation: ExistingDocumentMutation)

    var operation: MCPWriteOperation {
        switch self {
        case .create:
            return .create
        case .replaceExisting(_, let mutation):
            return mutation.operation
        }
    }

    var isCreate: Bool {
        if case .create = self { return true }
        return false
    }

    var expectedRevision: String? {
        switch self {
        case .create:
            return nil
        case .replaceExisting(let expectedRevision, _):
            return expectedRevision
        }
    }

    var inputByteCount: Int {
        switch self {
        case .create(let content):
            return content.utf8.count
        case .replaceExisting(_, let mutation):
            return mutation.inputByteCount
        }
    }
}

/// Safe, atomic, revision-checked write service for Neon Ink's MCP server.
///
/// Write contract:
/// - `expectedRevision == nil`, `sectionID == nil`: create-only (Markdown or HTML, never clobbers).
/// - `expectedRevision != nil`, `sectionID != nil`: Markdown section replacement including heading,
///   preserving all untouched bytes verbatim and preserving line endings.
/// - `expectedRevision != nil`, `sectionID == nil`: complete HTML document replacement only.
///
/// Concurrency and residual-race model:
/// - Cooperating writers sharing the same outside-library lock directory (`stateURL`) are strictly
///   serialized via an in-process mutex + kernel BSD exclusive lock (`O_EXLOCK`, interoperable with `flock(2)`).
/// - Immediately after lock acquisition—before reading target bytes, creating missing directories, or
///   staging temporary files—the service reauthorizes, verifies the pinned root identity, and enforces
///   updated exclusions so writers that waited on a lock never mutate a revoked, excluded, or swapped library.
/// - Slow temporary file staging, `fsync`, and `close` complete *before* final pre-commit reauthorization,
///   fresh `O_NOFOLLOW` root/parent identity and exclusion verification, and target byte revalidation so
///   the final check runs as close to the atomic rename syscall as possible.
/// - For non-cooperating external writers (e.g. another editor saving directly to disk without acquiring
///   Neon Ink's lock):
///   - Create mode (`expectedRevision == nil`) uses atomic no-clobber `renameatx_np(..., RENAME_EXCL)`
///     (with `linkat` fallback), preventing clobbering at the kernel level.
///   - Edit mode (`expectedRevision != nil`) has an unavoidable, narrow POSIX residual TOCTOU window
///     between the final post-staging byte revalidation and `renameat` because POSIX/macOS has no
///     content-hash compare-and-swap rename. Performing staging and `fsync` before final revalidation
///     keeps this residual window minimal (as noted in `docs/architecture.md`).
public enum MCPWriteService {
    private static let maxSectionIDBytes = 1024

    /// Returns the outside-library lock directory derived from the app `stateURL`.
    public static func lockDirectoryURL(stateURL: URL) -> URL {
        MCPWriteLockDirectory.lockDirectoryURL(stateURL: stateURL)
    }

    /// Applies or previews a write using the default outside-library lock directory and safety limits.
    public static func apply(
        library: LibraryRecord,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        try apply(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            content: content,
            sectionID: sectionID,
            preview: preview,
            stateURL: nil,
            limits: .default,
            resolveSection: resolveSection,
            reauthorize: reauthorize
        )
    }

    /// Applies or previews a write with explicit outside-library `stateURL` and `limits`.
    public static func apply(
        library: LibraryRecord,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        stateURL: URL?,
        limits: MCPWriteLimits = .default,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        try applyInternal(
            library: library,
            path: path,
            expectedRevision: expectedRevision,
            content: content,
            sectionID: sectionID,
            preview: preview,
            stateURL: stateURL,
            limits: limits,
            hooks: .none,
            resolveSection: resolveSection,
            reauthorize: reauthorize
        )
    }

    static func applyInternal(
        library: LibraryRecord,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        stateURL: URL?,
        limits: MCPWriteLimits,
        hooks: MCPWriteHooks,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        // 1. Pure in-memory request validation (zero library metadata or filesystem touches).
        let contentByteCount = content.utf8.count
        if contentByteCount > limits.maxInputBytes {
            throw MCPWriteError.inputTooLarge(actualBytes: contentByteCount, limitBytes: limits.maxInputBytes)
        }

        let target = try MCPWritePathGuard.validateTargetSyntaxAndFormat(path: path)
        let operation = try validateContract(
            format: target.format,
            expectedRevision: expectedRevision,
            sectionID: sectionID
        )

        let plan: WriteMutationPlan
        switch operation {
        case .create:
            plan = .create(content: content)
        case .replaceSection:
            guard let expectedRevision, let sectionID else {
                throw MCPWriteError.invalidOperation(reason: "Markdown edits require expected_revision and section_id.")
            }
            plan = .replaceExisting(
                expectedRevision: expectedRevision,
                mutation: .replaceMarkdownSection(
                    sectionID: sectionID,
                    content: content
                )
            )
        case .replaceDocument:
            guard let expectedRevision, target.format == .html else {
                throw MCPWriteError.invalidOperation(
                    reason: "Markdown edits require section_id; full-file replacement is only supported for HTML."
                )
            }
            plan = .replaceExisting(
                expectedRevision: expectedRevision,
                mutation: .replaceHTMLDocument(content: content)
            )
        }

        return try executeMutation(
            library: library,
            target: target,
            plan: plan,
            preview: preview,
            stateURL: stateURL,
            limits: limits,
            hooks: hooks,
            resolveSection: resolveSection,
            reauthorize: reauthorize
        )
    }

    /// Shared pinned-descriptor, lock-serialized, atomic write transaction used by both
    /// `MCPWriteService` and `HumanMarkdownSaveService`.
    static func executeMutation(
        library: LibraryRecord,
        target: ValidatedWriteTarget,
        plan: WriteMutationPlan,
        preview: Bool,
        stateURL: URL?,
        limits: MCPWriteLimits,
        hooks: MCPWriteHooks,
        resolveSection: @Sendable (Data, String) throws -> Range<Int> = { _, _ in
            throw MCPWriteError.invalidOperation(reason: "Section resolver is required for Markdown section edits.")
        },
        validatePinnedRoot: (@Sendable (LibraryRecord, LibraryRecord, Int32) throws -> Void)? = nil,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> MCPWriteResult {
        let inputByteCount = plan.inputByteCount
        if inputByteCount > limits.maxInputBytes {
            throw MCPWriteError.inputTooLarge(actualBytes: inputByteCount, limitBytes: limits.maxInputBytes)
        }

        if case .replaceExisting(_, .replaceExactMarkdownBytes) = plan {
            guard !preview else {
                throw MCPWriteError.invalidOperation(reason: "Human Markdown save does not support preview mode.")
            }
            guard target.format == .markdown else {
                throw MCPWriteError.invalidOperation(reason: "Human Markdown save only supports Markdown files.")
            }
        }

        let operation = plan.operation
        let expectedRevision = plan.expectedRevision

        // 2. Authorize BEFORE inspecting library exclusions or probing the root directory
        // so private/revoked roots never leak exclusions or filesystem metadata.
        let initialAuthorizedLibrary = try reauthorize()
        guard initialAuthorizedLibrary.id == library.id else {
            throw MCPWriteError.rootIdentityChanged(libraryID: library.id)
        }

        // 3. Pin the library root directory FD and verify caller's LibraryRecord matches the authorized root.
        let initialRoot = try MCPWritePathGuard.openPinnedRootDirectory(for: initialAuthorizedLibrary)
        defer { initialRoot.close() }

        let callerRoot = try MCPWritePathGuard.reopenAndVerifyRoot(
            for: library,
            expectedCanonicalRoot: initialRoot.canonicalRootURL,
            expectedIdentity: initialRoot.identity
        )
        callerRoot.close()

        try validatePinnedRoot?(library, initialAuthorizedLibrary, initialRoot.fd)

        let rootCaseInsensitive = MCPWritePathGuard.isRootCaseInsensitive(rootFD: initialRoot.fd)
        try MCPWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: library.exclusions,
            caseInsensitive: rootCaseInsensitive
        )
        try MCPWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: initialAuthorizedLibrary.exclusions,
            caseInsensitive: rootCaseInsensitive
        )

        // 4. Preview path: zero mutations, zero locks, zero temp files, zero directory creation.
        if preview {
            return try runPreview(
                libraryID: library.id,
                root: initialRoot,
                exclusions: initialAuthorizedLibrary.exclusions,
                caseInsensitive: rootCaseInsensitive,
                target: target,
                plan: plan,
                limits: limits,
                resolveSection: resolveSection
            )
        }

        // 5. Commit path: serialize cooperating threads and processes via outside-library lock.
        let fileLock = try MCPWriteFileLock.acquire(
            rootIdentity: initialRoot.identity,
            relativePath: target.relativePath,
            stateURL: stateURL,
            timeoutSeconds: limits.lockTimeoutSeconds
        )
        defer { fileLock.release() }

        try hooks.afterLockAcquired?()

        // 5b. Post-lock gate BEFORE reading target bytes, creating directories, or staging temp files:
        // reauthorize, verify the pinned root identity, and re-enforce exclusions in case state changed
        // while waiting for the lock.
        let lockedAuthorizedLibrary = try reauthorize()
        guard lockedAuthorizedLibrary.id == library.id else {
            throw MCPWriteError.rootIdentityChanged(libraryID: library.id)
        }

        let lockedRoot = try MCPWritePathGuard.reopenAndVerifyRoot(
            for: lockedAuthorizedLibrary,
            expectedCanonicalRoot: initialRoot.canonicalRootURL,
            expectedIdentity: initialRoot.identity
        )
        do {
            try validatePinnedRoot?(library, lockedAuthorizedLibrary, lockedRoot.fd)
        } catch {
            lockedRoot.close()
            throw error
        }
        let lockedCaseInsensitive = MCPWritePathGuard.isRootCaseInsensitive(rootFD: lockedRoot.fd)
        lockedRoot.close()

        try MCPWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: lockedAuthorizedLibrary.exclusions,
            caseInsensitive: lockedCaseInsensitive
        )

        // 6. Prepare proposed bytes under lock (no disk mutation yet).
        let prepared = try prepareWrite(
            libraryID: library.id,
            root: initialRoot,
            exclusions: lockedAuthorizedLibrary.exclusions,
            caseInsensitive: lockedCaseInsensitive,
            target: target,
            plan: plan,
            limits: limits,
            resolveSection: resolveSection
        )

        // 7. Walk to the staging parent directory and stage + fsync + close the temp file BEFORE
        // final reauthorization and byte revalidation so slow staging I/O cannot widen the commit race.
        let isCreate = plan.isCreate
        let isNoOpEdit = (!isCreate && prepared.priorBytes == prepared.proposedBytes)

        guard let stagingParentDir = try MCPWritePathGuard.walkToParentDirectory(
            rootFD: initialRoot.fd,
            target: target,
            createMissing: isCreate,
            stopOnMissingForPreview: false
        ) else {
            throw MCPWriteError.fileNotFound(path: target.relativePath)
        }

        var committed = false
        var directorySwapDetected = false
        var stagedTemp: StagedTempFile?

        defer {
            if !committed, let stagedTemp {
                // Always unlink our staged temp file from the pinned staging directory FD after
                // confirming its exact (dev, ino) regular-file identity — safe even after directory swaps.
                MCPWritePathGuard.safelyUnlinkTempFile(
                    in: stagingParentDir.fd,
                    name: stagedTemp.name,
                    expectedIdentity: stagedTemp.identity
                )
            }
            stagingParentDir.close()
            if !committed && !directorySwapDetected && !stagingParentDir.createdDirectories.isEmpty {
                // Only remove empty directories we created when no directory/root swap occurred,
                // verifying every parent and target (dev, ino) with O_NOFOLLOW before rmdir.
                MCPWritePathGuard.safelyRemoveCreatedDirectories(
                    rootFD: initialRoot.fd,
                    records: stagingParentDir.createdDirectories
                )
            }
        }

        if !isNoOpEdit {
            stagedTemp = try stageTempFile(
                parentFD: stagingParentDir.fd,
                bytes: prepared.proposedBytes,
                isCreate: isCreate,
                preserveMode: isCreate ? nil : prepared.existingMode,
                hooks: hooks
            )
        }

        // 8. Final pre-rename gate AFTER staging, fsync, and close:
        // reauthorize, recheck root & parent identities/exclusions along a fresh O_NOFOLLOW walk,
        // and revalidate expected bytes as close to final rename as possible.
        try hooks.beforeCommitReauthorize?()

        let commitAuthorizedLibrary = try reauthorize()
        guard commitAuthorizedLibrary.id == library.id else {
            directorySwapDetected = true
            throw MCPWriteError.rootIdentityChanged(libraryID: library.id)
        }

        let commitRoot: OpenedRootDirectory
        do {
            commitRoot = try MCPWritePathGuard.reopenAndVerifyRoot(
                for: commitAuthorizedLibrary,
                expectedCanonicalRoot: initialRoot.canonicalRootURL,
                expectedIdentity: initialRoot.identity
            )
        } catch {
            directorySwapDetected = true
            throw error
        }
        defer { commitRoot.close() }

        do {
            try validatePinnedRoot?(library, commitAuthorizedLibrary, commitRoot.fd)
        } catch {
            directorySwapDetected = true
            throw error
        }

        let commitCaseInsensitive = MCPWritePathGuard.isRootCaseInsensitive(rootFD: commitRoot.fd)
        try MCPWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: commitAuthorizedLibrary.exclusions,
            caseInsensitive: commitCaseInsensitive
        )

        let verifiedParentDir: OpenedParentDirectory
        do {
            guard let walked = try MCPWritePathGuard.walkToParentDirectory(
                rootFD: commitRoot.fd,
                target: target,
                createMissing: false,
                stopOnMissingForPreview: false
            ) else {
                directorySwapDetected = true
                throw MCPWriteError.fileNotFound(path: target.relativePath)
            }
            verifiedParentDir = walked
        } catch {
            directorySwapDetected = true
            throw error
        }
        defer { verifiedParentDir.close() }

        guard verifiedParentDir.identity == stagingParentDir.identity else {
            directorySwapDetected = true
            throw MCPWriteError.ioFailure(operation: "parent_identity", errno: ESTALE)
        }

        // Revalidate target state/bytes in the freshly verified parent directory immediately before rename.
        if isCreate {
            switch try MCPWritePathGuard.inspectLeaf(
                in: verifiedParentDir.fd,
                fileName: target.fileName,
                relativePath: target.relativePath
            ) {
            case .missing:
                break
            case .regularFile:
                let freshRevision = try MCPWritePathGuard.streamRevisionOfRegularFile(
                    in: verifiedParentDir.fd,
                    fileName: target.fileName,
                    relativePath: target.relativePath
                )
                throw MCPWriteError.conflict(
                    MCPWriteConflict(
                        libraryID: library.id,
                        path: target.relativePath,
                        reason: .alreadyExists,
                        expectedRevision: nil,
                        currentRevision: freshRevision
                    )
                )
            }
        } else {
            let revalidated = try MCPWritePathGuard.readRegularFileBounded(
                in: verifiedParentDir.fd,
                fileName: prepared.onDiskFileName,
                relativePath: prepared.canonicalRelativePath,
                root: commitRoot,
                libraryID: library.id,
                exclusions: commitAuthorizedLibrary.exclusions,
                caseInsensitive: commitCaseInsensitive,
                expectedFormat: target.format,
                maxBytes: limits.maxFileBytes
            )
            let revalidatedRevision = DocumentRevisionHasher.sha256Hex(data: revalidated.data)
            if revalidatedRevision != expectedRevision
                || revalidated.data != prepared.priorBytes
                || revalidated.canonicalRelativePath != prepared.canonicalRelativePath
                || revalidated.onDiskFileName != prepared.onDiskFileName {
                throw MCPWriteError.conflict(
                    MCPWriteConflict(
                        libraryID: library.id,
                        path: revalidated.canonicalRelativePath,
                        reason: .changedBeforeCommit,
                        expectedRevision: expectedRevision,
                        currentRevision: revalidatedRevision
                    )
                )
            }

            if isNoOpEdit {
                committed = true
                return MCPWriteResult(
                    libraryID: library.id,
                    path: revalidated.canonicalRelativePath,
                    format: target.format,
                    operation: operation,
                    preview: false,
                    applied: true,
                    previousRevision: expectedRevision,
                    revision: prepared.newRevision,
                    byteCount: prepared.proposedBytes.count,
                    diff: prepared.diff
                )
            }
        }

        // 9. Immediately commit staged temp file atomically into verifiedParentDir.fd.
        guard let tempToCommit = stagedTemp else {
            throw MCPWriteError.ioFailure(operation: "stage_missing", errno: EIO)
        }

        let commitFileName = isCreate ? target.fileName : prepared.onDiskFileName
        let resultPath = isCreate ? target.relativePath : prepared.canonicalRelativePath

        let committedViaLink = try commitStagedFile(
            libraryID: library.id,
            parentFD: verifiedParentDir.fd,
            tempName: tempToCommit.name,
            targetFileName: commitFileName,
            target: target,
            isCreate: isCreate,
            hooks: hooks
        )
        if committedViaLink {
            // Linkat fallback succeeded: target entry exists; unlink temp name cleanly now.
            MCPWritePathGuard.safelyUnlinkTempFile(
                in: stagingParentDir.fd,
                name: tempToCommit.name,
                expectedIdentity: tempToCommit.identity
            )
        }
        committed = true

        return MCPWriteResult(
            libraryID: library.id,
            path: resultPath,
            format: target.format,
            operation: operation,
            preview: false,
            applied: true,
            previousRevision: expectedRevision,
            revision: prepared.newRevision,
            byteCount: prepared.proposedBytes.count,
            diff: prepared.diff
        )
    }

    // MARK: - Validation & Preparation

    private static func validateContract(
        format: DocumentFormat,
        expectedRevision: String?,
        sectionID: String?
    ) throws -> MCPWriteOperation {
        if let sectionID {
            guard !sectionID.isEmpty else {
                throw MCPWriteError.invalidOperation(reason: "section_id must not be empty when provided.")
            }
            guard sectionID.utf8.count <= maxSectionIDBytes else {
                throw MCPWriteError.invalidOperation(reason: "section_id exceeds maximum length.")
            }
        }

        guard let expectedRevision else {
            if sectionID != nil {
                throw MCPWriteError.invalidOperation(
                    reason: "section_id cannot be specified when creating a new document (expected_revision is nil)."
                )
            }
            return .create
        }

        guard !expectedRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPWriteError.invalidOperation(reason: "expected_revision must not be empty for edits.")
        }

        switch format {
        case .markdown:
            guard sectionID != nil else {
                throw MCPWriteError.invalidOperation(
                    reason: "Markdown edits require section_id; full-file replacement is only supported for HTML."
                )
            }
            return .replaceSection

        case .html:
            guard sectionID == nil else {
                throw MCPWriteError.invalidOperation(
                    reason: "HTML edits replace the complete document and must not specify section_id."
                )
            }
            return .replaceDocument
        }
    }

    private struct PreparedWrite {
        let canonicalRelativePath: String
        let onDiskFileName: String
        let priorBytes: Data?
        let existingMode: mode_t?
        let proposedBytes: Data
        let newRevision: String
        let diff: MCPWriteDiff
    }

    private struct StagedTempFile {
        let name: String
        let identity: FilesystemIdentity
    }

    private static func runPreview(
        libraryID: UUID,
        root: OpenedRootDirectory,
        exclusions: [String],
        caseInsensitive: Bool,
        target: ValidatedWriteTarget,
        plan: WriteMutationPlan,
        limits: MCPWriteLimits,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>
    ) throws -> MCPWriteResult {
        let prepared = try prepareWrite(
            libraryID: libraryID,
            root: root,
            exclusions: exclusions,
            caseInsensitive: caseInsensitive,
            target: target,
            plan: plan,
            limits: limits,
            resolveSection: resolveSection
        )
        return MCPWriteResult(
            libraryID: libraryID,
            path: prepared.canonicalRelativePath,
            format: target.format,
            operation: plan.operation,
            preview: true,
            applied: false,
            previousRevision: plan.expectedRevision,
            revision: prepared.newRevision,
            byteCount: prepared.proposedBytes.count,
            diff: prepared.diff
        )
    }

    private static func prepareWrite(
        libraryID: UUID,
        root: OpenedRootDirectory,
        exclusions: [String],
        caseInsensitive: Bool,
        target: ValidatedWriteTarget,
        plan: WriteMutationPlan,
        limits: MCPWriteLimits,
        resolveSection: @Sendable (Data, String) throws -> Range<Int>
    ) throws -> PreparedWrite {
        switch plan {
        case .create(let content):
            if let parentDir = try MCPWritePathGuard.walkToParentDirectory(
                rootFD: root.fd,
                target: target,
                createMissing: false,
                stopOnMissingForPreview: true
            ) {
                defer { parentDir.close() }
                switch try MCPWritePathGuard.inspectLeaf(
                    in: parentDir.fd,
                    fileName: target.fileName,
                    relativePath: target.relativePath
                ) {
                case .missing:
                    break
                case .regularFile:
                    let existingRevision = try MCPWritePathGuard.streamRevisionOfRegularFile(
                        in: parentDir.fd,
                        fileName: target.fileName,
                        relativePath: target.relativePath
                    )
                    throw MCPWriteError.conflict(
                        MCPWriteConflict(
                            libraryID: libraryID,
                            path: target.relativePath,
                            reason: .alreadyExists,
                            expectedRevision: nil,
                            currentRevision: existingRevision
                        )
                    )
                }
            }

            let proposedBytes = Data(content.utf8)
            if proposedBytes.count > limits.maxFileBytes {
                throw MCPWriteError.inputTooLarge(actualBytes: proposedBytes.count, limitBytes: limits.maxFileBytes)
            }
            let newRevision = DocumentRevisionHasher.sha256Hex(data: proposedBytes)
            let diff = MCPWriteContentBuilder.buildDiff(
                priorData: nil,
                newData: proposedBytes,
                relativePath: target.relativePath,
                format: target.format,
                isCreate: true,
                maxDiffBytes: limits.maxDiffBytes
            )
            return PreparedWrite(
                canonicalRelativePath: target.relativePath,
                onDiskFileName: target.fileName,
                priorBytes: nil,
                existingMode: nil,
                proposedBytes: proposedBytes,
                newRevision: newRevision,
                diff: diff
            )

        case .replaceExisting(let expectedRevision, let mutation):
            guard let parentDir = try MCPWritePathGuard.walkToParentDirectory(
                rootFD: root.fd,
                target: target,
                createMissing: false,
                stopOnMissingForPreview: false
            ) else {
                throw MCPWriteError.fileNotFound(path: target.relativePath)
            }
            defer { parentDir.close() }

            let existingRead = try MCPWritePathGuard.readRegularFileBounded(
                in: parentDir.fd,
                fileName: target.fileName,
                relativePath: target.relativePath,
                root: root,
                libraryID: libraryID,
                exclusions: exclusions,
                caseInsensitive: caseInsensitive,
                expectedFormat: target.format,
                maxBytes: limits.maxFileBytes
            )
            let existingData = existingRead.data
            let existingMode = existingRead.mode
            let canonicalPath = existingRead.canonicalRelativePath
            let currentRevision = DocumentRevisionHasher.sha256Hex(data: existingData)
            if currentRevision != expectedRevision {
                throw MCPWriteError.conflict(
                    MCPWriteConflict(
                        libraryID: libraryID,
                        path: canonicalPath,
                        reason: .revisionMismatch,
                        expectedRevision: expectedRevision,
                        currentRevision: currentRevision
                    )
                )
            }

            let proposedBytes: Data
            switch mutation {
            case .replaceMarkdownSection(let sectionID, let content):
                let range = try resolveSection(existingData, sectionID)
                proposedBytes = try MCPWriteContentBuilder.buildMarkdownSectionReplacement(
                    existingData: existingData,
                    sectionRange: range,
                    sectionID: sectionID,
                    replacementContent: content
                )

            case .replaceHTMLDocument(let content):
                proposedBytes = MCPWriteContentBuilder.buildHTMLReplacement(
                    existingData: existingData,
                    replacementContent: content
                )

            case .replaceExactMarkdownBytes(let data):
                proposedBytes = data
            }

            if proposedBytes.count > limits.maxFileBytes {
                throw MCPWriteError.inputTooLarge(actualBytes: proposedBytes.count, limitBytes: limits.maxFileBytes)
            }

            let newRevision = DocumentRevisionHasher.sha256Hex(data: proposedBytes)
            let diff = MCPWriteContentBuilder.buildDiff(
                priorData: existingData,
                newData: proposedBytes,
                relativePath: canonicalPath,
                format: target.format,
                isCreate: false,
                maxDiffBytes: limits.maxDiffBytes
            )
            return PreparedWrite(
                canonicalRelativePath: canonicalPath,
                onDiskFileName: existingRead.onDiskFileName,
                priorBytes: existingData,
                existingMode: existingMode,
                proposedBytes: proposedBytes,
                newRevision: newRevision,
                diff: diff
            )
        }
    }

    // MARK: - Safe Atomic Staging & Commit

    private static func stageTempFile(
        parentFD: Int32,
        bytes: Data,
        isCreate: Bool,
        preserveMode: mode_t?,
        hooks: MCPWriteHooks
    ) throws -> StagedTempFile {
        let tempName = ".neonink-tmp-\(UUID().uuidString.lowercased())"
        let openMode: mode_t = isCreate ? 0o644 : 0o600
        let tempFD = Darwin.openat(
            parentFD,
            tempName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            openMode
        )
        if tempFD < 0 {
            throw MCPWriteError.ioFailure(operation: "temp_create", errno: errno)
        }

        var fdOpen = true
        var stagedIdentity: FilesystemIdentity?
        var succeeded = false
        defer {
            if fdOpen {
                _ = Darwin.close(tempFD)
            }
            if !succeeded {
                if let stagedIdentity {
                    MCPWritePathGuard.safelyUnlinkTempFile(
                        in: parentFD,
                        name: tempName,
                        expectedIdentity: stagedIdentity
                    )
                } else {
                    _ = Darwin.unlinkat(parentFD, tempName, 0)
                }
            }
        }

        guard let identity = MCPWritePathGuard.regularFileIdentity(of: tempFD) else {
            throw MCPWriteError.ioFailure(operation: "temp_fstat", errno: errno)
        }
        stagedIdentity = identity

        if let preserveMode {
            // Preserve the original file's POSIX permissions regardless of process umask.
            _ = Darwin.fchmod(tempFD, preserveMode)
        }

        try writeAll(bytes, to: tempFD)
        try hooks.afterTempFileWriteBeforeSync?()

        // Flush staged file contents before closing and before final pre-rename checks.
        while Darwin.fsync(tempFD) != 0 {
            let err = errno
            if err == EINTR { continue }
            throw MCPWriteError.ioFailure(operation: "fsync", errno: err)
        }

        // Close before final reauthorization/revalidation/rename and check delayed write errors (ENOSPC/EIO).
        fdOpen = false
        while Darwin.close(tempFD) != 0 {
            let err = errno
            if err == EINTR { continue }
            throw MCPWriteError.ioFailure(operation: "close", errno: err)
        }

        succeeded = true
        return StagedTempFile(name: tempName, identity: identity)
    }

    /// Commits a previously staged, fsynced, and closed temporary file atomically into `parentFD`.
    /// Returns `true` if committed via `linkat` fallback (caller should unlink `tempName`), `false` if renamed.
    private static func commitStagedFile(
        libraryID: UUID,
        parentFD: Int32,
        tempName: String,
        targetFileName: String,
        target: ValidatedWriteTarget,
        isCreate: Bool,
        hooks: MCPWriteHooks
    ) throws -> Bool {
        try hooks.beforeAtomicRename?()

        if isCreate {
            // Atomic no-clobber create via macOS renameatx_np(RENAME_EXCL).
            let renameResult = Darwin.renameatx_np(
                parentFD,
                tempName,
                parentFD,
                targetFileName,
                UInt32(RENAME_EXCL)
            )
            if renameResult == 0 {
                _ = Darwin.fsync(parentFD)
                return false
            }

            let err = errno
            if err == ENOTSUP {
                // POSIX atomic no-clobber fallback: linkat fails with EEXIST if target appeared.
                if Darwin.linkat(parentFD, tempName, parentFD, targetFileName, 0) == 0 {
                    _ = Darwin.fsync(parentFD)
                    return true
                }
                let linkErr = errno
                if linkErr == EEXIST {
                    throw try makeConcurrentCreateConflictError(
                        libraryID: libraryID,
                        parentFD: parentFD,
                        target: target
                    )
                }
                throw MCPWriteError.ioFailure(operation: "linkat", errno: linkErr)
            } else if err == EEXIST {
                throw try makeConcurrentCreateConflictError(
                    libraryID: libraryID,
                    parentFD: parentFD,
                    target: target
                )
            } else {
                throw MCPWriteError.ioFailure(operation: "rename", errno: err)
            }
        } else {
            if Darwin.renameat(parentFD, tempName, parentFD, targetFileName) != 0 {
                throw MCPWriteError.ioFailure(operation: "rename", errno: errno)
            }
            _ = Darwin.fsync(parentFD)
            return false
        }
    }

    private static func makeConcurrentCreateConflictError(
        libraryID: UUID,
        parentFD: Int32,
        target: ValidatedWriteTarget
    ) throws -> MCPWriteError {
        switch try MCPWritePathGuard.inspectLeaf(
            in: parentFD,
            fileName: target.fileName,
            relativePath: target.relativePath
        ) {
        case .regularFile:
            let freshRevision = try MCPWritePathGuard.streamRevisionOfRegularFile(
                in: parentFD,
                fileName: target.fileName,
                relativePath: target.relativePath
            )
            return MCPWriteError.conflict(
                MCPWriteConflict(
                    libraryID: libraryID,
                    path: target.relativePath,
                    reason: .alreadyExists,
                    expectedRevision: nil,
                    currentRevision: freshRevision
                )
            )
        case .missing:
            return MCPWriteError.ioFailure(operation: "rename", errno: EEXIST)
        }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        guard !data.isEmpty else { return }
        let errorCode: Int32 = data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return 0 }
            var offset = 0
            let total = rawBuffer.count
            while offset < total {
                let written = Darwin.write(fd, base.advanced(by: offset), total - offset)
                if written < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    return err
                }
                if written == 0 {
                    return EIO
                }
                offset += written
            }
            return 0
        }
        if errorCode != 0 {
            throw MCPWriteError.ioFailure(operation: "write", errno: errorCode)
        }
    }
}
