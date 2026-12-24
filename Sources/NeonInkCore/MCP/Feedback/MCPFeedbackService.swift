import Darwin
import Foundation

// MARK: - Test Hooks

package struct MCPFeedbackHooks: Sendable {
    var fileAccess: MCPFileAccess.TestHooks
    var beforeStoreRead: (@Sendable () throws -> Void)?
    var beforeReturnGetComments: (@Sendable () throws -> Void)?
    var beforeStoreReply: (@Sendable () throws -> Void)?
    var beforeCommitReauthorize: (@Sendable () throws -> Void)?
    var beforeReturnReply: (@Sendable () throws -> Void)?
    var onInLockFullRehash: (@Sendable () -> Void)?
    var forceUnavailableWriteGenerationCount: Bool

    init(
        fileAccess: MCPFileAccess.TestHooks = MCPFileAccess.TestHooks(),
        beforeStoreRead: (@Sendable () throws -> Void)? = nil,
        beforeReturnGetComments: (@Sendable () throws -> Void)? = nil,
        beforeStoreReply: (@Sendable () throws -> Void)? = nil,
        beforeCommitReauthorize: (@Sendable () throws -> Void)? = nil,
        beforeReturnReply: (@Sendable () throws -> Void)? = nil,
        onInLockFullRehash: (@Sendable () -> Void)? = nil,
        forceUnavailableWriteGenerationCount: Bool = false
    ) {
        self.fileAccess = fileAccess
        self.beforeStoreRead = beforeStoreRead
        self.beforeReturnGetComments = beforeReturnGetComments
        self.beforeStoreReply = beforeStoreReply
        self.beforeCommitReauthorize = beforeCommitReauthorize
        self.beforeReturnReply = beforeReturnReply
        self.onInLockFullRehash = onInLockFullRehash
        self.forceUnavailableWriteGenerationCount = forceUnavailableWriteGenerationCount
    }

    package static let none = MCPFeedbackHooks()
}

// MARK: - MCPFeedbackService

/// Core authorization and privacy-scoped service for Milestone 4 MCP shared feedback operations
/// (`get_comments` and `reply_to_comment`).
///
/// Security and scope invariants:
/// - Fail-closed per-call authorization via `MCPAccessStore`, verifying live library registration,
///   grant level (`.readOnly`/`.readWrite` for reads; `.readWrite` only for replies), root path,
///   and root `(dev, ino)` filesystem identity.
/// - Enforces relative-path syntax, supported formats (Markdown/HTML), library exclusions
///   (including case-insensitive volumes, hidden files, and macOS packages), and `O_NOFOLLOW`
///   containment via `MCPFileAccess`.
/// - Resolves the kernel-verified canonical on-disk relative path before scoping `DocumentID`,
///   and defensively filters store results to that exact `(libraryID, canonicalPath)`.
/// - Only explicitly shared comment threads from `SharedCommentStore` are ever queried; private
///   notes, implicit anchor context/prefix/suffix, drafts, approval decisions, local paths, and
///   unrelated library metadata are never exposed.
/// - `reply_to_comment` verifies live `expected_revision` and canonical path, then invokes
///   `SharedCommentStore.reply(..., author: .agent, beforePersist:)` so endpoint lifetime,
///   scoped write grant, root path and `(dev, ino)` identity, exclusions, live canonical path,
///   and exact `expected_revision` are all re-verified inside `SharedCommentStore`'s exclusive
///   write lock immediately before atomic persistence.
public struct MCPFeedbackService: Sendable {
    public let accessStore: MCPAccessStore
    public let commentStore: SharedCommentStore
    public let limits: MCPFeedbackLimits

    private let lifetimeCheck: (@Sendable () throws -> Void)?
    private let onReplyCommitted: (@Sendable (DocumentID) -> Void)?
    private let hooks: MCPFeedbackHooks

    public init(
        accessStore: MCPAccessStore,
        commentStore: SharedCommentStore,
        limits: MCPFeedbackLimits = .default,
        lifetimeCheck: (@Sendable () throws -> Void)? = nil,
        onReplyCommitted: (@Sendable (DocumentID) -> Void)? = nil
    ) {
        self.init(
            accessStore: accessStore,
            commentStore: commentStore,
            limits: limits,
            lifetimeCheck: lifetimeCheck,
            onReplyCommitted: onReplyCommitted,
            hooks: .none
        )
    }

    package init(
        accessStore: MCPAccessStore,
        commentStore: SharedCommentStore,
        limits: MCPFeedbackLimits = .default,
        lifetimeCheck: (@Sendable () throws -> Void)? = nil,
        onReplyCommitted: (@Sendable (DocumentID) -> Void)? = nil,
        hooks: MCPFeedbackHooks = .none
    ) {
        self.accessStore = accessStore
        self.commentStore = commentStore
        self.limits = limits
        self.lifetimeCheck = lifetimeCheck
        self.onReplyCommitted = onReplyCommitted
        self.hooks = hooks
    }

    // MARK: - get_comments

