import NeonInkCore

public extension ReviewInboxStore {
    /// Best effort per submission. Keep the revision captured by the selection across each suspension.
    nonisolated func reviewPending(_ entries: [ReviewInboxRowItem]) async -> (applied: Int, stale: Int) {
        var applied = 0
        var stale = 0
        for entry in entries where entry.needsReview {
            guard let result = try? await markReviewed(documentID: entry.documentID, expected: entry.target) else { continue }
            if result.isApplied {
                applied += 1
            } else if case .staleRevision = result.rejection {
                stale += 1
            }
        }
        return (applied, stale)
    }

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
