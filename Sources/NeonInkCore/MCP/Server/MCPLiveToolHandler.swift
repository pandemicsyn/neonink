import Foundation

/// Live `MCPToolHandler` wired to `MCPAccessStore`, `MCPReadService`,
/// `MCPWriteService`, `MCPReviewQueue`, and `MCPFeedbackService`.
///
/// Enforces fail-closed per-call authorization (and post-read re-authorization before
/// returning sensitive results), keeps all storage derived from `stateURL` outside user
/// libraries, and exposes only sanitized metadata and error messages.
public struct MCPLiveToolHandler: MCPToolHandler, Sendable {
    public let stateURL: URL
    public let limits: MCPInputLimits

    private let accessStore: MCPAccessStore
    private let reviewQueue: MCPReviewQueue
    private let commentStore: SharedCommentStore
    private let writeLimits: MCPWriteLimits
    private let feedbackLimits: MCPFeedbackLimits
    private let onFeedbackChange: (@Sendable (DocumentID) -> Void)?
    var lifetime: MCPServiceLifetime?

    public init(
        accessStore: MCPAccessStore,
        reviewQueue: MCPReviewQueue,
        commentStore: SharedCommentStore? = nil,
        limits: MCPInputLimits = .default,
        onFeedbackChange: (@Sendable (DocumentID) -> Void)? = nil
    ) {
        let standardizedStateURL = accessStore.stateURL.standardizedFileURL
        self.stateURL = standardizedStateURL
        self.limits = limits
        self.accessStore = accessStore
        self.reviewQueue = reviewQueue
        self.commentStore = commentStore ?? SharedCommentStore(stateURL: standardizedStateURL)
        self.writeLimits = MCPWriteLimits(
            maxInputBytes: limits.maxContentBytes,
            maxFileBytes: max(4 * 1024 * 1024, limits.maxContentBytes)
        )
        self.feedbackLimits = MCPFeedbackLimits(
            maxPathBytes: limits.maxPathBytes,
            maxReplyBodyBytes: limits.maxReplyBodyBytes,
            defaultThreadsLimit: min(MCPFeedbackLimits.default.defaultThreadsLimit, limits.maxCommentsLimit),
            maxThreadsLimit: limits.maxCommentsLimit,
            maxOffset: limits.maxListOffset,
            defaultMessagesPerThread: min(MCPFeedbackLimits.default.defaultMessagesPerThread, limits.maxMessagesPerThread),
            maxMessagesPerThread: limits.maxMessagesPerThread
        )
        self.onFeedbackChange = onFeedbackChange
    }

    public init(
        stateURL: URL,
        commentStore: SharedCommentStore? = nil,
        limits: MCPInputLimits = .default,
        onFeedbackChange: (@Sendable (DocumentID) -> Void)? = nil
    ) {
        let standardized = stateURL.standardizedFileURL
        self.init(
            accessStore: MCPAccessStore(stateURL: standardized),
            reviewQueue: MCPReviewQueue(stateURL: standardized),
            commentStore: commentStore,
            limits: limits,
            onFeedbackChange: onFeedbackChange
        )
    }

    // MARK: - Discovery & Reads

    public func listLibraries(_ request: MCPListLibrariesRequest) async throws -> MCPListLibrariesResponse {
        try execute {
            let grants = try accessStore.sharedLibraryGrants()
            let summaries: [MCPSharedLibrarySummary] = grants.compactMap { shared in
                guard let wireLevel = Self.wireAccessLevel(from: shared.accessLevel) else {
                    return nil
                }
                return MCPSharedLibrarySummary(
                    libraryID: shared.library.id,
                    displayName: shared.library.displayName,
                    accessLevel: wireLevel
                )
            }
            return MCPListLibrariesResponse(libraries: summaries)
        }
    }

