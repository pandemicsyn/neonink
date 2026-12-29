import Foundation
import NeonInkCore
import struct NeonInkKit.AgentDocumentSubmissions
import NeonInkLinks

/// Maps MCP requests and responses to authorized reads, agent submissions and shared feedback.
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
    /// Moving changes path-keyed state in the open app. A detached file-only
    /// handler cannot safely assume that the editor and history are idle.
    package var coordinateMove: (@MainActor @Sendable (MCPDocumentMovePlan) async throws -> LinkImpact.MoveResult?)?
    var lifetime: MCPServiceLifetime?
    var beforeReadReauthorizationForTesting: (@Sendable () throws -> Void)?
    var beforeWriteDisclosureForTesting: (@Sendable () throws -> Void)?
    var beforeAutoReviewSubmitForTesting: (@Sendable () -> Void)?
    var feedbackHooksForTesting: MCPFeedbackHooks = .none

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
        self.feedbackLimits = MCPFeedbackLimits(inputLimits: limits)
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

    private func withReadScope<T>(_ id: UUID, _ read: (LibraryRecord) throws -> T) throws -> T {
        try execute {
            let library = try accessStore.authorizeRead(libraryID: id)
            // Errors can carry sensitive metadata too, including the current revision.
            let result = Result { try read(library) }
                .mapError { cloudReadError($0, in: library) }
            _ = try refreshedReadLibrary(library)
            return try result.get()
        }
    }

    /// A dataless file and a legacy stub fail differently. Offer the same recovery
    /// only for a confirmed offloaded document. All results still pass the grant recheck.
    private func cloudReadError(_ error: Error, in library: LibraryRecord) -> Error {
        guard let readError = error as? MCPReadError else { return error }
        switch readError {
        case .documentNotFound(let path), .unreadableDocument(let path):
            guard MCPReadService.offloadedDocument(in: library, path: path) != nil else { return error }
            return Self.downloadRequired
        default:
            return error
        }
    }

    private static let downloadRequired = MCPToolExecutionError(
        code: .serviceUnavailable,
        message: "This document is in iCloud. Open it in Neon Ink to download it, then try again."
    )

    /// Feedback and submissions verify documents in their own transactions. Only
    /// inspect provider metadata on a failed lookup of an existing document. A
    /// create collision must remain a conflict, and a saved write must never be retried.
    private func cloudRecovery(
        _ error: Error, libraryID: UUID?, path: String?, write: Bool
    ) throws -> MCPToolExecutionError? {
        guard let libraryID, let path else { return nil }
        switch error {
        case MCPFeedbackError.documentNotFound, MCPFeedbackError.documentUnreadable,
             MCPReadError.documentNotFound, MCPReadError.unreadableDocument,
             MCPWriteError.fileNotFound, MCPWriteError.ioFailure("read", _), MCPWriteError.ioFailure("openat", _):
            break
        default: return nil
        }
        func authorize() throws -> LibraryRecord {
            try write ? accessStore.authorizeWrite(libraryID: libraryID) : accessStore.authorizeRead(libraryID: libraryID)
        }
        do {
            try lifetime?.check()
            let library = try authorize()
            guard MCPReadService.offloadedDocument(in: library, path: path) != nil else { return nil }
            try beforeReadReauthorizationForTesting?()
            guard try LibraryScopeID(authorize()) == LibraryScopeID(library) else { throw MCPAccessError.accessDenied }
            try lifetime?.check()
            return Self.downloadRequired
        } catch let access as MCPAccessError {
            return Self.mapAccessError(access)
        }
    }

    public func listDocuments(_ request: MCPListDocumentsRequest) async throws -> MCPListDocumentsResponse {
        try withReadScope(request.libraryID) { library in
            let result = try MCPReadService.listDocuments(
                in: library,
                pathPrefix: request.pathPrefix,
                format: request.format,
                includeRevisions: true,
                limit: request.limit,
                offset: request.offset
            )

            let documents = result.documents.map { item in
                MCPWireDocumentSummary(
                    libraryID: item.libraryID,
                    path: item.path,
                    title: item.title,
                    format: item.format,
                    sizeBytes: item.byteCount,
                    modifiedAt: item.modifiedAt,
                    revision: item.revision,
                    availability: item.availability
                )
            }
            return MCPListDocumentsResponse(
                libraryID: library.id,
                documents: documents,
                totalCount: result.totalCount,
                truncated: result.hasMore,
                incomplete: result.incomplete
            )
        }
    }

    private func refreshedReadLibrary(_ library: LibraryRecord) throws -> LibraryRecord {
        try beforeReadReauthorizationForTesting?()
        let refreshed = try accessStore.authorizeRead(libraryID: library.id)
        guard LibraryScopeID(library) == LibraryScopeID(refreshed) else {
            throw MCPAccessError.accessDenied
        }
        return refreshed
    }

    /// Recompute counts, pages and incomplete flags once after a scope change.
    /// Only revisit roots authorized at the beginning, with their current exclusions.
    private func withDiscoveryScope<T>(
        _ id: UUID?, read: ([LibraryRecord]) throws -> T
    ) throws -> (T, [LibraryRecord]) {
        try execute {
            var libraries = try id.map { [try accessStore.authorizeRead(libraryID: $0)] }
                ?? accessStore.sharedReadLibraries()
            for _ in 0...1 {
                let result = Result { try read(libraries) }
                if id != nil {
                    let refreshed = try refreshedReadLibrary(libraries[0])
                    return try (result.get(), [refreshed])
                }
                try beforeReadReauthorizationForTesting?()
                let original = Dictionary(grouping: libraries, by: \.id)
                let allowed = try accessStore.sharedReadLibraries().filter { current in
                    original[current.id]?.contains {
                        $0.rootIdentity == current.rootIdentity && $0.rootPath == current.rootPath
                    } == true
                }
                if Set(libraries.map(LibraryScopeID.init)) == Set(allowed.map(LibraryScopeID.init)) {
                    return try (result.get(), allowed)
                }
                libraries = allowed
            }
            throw MCPAccessError.accessDenied
        }
    }

    public func listTags(_ request: MCPListTagsRequest) async throws -> MCPListTagsResponse {
        try withDiscoveryScope(request.libraryID) { libraries in
            try MCPReadService.listTags(in: libraries, libraryID: request.libraryID, prefix: request.prefix,
                                        limit: request.limit, offset: request.offset, maxFileBytes: limits.maxContentBytes)
        }.0
    }

    public func search(_ request: MCPSearchRequest) async throws -> MCPSearchResponse {
        let (result, allowed) = try withDiscoveryScope(request.libraryID) { libraries in
            try MCPReadService.search(query: request.query, in: libraries, libraryID: request.libraryID,
                                      pathPrefix: request.pathPrefix, format: request.format,
                                      limit: request.limit, maxFileBytes: limits.maxContentBytes)
        }

        let names = Dictionary(uniqueKeysWithValues: allowed.map { ($0.id, $0.displayName) })
        let matches: [MCPSearchMatch] = result.hits.compactMap { hit in
            guard let name = names[hit.libraryID] else { return nil }
            return MCPSearchMatch(
                libraryID: hit.libraryID,
                libraryName: name,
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
            truncated: result.truncated,
            incomplete: result.incomplete
        )
    }

    public func getMetadata(_ request: MCPGetMetadataRequest) async throws -> MCPGetMetadataResponse {
        try withReadScope(request.libraryID) { library in
            func noteURL(_ path: String) -> URL? {
                NoteLink(library: library.id, path: path, heading: nil).url
            }
            if let cloud = MCPReadService.offloadedDocument(in: library, path: request.path) {
                return MCPGetMetadataResponse(
                    libraryID: library.id, path: cloud.path, format: cloud.format,
                    availability: cloud.availability, noteURL: noteURL(cloud.path)
                )
            }
            let raw = try MCPReadService.readRaw(library: library, path: request.path, maxBytes: limits.maxContentBytes)
            let fields = try MCPReadService.metadata(for: raw)
            let title = truncateUTF8Scalars(fields.title, maxBytes: 1024)
            let tags = Array(fields.tags.prefix(256))
            let aliases = Array(fields.aliases.prefix(64))
            return MCPGetMetadataResponse(
                libraryID: raw.libraryID, path: raw.path, format: raw.format, availability: .local,
                noteURL: noteURL(raw.path), title: title.text, revision: raw.revision,
                sizeBytes: raw.byteCount, modifiedAt: raw.modifiedAt, tags: tags, aliases: aliases,
                truncated: title.truncated || fields.tags.count > tags.count || fields.aliases.count > aliases.count
            )
        }
    }

    public func getOutline(_ request: MCPGetOutlineRequest) async throws -> MCPGetOutlineResponse {
        try withReadScope(request.libraryID) { library in
            let result = try MCPReadService.outline(
                library: library,
                path: request.path,
                maxBytes: limits.maxContentBytes
            )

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
        try withReadScope(request.libraryID) { library in
            let result = try MCPReadService.readDocument(
                library: library,
                path: request.path,
                maxBytes: limits.maxContentBytes
            )

            let finalContent: String
            let truncated: Bool
            if let requestedMax = request.maxBytes, result.content.utf8.count > requestedMax {
                finalContent = truncateUTF8Scalars(result.content, maxBytes: requestedMax).text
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
        try withReadScope(request.libraryID) { library in
            let result = try MCPReadService.readSection(
                library: library,
                path: request.path,
                sectionID: request.sectionID,
                maxBytes: limits.maxContentBytes
            )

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
        try withReadScope(request.libraryID) { library in
            let result = try MCPReadService.backlinks(
                library: library,
                path: request.path,
                limit: request.limit,
                maxFileBytes: limits.maxContentBytes
            )

            let items = result.backlinks.map { entry in
                MCPBacklinkItem(
                    libraryID: entry.libraryID,
                    sourcePath: entry.path,
                    sourceTitle: entry.title,
                    linkText: entry.references.first?.rawHref,
                    context: entry.references.first?.context,
                    sourceRevision: entry.revision,
                    references: entry.references,
                    referencesTruncated: entry.referencesTruncated
                )
            }

            return MCPGetBacklinksResponse(
                libraryID: result.libraryID,
                path: result.path,
                backlinks: items,
                truncated: result.truncated,
                targetRevision: result.revision,
                incomplete: result.incomplete
            )
        }
    }

    // MARK: - Writes (Preview by Default; Explicit preview: false to Commit)

    private static let staleAutomaticReviewWarning =
        "Document changes were saved at resulting_revision, but the document changed again before that revision could be queued for review. It is out of date, so don't request review of it. Read the document again before continuing."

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

    public func moveDocument(_ request: MCPMoveDocumentRequest) async throws -> MCPMoveDocumentResponse {
        let grant = try execute { try accessStore.writeGrant(libraryID: request.libraryID) }
        let authorize: @Sendable () throws -> LibraryRecord = {
            try Task.checkCancellation()
            try lifetime?.check()
            let live = try accessStore.writeGrant(libraryID: request.libraryID)
            guard LibraryScopeID(live.library) == LibraryScopeID(grant.library), live.sharingID == grant.sharingID else {
                throw MCPAccessError.accessDenied
            }
            return live.library
        }

        let move: MCPDocumentMovePlan
        let outcome: LinkImpact.MoveResult?
        do {
            guard let coordinateMove else {
                throw MCPToolExecutionError(code: .serviceUnavailable, message: "Open the library in Neon Ink before moving a note.")
            }
            move = try MCPDocumentMovePlan(
                request: request, library: grant.library, sharingID: grant.sharingID, limits: limits,
                stateURL: stateURL, queue: reviewQueue, reauthorize: authorize
            )
            _ = try authorize()
            outcome = try await coordinateMove(move)
            guard request.preview == (outcome == nil) else { throw ItemOperationError.changed }
        } catch {
            // Recheck even on stale reads before returning a current revision.
            return try execute(libraryIDForConflictCheck: request.libraryID, requireWriteForConflictCheck: true, existingPath: request.path) {
                _ = try authorize()
                switch error {
                case is MCPToolExecutionError, is CancellationError, is MCPReadError, is MCPWriteError, is MCPAccessError:
                    throw error
                case ItemOperationError.invalid, ItemOperationError.unsafeItem:
                    throw MCPToolExecutionError(code: .invalidPath, message: "Use valid Markdown paths in the same shared library and keep the extension.")
                case ItemOperationError.occupied:
                    throw MCPToolExecutionError(code: .conflict, message: "Choose an unused destination path.")
                case ItemOperationError.unavailable:
                    throw MCPToolExecutionError(code: .accessDenied, message: "Check file and folder permissions in Neon Ink.")
                default:
                    throw MCPToolExecutionError(code: .conflict, message: "The move is no longer available. Check Neon Ink for changes, then preview again.")
                }
            }
        }

        return try execute {
            do {
                var repairs = [MCPMoveDocumentResponse.Repair]()
                for save in outcome?.savedRepairs ?? [] {
                    let library = try authorize()
                    let review = try submissions.reviewSavedRevision(
                        library: library, path: save.path, revision: save.revision, metadata: request.meta
                    )
                    let (path, queued, warning) = Self.reviewStatus(review, path: save.path)
                    repairs.append(.init(path: path, resultingRevision: save.revision, reviewQueued: queued == true, reviewWarning: warning))
                }
                try beforeWriteDisclosureForTesting?()
                _ = try authorize()
                return MCPMoveDocumentResponse(
                    request: request, previewID: move.previewID, linkChanges: move.changes,
                    skippedCount: move.impact.skippedItems.count, repairs: repairs, remainingRepairs: outcome?.remaining ?? []
                )
            } catch let error as MCPAccessError where !request.preview {
                throw MCPToolExecutionError(
                    code: Self.mapAccessError(error).code,
                    message: "The note moved. Access changed before Neon Ink could return details. Don’t repeat the move."
                )
            }
        }
    }

    public func updateSection(_ request: MCPUpdateSectionRequest) async throws -> MCPWriteResponse {
        let revision = try execute { try MCPMarkdownSectionParser.sectionRevision(request.sectionID) }
        return try applyWrite(
            libraryID: request.libraryID,
            path: request.path,
            expectedRevision: revision,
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

    /// Capture the lifetime installed on this handler copy by the HTTP service.
    private var submissions: AgentDocumentSubmissions {
        AgentDocumentSubmissions(
            accessStore: accessStore, reviewQueue: reviewQueue, limits: writeLimits,
            checkLifetime: { [lifetime] in try lifetime?.check() }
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
        try execute(libraryIDForConflictCheck: libraryID, requireWriteForConflictCheck: true,
                    existingPath: expectedRevision == nil ? nil : path) {
            let (result, review) = try submissions.write(
                libraryID: libraryID, path: path, expectedRevision: expectedRevision,
                content: content, sectionID: sectionID, preview: preview, metadata: metadata,
                beforeDisclosure: beforeWriteDisclosureForTesting,
                beforeAutomaticReview: beforeAutoReviewSubmitForTesting
            )
            let (responsePath, reviewQueued, reviewWarning) = Self.reviewStatus(review, path: result.path)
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

    private static func reviewStatus(_ review: AgentDocumentSubmissions.ReviewOutcome, path: String) -> (String, Bool?, String?) {
        switch review {
        case .preview: (path, nil, nil)
        case .unchanged, .quiet: (path, false, nil)
        case .queued(let canonicalPath): (canonicalPath, true, nil)
        case .stale: (path, false, staleAutomaticReviewWarning)
        case .failed: (path, false, automaticReviewEnqueueFailureWarning)
        }
    }

    // MARK: - Review Requests

    public func requestReview(_ request: MCPRequestReviewRequest) async throws -> MCPRequestReviewResponse {
        try execute(libraryIDForConflictCheck: request.libraryID, requireWriteForConflictCheck: true, existingPath: request.path) {
            let verified = try submissions.requestReview(
                libraryID: request.libraryID, path: request.path,
                expectedRevision: request.expectedRevision, metadata: request.meta
            )
            return MCPRequestReviewResponse(
                libraryID: request.libraryID,
                path: verified.canonicalPath,
                format: verified.format,
                revision: verified.revision,
                created: verified.created,
                status: "pending"
            )
        }
    }

    // MARK: - Shared Feedback

    public func getComments(_ request: MCPGetCommentsRequest) async throws -> MCPGetCommentsResponse {
        try await executeFeedback(libraryID: request.libraryID, path: request.path, write: false) {
            let service = makeFeedbackService()
            return try await service.getComments(request)
        }
    }

    public func replyToComment(_ request: MCPReplyToCommentRequest) async throws -> MCPReplyToCommentResponse {
        try await executeFeedback(libraryID: request.libraryID, path: request.path, write: true) {
            let service = makeFeedbackService(onReplyCommitted: onFeedbackChange)
            return try await service.replyToComment(request)
        }
    }

    /// Builds `MCPFeedbackService` at call time so it captures the live scoped `lifetime`
    /// injected by `MCPHTTPService` after copying the handler.
    private func makeFeedbackService(
        onReplyCommitted: (@Sendable (DocumentID) -> Void)? = nil
    ) -> MCPFeedbackService {
        MCPFeedbackService(
            accessStore: accessStore,
            commentStore: commentStore,
            limits: feedbackLimits,
            lifetimeCheck: { [lifetime] in try lifetime?.check() },
            onReplyCommitted: onReplyCommitted,
            hooks: feedbackHooksForTesting
        )
    }

    // MARK: - Error Translation & Helpers

    private func executeFeedback<T>(
        libraryID: UUID, path: String, write: Bool,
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
            if let recovery = try cloudRecovery(feedbackError, libraryID: libraryID, path: path, write: write) { throw recovery }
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
        existingPath: String? = nil,
        _ body: () throws -> T
    ) throws -> T {
        do {
            try lifetime?.check()
            let result = try body()
            try lifetime?.check()
            return result
        } catch let executionError as MCPToolExecutionError {
            throw executionError
        } catch let saved as AgentDocumentSubmissions.SavedWriteAccessError {
            throw MCPToolExecutionError(
                code: Self.mapAccessError(saved.cause).code,
                message: "Document changes were saved. Access could not be confirmed to return details. Do not repeat the write."
            )
        } catch let accessError as MCPAccessError {
            throw Self.mapAccessError(accessError)
        } catch let readError as MCPReadError {
            if let recovery = try cloudRecovery(
                readError, libraryID: libraryIDForConflictCheck, path: existingPath, write: requireWriteForConflictCheck
            ) { throw recovery }
            throw mapReadError(
                readError,
                libraryID: libraryIDForConflictCheck,
                requireWrite: requireWriteForConflictCheck
            )
        } catch let writeError as MCPWriteError {
            if let recovery = try cloudRecovery(
                writeError, libraryID: libraryIDForConflictCheck, path: existingPath, write: requireWriteForConflictCheck
            ) { throw recovery }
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
            return Self.mapAccessError(.accessDenied)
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
                return Self.mapAccessError(.accessDenied)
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
                return Self.mapAccessError(.accessDenied)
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
            return Self.mapAccessError(.accessDenied)
        case .lockTimeout:
            return MCPToolExecutionError(
                code: .conflict,
                message: "Another write is in progress for this document; retry shortly."
            )
        case .ioFailure("create", EEXIST):
            if let libraryID, (try? accessStore.authorize(libraryID: libraryID, write: requireWrite)) == nil {
                return Self.mapAccessError(.accessDenied)
            }
            return MCPToolExecutionError(code: .conflict, message: "A document already exists at this path. Its revision is unavailable on this Mac.")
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
}
