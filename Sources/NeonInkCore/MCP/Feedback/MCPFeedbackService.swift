import Darwin
import Foundation

// MARK: - Test Hooks

struct MCPFeedbackHooks: Sendable {
    var fileAccess: MCPFileAccess.TestHooks
    var beforeStoreRead: (@Sendable () throws -> Void)?
    var beforeReturnGetComments: (@Sendable () throws -> Void)?
    var beforeStoreReply: (@Sendable () throws -> Void)?
    var beforeCommitReauthorize: (@Sendable () throws -> Void)?
    var beforeReturnReply: (@Sendable () throws -> Void)?

    init(
        fileAccess: MCPFileAccess.TestHooks = MCPFileAccess.TestHooks(),
        beforeStoreRead: (@Sendable () throws -> Void)? = nil,
        beforeReturnGetComments: (@Sendable () throws -> Void)? = nil,
        beforeStoreReply: (@Sendable () throws -> Void)? = nil,
        beforeCommitReauthorize: (@Sendable () throws -> Void)? = nil,
        beforeReturnReply: (@Sendable () throws -> Void)? = nil
    ) {
        self.fileAccess = fileAccess
        self.beforeStoreRead = beforeStoreRead
        self.beforeReturnGetComments = beforeReturnGetComments
        self.beforeStoreReply = beforeStoreReply
        self.beforeCommitReauthorize = beforeCommitReauthorize
        self.beforeReturnReply = beforeReturnReply
    }

    static let none = MCPFeedbackHooks()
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
    private let hooks: MCPFeedbackHooks

    public init(
        accessStore: MCPAccessStore,
        commentStore: SharedCommentStore,
        limits: MCPFeedbackLimits = .default,
        lifetimeCheck: (@Sendable () throws -> Void)? = nil
    ) {
        self.init(
            accessStore: accessStore,
            commentStore: commentStore,
            limits: limits,
            lifetimeCheck: lifetimeCheck,
            hooks: .none
        )
    }

    init(
        accessStore: MCPAccessStore,
        commentStore: SharedCommentStore,
        limits: MCPFeedbackLimits = .default,
        lifetimeCheck: (@Sendable () throws -> Void)? = nil,
        hooks: MCPFeedbackHooks = .none
    ) {
        self.accessStore = accessStore
        self.commentStore = commentStore
        self.limits = limits
        self.lifetimeCheck = lifetimeCheck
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

        // 6. Defensively enforce exact DocumentID scope, apply resolution filter, sort, and page.
        let scopedThreads = rawThreads
            .filter { thread in
                guard thread.documentID == documentID else { return false }
                return request.includeResolved || !thread.isResolved
            }
            .sorted { lhs, rhs in
                let lhsDate = lhs.messages.map(\.createdAt).min() ?? lhs.createdAt
                let rhsDate = rhs.messages.map(\.createdAt).min() ?? rhs.createdAt
                if lhsDate != rhsDate {
                    return lhsDate < rhsDate
                }
                return lhs.id.uuidString.lowercased() < rhs.id.uuidString.lowercased()
            }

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

        // 4. Post-commit authorization check before returning updated thread contents.
        try hooks.beforeReturnReply?()
        try verifyActiveGrantAndScope(
            libraryID: request.libraryID,
            write: true,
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
        if path.utf8.count > limits.maxPathBytes {
            throw MCPFeedbackError.payloadTooLarge(
                reason: "Argument 'path' exceeds maximum size of \(limits.maxPathBytes) UTF-8 bytes."
            )
        }
        guard !path.isEmpty else {
            throw MCPFeedbackError.invalidPath(reason: "Path must not be empty.")
        }
        if path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw MCPFeedbackError.invalidPath(reason: "Path must not contain control characters.")
        }
        if path.hasPrefix("/") || path.hasPrefix("~") || path.contains("\\") {
            throw MCPFeedbackError.invalidPath(
                reason: "Path must be a relative forward-slash path within the library."
            )
        }
        if path.hasSuffix("/") {
            throw MCPFeedbackError.invalidPath(reason: "Path must refer to a file, not a directory.")
        }

        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else {
            throw MCPFeedbackError.invalidPath(reason: "Path must not be empty.")
        }
        for component in components {
            if component.isEmpty {
                throw MCPFeedbackError.invalidPath(reason: "Path contains an empty path segment.")
            }
            if component == "." || component == ".." {
                throw MCPFeedbackError.invalidPath(
                    reason: "Relative traversal segments ('.' or '..') are not allowed."
                )
            }
        }

        let fileName = String(components[components.count - 1])
        let ext = (fileName as NSString).pathExtension
        guard DocumentFormat.from(fileExtension: ext) != nil else {
            throw MCPFeedbackError.unsupportedFormat(path: path)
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
        if body.utf8.contains(0) {
            throw MCPFeedbackError.invalidArguments(reason: "Argument 'body' must not contain NUL bytes.")
        }
        if body.utf8.count > limits.maxReplyBodyBytes {
            throw MCPFeedbackError.payloadTooLarge(
                reason: "Argument 'body' exceeds maximum size of \(limits.maxReplyBodyBytes) UTF-8 bytes."
            )
        }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPFeedbackError.invalidArguments(reason: "Argument 'body' must not be empty.")
        }
    }