    public func listDocuments(_ request: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse {
        try execute {
            let library = try accessStore.authorize(libraryID: request.libraryID, write: false)
            let result = try MCPReadService.listDocuments(
                in: library,
                pathPrefix: request.pathPrefix,
                format: request.format,
                includeRevisions: true,
                limit: request.limit,
                offset: request.offset
            )
            // Re-authorize before returning any document metadata in case access was revoked mid-scan.
            _ = try accessStore.authorize(libraryID: request.libraryID, write: false)

            let documents = result.documents.map { item in
                MCPWireDocumentSummary(
                    libraryID: item.libraryID,
                    path: item.path,
                    title: item.title,
                    format: item.format,
                    sizeBytes: item.byteCount,
                    modifiedAt: item.modifiedAt,
                    revision: item.revision
                )
            }
            return MCPListDocumentsResponse(
                libraryID: library.id,
                documents: documents,
                totalCount: result.totalCount,
                truncated: result.hasMore
            )
        }
    }

    public func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        try execute {
            let scopedLibraries: [LibraryRecord]
            var displayNamesByID: [UUID: String]

            if let targetLibraryID = request.libraryID {
                let authorized = try accessStore.authorize(libraryID: targetLibraryID, write: false)
                scopedLibraries = [authorized]
                displayNamesByID = [authorized.id: authorized.displayName]
            } else {
                let grants = try accessStore.sharedLibraryGrants()
                if grants.isEmpty {
                    return MCPSearchResponse(query: request.query, matches: [], truncated: false)
                }
                scopedLibraries = grants.map(\.library)
                displayNamesByID = Dictionary(
                    uniqueKeysWithValues: grants.map { ($0.library.id, $0.library.displayName) }
                )
            }

            let result = try MCPReadService.search(
                query: request.query,
                in: scopedLibraries,
                libraryID: request.libraryID,
                format: request.format,
                limit: request.limit,
                maxFileBytes: limits.maxContentBytes
            )

            // Re-verify authorization immediately before returning sensitive search snippets.
            let allowedIDs: Set<UUID>
            if let targetLibraryID = request.libraryID {
                let refreshed = try accessStore.authorize(libraryID: targetLibraryID, write: false)
                allowedIDs = [refreshed.id]
                displayNamesByID[refreshed.id] = refreshed.displayName
            } else {
                let refreshedGrants = try accessStore.sharedLibraryGrants()
                allowedIDs = Set(refreshedGrants.map(\.library.id))
                displayNamesByID = Dictionary(
                    uniqueKeysWithValues: refreshedGrants.map { ($0.library.id, $0.library.displayName) }
                )
            }

            let matches: [MCPSearchMatch] = result.hits.compactMap { hit in
                guard allowedIDs.contains(hit.libraryID) else {
                    return nil
                }
                return MCPSearchMatch(
                    libraryID: hit.libraryID,
                    libraryName: displayNamesByID[hit.libraryID] ?? "",
                    path: hit.path,
                    title: hit.title,
                    format: hit.format,
                    headingPath: hit.matchedHeading.map { [$0] } ?? [],
                    snippet: hit.snippet,
                    score: Double(hit.score),
                    revision: hit.revision,
                    sectionID: hit.sectionID,
                    line: hit.line
                )
            }

            return MCPSearchResponse(
                query: result.query,
                matches: matches,
                truncated: result.truncated
            )
        }
    }

