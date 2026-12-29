import Foundation
import NeonInkCore

/// Agents may submit a revision, but cannot make reviewer decisions.
/// Resolve grants from disk at each gate, never from caller-supplied library records.
package struct AgentDocumentSubmissions: Sendable {
    package struct SavedWriteAccessError: Error {
        package let cause: MCPAccessError
    }

    package enum ReviewOutcome: Equatable, Sendable {
        case preview
        case unchanged
        case quiet
        case queued(canonicalPath: String)
        /// The document changed again before this save could be queued.
        case stale
        case failed
    }

    private let accessStore: MCPAccessStore
    private let reviewQueue: MCPReviewQueue
    private let limits: DocumentWriteLimits
    private let checkLifetime: @Sendable () throws -> Void

    package init(
        accessStore: MCPAccessStore, reviewQueue: MCPReviewQueue, limits: DocumentWriteLimits,
        checkLifetime: @escaping @Sendable () throws -> Void
    ) {
        self.accessStore = accessStore
        self.reviewQueue = reviewQueue
        self.limits = limits
        self.checkLifetime = checkLifetime
    }

    package func write(
        libraryID: UUID, path: String, expectedRevision: String?,
        content: String, sectionID: String?, preview: Bool, metadata: ReviewSubmissionMetadata?,
        beforeDisclosure: (@Sendable () throws -> Void)? = nil,
        beforeAutomaticReview: (@Sendable () -> Void)? = nil
    ) throws -> (DocumentWriteResult, ReviewOutcome) {
        let library = try accessStore.authorizeWrite(libraryID: libraryID)
        let result: DocumentWriteResult
        do {
            result = try MCPWriteService.apply(
                library: library, path: path, expectedRevision: expectedRevision,
                content: content, sectionID: sectionID, preview: preview,
                stateURL: accessStore.stateURL, limits: limits,
                beforeAtomicRename: checkLifetime,
                // The file is already committed, even if the service retires or access changes now.
                // Record it before the next save to this document can commit.
                afterCommit: { [stateURL = accessStore.stateURL] in
                    guard Self.changed($0) else { return }
                    try? AgentEditStore(stateURL: stateURL).append($0, in: library, metadata: metadata)
                },
                resolveSection: MCPReadService.sectionRange,
                reauthorize: { try refreshedWriteLibrary(library) }
            )
        } catch {
            // Both the conflict message and its structured payload disclose the current revision.
            switch error {
            case DocumentWriteError.conflict, MCPReadError.staleRevision:
                try beforeDisclosure?()
                _ = try refreshedWriteLibrary(library)
            default: break
            }
            throw error
        }

        let changed = Self.changed(result)
        do {
            let outcome: ReviewOutcome
            if changed {
                outcome = try reviewSavedRevision(
                    library: library, path: result.path, revision: result.revision,
                    metadata: metadata, beforeAutomaticReview: beforeAutomaticReview
                )
            } else {
                outcome = result.preview || !result.applied ? .preview : .unchanged
            }
            // Check after queue work too, including failures before its first authorization.
            try beforeDisclosure?()
            _ = try refreshedWriteLibrary(library)
            return (result, outcome)
        } catch let error as MCPAccessError where changed {
            throw SavedWriteAccessError(cause: error)
        }
    }

    /// A path-only move keeps its revision. Only newly saved link repairs
    /// use the same optional Inbox policy as other content edits.
    package func reviewSavedRevision(
        library: LibraryRecord, path: String, revision: String, metadata: ReviewSubmissionMetadata?,
        beforeAutomaticReview: (@Sendable () -> Void)? = nil
    ) throws -> ReviewOutcome {
        try checkLifetime()
        beforeAutomaticReview?()
        guard try refreshedWriteGrant(library).automaticReview else { return .quiet }
        do {
            let submission = try submit(
                library: library, path: path, expectedRevision: revision,
                metadata: metadata, automatic: true
            )
            return .queued(canonicalPath: submission.canonicalPath)
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch let accessError as MCPAccessError {
            throw accessError
        } catch MCPReadError.staleRevision {
            return .stale
        } catch {
            return .failed
        }
    }

    private static func changed(_ result: DocumentWriteResult) -> Bool {
        result.applied && !result.preview &&
            (result.operation == .create || (result.diff.hasChanges && result.previousRevision != result.revision))
    }

    private func refreshedWriteLibrary(_ library: LibraryRecord) throws -> LibraryRecord {
        try refreshedWriteGrant(library).library
    }

    private func refreshedWriteGrant(_ library: LibraryRecord) throws -> (library: LibraryRecord, automaticReview: Bool) {
        try checkLifetime()
        let grant = try accessStore.writeGrant(libraryID: library.id)
        guard LibraryScopeID(grant.library) == LibraryScopeID(library) else { throw MCPAccessError.accessDenied }
        return (grant.library, grant.automaticReview)
    }

    package func requestReview(
        libraryID: UUID, path: String, expectedRevision: String, metadata: ReviewSubmissionMetadata?
    ) throws -> MCPReviewQueue.VerifiedSubmissionResult {
        let library = try accessStore.authorizeWrite(libraryID: libraryID)
        return try submit(
            library: library, path: path, expectedRevision: expectedRevision,
            metadata: metadata, automatic: false
        )
    }

    private func submit(
        library: LibraryRecord, path: String, expectedRevision: String,
        metadata: ReviewSubmissionMetadata?, automatic: Bool
    ) throws -> MCPReviewQueue.VerifiedSubmissionResult {
        try reviewQueue.submitVerified(
            library: library, path: path, expectedRevision: expectedRevision,
            metadata: metadata, isAutomatic: automatic
        ) {
            try refreshedWriteLibrary(library)
        }
    }
}