    // MARK: - Authorization & Guarded Disk Verification

    private struct VerifiedLiveDocument: Sendable {
        let library: LibraryRecord
        let rootIdentity: FilesystemIdentity
        let canonicalPath: String
        let format: DocumentFormat
        let revision: String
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
        let pinnedRoot: MCPFileAccess.PinnedRoot
        do {
            pinnedRoot = try MCPFileAccess.openPinnedRoot(for: library, hooks: hooks.fileAccess)
        } catch let readError as MCPReadError {
            try checkActive()
            _ = try authorize(libraryID: library.id, write: requireWrite)
            throw Self.mapReadError(readError)
        } catch {
            try checkActive()
            _ = try authorize(libraryID: library.id, write: requireWrite)
            throw MCPFeedbackError.accessDenied
        }
        defer { pinnedRoot.close() }

        guard let rootIdentity = Self.directoryIdentity(of: pinnedRoot.fd) else {
            throw MCPFeedbackError.accessDenied
        }

        let liveRevision: String
        let canonicalPath: String
        do {
            let hashed = try MCPFileAccess.hashFileWithCanonicalPathUnderPinnedRoot(
                pinnedRoot: pinnedRoot,
                library: library,
                path: requestedPath,
                hooks: hooks.fileAccess
            )
            liveRevision = hashed.revision
            canonicalPath = hashed.canonicalPath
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

        let ext = (canonicalPath as NSString).pathExtension
        guard let format = DocumentFormat.from(fileExtension: ext) else {
            throw MCPFeedbackError.unsupportedFormat(path: canonicalPath)
        }

        return VerifiedLiveDocument(
            library: library,
            rootIdentity: rootIdentity,
            canonicalPath: canonicalPath,
            format: format,
            revision: liveRevision
        )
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

        let commitDocument = try verifyLiveDocument(
            in: commitLibrary,
            requestedPath: initialDocument.canonicalPath,
            requireWrite: true
        )

        guard commitDocument.rootIdentity == initialDocument.rootIdentity else {
            throw MCPFeedbackError.accessDenied
        }
        guard commitDocument.canonicalPath == initialDocument.canonicalPath else {
            try verifyActiveGrantAndScope(
                libraryID: initialDocument.library.id,
                write: true,
                expectedLibrary: commitLibrary,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            throw MCPFeedbackError.documentNotFound(path: initialDocument.canonicalPath)
        }
        if commitDocument.revision != expectedRevision {
            try verifyActiveGrantAndScope(
                libraryID: initialDocument.library.id,
                write: true,
                expectedLibrary: commitLibrary,
                expectedRootIdentity: initialDocument.rootIdentity,
                canonicalPath: initialDocument.canonicalPath
            )
            throw MCPFeedbackError.staleRevision(
                expectedRevision: expectedRevision,
                currentRevision: commitDocument.revision
            )
        }

        try checkActive()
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
            case .bodyTooLong(let maxCharacters):
                throw MCPFeedbackError.payloadTooLarge(
                    reason: "Argument 'body' exceeds maximum length of \(maxCharacters) characters."
                )
            case .emptyBody, .invalidBody:
                throw MCPFeedbackError.invalidArguments(
                    reason: storeError.localizedDescription
                )
            case .invalidDocumentPath, .invalidDocumentRename, .invalidAnchor,
                 .capacityExceeded, .noteNotFound, .corruptedStorage, .persistenceFailed:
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
        let boundedQuote = Self.truncateUTF8(stored.anchor.quote, maxBytes: limits.maxQuoteBytes)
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
        let boundedBody = Self.truncateUTF8(stored.body, maxBytes: limits.maxMessageBodyBytes)
        let message = MCPFeedbackMessage(
            messageID: stored.id,
            author: Self.feedbackAuthor(from: stored.author),
            body: boundedBody.text,
            createdAt: stored.createdAt
        )
        return (message: message, truncated: boundedBody.truncated)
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

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        guard maxBytes > 0 else {
            return ("", !text.isEmpty)
        }
        guard text.utf8.count > maxBytes else {
            return (text, false)
        }

        var byteCount = 0
        var endIndex = text.startIndex
        for scalarIndex in text.unicodeScalars.indices {
            let scalar = text.unicodeScalars[scalarIndex]
            let scalarLen = scalar.utf8.count
            if byteCount + scalarLen > maxBytes {
                break
            }
            byteCount += scalarLen
            endIndex = text.unicodeScalars.index(after: scalarIndex)
        }
        return (String(text[..<endIndex]), true)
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
