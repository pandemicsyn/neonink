import Darwin
import Foundation

struct DocumentWriteHooks: Sendable {
    var afterLockAcquired: (@Sendable () throws -> Void)?
    var beforeCommitReauthorize: (@Sendable () throws -> Void)?
    var afterTempFileWriteBeforeSync: (@Sendable () throws -> Void)?
    var beforeAtomicRename: (@Sendable () throws -> Void)?
    /// Runs for a committed change while the document lock is still held, so records of saves to
    /// one document stay in commit order. Keep it short. It can't fail the save.
    var afterCommit: (@Sendable (DocumentWriteResult) -> Void)?

    var exclusiveRenameError: Int32?

    static let none = DocumentWriteHooks()
}

/// Neutral, caller-agnostic mutation plan executed by `PinnedDocumentWriteTransaction`.
/// Callers (`MCPWriteService`, `HumanMarkdownSaveService`) own their contract validation and
/// byte-transformation policies independently before invoking the transaction.
enum PinnedDocumentWritePlan: Sendable {
    case create(proposedBytes: Data)
    case replaceExisting(
        expectedRevision: String,
        operation: DocumentWriteOperation,
        inputByteCount: Int
    )

    var operation: DocumentWriteOperation {
        switch self {
        case .create:
            return .create
        case .replaceExisting(_, let operation, _):
            return operation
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
        case .replaceExisting(let expectedRevision, _, _):
            return expectedRevision
        }
    }

    var inputByteCount: Int {
        switch self {
        case .create(let proposedBytes):
            return proposedBytes.count
        case .replaceExisting(_, _, let inputByteCount):
            return inputByteCount
        }
    }
}