    /// Returns bounded, paged, explicitly shared comment threads for the canonical document at
    /// `(request.libraryID, request.path)`.
    ///
    /// Requires current read authorization (`.readOnly` or `.readWrite`). Re-verifies authorization,
    /// root identity, and exclusions before querying the store and before returning any data.
    public func getComments(_ request: MCPGetCommentsRequest) async throws -> MCPGetCommentsResponse {
        try checkActive()

        // 1. Pure input validation before any library lookup or filesystem probe.
        try validateRequestPathSyntaxAndFormat(request.path)
        let effectiveMaxMessages = try validatePagination(
            limit: request.limit,
            offset: request.offset,
            maxMessagesPerThread: request.maxMessagesPerThread
        )

        // 2. Authorize read access and verify live canonical document on disk.
        let authorizedLibrary = try authorize(libraryID: request.libraryID, write: false)
        let verifiedDocument = try verifyLiveDocument(
            in: authorizedLibrary,
            requestedPath: request.path,
            requireWrite: false
        )

        // 3. Re-verify authorization/exclusions/identity before touching the comment store.
        try hooks.beforeStoreRead?()
        try verifyActiveGrantAndScope(
            libraryID: request.libraryID,
            write: false,
            expectedLibrary: verifiedDocument.library,
            expectedRootIdentity: verifiedDocument.rootIdentity,
            canonicalPath: verifiedDocument.canonicalPath
        )

        // 4. Query only explicitly shared threads scoped to the exact canonical DocumentID.
        let documentID = DocumentID(
            libraryID: verifiedDocument.library.id,
            relativePath: verifiedDocument.canonicalPath
        )
        let rawThreads = try await loadStoredThreads(
            for: documentID,
            expectedLibrary: verifiedDocument.library,
            expectedRootIdentity: verifiedDocument.rootIdentity,
            canonicalPath: verifiedDocument.canonicalPath
        )

        // 5. Post-read re-authorization before returning any shared feedback content.
        try hooks.beforeReturnGetComments?()
        try verifyActiveGrantAndScope(
            libraryID: request.libraryID,
            write: false,
            expectedLibrary: verifiedDocument.library,
            expectedRootIdentity: verifiedDocument.rootIdentity,
            canonicalPath: verifiedDocument.canonicalPath
        )

        // 6. Defensively enforce exact DocumentID scope, apply resolution filter, precompute
        //    sort keys once without allocating intermediate arrays, sort, and page.
        let scopedThreads = rawThreads
            .compactMap { thread -> (thread: SharedCommentThread, earliestDate: Date, lowercasedID: String)? in
                guard thread.documentID == documentID else { return nil }
                guard request.includeResolved || !thread.isResolved else { return nil }
                return (
                    thread: thread,
                    earliestDate: Self.earliestMessageDate(in: thread),
                    lowercasedID: encodeCanonicalUUID(thread.id)
                )
            }
            .sorted { lhs, rhs in
                if lhs.earliestDate != rhs.earliestDate {
                    return lhs.earliestDate < rhs.earliestDate
                }
                return lhs.lowercasedID < rhs.lowercasedID
            }
            .map(\.thread)

        let totalCount = scopedThreads.count
        let pageSlice: ArraySlice<SharedCommentThread>
        if request.offset < totalCount {
            let endIndex = min(totalCount, request.offset + request.limit)
            pageSlice = scopedThreads[request.offset..<endIndex]
        } else {
            pageSlice = []
        }

        let hasMore = (request.offset + pageSlice.count) < totalCount
        var anyContentTruncated = false
        var projectedThreads: [MCPFeedbackThread] = []
        projectedThreads.reserveCapacity(pageSlice.count)

        for stored in pageSlice {
            let projected = projectThread(stored, maxMessages: effectiveMaxMessages)
            if projected.truncated {
                anyContentTruncated = true
            }
            projectedThreads.append(projected.thread)
        }

        return MCPGetCommentsResponse(
            libraryID: verifiedDocument.library.id,
            path: verifiedDocument.canonicalPath,
            format: verifiedDocument.format,
            revision: verifiedDocument.revision,
            threads: projectedThreads,
            totalCount: totalCount,
            limit: request.limit,
            offset: request.offset,
            hasMore: hasMore,
            truncated: hasMore || anyContentTruncated
        )
    }

    // MARK: - reply_to_comment