    public func getOutline(_ request: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse {
        try execute {
            let library = try accessStore.authorize(libraryID: request.libraryID, write: false)
            let result = try MCPReadService.outline(
                library: library,
                path: request.path,
                maxBytes: limits.maxContentBytes
            )
            _ = try accessStore.authorize(libraryID: request.libraryID, write: false)

            let sections = result.sections.map { section in
                MCPWireOutlineSection(
                    sectionID: section.sectionID,
                    level: section.level,
                    title: section.title,
                    headingPath: section.headingPath,
                    occurrence: section.occurrenceIndex + 1,
                    byteRange: MCPByteRange(start: section.byteStart, end: section.byteEnd),
                    line: section.line,
                    endLine: section.endLine,
                    preview: section.preview.isEmpty ? nil : section.preview
                )
            }

            return MCPGetOutlineResponse(
                libraryID: result.libraryID,
                path: result.path,
                format: result.format,
                revision: result.revision,
                sections: sections
            )
        }
    }

    public func readDocument(_ request: MCPReadDocumentRequest) async throws -> MCPReadDocumentResponse {
        try execute {
            let library = try accessStore.authorize(libraryID: request.libraryID, write: false)
            let result = try MCPReadService.readDocument(
                library: library,
                path: request.path,
                maxBytes: limits.maxContentBytes
            )
            _ = try accessStore.authorize(libraryID: request.libraryID, write: false)

            let finalContent: String
            let truncated: Bool
            if let requestedMax = request.maxBytes, result.content.utf8.count > requestedMax {
                finalContent = Self.truncateUTF8(result.content, maxBytes: requestedMax)
                truncated = true
            } else {
                finalContent = result.content
                truncated = false
            }

            return MCPReadDocumentResponse(
                libraryID: result.libraryID,
                path: result.path,
                format: result.format,
                revision: result.revision,
                content: finalContent,
                byteCount: result.byteCount,
                truncated: truncated
            )
        }
    }

    public func readSection(_ request: MCPReadSectionRequest) async throws -> MCPReadSectionResponse {
        try execute(libraryIDForConflictCheck: request.libraryID, requireWriteForConflictCheck: false) {
            let library = try accessStore.authorize(libraryID: request.libraryID, write: false)
            let result = try MCPReadService.readSection(
                library: library,
                path: request.path,
                sectionID: request.sectionID,
                expectedRevision: request.expectedRevision,
                maxBytes: limits.maxContentBytes
            )
            _ = try accessStore.authorize(libraryID: request.libraryID, write: false)

            return MCPReadSectionResponse(
                libraryID: result.libraryID,
                path: result.path,
                format: .markdown,
                revision: result.revision,
                sectionID: result.section.sectionID,
                level: result.section.level,
                title: result.section.title,
                headingPath: result.section.headingPath,
                content: result.content,
                byteRange: MCPByteRange(
                    start: result.section.byteStart,
                    end: result.section.byteEnd
                )
            )
        }
    }

    public func getBacklinks(_ request: MCPGetBacklinksRequest) async throws -> MCPGetBacklinksResponse {
        try execute {
            let library = try accessStore.authorize(libraryID: request.libraryID, write: false)
            let result = try MCPReadService.backlinks(
                library: library,
                path: request.path,
                limit: request.limit,
                maxFileBytes: limits.maxContentBytes
            )
            _ = try accessStore.authorize(libraryID: request.libraryID, write: false)

            let items = result.backlinks.map { entry in
                MCPBacklinkItem(
                    libraryID: entry.libraryID,
                    sourcePath: entry.path,
                    sourceTitle: entry.title,
                    linkText: entry.references.first?.rawHref,
                    context: entry.references.first?.context
                )
            }

            return MCPGetBacklinksResponse(
                libraryID: result.libraryID,
                path: result.path,
                backlinks: items,
                truncated: result.truncated
            )
        }
    }

    // MARK: - Writes (Preview by Default; Explicit preview: false to Commit)

    private static let automaticReviewEnqueueFailureWarning =
        "Document changes were saved at resulting_revision, but automatic review queueing failed. Call request_review with library_id, path, and expected_revision set to resulting_revision to submit this revision for review."

    public func createDocument(_ request: MCPCreateDocumentRequest) async throws -> MCPWriteResponse {
        try applyWrite(
            libraryID: request.libraryID,
            path: request.path,
            expectedRevision: nil,
            content: request.content,
            sectionID: nil,
            preview: request.preview,
            metadata: request.meta
        )
    }

    public func updateSection(_ request: MCPUpdateSectionRequest) async throws -> MCPWriteResponse {
        try applyWrite(
            libraryID: request.libraryID,
            path: request.path,
            expectedRevision: request.expectedRevision,
            content: request.content,
            sectionID: request.sectionID,
            preview: request.preview,
            metadata: request.meta
        )
    }

    public func replaceReport(_ request: MCPReplaceReportRequest) async throws -> MCPWriteResponse {
        try applyWrite(
            libraryID: request.libraryID,
            path: request.path,
            expectedRevision: request.expectedRevision,
            content: request.content,
            sectionID: nil,
            preview: request.preview,
            metadata: request.meta
        )
    }

    private func applyWrite(
        libraryID: UUID,
        path: String,
        expectedRevision: String?,
        content: String,
        sectionID: String?,
        preview: Bool,
        metadata: ReviewSubmissionMetadata?
    ) throws -> MCPWriteResponse {
        try execute(libraryIDForConflictCheck: libraryID, requireWriteForConflictCheck: true) {
            let library = try accessStore.authorize(libraryID: libraryID, write: true)
            let store = accessStore
            let result = try MCPWriteService.applyInternal(
                library: library,
                path: path,
                expectedRevision: expectedRevision,
                content: content,
                sectionID: sectionID,
                preview: preview,
                stateURL: stateURL,
                limits: writeLimits,
                hooks: MCPWriteHooks(beforeAtomicRename: { try lifetime?.check() }),
                resolveSection: { data, resolvedSectionID in
                    try MCPReadService.sectionRange(in: data, sectionID: resolvedSectionID)
                },
                reauthorize: {
                    try lifetime?.check()
                    return try store.authorize(libraryID: libraryID, write: true)
                }
            )
            // Re-verify write authorization before returning preview/commit diffs and revisions.
            let verifiedLibrary = try accessStore.authorize(libraryID: libraryID, write: true)
            guard verifiedLibrary.rootPath == library.rootPath else {
                throw MCPAccessError.accessDenied
            }

            let didCreateOrChangeBytes = result.applied
                && !result.preview
                && (result.operation == .create
                    || (result.diff.hasChanges && result.previousRevision != result.revision))

            guard didCreateOrChangeBytes else {
                let reviewQueued: Bool? = (result.applied && !result.preview) ? false : nil
                return MCPWriteResponse(
                    libraryID: result.libraryID,
                    path: result.path,
                    format: result.format,
                    applied: result.applied,
                    preview: result.preview,
                    previousRevision: result.previousRevision,
                    resultingRevision: result.revision,
                    diff: result.diff.unifiedDiff,
                    byteCount: result.byteCount,
                    reviewQueued: reviewQueued,
                    reviewWarning: nil
                )
            }

            var responsePath = result.path
            var reviewQueued = false
            var reviewWarning: String?

            do {
                try lifetime?.check()
                let canonicalPath = try MCPReadService.canonicalPath(
                    library: verifiedLibrary,
                    path: result.path
                )
                responsePath = canonicalPath

                let normalizedMetadata = metadata.flatMap { $0.isEmpty ? nil : $0 }
                _ = try reviewQueue.submit(
                    library: verifiedLibrary,
                    path: canonicalPath,
                    revision: result.revision,
                    requestedAt: Date(),
                    metadata: normalizedMetadata,
                    isAutomatic: true
                ) {
                    try lifetime?.check()
                    let active = try accessStore.authorize(libraryID: libraryID, write: true)
                    guard active.rootPath == verifiedLibrary.rootPath,
                          active.exclusions == verifiedLibrary.exclusions else {
                        throw MCPAccessError.accessDenied
                    }
                }
                reviewQueued = true
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch let accessError as MCPAccessError {
                throw accessError
            } catch {
                // Durable file commit already succeeded; do not falsely report the write as failed.
                // Provide sanitized, actionable recovery guidance via request_review.
                reviewQueued = false
                reviewWarning = Self.automaticReviewEnqueueFailureWarning
            }

            return MCPWriteResponse(
                libraryID: result.libraryID,
                path: responsePath,
                format: result.format,
                applied: result.applied,
                preview: result.preview,
                previousRevision: result.previousRevision,
                resultingRevision: result.revision,
                diff: result.diff.unifiedDiff,
                byteCount: result.byteCount,
                reviewQueued: reviewQueued,
                reviewWarning: reviewWarning
            )
        }
    }

    // MARK: - Review Requests

    public func requestReview(_ request: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse {
        try execute(libraryIDForConflictCheck: request.libraryID, requireWriteForConflictCheck: true) {
            let library = try accessStore.authorize(libraryID: request.libraryID, write: true)
            let rawDocument = try MCPReadService.readRaw(
                library: library,
                path: request.path
            )
            let canonicalPath = rawDocument.path
            let currentRevision = rawDocument.revision

            // Re-authorize immediately before checking conflict or submitting to the durable queue.
            let verifiedLibrary = try accessStore.authorize(libraryID: request.libraryID, write: true)
            guard verifiedLibrary.rootPath == library.rootPath else {
                throw MCPAccessError.accessDenied
            }

            if verifiedLibrary.exclusions != library.exclusions {
                let pinnedRoot = try MCPFileAccess.openPinnedRoot(for: verifiedLibrary)
                defer { pinnedRoot.close() }
                if MCPFileAccess.isPathExcluded(
                    relativePath: canonicalPath,
                    exclusions: verifiedLibrary.exclusions,
                    isCaseSensitiveVolume: pinnedRoot.isCaseSensitiveVolume,
                    isDirectory: false
                ) {
                    throw MCPReadError.excludedPath(path: canonicalPath)
                }
            }

            guard currentRevision == request.expectedRevision else {
                throw MCPToolExecutionError(
                    code: .conflict,
                    message: "Document revision does not match expected_revision. Reread the current revision before requesting review.",
                    currentRevision: currentRevision
                )
            }

            let normalizedMetadata = request.meta.flatMap { $0.isEmpty ? nil : $0 }
            let created = try reviewQueue.submit(
                library: verifiedLibrary,
                path: canonicalPath,
                revision: currentRevision,
                requestedAt: Date(),
                metadata: normalizedMetadata,
                isAutomatic: false
            ) {
                try lifetime?.check()
                let active = try accessStore.authorize(libraryID: request.libraryID, write: true)
                guard active.rootPath == verifiedLibrary.rootPath,
                      active.exclusions == verifiedLibrary.exclusions else {
                    throw MCPAccessError.accessDenied
                }
            }

            return MCPRequestReviewResponse(
                libraryID: verifiedLibrary.id,
                path: canonicalPath,
                format: rawDocument.format,
                revision: currentRevision,
                created: created,
                status: "pending"
            )
        }
    }

    // MARK: - Shared Feedback

    public func getComments(_ request: MCPGetCommentsRequest) async throws -> MCPGetCommentsResponse {
        try await executeAsync {
            let service = makeFeedbackService()
            return try await service.getComments(request)
        }
    }

    public func replyToComment(_ request: MCPReplyToCommentRequest) async throws -> MCPReplyToCommentResponse {
        try await executeAsync {
            let service = makeFeedbackService()
            let response = try await service.replyToComment(request)
            onFeedbackChange?(DocumentID(libraryID: response.libraryID, relativePath: response.path))
            return response
        }
    }

    /// Builds `MCPFeedbackService` at call time so it captures the live scoped `lifetime`
    /// injected by `MCPHTTPService` after copying the handler.
    private func makeFeedbackService() -> MCPFeedbackService {
        let lifetimeCheck: (@Sendable () throws -> Void)?
        if let activeLifetime = lifetime {
            lifetimeCheck = { @Sendable [activeLifetime] in
                try activeLifetime.check()
            }
        } else {
            lifetimeCheck = nil
        }
        return MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            limits: feedbackLimits,
            lifetimeCheck: lifetimeCheck
        )
    }

    // MARK: - Error Translation & Helpers

    private func executeAsync<T>(
        _ body: () async throws -> T
    ) async throws -> T {
        do {
            try lifetime?.check()
            let result = try await body()
            try lifetime?.check()
            return result
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch where Task.isCancelled {
            throw CancellationError()
        } catch let executionError as MCPToolExecutionError {
            throw executionError
        } catch let feedbackError as MCPFeedbackError {
            throw feedbackError.toolExecutionError
        } catch let accessError as MCPAccessError {
            throw Self.mapAccessError(accessError)
        } catch {
            throw MCPToolExecutionError(
                code: .internalError,
                message: "Shared comments are currently unavailable."
            )
        }
    }

    private func execute<T>(
        libraryIDForConflictCheck: UUID? = nil,
        requireWriteForConflictCheck: Bool = false,
        _ body: () throws -> T
    ) throws -> T {
        do {
            try lifetime?.check()
            let result = try body()
            try lifetime?.check()
            return result
        } catch let executionError as MCPToolExecutionError {
            throw executionError
        } catch let accessError as MCPAccessError {
            throw Self.mapAccessError(accessError)
        } catch let readError as MCPReadError {
            throw mapReadError(
                readError,
                libraryID: libraryIDForConflictCheck,
                requireWrite: requireWriteForConflictCheck
            )
        } catch let writeError as MCPWriteError {
            throw mapWriteError(
                writeError,
                libraryID: libraryIDForConflictCheck,
                requireWrite: requireWriteForConflictCheck
            )
        } catch let reviewError as MCPReviewQueueError {
            throw Self.mapReviewError(reviewError)
        }
    }

    private static func wireAccessLevel(from level: MCPAccessLevel) -> MCPWireAccessLevel? {
        switch level {
        case .off:
            return nil
        case .readOnly:
            return .readOnly
        case .readWrite:
            return .readWrite
        }
    }

    private static func mapAccessError(_ error: MCPAccessError) -> MCPToolExecutionError {
        switch error {
        case .accessDenied:
            return MCPToolExecutionError(
                code: .accessDenied,
                message: "Library is not available or not shared with MCP."
            )
        case .writeAccessRequired:
            return MCPToolExecutionError(
                code: .writeAccessRequired,
                message: "Read and write access is required for this operation."
            )
        case .invalidState, .invalidGrantState, .persistenceFailed:
            return MCPToolExecutionError(
                code: .internalError,
                message: "Library access configuration is unavailable."
            )
        }
    }

    private func mapReadError(
        _ error: MCPReadError,
        libraryID: UUID?,
        requireWrite: Bool
    ) -> MCPToolExecutionError {
        switch error {
        case .invalidPath, .excludedPath, .symlinkNotAllowed, .notRegularFile:
            return MCPToolExecutionError(
                code: .invalidPath,
                message: error.localizedDescription
            )
        case .unsupportedFileType, .unsupportedOperation:
            return MCPToolExecutionError(
                code: .unsupportedFormat,
                message: error.localizedDescription
            )
        case .documentNotFound:
            return MCPToolExecutionError(
                code: .notFound,
                message: error.localizedDescription
            )
        case .libraryUnavailable:
            return MCPToolExecutionError(
                code: .accessDenied,
                message: "Library is not available or not shared with MCP."
            )
        case .fileTooLarge:
            return MCPToolExecutionError(
                code: .payloadTooLarge,
                message: error.localizedDescription
            )
        case .invalidUTF8, .invalidSectionID:
            return MCPToolExecutionError(
                code: .invalidArguments,
                message: error.localizedDescription
            )
        case .staleRevision(_, let actualRevision):
            if let libraryID,
               (try? accessStore.authorize(libraryID: libraryID, write: requireWrite)) == nil {
                return MCPToolExecutionError(
                    code: .accessDenied,
                    message: "Library is not available or not shared with MCP."
                )
            }
            return MCPToolExecutionError(
                code: .conflict,
                message: "Document revision does not match expected revision. Reread before retrying.",
                currentRevision: actualRevision
            )
        case .unreadableDocument:
            return MCPToolExecutionError(
                code: .internalError,
                message: "Document could not be read."
            )
        }
    }

    private func mapWriteError(
        _ error: MCPWriteError,
        libraryID: UUID?,
        requireWrite: Bool
    ) -> MCPToolExecutionError {
        switch error {
        case .conflict(let conflict):
            if let libraryID,
               (try? accessStore.authorize(libraryID: libraryID, write: requireWrite)) == nil {
                return MCPToolExecutionError(
                    code: .accessDenied,
                    message: "Library is not available or not shared with MCP."
                )
            }
            return MCPToolExecutionError(
                code: .conflict,
                message: error.localizedDescription,
                currentRevision: conflict.currentRevision
            )
        case .invalidPath, .excludedPath, .symlinkNotAllowed, .invalidFileType:
            return MCPToolExecutionError(
                code: .invalidPath,
                message: error.localizedDescription
            )
        case .unsupportedFileType:
            return MCPToolExecutionError(
                code: .unsupportedFormat,
                message: error.localizedDescription
            )
        case .invalidOperation, .invalidSectionRange:
            return MCPToolExecutionError(
                code: .invalidArguments,
                message: error.localizedDescription
            )
        case .fileNotFound:
            return MCPToolExecutionError(
                code: .notFound,
                message: error.localizedDescription
            )
        case .inputTooLarge:
            return MCPToolExecutionError(
                code: .payloadTooLarge,
                message: error.localizedDescription
            )
        case .libraryUnavailable, .rootIdentityChanged:
            return MCPToolExecutionError(
                code: .accessDenied,
                message: "Library is not available or not shared with MCP."
            )
        case .lockTimeout:
            return MCPToolExecutionError(
                code: .conflict,
                message: "Another write is in progress for this document; retry shortly."
            )
        case .ioFailure:
            return MCPToolExecutionError(
                code: .internalError,
                message: "Write failed due to a filesystem error."
            )
        }
    }

    private static func mapReviewError(_ error: MCPReviewQueueError) -> MCPToolExecutionError {
        switch error {
        case .invalidRelativePath, .excludedPath:
            return MCPToolExecutionError(
                code: .invalidPath,
                message: error.localizedDescription
            )
        case .unsupportedDocumentFormat:
            return MCPToolExecutionError(
                code: .unsupportedFormat,
                message: error.localizedDescription
            )
        case .invalidRevisionFormat:
            return MCPToolExecutionError(
                code: .invalidArguments,
                message: error.localizedDescription
            )
        case .storageFailure:
            return MCPToolExecutionError(
                code: .internalError,
                message: "Could not persist review request."
            )
        }
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        let utf8 = text.utf8
        guard utf8.count > maxBytes else { return text }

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
        return String(text[..<endIndex])
    }
}
