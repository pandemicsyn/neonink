import Foundation
import NeonInkCore

/// Agents may submit a revision, but cannot make reviewer decisions.
/// Resolve grants from disk at each gate, never from caller-supplied library records.
package struct AgentDocumentSubmissions: Sendable {
    package enum ReviewOutcome: Equatable, Sendable {
        case preview
        case unchanged
        case queued(canonicalPath: String)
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
        beforeAutomaticReview: (@Sendable () -> Void)? = nil
    ) throws -> (DocumentWriteResult, ReviewOutcome) {
        let library = try accessStore.authorize(libraryID: libraryID, write: true)
        let result = try MCPWriteService.apply(
            library: library, path: path, expectedRevision: expectedRevision,
            content: content, sectionID: sectionID, preview: preview,
            stateURL: accessStore.stateURL, limits: limits,
            beforeAtomicRename: checkLifetime,
            resolveSection: MCPReadService.sectionRange,
            reauthorize: {
                try checkLifetime()
                return try accessStore.authorize(libraryID: libraryID, write: true)
            }
        )
        // Even previews and unchanged writes disclose diffs and revisions.
        let verified = try accessStore.authorize(libraryID: libraryID, write: true)
        guard verified.rootPath == library.rootPath else { throw MCPAccessError.accessDenied }
        guard result.applied, !result.preview else { return (result, .preview) }
        guard result.operation == .create || (result.diff.hasChanges && result.previousRevision != result.revision) else {
            return (result, .unchanged)
        }

        do {
            try checkLifetime()
            beforeAutomaticReview?()
            let submission = try submit(
                library: verified, path: result.path, expectedRevision: result.revision,
                metadata: metadata, automatic: true
            )
            return (result, .queued(canonicalPath: submission.canonicalPath))
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch let accessError as MCPAccessError {
            throw accessError
        } catch {
            // The file is durable even if queue storage failed or a later edit won the race.
            return (result, .failed)
        }
    }

    package func requestReview(
        libraryID: UUID, path: String, expectedRevision: String, metadata: ReviewSubmissionMetadata?
    ) throws -> MCPReviewQueue.VerifiedSubmissionResult {
        let library = try accessStore.authorize(libraryID: libraryID, write: true)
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
            try checkLifetime()
            let active = try accessStore.authorize(libraryID: library.id, write: true)
            // Automatic submissions must still match the scope verified after the write.
            // Explicit requests use current exclusions, checked again after hashing by the queue.
            guard active.rootPath == library.rootPath,
                  !automatic || active.exclusions == library.exclusions else {
                throw MCPAccessError.accessDenied
            }
            return active
        }
    }
}