    /// Appends an `.agent` reply to an existing explicitly shared comment thread on the canonical
    /// document at `(request.libraryID, request.path)`.
    ///
    /// Requires `.readWrite` authorization, matching live `expected_revision`, valid thread membership
    /// on the exact canonical document, and a fresh in-lock recheck of endpoint lifetime, write grant,
    /// root identity, exclusions, canonical path, and live disk revision immediately before atomic
    /// persistence. Does not resolve threads or modify approval state.
    public func replyToComment(_ request: MCPReplyToCommentRequest) async throws -> MCPReplyToCommentResponse {
        try checkActive()

        // 1. Pure input validation before any library lookup or filesystem probe.
        try validateRequestPathSyntaxAndFormat(request.path)
        try validateExpectedRevision(request.expectedRevision)
        try validateReplyBody(request.body)

        // 2. Authorize read/write access and verify live canonical document + expected_revision.
        let authorizedLibrary = try authorize(libraryID: request.libraryID, write: true)
        let initialDocument = try verifyLiveDocument(
            in: authorizedLibrary,
            requestedPath: request.path,
            requireWrite: true
        )

        if initialDocument.revision != request.expectedRevision {
            // Confirm caller is still authorized before disclosing current_revision in a conflict.
            try verifyActiveGrantAndScope(
                libraryID: request.libraryID,
                write: true,
                expectedLibrary: initialDocument.library,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            throw MCPFeedbackError.staleRevision(
                expectedRevision: request.expectedRevision,
                currentRevision: initialDocument.revision
            )
        }

        let documentID = DocumentID(
            libraryID: initialDocument.library.id,
            relativePath: initialDocument.canonicalPath
        )

        // 3. Commit the reply as `.agent` (callers can never spoof `.human`), re-verifying
        //    endpoint lifetime, write grant, root identity, exclusions, canonical path, and
        //    exact live revision inside `SharedCommentStore`'s write lock immediately before
        //    persistence.
        try hooks.beforeStoreReply?()
        let updatedThread = try await commitAgentReply(
            documentID: documentID,
            threadID: request.threadID,
            body: request.body,
            expectedRevision: request.expectedRevision,
            initialDocument: initialDocument
        )

        // 4. Post-commit read-scope check before returning prior thread contents.
        //    The write itself was strictly authorized under `.readWrite` inside the store lock
        //    and `onReplyCommitted` has already fired. Requiring read scope here prevents
        //    disclosing prior reviewer feedback after revocation, exclusion, or root swap while
        //    avoiding a duplicate-inducing false `write_access_required` error if the grant was
        //    merely downgraded to `.readOnly` after commit.
        try hooks.beforeReturnReply?()
        try verifyActiveGrantAndScope(
            libraryID: request.libraryID,
            write: false,
            expectedLibrary: initialDocument.library,
            expectedRootIdentity: initialDocument.rootIdentity,
            canonicalPath: initialDocument.canonicalPath
        )

        guard let appendedRawMessage = updatedThread.messages.last,
              appendedRawMessage.author == .agent else {
            throw MCPFeedbackError.storageUnavailable
        }

        let projectedThread = projectThread(
            updatedThread,
            maxMessages: limits.defaultMessagesPerThread
        ).thread
        let projectedReply = projectMessage(appendedRawMessage).message

        return MCPReplyToCommentResponse(
            libraryID: initialDocument.library.id,
            path: initialDocument.canonicalPath,
            format: initialDocument.format,
            revision: request.expectedRevision,
            thread: projectedThread,
            reply: projectedReply
        )
    }

    // MARK: - Validation Helpers

    private func checkActive() throws {
        try Task.checkCancellation()
        try lifetimeCheck?()
    }

    private func validateRequestPathSyntaxAndFormat(_ path: String) throws {
        do {
            _ = try MCPArgumentValidator.validateDocumentPath(
                path,
                key: "path",
                allowedFormats: .markdownOrHTML,
                maxBytes: limits.maxPathBytes
            )
        } catch let error as MCPArgumentValidationError {
            throw Self.mapValidationError(error, path: path)
        }
    }

    private func validatePagination(
        limit: Int,
        offset: Int,
        maxMessagesPerThread: Int?
    ) throws -> Int {
        guard (1...limits.maxThreadsLimit).contains(limit) else {
            throw MCPFeedbackError.invalidArguments(
                reason: "Argument 'limit' must be between 1 and \(limits.maxThreadsLimit)."
            )
        }
        guard (0...limits.maxOffset).contains(offset) else {
            throw MCPFeedbackError.invalidArguments(
                reason: "Argument 'offset' must be between 0 and \(limits.maxOffset)."
            )
        }
        if let requestedMaxMessages = maxMessagesPerThread {
            guard (1...limits.maxMessagesPerThread).contains(requestedMaxMessages) else {
                throw MCPFeedbackError.invalidArguments(
                    reason: "Argument 'max_messages_per_thread' must be between 1 and \(limits.maxMessagesPerThread)."
                )
            }
            return requestedMaxMessages
        }
        return limits.defaultMessagesPerThread
    }

    private func validateExpectedRevision(_ revision: String) throws {
        guard MCPArgumentValidator.isValidRevision(revision) else {
            throw MCPFeedbackError.invalidArguments(
                reason: "Argument 'expected_revision' must be a lowercase 64-character SHA-256 hex digest."
            )
        }
    }

    private func validateReplyBody(_ body: String) throws {
        do {
            _ = try MCPArgumentValidator.validateNonEmptyString(
                body,
                key: "body",
                maxBytes: limits.maxReplyBodyBytes
            )
        } catch let error as MCPArgumentValidationError {
            throw Self.mapValidationError(error, path: nil)
        }
    }

    private static func mapValidationError(
        _ error: MCPArgumentValidationError,
        path: String?
    ) -> MCPFeedbackError {
        switch error.code {
        case .payloadTooLarge:
            return .payloadTooLarge(reason: error.message)
        case .invalidPath:
            return .invalidPath(reason: error.message)
        case .unsupportedFormat:
            return .unsupportedFormat(path: path ?? "")
        default:
            return .invalidArguments(reason: error.message)
        }
    }

    // MARK: - Authorization & Guarded Disk Verification

    /// Data-only file fingerprint requiring a non-zero kernel `ATTR_CMN_GEN_COUNT`.
    /// When absent (unsupported filesystem or `mmap`'d file), callers fall back to full SHA-256.
    private struct DocumentFastFingerprint: Equatable, Sendable {
        let deviceID: Int64
        let inode: UInt64
        let inodeGeneration: UInt32
        let fileSize: Int64
        let writeGenerationCount: UInt32
    }

    private struct DocumentReadStabilitySnapshot: Equatable, Sendable {
        let deviceID: Int64
        let inode: UInt64
        let inodeGeneration: UInt32
        let fileSize: Int64
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64
        let writeGenerationCount: UInt32?

        var fastFingerprint: DocumentFastFingerprint? {
            guard let writeGenerationCount else { return nil }
            return DocumentFastFingerprint(
                deviceID: deviceID,
                inode: inode,
                inodeGeneration: inodeGeneration,
                fileSize: fileSize,
                writeGenerationCount: writeGenerationCount
            )
        }
    }

    private struct VerifiedLiveDocument: Sendable {
        let library: LibraryRecord
        let rootIdentity: FilesystemIdentity
        let canonicalPath: String
        let format: DocumentFormat
        let revision: String
        let fastFingerprint: DocumentFastFingerprint?
    }

    private func authorize(libraryID: UUID, write: Bool) throws -> LibraryRecord {
        do {
            return try accessStore.authorize(libraryID: libraryID, write: write)
        } catch let error as MCPAccessError {
            throw Self.mapAccessError(error)
        } catch {
            throw MCPFeedbackError.accessConfigurationUnavailable
        }
    }

    private func verifyLiveDocument(
        in library: LibraryRecord,
        requestedPath: String,
        requireWrite: Bool
    ) throws -> VerifiedLiveDocument {
        let pinnedRoot = try openAuthorizedPinnedRoot(for: library, requireWrite: requireWrite)
        defer { pinnedRoot.close() }

        guard let rootIdentity = Self.directoryIdentity(of: pinnedRoot.fd) else {
            throw MCPFeedbackError.accessDenied
        }

        let inspected: (revision: String, canonicalPath: String, format: DocumentFormat, fastFingerprint: DocumentFastFingerprint?)
        do {
            let fileFD = try openRegularFileUnderPinnedRoot(
                pinnedRoot: pinnedRoot,
                library: library,
                requestedPath: requestedPath
            )
            defer { _ = Darwin.close(fileFD) }

            hooks.fileAccess.afterOpenFile?(requestedPath)

            _ = try verifyOpenedFileWithinRoot(
                fd: fileFD,
                requestedPath: requestedPath,
                pinnedRoot: pinnedRoot,
                exclusions: library.exclusions
            )

            let hashed = try hashOpenFileWithStability(fd: fileFD, path: requestedPath)
            let canonicalPath = try verifyOpenedFileWithinRoot(
                fd: fileFD,
                requestedPath: requestedPath,
                pinnedRoot: pinnedRoot,
                exclusions: library.exclusions
            )
            let ext = (canonicalPath as NSString).pathExtension
            guard let format = DocumentFormat.from(fileExtension: ext) else {
                throw MCPReadError.unsupportedFileType(path: requestedPath)
            }
            inspected = (
                revision: hashed.revision,
                canonicalPath: canonicalPath,
                format: format,
                fastFingerprint: hashed.fastFingerprint
            )
        } catch let readError as MCPReadError {
            try checkActive()
            _ = try authorize(libraryID: library.id, write: requireWrite)
            throw Self.mapReadError(readError)
        } catch {
            try checkActive()
            _ = try authorize(libraryID: library.id, write: requireWrite)
            throw MCPFeedbackError.documentUnreadable
        }

        try checkActive()

        return VerifiedLiveDocument(
            library: library,
            rootIdentity: rootIdentity,
            canonicalPath: inspected.canonicalPath,
            format: inspected.format,
            revision: inspected.revision,
            fastFingerprint: inspected.fastFingerprint
        )
    }

    private func openAuthorizedPinnedRoot(
        for library: LibraryRecord,
        requireWrite: Bool
    ) throws -> MCPFileAccess.PinnedRoot {
        do {
            return try MCPFileAccess.openPinnedRoot(for: library, hooks: hooks.fileAccess)
        } catch let readError as MCPReadError {
            try checkActive()
            _ = try authorize(libraryID: library.id, write: requireWrite)
            throw Self.mapReadError(readError)
        } catch {
            try checkActive()
            _ = try authorize(libraryID: library.id, write: requireWrite)
            throw MCPFeedbackError.accessDenied
        }
    }

    private func verifyActiveGrantAndScope(
        libraryID: UUID,
        write: Bool,
        expectedLibrary: LibraryRecord,
        expectedRootIdentity: FilesystemIdentity,
        canonicalPath: String
    ) throws {
        try checkActive()

        let activeLibrary = try authorize(libraryID: libraryID, write: write)
        guard activeLibrary.id == expectedLibrary.id,
              activeLibrary.rootPath == expectedLibrary.rootPath else {
            throw MCPFeedbackError.accessDenied
        }

        let pinnedRoot: MCPFileAccess.PinnedRoot
        do {
            pinnedRoot = try MCPFileAccess.openPinnedRoot(for: activeLibrary, hooks: hooks.fileAccess)
        } catch {
            throw MCPFeedbackError.accessDenied
        }
        defer { pinnedRoot.close() }

        guard let liveRootIdentity = Self.directoryIdentity(of: pinnedRoot.fd),
              liveRootIdentity == expectedRootIdentity else {
            throw MCPFeedbackError.accessDenied
        }

        if MCPFileAccess.isPathExcluded(
            relativePath: canonicalPath,
            exclusions: activeLibrary.exclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: false
        ) || MCPFileAccess.hasPackageAncestorOnDisk(
            realRelativePath: canonicalPath,
            pinnedRootRealPath: pinnedRoot.realPath,
            includeLeaf: false
        ) {
            throw MCPFeedbackError.excludedPath(path: canonicalPath)
        }
    }

    private func verifyPreCommitInLock(
        expectedRevision: String,
        initialDocument: VerifiedLiveDocument
    ) throws {
        try hooks.beforeCommitReauthorize?()
        try checkActive()

        let commitLibrary = try authorize(libraryID: initialDocument.library.id, write: true)
        guard commitLibrary.id == initialDocument.library.id,
              commitLibrary.rootPath == initialDocument.library.rootPath else {
            throw MCPFeedbackError.accessDenied
        }

        let pinnedRoot = try openAuthorizedPinnedRoot(for: commitLibrary, requireWrite: true)
        defer { pinnedRoot.close() }

        guard let liveRootIdentity = Self.directoryIdentity(of: pinnedRoot.fd),
              liveRootIdentity == initialDocument.rootIdentity else {
            throw MCPFeedbackError.accessDenied
        }

        let fileFD: Int32
        let canonicalPathBeforeCheck: String
        let liveStability: DocumentReadStabilitySnapshot
        do {
            fileFD = try openRegularFileUnderPinnedRoot(
                pinnedRoot: pinnedRoot,
                library: commitLibrary,
                requestedPath: initialDocument.canonicalPath
            )
        } catch let readError as MCPReadError {
            try checkActive()
            _ = try authorize(libraryID: commitLibrary.id, write: true)
            throw Self.mapReadError(readError)
        } catch {
            try checkActive()
            _ = try authorize(libraryID: commitLibrary.id, write: true)
            throw MCPFeedbackError.documentUnreadable
        }
        defer { _ = Darwin.close(fileFD) }

        do {
            hooks.fileAccess.afterOpenFile?(initialDocument.canonicalPath)
            canonicalPathBeforeCheck = try verifyOpenedFileWithinRoot(
                fd: fileFD,
                requestedPath: initialDocument.canonicalPath,
                pinnedRoot: pinnedRoot,
                exclusions: commitLibrary.exclusions
            )
            liveStability = try readStabilitySnapshot(
                forFD: fileFD,
                path: initialDocument.canonicalPath
            )
        } catch let readError as MCPReadError {
            try checkActive()
            _ = try authorize(libraryID: commitLibrary.id, write: true)
            throw Self.mapReadError(readError)
        } catch {
            try checkActive()
            _ = try authorize(libraryID: commitLibrary.id, write: true)
            throw MCPFeedbackError.documentUnreadable
        }

        guard canonicalPathBeforeCheck == initialDocument.canonicalPath else {
            try verifyActiveGrantAndScope(
                libraryID: initialDocument.library.id,
                write: true,
                expectedLibrary: commitLibrary,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            throw MCPFeedbackError.documentNotFound(path: initialDocument.canonicalPath)
        }

        // Fast path: when both pre-lock and in-lock inspections observe a non-zero kernel
        // `ATTR_CMN_GEN_COUNT` and identical `(dev, ino, gen, size, writeGenCount)` on the
        // verified descriptor, file bytes have not changed and we avoid re-reading/hashing
        // megabytes inside `SharedCommentStore`'s exclusive lock.
        if let expectedFP = initialDocument.fastFingerprint,
           let liveFP = liveStability.fastFingerprint,
           liveFP == expectedFP {
            try checkActive()
            return
        }

        // Slow path: fingerprint changed or kernel write generation count is unavailable
        // (e.g., `mmap`'d file or unsupported volume). Re-hash the already-opened descriptor
        // in place and confirm authorization before disclosing any conflict revision.
        hooks.onInLockFullRehash?()
        let liveRevision: String
        let canonicalPathAfterRead: String
        do {
            liveRevision = try hashOpenFileWithStability(
                fd: fileFD,
                path: initialDocument.canonicalPath
            ).revision
            canonicalPathAfterRead = try verifyOpenedFileWithinRoot(
                fd: fileFD,
                requestedPath: initialDocument.canonicalPath,
                pinnedRoot: pinnedRoot,
                exclusions: commitLibrary.exclusions
            )
        } catch let readError as MCPReadError {
            try checkActive()
            _ = try authorize(libraryID: commitLibrary.id, write: true)
            throw Self.mapReadError(readError)
        } catch {
            try checkActive()
            _ = try authorize(libraryID: commitLibrary.id, write: true)
            throw MCPFeedbackError.documentUnreadable
        }

        guard canonicalPathAfterRead == initialDocument.canonicalPath else {
            try verifyActiveGrantAndScope(
                libraryID: initialDocument.library.id,
                write: true,
                expectedLibrary: commitLibrary,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            throw MCPFeedbackError.documentNotFound(path: initialDocument.canonicalPath)
        }
        if liveRevision != expectedRevision {
            try verifyActiveGrantAndScope(
                libraryID: initialDocument.library.id,
                write: true,
                expectedLibrary: commitLibrary,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            throw MCPFeedbackError.staleRevision(
                expectedRevision: expectedRevision,
                currentRevision: liveRevision
            )
        }

        try checkActive()
    }

    private func openRegularFileUnderPinnedRoot(
        pinnedRoot: MCPFileAccess.PinnedRoot,
        library: LibraryRecord,
        requestedPath: String
    ) throws -> Int32 {
        let (components, _) = try MCPFileAccess.validateDocumentPath(
            requestedPath,
            exclusions: library.exclusions
        )
        if MCPFileAccess.isPathExcluded(
            relativePath: requestedPath,
            exclusions: library.exclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: false
        ) {
            throw MCPReadError.excludedPath(path: requestedPath)
        }

        var currentDirFD = pinnedRoot.fd
        var ownsCurrentDirFD = false

        for dirComponent in components.dropLast() {
            let nextDirFD = LocalFileAccess.openat(
                currentDirFD,
                dirComponent,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            let openErr = nextDirFD < 0 ? errno : 0
            if nextDirFD < 0 {
                var lst = stat()
                let isSymlink = Darwin.fstatat(currentDirFD, dirComponent, &lst, AT_SYMLINK_NOFOLLOW) == 0
                    && (lst.st_mode & S_IFMT) == S_IFLNK
                if ownsCurrentDirFD {
                    _ = Darwin.close(currentDirFD)
                }
                if isSymlink || openErr == ELOOP {
                    throw MCPReadError.symlinkNotAllowed(path: requestedPath)
                }
                if openErr == ENOENT || openErr == ENOTDIR {
                    throw MCPReadError.documentNotFound(path: requestedPath)
                }
                throw MCPReadError.unreadableDocument(path: requestedPath)
            }
            if let dirRealPath = MCPFileAccess.resolveRealPath(forFD: nextDirFD, hooks: hooks.fileAccess),
               MCPFileAccess.isPackageDirectory(atRealPath: dirRealPath) {
                _ = Darwin.close(nextDirFD)
                if ownsCurrentDirFD {
                    _ = Darwin.close(currentDirFD)
                }
                throw MCPReadError.excludedPath(path: requestedPath)
            }
            if ownsCurrentDirFD {
                _ = Darwin.close(currentDirFD)
            }
            currentDirFD = nextDirFD
            ownsCurrentDirFD = true
        }

        let fileName = components[components.count - 1]
        let fileFD = LocalFileAccess.openat(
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
                throw MCPReadError.symlinkNotAllowed(path: requestedPath)
            }
            if openErr == ENOENT {
                throw MCPReadError.documentNotFound(path: requestedPath)
            }
            if openErr == EISDIR || openErr == ENXIO || (statOK && (lst.st_mode & S_IFMT) != S_IFREG) {
                throw MCPReadError.notRegularFile(path: requestedPath)
            }
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }
        if ownsCurrentDirFD {
            _ = Darwin.close(currentDirFD)
        }

        var st = stat()
        if Darwin.fstat(fileFD, &st) != 0 {
            let err = errno
            _ = Darwin.close(fileFD)
            if err == ENOENT {
                throw MCPReadError.documentNotFound(path: requestedPath)
            }
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }

        guard (st.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fileFD)
            throw MCPReadError.notRegularFile(path: requestedPath)
        }

        return fileFD
    }

    private func verifyOpenedFileWithinRoot(
        fd: Int32,
        requestedPath: String,
        pinnedRoot: MCPFileAccess.PinnedRoot,
        exclusions: [String]
    ) throws -> String {
        try MCPFileAccess.verifyPinnedRootUnchanged(pinnedRoot, hooks: hooks.fileAccess)

        guard let realFilePath = MCPFileAccess.resolveRealPath(forFD: fd, hooks: hooks.fileAccess) else {
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }

        guard let realRelPath = MCPFileAccess.relativePath(
            fromRootRealPath: pinnedRoot.realPath,
            toFileRealPath: realFilePath,
            isCaseSensitive: pinnedRoot.isCaseSensitiveVolume
        ) else {
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }

        if MCPFileAccess.isPathExcluded(
            relativePath: realRelPath,
            exclusions: exclusions,
            isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
            isDirectory: false
        ) || MCPFileAccess.hasPackageAncestorOnDisk(
            realRelativePath: realRelPath,
            pinnedRootRealPath: pinnedRoot.realPath,
            includeLeaf: false
        ) {
            throw MCPReadError.excludedPath(path: requestedPath)
        }

        let realExt = (realRelPath as NSString).pathExtension
        guard DocumentFormat.from(fileExtension: realExt) != nil else {
            throw MCPReadError.unsupportedFileType(path: requestedPath)
        }

        guard Self.pathsMatch(
            realRelPath,
            requestedPath,
            isCaseSensitive: pinnedRoot.isCaseSensitiveVolume
        ) else {
            throw MCPReadError.unreadableDocument(path: requestedPath)
        }

        return realRelPath
    }

    private func hashOpenFileWithStability(
        fd: Int32,
        path: String
    ) throws -> (revision: String, fastFingerprint: DocumentFastFingerprint?) {
        let maxAttempts = 2
        var attempt = 0
        while true {
            attempt += 1
            let before = try readStabilitySnapshot(forFD: fd, path: path)
            let digest: String
            do {
                digest = try DocumentRevisionHasher.sha256Hex(fileDescriptor: fd)
            } catch {
                throw MCPReadError.unreadableDocument(path: path)
            }
            let after = try readStabilitySnapshot(forFD: fd, path: path)
            if before == after {
                return (revision: digest, fastFingerprint: after.fastFingerprint)
            }
            guard attempt < maxAttempts, Darwin.lseek(fd, 0, SEEK_SET) == 0 else {
                throw MCPReadError.unreadableDocument(path: path)
            }
        }
    }

    private func readStabilitySnapshot(
        forFD fd: Int32,
        path: String
    ) throws -> DocumentReadStabilitySnapshot {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG else {
            throw MCPReadError.unreadableDocument(path: path)
        }

        let writeGenCount: UInt32? = hooks.forceUnavailableWriteGenerationCount
            ? nil
            : MCPFileAccess.dataWriteGenerationCount(forFD: fd)

        return DocumentReadStabilitySnapshot(
            deviceID: Int64(st.st_dev),
            inode: UInt64(st.st_ino),
            inodeGeneration: UInt32(st.st_gen),
            fileSize: Int64(st.st_size),
            mtimeSeconds: Int64(st.st_mtimespec.tv_sec),
            mtimeNanoseconds: Int64(st.st_mtimespec.tv_nsec),
            writeGenerationCount: writeGenCount
        )
    }

    private static func pathsMatch(_ lhs: String, _ rhs: String, isCaseSensitive: Bool) -> Bool {
        let normL = lhs.precomposedStringWithCanonicalMapping
        let normR = rhs.precomposedStringWithCanonicalMapping
        if isCaseSensitive {
            return normL == normR
        }
        return normL.caseInsensitiveCompare(normR) == .orderedSame
    }

    // MARK: - Store Bridging (Non-Leaky Errors)

    private func loadStoredThreads(
        for documentID: DocumentID,
        expectedLibrary: LibraryRecord,
        expectedRootIdentity: FilesystemIdentity,
        canonicalPath: String
    ) async throws -> [SharedCommentThread] {
        do {
            return try await commentStore.threads(for: documentID)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch let feedbackError as MCPFeedbackError {
            throw feedbackError
        } catch {
            try checkActive()
            try verifyActiveGrantAndScope(
                libraryID: documentID.libraryID,
                write: false,
                expectedLibrary: expectedLibrary,
                expectedRootIdentity: expectedRootIdentity,
                canonicalPath: canonicalPath
            )
            throw MCPFeedbackError.storageUnavailable
        }
    }

    private func commitAgentReply(
        documentID: DocumentID,
        threadID: UUID,
        body: String,
        expectedRevision: String,
        initialDocument: VerifiedLiveDocument
    ) async throws -> SharedCommentThread {
        do {
            let updated = try await commentStore.reply(
                documentID: documentID,
                threadID: threadID,
                body: body,
                author: .agent,
                beforePersist: {
                    try self.verifyPreCommitInLock(
                        expectedRevision: expectedRevision,
                        initialDocument: initialDocument
                    )
                }
            )
            // The reply is now durably persisted in SharedCommentStore. Notify listeners
            // immediately so local UI state refreshes even if a post-commit check fails.
            onReplyCommitted?(documentID)
            guard updated.id == threadID, updated.documentID == documentID else {
                throw MCPFeedbackError.storageUnavailable
            }
            return updated
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch let feedbackError as MCPFeedbackError {
            throw feedbackError
        } catch let storeError as AnnotationStoreError {
            try checkActive()
            try verifyActiveGrantAndScope(
                libraryID: documentID.libraryID,
                write: true,
                expectedLibrary: initialDocument.library,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            switch storeError {
            case .threadNotFound:
                throw MCPFeedbackError.threadNotFound(threadID: threadID)
            case .capacityExceeded(let limit):
                throw MCPFeedbackError.threadCapacityExceeded(limit: limit)
            case .bodyTooLong(let maxCharacters):
                throw MCPFeedbackError.payloadTooLarge(
                    reason: "Argument 'body' exceeds maximum length of \(maxCharacters) characters."
                )
            case .emptyBody, .invalidBody:
                throw MCPFeedbackError.invalidArguments(
                    reason: storeError.localizedDescription
                )
            case .invalidDocumentPath, .invalidDocumentRename, .invalidAnchor,
                 .noteNotFound, .corruptedStorage, .persistenceFailed:
                throw MCPFeedbackError.storageUnavailable
            }
        } catch {
            try checkActive()
            try verifyActiveGrantAndScope(
                libraryID: documentID.libraryID,
                write: true,
                expectedLibrary: initialDocument.library,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            throw MCPFeedbackError.storageUnavailable
        }
    }

    // MARK: - Bounded Privacy-Safe Projection

    /// Projects a `SharedCommentThread` onto the strict MCP wire allow-list.
    ///
    /// Intentionally omits implicit anchor prefix/suffix/context, UTF-16 ranges, surface kind,
    /// resolution timestamps, private notes, drafts, and approval metadata.
    private func projectThread(
        _ stored: SharedCommentThread,
        maxMessages: Int
    ) -> (thread: MCPFeedbackThread, truncated: Bool) {
        let boundedQuote = truncateUTF8Scalars(stored.anchor.quote, maxBytes: limits.maxQuoteBytes)
        let totalMessageCount = stored.messages.count
        let messagesTruncated = totalMessageCount > maxMessages
        let visibleRawMessages: ArraySlice<SharedCommentMessage> = messagesTruncated
            ? stored.messages.suffix(maxMessages)
            : stored.messages[...]

        var anyMessageBodyTruncated = false
        var projectedMessages: [MCPFeedbackMessage] = []
        projectedMessages.reserveCapacity(visibleRawMessages.count)
        for rawMessage in visibleRawMessages {
            let projected = projectMessage(rawMessage)
            if projected.truncated {
                anyMessageBodyTruncated = true
            }
            projectedMessages.append(projected.message)
        }

        let thread = MCPFeedbackThread(
            threadID: stored.id,
            anchor: MCPFeedbackAnchor(
                quote: boundedQuote.text,
                anchoredRevision: stored.anchor.anchoredRevision
            ),
            isResolved: stored.isResolved,
            messages: projectedMessages,
            messageCount: totalMessageCount,
            messagesTruncated: messagesTruncated
        )
        return (
            thread: thread,
            truncated: boundedQuote.truncated || messagesTruncated || anyMessageBodyTruncated
        )
    }

    private func projectMessage(
        _ stored: SharedCommentMessage
    ) -> (message: MCPFeedbackMessage, truncated: Bool) {
        let boundedBody = truncateUTF8Scalars(stored.body, maxBytes: limits.maxMessageBodyBytes)
        let message = MCPFeedbackMessage(
            messageID: stored.id,
            author: Self.feedbackAuthor(from: stored.author),
            body: boundedBody.text,
            createdAt: stored.createdAt
        )
        return (message: message, truncated: boundedBody.truncated)
    }

    private static func earliestMessageDate(in thread: SharedCommentThread) -> Date {
        var earliest: Date?
        for message in thread.messages {
            if let current = earliest {
                if message.createdAt < current {
                    earliest = message.createdAt
                }
            } else {
                earliest = message.createdAt
            }
        }
        return earliest ?? thread.createdAt
    }

    private static func feedbackAuthor(from author: SharedCommentAuthor) -> MCPFeedbackAuthor {
        switch author {
        case .human:
            return .human
        case .agent:
            return .agent
        }
    }

    // MARK: - Low-Level Helpers & Error Mapping

    private static func directoryIdentity(of fd: Int32) -> FilesystemIdentity? {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFDIR else {
            return nil
        }
        return FilesystemIdentity(
            systemNumber: UInt64(bitPattern: Int64(st.st_dev)),
            fileNumber: UInt64(st.st_ino)
        )
    }

    private static func mapAccessError(_ error: MCPAccessError) -> MCPFeedbackError {
        switch error {
        case .accessDenied:
            return .accessDenied
        case .writeAccessRequired:
            return .writeAccessRequired
        case .invalidState, .invalidGrantState, .persistenceFailed:
            return .accessConfigurationUnavailable
        }
    }

    private static func mapReadError(_ error: MCPReadError) -> MCPFeedbackError {
        switch error {
        case .invalidPath(let reason):
            return .invalidPath(reason: reason)
        case .excludedPath(let path):
            return .excludedPath(path: path)
        case .unsupportedFileType(let path):
            return .unsupportedFormat(path: path)
        case .symlinkNotAllowed(let path):
            return .symlinkNotAllowed(path: path)
        case .notRegularFile(let path):
            return .notRegularFile(path: path)
        case .documentNotFound(let path):
            return .documentNotFound(path: path)
        case .libraryUnavailable:
            return .accessDenied
        case .fileTooLarge(_, let actualBytes, let maxBytes):
            return .payloadTooLarge(
                reason: "Document exceeds maximum size (\(actualBytes) > \(maxBytes) bytes)."
            )
        case .invalidUTF8, .invalidSectionID:
            return .invalidArguments(reason: error.localizedDescription)
        case .staleRevision(let expected, let actual):
            return .staleRevision(expectedRevision: expected, currentRevision: actual)
        case .unsupportedOperation(let reason):
            return .unsupportedFormat(path: reason)
        case .unreadableDocument:
            return .documentUnreadable
        }
    }
}
