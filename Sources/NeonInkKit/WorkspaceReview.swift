import NeonInkCore

public extension ReviewInboxStore {
    /// Best effort per submission. Keep the revision captured by the selection across each suspension.
    nonisolated func reviewPending(_ entries: [ReviewInboxRowItem]) async -> (applied: Int, stale: Int) {
        let result = await reviewPendingDetails(entries)
        return (result.applied, result.stale)
    }
}

package extension ReviewInboxStore {
    nonisolated func reviewPendingDetails(_ entries: [ReviewInboxRowItem]) async -> (applied: Int, stale: Int, unavailable: Int, failed: Int) {
        var counts = (applied: 0, stale: 0, unavailable: 0, failed: 0)
        for entry in entries where entry.needsReview {
            do {
                switch try await markReviewed(documentID: entry.documentID, expected: entry.target) {
                case .applied: counts.applied += 1
                case .rejected(.staleRevision): counts.stale += 1
                case .rejected(.unknownDocument), .rejected(.documentUnavailable): counts.unavailable += 1
                }
            } catch {
                counts.failed += 1
            }
        }
        return counts
    }
}

public extension ReviewInboxStore {
    /// Called only after disk validation. A rejected request stays queued until a scan catches up.
    func applyValidatedSubmission(_ request: MCPReviewRequest) throws -> (resolution: MCPReviewRequestResolution, changed: Bool, appliedMetadata: ReviewSubmissionMetadata?)? {
        let outcome = try applyReviewRequest(
            documentID: request.documentID, expectedRevision: request.revision, at: request.requestedAt,
            metadata: request.metadata, isAutomatic: request.isAutomatic
        )
        switch outcome {
        case .requested(let state): return (.applied, true, state.submissionMetadata)
        case .alreadyRequested(let state): return (.applied, false, state.submissionMetadata)
        case .alreadyReviewed: return (.alreadyReviewed, false, nil)
        case .rejected: return nil
        }
    }
}

public enum HumanRevisionDecision: Sendable {
    case advance
    case approve
    case revoke
}

public extension RevisionReviewStore {
    /// The caller verifies the live file. Bind that loaded source to the selected document and
    /// revision before the store checks the generation against its durable observations.
    func apply(
        _ decision: HumanRevisionDecision, to document: LoadedDocument,
        state: ReviewDocumentState, expected: DocumentRevisionAuthority
    ) throws -> RevisionReviewRejection? {
        guard document.id == state.id else {
            return .documentMismatch(expected: state.id, actual: document.id)
        }
        guard document.contentRevision == expected.revision else {
            return .staleRevision(
                documentID: state.id, expected: expected,
                current: DocumentRevisionAuthority(revision: document.contentRevision, revisionGeneration: state.revisionGeneration)
            )
        }
        switch decision {
        case .advance:
            return try advanceBaseline(for: state, expected: expected, sourceText: document.isTruncatedExcerpt ? nil : document.sourceText).rejection
        case .approve:
            return try approveByHuman(for: state, expected: expected).rejection
        case .revoke:
            return try revokeApprovalByHuman(for: state, expected: expected).rejection
        }
    }
}