/// Shared, domain-neutral pinned-descriptor, lock-serialized, atomic write transaction.
///
/// Both `MCPWriteService` (agent writes) and `HumanMarkdownSaveService` (human editor saves)
/// delegate their low-level POSIX root pinning, outside-library `DocumentWriteFileLock` serialization,
/// three-gate reauthorization, temp staging/`fsync`, pre-commit byte revalidation, and atomic
/// `renameat`/`renameatx_np` commit here so cooperating writers serialize on the exact same
/// document lock without coupling human saves to MCP-specific contracts or limits.
///
/// Concurrency and residual-race model:
/// - Cooperating writers sharing the same outside-library lock directory (`stateURL`) are strictly
///   serialized via an in-process mutex + kernel BSD exclusive lock (`O_EXLOCK`, interoperable with `flock(2)`).
/// - Immediately after lock acquisition—before reading target bytes, creating missing directories, or
///   staging temporary files—the transaction reauthorizes, verifies the pinned root identity, and enforces
///   updated exclusions so writers that waited on a lock never mutate a revoked, excluded, or swapped library.
/// - Slow temporary file staging, `fsync`, and `close` complete *before* final pre-commit reauthorization,
///   fresh `O_NOFOLLOW` root/parent identity and exclusion verification, and target byte revalidation so
///   the final check runs as close to the atomic rename syscall as possible.
/// - For non-cooperating external writers (e.g. another editor saving directly to disk without acquiring
///   Neon Ink's lock):
///   - Create mode (`plan.isCreate`) uses atomic no-clobber `renameatx_np(..., RENAME_EXCL)`
///     (with `linkat` fallback), preventing clobbering at the kernel level.
///   - Edit mode (`!plan.isCreate`) has an unavoidable, narrow POSIX residual TOCTOU window
///     between the final post-staging byte revalidation and `renameat` because POSIX/macOS has no
///     content-hash compare-and-swap rename. Performing staging and `fsync` before final revalidation
///     keeps this residual window minimal (as noted in `docs/architecture.md`).
enum PinnedDocumentWriteTransaction {
    static func execute(
        library: LibraryRecord,
        target: ValidatedWriteTarget,
        plan: PinnedDocumentWritePlan,
        transformExisting: @Sendable (Data) throws -> Data,
        preview: Bool,
        stateURL: URL?,
        limits: DocumentWriteLimits,
        hooks: DocumentWriteHooks,
        allowMissingParents: Bool = true,
        expectedParent: FilesystemIdentity? = nil,
        validatePinnedRoot: (@Sendable (LibraryRecord, LibraryRecord, Int32) throws -> Void)? = nil,
        reauthorize: @Sendable () throws -> LibraryRecord
    ) throws -> DocumentWriteResult {
        let inputByteCount = plan.inputByteCount
        if inputByteCount > limits.maxInputBytes {
            throw DocumentWriteError.inputTooLarge(actualBytes: inputByteCount, limitBytes: limits.maxInputBytes)
        }

        let operation = plan.operation
        let expectedRevision = plan.expectedRevision

        // 1. Authorize BEFORE inspecting library exclusions or probing the root directory
        // so private/revoked roots never leak exclusions or filesystem metadata.
        let initialAuthorizedLibrary = try reauthorize()
        guard initialAuthorizedLibrary.id == library.id else {
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
        }

        // 2. Pin the library root directory FD and verify caller's LibraryRecord matches the authorized root.
        let initialRoot = try DocumentWritePathGuard.openPinnedRootDirectory(for: initialAuthorizedLibrary)
        defer { initialRoot.close() }

        let callerRoot = try DocumentWritePathGuard.reopenAndVerifyRoot(
            for: library,
            expectedCanonicalRoot: initialRoot.canonicalRootURL,
            expectedIdentity: initialRoot.identity
        )
        callerRoot.close()

        try validatePinnedRoot?(library, initialAuthorizedLibrary, initialRoot.fd)

        let rootCaseInsensitive = DocumentWritePathGuard.isRootCaseInsensitive(rootFD: initialRoot.fd)
        try DocumentWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: library.exclusions,
            caseInsensitive: rootCaseInsensitive
        )
        try DocumentWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: initialAuthorizedLibrary.exclusions,
            caseInsensitive: rootCaseInsensitive
        )

        // 3. Preview path: zero mutations, zero locks, zero temp files, zero directory creation.
        if preview {
            return try runPreview(
                libraryID: library.id,
                root: initialRoot,
                exclusions: initialAuthorizedLibrary.exclusions,
                caseInsensitive: rootCaseInsensitive,
                target: target,
                plan: plan,
                transformExisting: transformExisting,
                limits: limits
            )
        }

        // 4. Commit path: serialize cooperating threads and processes via outside-library lock.
        let treeLock = try LibraryMutationLock.acquire(root: initialRoot.identity, stateURL: stateURL, exclusive: false, timeout: limits.lockTimeoutSeconds)
        defer { Darwin.close(treeLock) }
        let fileLock = try DocumentWriteFileLock.acquire(
            rootIdentity: initialRoot.identity,
            relativePath: target.relativePath,
            stateURL: stateURL,
            timeoutSeconds: limits.lockTimeoutSeconds
        )
        defer { fileLock.release() }

        try hooks.afterLockAcquired?()

        // 4b. Post-lock gate BEFORE reading target bytes, creating directories, or staging temp files:
        // reauthorize, verify the pinned root identity, and re-enforce exclusions in case state changed
        // while waiting for the lock.
        let lockedAuthorizedLibrary = try reauthorize()
        guard lockedAuthorizedLibrary.id == library.id else {
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
        }

        let lockedRoot = try DocumentWritePathGuard.reopenAndVerifyRoot(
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
        let lockedCaseInsensitive = DocumentWritePathGuard.isRootCaseInsensitive(rootFD: lockedRoot.fd)
        lockedRoot.close()

        try DocumentWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: lockedAuthorizedLibrary.exclusions,
            caseInsensitive: lockedCaseInsensitive
        )

        // 5. Prepare proposed bytes under lock (no disk mutation yet).
        let prepared = try prepareWrite(
            libraryID: library.id,
            root: initialRoot,
            exclusions: lockedAuthorizedLibrary.exclusions,
            caseInsensitive: lockedCaseInsensitive,
            target: target,
            plan: plan,
            transformExisting: transformExisting,
            limits: limits
        )

        // 6. Walk to the staging parent directory and stage + fsync + close the temp file BEFORE
        // final reauthorization and byte revalidation so slow staging I/O cannot widen the commit race.
        let isCreate = plan.isCreate
        let isNoOpEdit = (!isCreate && prepared.priorBytes == prepared.proposedBytes)

        guard let stagingParentDir = try DocumentWritePathGuard.walkToParentDirectory(
            rootFD: initialRoot.fd,
            target: target,
            createMissing: isCreate && allowMissingParents,
            stopOnMissingForPreview: false
        ) else {
            throw DocumentWriteError.fileNotFound(path: target.relativePath)
        }

        var committed = false
        var directorySwapDetected = false
        var stagedTemp: StagedTempFile?

        defer {
            if !committed, let stagedTemp {
                // Always unlink our staged temp file from the pinned staging directory FD after
                // confirming its exact (dev, ino) regular-file identity — safe even after directory swaps.
                DocumentWritePathGuard.safelyUnlinkTempFile(
                    in: stagingParentDir.fd,
                    name: stagedTemp.name,
                    expectedIdentity: stagedTemp.identity
                )
            }
            stagingParentDir.close()
            if !committed && !directorySwapDetected && !stagingParentDir.createdDirectories.isEmpty {
                // Only remove empty directories we created when no directory/root swap occurred,
                // verifying every parent and target (dev, ino) with O_NOFOLLOW before rmdir.
                DocumentWritePathGuard.safelyRemoveCreatedDirectories(
                    rootFD: initialRoot.fd,
                    records: stagingParentDir.createdDirectories
                )
            }
        }

        if let expectedParent, stagingParentDir.identity != expectedParent {
            throw DocumentWriteError.ioFailure(operation: "parent_identity", errno: ESTALE)
        }

        if !isCreate {
            try DocumentWritePathGuard.verifyRegularFileWritable(
                in: stagingParentDir.fd,
                fileName: prepared.onDiskFileName,
                relativePath: prepared.canonicalRelativePath
            )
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

        // 7. Final pre-rename gate AFTER staging, fsync, and close:
        // reauthorize, recheck root & parent identities/exclusions along a fresh O_NOFOLLOW walk,
        // and revalidate expected bytes as close to final rename as possible.
        try hooks.beforeCommitReauthorize?()

        let commitAuthorizedLibrary = try reauthorize()
        guard commitAuthorizedLibrary.id == library.id else {
            directorySwapDetected = true
            throw DocumentWriteError.rootIdentityChanged(libraryID: library.id)
        }

        let commitRoot: OpenedRootDirectory
        do {
            commitRoot = try DocumentWritePathGuard.reopenAndVerifyRoot(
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

        let commitCaseInsensitive = DocumentWritePathGuard.isRootCaseInsensitive(rootFD: commitRoot.fd)
        try DocumentWritePathGuard.enforceExclusions(
            relativePath: target.relativePath,
            components: target.components,
            exclusions: commitAuthorizedLibrary.exclusions,
            caseInsensitive: commitCaseInsensitive
        )

        let verifiedParentDir: OpenedParentDirectory
        do {
            guard let walked = try DocumentWritePathGuard.walkToParentDirectory(
                rootFD: commitRoot.fd,
                target: target,
                createMissing: false,
                stopOnMissingForPreview: false
            ) else {
                directorySwapDetected = true
                throw DocumentWriteError.fileNotFound(path: target.relativePath)
            }
            verifiedParentDir = walked
        } catch {
            directorySwapDetected = true
            throw error
        }
        defer { verifiedParentDir.close() }

        guard verifiedParentDir.identity == stagingParentDir.identity else {
            directorySwapDetected = true
            throw DocumentWriteError.ioFailure(operation: "parent_identity", errno: ESTALE)
        }

        var replacedIdentity: FilesystemIdentity?
        // Revalidate target state/bytes in the freshly verified parent directory immediately before rename.
        if isCreate {
            switch try DocumentWritePathGuard.inspectLeaf(
                in: verifiedParentDir.fd,
                fileName: target.fileName,
                relativePath: target.relativePath
            ) {
            case .missing:
                break
            case .regularFile:
                let freshRevision = try DocumentWritePathGuard.streamRevisionOfRegularFile(
                    in: verifiedParentDir.fd,
                    fileName: target.fileName,
                    relativePath: target.relativePath
                )
                throw DocumentWriteError.conflict(
                    DocumentWriteConflict(
                        libraryID: library.id,
                        path: target.relativePath,
                        reason: .alreadyExists,
                        expectedRevision: nil,
                        currentRevision: freshRevision
                    )
                )
            }
        } else {
            let revalidated = try DocumentWritePathGuard.readRegularFileBounded(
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
            replacedIdentity = revalidated.filesystemIdentity
            let revalidatedRevision = DocumentRevisionHasher.sha256Hex(data: revalidated.data)
            if revalidatedRevision != expectedRevision
                || revalidated.data != prepared.priorBytes
                || revalidated.canonicalRelativePath != prepared.canonicalRelativePath
                || revalidated.onDiskFileName != prepared.onDiskFileName {
                throw DocumentWriteError.conflict(
                    DocumentWriteConflict(
                        libraryID: library.id,
                        path: revalidated.canonicalRelativePath,
                        reason: .changedBeforeCommit,
                        expectedRevision: expectedRevision,
                        currentRevision: revalidatedRevision
                    )
                )
            }

            try DocumentWritePathGuard.verifyRegularFileWritable(
                in: verifiedParentDir.fd,
                fileName: revalidated.onDiskFileName,
                relativePath: revalidated.canonicalRelativePath
            )

            // An owner can still write after a change from 0644 to 0600. Never replace
            // the tightened permissions with the mode copied to the staged file.
            guard isNoOpEdit || revalidated.mode == prepared.existingMode else {
                throw DocumentWriteError.ioFailure(operation: "permissions_changed", errno: ESTALE)
            }

            if isNoOpEdit {
                committed = true
                return DocumentWriteResult(
                    libraryID: library.id,
                    path: revalidated.canonicalRelativePath,
                    format: target.format,
                    operation: operation,
                    preview: false,
                    applied: true,
                    previousRevision: expectedRevision,
                    revision: prepared.newRevision,
                    byteCount: prepared.proposedBytes.count,
                    diff: prepared.diff,
                    filesystemIdentity: revalidated.filesystemIdentity
                )
            }
        }

        // 8. Immediately commit staged temp file atomically into verifiedParentDir.fd.
        guard let tempToCommit = stagedTemp else {
            throw DocumentWriteError.ioFailure(operation: "stage_missing", errno: EIO)
        }

        let commitFileName = isCreate ? target.fileName : prepared.onDiskFileName
        let resultPath: String
        if isCreate {
            // Existing parent components may have been addressed with different casing.
            guard let parent = DocumentPathUtilities.realPathForFD(verifiedParentDir.fd),
                  let canonical = DocumentPathUtilities.relativePath(
                      fromRootRealPath: commitRoot.realPath, toFileRealPath: (parent as NSString).appendingPathComponent(commitFileName),
                      isCaseSensitive: !commitCaseInsensitive
                  ), DocumentWritePathGuard.pathsMatch(canonical, target.relativePath, isCaseSensitive: !commitCaseInsensitive) else {
                throw DocumentWriteError.ioFailure(operation: "path_confinement", errno: ESTALE)
            }
            resultPath = canonical
        } else {
            resultPath = prepared.canonicalRelativePath
        }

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
            DocumentWritePathGuard.safelyUnlinkTempFile(
                in: stagingParentDir.fd,
                name: tempToCommit.name,
                expectedIdentity: tempToCommit.identity
            )
        }
        committed = true
        if let replacedIdentity {
            DocumentReplacement(libraryID: library.id, previous: replacedIdentity, current: tempToCommit.identity).record()
        }

        var result = DocumentWriteResult(
            libraryID: library.id,
            path: resultPath,
            format: target.format,
            operation: operation,
            preview: false,
            applied: true,
            previousRevision: expectedRevision,
            revision: prepared.newRevision,
            byteCount: prepared.proposedBytes.count,
            diff: prepared.diff,
            filesystemIdentity: tempToCommit.identity
        )
        result.fileVersion = tempToCommit.version
        hooks.afterCommit?(result)
        return result
    }

    // MARK: - Preparation

    private struct PreparedWrite {
        let canonicalRelativePath: String
        let onDiskFileName: String
        let priorBytes: Data?
        let existingMode: mode_t?
        let proposedBytes: Data
        let newRevision: String
        let diff: DocumentWriteDiff
    }

    struct StagedTempFile {
        let name: String
        let identity: FilesystemIdentity
        /// Read after the last write. Renaming the file into place doesn't change it.
        let version: DocumentFileVersion?
    }

    private static func runPreview(
        libraryID: UUID,
        root: OpenedRootDirectory,
        exclusions: [String],
        caseInsensitive: Bool,
        target: ValidatedWriteTarget,
        plan: PinnedDocumentWritePlan,
        transformExisting: @Sendable (Data) throws -> Data,
        limits: DocumentWriteLimits
    ) throws -> DocumentWriteResult {
        let prepared = try prepareWrite(
            libraryID: libraryID,
            root: root,
            exclusions: exclusions,
            caseInsensitive: caseInsensitive,
            target: target,
            plan: plan,
            transformExisting: transformExisting,
            limits: limits
        )
        return DocumentWriteResult(
            libraryID: libraryID,
            path: prepared.canonicalRelativePath,
            format: target.format,
            operation: plan.operation,
            preview: true,
            applied: false,
            previousRevision: plan.expectedRevision,
            revision: prepared.newRevision,
            byteCount: prepared.proposedBytes.count,
            diff: prepared.diff,
            filesystemIdentity: nil
        )
    }

    private static func prepareWrite(
        libraryID: UUID,
        root: OpenedRootDirectory,
        exclusions: [String],
        caseInsensitive: Bool,
        target: ValidatedWriteTarget,
        plan: PinnedDocumentWritePlan,
        transformExisting: @Sendable (Data) throws -> Data,
        limits: DocumentWriteLimits
    ) throws -> PreparedWrite {
        switch plan {
        case .create(let proposedBytes):
            if let parentDir = try DocumentWritePathGuard.walkToParentDirectory(
                rootFD: root.fd,
                target: target,
                createMissing: false,
                stopOnMissingForPreview: true
            ) {
                defer { parentDir.close() }
                switch try DocumentWritePathGuard.inspectLeaf(
                    in: parentDir.fd,
                    fileName: target.fileName,
                    relativePath: target.relativePath
                ) {
                case .missing:
                    break
                case .regularFile:
                    let existingRevision = try DocumentWritePathGuard.streamRevisionOfRegularFile(
                        in: parentDir.fd,
                        fileName: target.fileName,
                        relativePath: target.relativePath
                    )
                    throw DocumentWriteError.conflict(
                        DocumentWriteConflict(
                            libraryID: libraryID,
                            path: target.relativePath,
                            reason: .alreadyExists,
                            expectedRevision: nil,
                            currentRevision: existingRevision
                        )
                    )
                }
            }

            if proposedBytes.count > limits.maxFileBytes {
                throw DocumentWriteError.inputTooLarge(actualBytes: proposedBytes.count, limitBytes: limits.maxFileBytes)
            }
            let newRevision = DocumentRevisionHasher.sha256Hex(data: proposedBytes)
            let diff = DocumentWriteDiffBuilder.buildDiff(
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

        case .replaceExisting(let expectedRevision, _, _):
            guard let parentDir = try DocumentWritePathGuard.walkToParentDirectory(
                rootFD: root.fd,
                target: target,
                createMissing: false,
                stopOnMissingForPreview: false
            ) else {
                throw DocumentWriteError.fileNotFound(path: target.relativePath)
            }
            defer { parentDir.close() }

            let existingRead = try DocumentWritePathGuard.readRegularFileBounded(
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
                throw DocumentWriteError.conflict(
                    DocumentWriteConflict(
                        libraryID: libraryID,
                        path: canonicalPath,
                        reason: .revisionMismatch,
                        expectedRevision: expectedRevision,
                        currentRevision: currentRevision
                    )
                )
            }

            let proposedBytes = try transformExisting(existingData)
            if proposedBytes.count > limits.maxFileBytes {
                throw DocumentWriteError.inputTooLarge(actualBytes: proposedBytes.count, limitBytes: limits.maxFileBytes)
            }

            let newRevision = DocumentRevisionHasher.sha256Hex(data: proposedBytes)
            let diff = DocumentWriteDiffBuilder.buildDiff(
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

    /// Darwin releases the descriptor before reporting EINTR. Retrying could close a reused fd.
    static func closeSyncedFile(_ fd: Int32, using closeFile: (Int32) -> Int32 = Darwin.close) throws {
        if closeFile(fd) != 0 {
            let error = errno
            if error != EINTR { throw DocumentWriteError.ioFailure(operation: "close", errno: error) }
        }
    }

    static func stageTempFile(
        parentFD: Int32,
        bytes: Data,
        isCreate: Bool,
        preserveMode: mode_t?,
        hooks: DocumentWriteHooks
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
            throw DocumentWriteError.ioFailure(operation: "temp_create", errno: errno)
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
                    DocumentWritePathGuard.safelyUnlinkTempFile(
                        in: parentFD,
                        name: tempName,
                        expectedIdentity: stagedIdentity
                    )
                } else {
                    _ = Darwin.unlinkat(parentFD, tempName, 0)
                }
            }
        }

        guard let identity = DocumentWritePathGuard.regularFileIdentity(of: tempFD) else {
            throw DocumentWriteError.ioFailure(operation: "temp_fstat", errno: errno)
        }
        stagedIdentity = identity

        if let preserveMode {
            // Preserve the original file's POSIX permissions regardless of process umask.
            guard Darwin.fchmod(tempFD, preserveMode) == 0 else {
                throw DocumentWriteError.ioFailure(operation: "temp_chmod", errno: errno)
            }
        }

        try writeAll(bytes, to: tempFD)
        try hooks.afterTempFileWriteBeforeSync?()

        // Flush staged file contents before closing and before final pre-rename checks.
        while Darwin.fsync(tempFD) != 0 {
            let err = errno
            if err == EINTR { continue }
            throw DocumentWriteError.ioFailure(operation: "fsync", errno: err)
        }

        let version = DocumentFileStat.read(tempFD)?.version

        // Close before final reauthorization/revalidation/rename and check delayed write errors (ENOSPC/EIO).
        fdOpen = false
        try closeSyncedFile(tempFD)

        succeeded = true
        return StagedTempFile(name: tempName, identity: identity, version: version)
    }

    /// Both operations publish exclusively. A hard link keeps the staging name
    /// and inode, so the caller must still remove the staging name on success.
    static func publishExclusive(parentFD: Int32, tempName: String, name: String, hooks: DocumentWriteHooks) throws -> Bool {
        let code: Int32
        if let injected = hooks.exclusiveRenameError {
            code = injected
        } else if Darwin.renameatx_np(parentFD, tempName, parentFD, name, UInt32(RENAME_EXCL)) == 0 {
            _ = Darwin.fsync(parentFD)
            return false
        } else {
            code = errno
        }
        guard code == ENOTSUP else { throw DocumentWriteError.ioFailure(operation: "rename", errno: code) }
        guard Darwin.linkat(parentFD, tempName, parentFD, name, 0) == 0 else {
            throw DocumentWriteError.ioFailure(operation: "linkat", errno: errno)
        }
        _ = Darwin.fsync(parentFD)
        return true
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
        hooks: DocumentWriteHooks
    ) throws -> Bool {
        try hooks.beforeAtomicRename?()

        if isCreate {
            do {
                return try publishExclusive(parentFD: parentFD, tempName: tempName, name: targetFileName, hooks: hooks)
            } catch DocumentWriteError.ioFailure(_, EEXIST) {
                throw try makeConcurrentCreateConflictError(libraryID: libraryID, parentFD: parentFD, target: target)
            }
        } else {
            if Darwin.renameat(parentFD, tempName, parentFD, targetFileName) != 0 {
                throw DocumentWriteError.ioFailure(operation: "rename", errno: errno)
            }
            _ = Darwin.fsync(parentFD)
            return false
        }
    }

    private static func makeConcurrentCreateConflictError(
        libraryID: UUID,
        parentFD: Int32,
        target: ValidatedWriteTarget
    ) throws -> DocumentWriteError {
        switch try DocumentWritePathGuard.inspectLeaf(
            in: parentFD,
            fileName: target.fileName,
            relativePath: target.relativePath
        ) {
        case .regularFile:
            let freshRevision = try DocumentWritePathGuard.streamRevisionOfRegularFile(
                in: parentFD,
                fileName: target.fileName,
                relativePath: target.relativePath
            )
            return DocumentWriteError.conflict(
                DocumentWriteConflict(
                    libraryID: libraryID,
                    path: target.relativePath,
                    reason: .alreadyExists,
                    expectedRevision: nil,
                    currentRevision: freshRevision
                )
            )
        case .missing:
            return DocumentWriteError.ioFailure(operation: "rename", errno: EEXIST)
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
            throw DocumentWriteError.ioFailure(operation: "write", errno: errorCode)
        }
    }
}
