import Foundation
import NeonInkCore

@MainActor
enum ReviewPresentationMapper {
    static func baselineID(for authority: DocumentRevisionAuthority) -> String {
        "\(authority.revision):\(authority.revisionGeneration)"
    }

    // MARK: - Presentation State Mapping

    typealias Verification = (
        availability: ReviewDocumentAvailability,
        authoritySynced: Bool,
        revisionToken: ReviewRevisionToken,
        authority: DocumentRevisionAuthority?
    )

    static func evaluateDocumentAvailability(
        diskVerification: LiveDiskVerificationResult,
        loadedRevision: String,
        reviewState: ReviewDocumentState?
    ) -> Verification {
        switch diskVerification {
        case .unavailable(let reason):
            let generation = reviewState?.revisionGeneration ?? 0
            return (
                .unavailable(reason: reason),
                false,
                ReviewRevisionToken(revision: loadedRevision, revisionGeneration: generation),
                nil
            )

        case .staleOnDisk(let liveDiskRevision):
            let generation = reviewState?.revisionGeneration ?? 0
            let shortLive = ReviewInboxPresentationAdapter.shortRevisionLabel(liveDiskRevision)
            return (
                .staleOnDisk(
                    detail: "This file changed on disk (now \(shortLive)). Wait for reload before approving or changing review state."
                ),
                false,
                ReviewRevisionToken(revision: loadedRevision, revisionGeneration: generation),
                nil
            )

        case .matches(let liveRevision):
            guard let reviewState else {
                return (
                    .available,
                    false,
                    ReviewRevisionToken(revision: liveRevision, revisionGeneration: 0),
                    nil
                )
            }

            if reviewState.presence != .present {
                return (
                    .unavailable(reason: DocumentReviewFormatting.presenceMessage(reviewState.presence)),
                    false,
                    ReviewRevisionToken(revision: liveRevision, revisionGeneration: reviewState.revisionGeneration),
                    nil
                )
            }

            if reviewState.currentRevision != liveRevision {
                return (
                    .staleOnDisk(detail: DocumentReviewFormatting.checkingVersion),
                    false,
                    ReviewRevisionToken(revision: liveRevision, revisionGeneration: reviewState.revisionGeneration),
                    nil
                )
            }

            let authority = DocumentRevisionAuthority(reviewState: reviewState)
            return (
                .available,
                true,
                ReviewRevisionToken(revision: authority.revision, revisionGeneration: authority.revisionGeneration),
                authority
            )
        }
    }

    static func buildDocumentContext(
        store: AppStore,
        loaded: LoadedDocument,
        verification: Verification,
        reviewState: ReviewDocumentState?,
        revisionSnapshot: DocumentRevisionReviewSnapshot?,
        privateNotes: [PrivateNote],
        sharedThreads: [SharedCommentThread],
        resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor],
        isSurfacePending: Bool,
        anchorSurface: AnchorSurfaceKind?
    ) -> ReviewDocumentContext {
        let docID = loaded.id
        let (availability, authoritySynced, revisionToken, _) = verification
        let now = Date()
        let title = (reviewState?.title.isEmpty == false ? reviewState?.title : nil)
            ?? loaded.outline.first?.title
            ?? docID.fileName

        let version = buildVersionSummary(
            store: store,
            loaded: loaded,
            availability: availability,
            authoritySynced: authoritySynced,
            revisionToken: revisionToken,
            reviewState: reviewState,
            revisionSnapshot: revisionSnapshot,
            now: now
        )

        let surfaceUnavailable = resolutions.values.contains {
            if case .unavailable = $0.status { return true }
            return false
        }
        let surfaceAllowsAnnotations = availability.isAvailable && anchorSurface != nil && !loaded.isTruncatedExcerpt && !surfaceUnavailable

        let items = buildAnnotationItems(
            privateNotes: privateNotes,
            sharedThreads: sharedThreads,
            resolutions: resolutions,
            isSurfacePending: isSurfacePending,
            canReattachOnSurface: surfaceAllowsAnnotations,
            now: now
        )

        let sharedNotice = buildSharedAudienceNotice(
            store: store,
            libraryID: docID.libraryID,
            loaded: loaded,
            anchorSurface: anchorSurface
        )

        return ReviewDocumentContext(
            documentID: DocumentReviewFormatting.documentKey(for: docID),
            title: title,
            format: loaded.format,
            availability: availability,
            version: version,
            items: items,
            canCreatePrivateNote: surfaceAllowsAnnotations,
            canCreateSharedComment: surfaceAllowsAnnotations,
            sharedAudienceNotice: sharedNotice,
            fileName: docID.fileName,
            location: store.displayLocation(docID),
            agentAccessEnabled: store.mcpAccessStoreError == nil && store.mcpGrantStatus(for: docID.libraryID).effectiveLevel != .off,
            libraryName: store.libraryLabel(for: docID.libraryID)
        )
    }

    private static func buildVersionSummary(
        store: AppStore,
        loaded: LoadedDocument,
        availability: ReviewDocumentAvailability,
        authoritySynced: Bool,
        revisionToken: ReviewRevisionToken,
        reviewState: ReviewDocumentState?,
        revisionSnapshot: DocumentRevisionReviewSnapshot?,
        now: Date
    ) -> ReviewVersionSummary {
        // 1. Human approval presentation (strictly distinct from reading, inbox review, and resolution).
        let approval: ReviewApprovalPresentation

        switch availability {
        case .staleOnDisk(let detail):
            approval = .staleRevision(detail: detail)
        case .unavailable(let reason):
            approval = .unavailable(reason: reason)
        case .available:
            if store.revisionReviewStore == nil {
                approval = .unavailable(reason: DocumentReviewFormatting.reviewUnavailable)
            } else if store.reviewInboxStore == nil {
                approval = .unavailable(reason: DocumentReviewFormatting.reviewUnavailable)
            } else if reviewState == nil {
                approval = .unavailable(reason: DocumentReviewFormatting.checkingVersion)
            } else if !authoritySynced {
                approval = .staleRevision(detail: DocumentReviewFormatting.checkingVersion)
            } else if let snapshot = revisionSnapshot {
                switch snapshot.approvalStatus {
                case .approved(let record):
                    let approvedToken = ReviewRevisionToken(
                        revision: record.authority.revision,
                        revisionGeneration: record.authority.revisionGeneration
                    )
                    approval = .approved(
                        revision: approvedToken,
                        approvedAtLabel: DocumentReviewFormatting.formatTimestamp(record.approvedAt, relativeTo: now),
                        canRevoke: true
                    )

                case .notApproved:
                    approval = .notApproved

                case .invalidatedByChange(let previousApproval, let current):
                    let prevToken = ReviewRevisionToken(
                        revision: previousApproval.authority.revision,
                        revisionGeneration: previousApproval.authority.revisionGeneration
                    )
                    let detail: String? = previousApproval.authority.revision == current.revision
                        ? "The text matches approved version \(prevToken.displayLabel) again. This newer version needs its own approval."
                        : nil
                    approval = .invalidatedByChange(
                        previousRevisionLabel: prevToken.displayLabel,
                        approvedAtLabel: DocumentReviewFormatting.formatTimestamp(
                            previousApproval.approvedAt,
                            relativeTo: now
                        ),
                        detail: detail
                    )

                case .staleAuthority(_, let lastObserved):
                    approval = .staleRevision(
                        detail: "A newer revision (\(ReviewInboxPresentationAdapter.shortRevisionLabel(lastObserved.revision))) has already been observed."
                    )

                case .documentUnavailable(let presence):
                    approval = .unavailable(reason: DocumentReviewFormatting.presenceMessage(presence))
                }
            } else {
                approval = .unavailable(reason: DocumentReviewFormatting.checkingVersion)
            }
        }

        // 2. Pinned review baseline (independent of M2 last-read diff).
        let historyIssue: String? = switch revisionSnapshot?.approvalStatus {
        case .staleAuthority: "A newer revision has already been observed."
        case .documentUnavailable(let presence): DocumentReviewFormatting.presenceMessage(presence)
        case nil: DocumentReviewFormatting.checkingVersion
        case .approved, .notApproved, .invalidatedByChange: nil
        }
        let canSetBaseline = availability.isAvailable && authoritySynced
            && historyIssue == nil && store.revisionReviewStore != nil
        let baselineSummary: ReviewBaselineSummary?
        let baselineOptions: [ReviewBaselineOption]
        let canAdvanceBaseline: Bool

        if let baselineMeta = revisionSnapshot?.baseline, let snapshot = revisionSnapshot {
            let baselineToken = ReviewRevisionToken(
                revision: baselineMeta.authority.revision,
                revisionGeneration: baselineMeta.authority.revisionGeneration
            )
            let baselineID = Self.baselineID(for: baselineMeta.authority)
            let label = DocumentReviewFormatting.baselineLabel(for: baselineMeta.trigger)

            let comparisonUnavailableReason: String?
            if !availability.isAvailable {
                comparisonUnavailableReason = availability.bannerMessage
            } else if !authoritySynced {
                comparisonUnavailableReason = DocumentReviewFormatting.checkingVersion
            } else if let historyIssue {
                comparisonUnavailableReason = historyIssue
            } else if loaded.isTruncatedExcerpt {
                comparisonUnavailableReason = "You can’t compare versions in a partial preview."
            } else if let reason = baselineMeta.snapshotUnavailableReason {
                comparisonUnavailableReason = DocumentReviewFormatting.unavailableComparisonMessage(for: reason)
            } else if !baselineMeta.hasRetainedSnapshot {
                comparisonUnavailableReason = "The text of the review version wasn’t saved."
            } else {
                comparisonUnavailableReason = nil
            }

            let canCompare = (comparisonUnavailableReason == nil)
            baselineSummary = ReviewBaselineSummary(
                id: baselineID,
                label: label,
                revision: baselineToken,
                hasChangesSinceBaseline: snapshot.hasChangesSinceBaseline,
                revertedToBaselineContent: snapshot.hasRevertedToBaselineContent,
                canCompare: canCompare,
                comparisonUnavailableReason: comparisonUnavailableReason
            )
            baselineOptions = [
                ReviewBaselineOption(
                    id: baselineID,
                    title: label,
                    revision: baselineToken,
                    isSelected: true,
                    canSelect: false
                )
            ]
            canAdvanceBaseline = canSetBaseline && snapshot.hasChangesSinceBaseline
        } else {
            baselineSummary = nil
            baselineOptions = []
            canAdvanceBaseline = canSetBaseline
        }

        // 3. Per-revision reading status (distinct from inbox review & approval).
        let readingStatus: ReviewReadingStatus
        if let reviewState, reviewState.presence == .present, authoritySynced {
            if reviewState.isCurrentRevisionRead {
                readingStatus = .read
            } else {
                readingStatus = .unread
            }
        } else {
            readingStatus = .untracked
        }

        // 4. Inbox review status (distinct from reading status, thread resolution & approval).
        let inboxStatus: ReviewInboxStatus
        if let reviewState, reviewState.presence == .present, authoritySynced {
            switch reviewState.status {
            case .baseline:
                inboxStatus = .untracked
            case .unread, .readPendingReview:
                inboxStatus = .pendingReview
            case .reviewed:
                inboxStatus = .reviewed
            }
        } else {
            inboxStatus = .untracked
        }

        return ReviewVersionSummary(
            currentRevision: revisionToken,
            baseline: baselineSummary,
            baselineOptions: baselineOptions,
            canAdvanceBaselineToCurrent: canAdvanceBaseline,
            approval: approval,
            readingStatus: readingStatus,
            inboxReviewStatus: inboxStatus,
            submittedGeneration: reviewState?.submittedGeneration,
            submissionID: reviewState?.submissionID
        )
    }

    private static func buildAnnotationItems(
        privateNotes: [PrivateNote],
        sharedThreads: [SharedCommentThread],
        resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor],
        isSurfacePending: Bool,
        canReattachOnSurface: Bool,
        now: Date
    ) -> [ReviewAnnotationItem] {
        struct SortableEntry {
            let location: Int
            let createdAt: Date
            let idString: String
            let item: ReviewAnnotationItem
        }

        var entries: [SortableEntry] = []
        entries.reserveCapacity(privateNotes.count + sharedThreads.count)

        func resolveAnchorStatus(
            for target: ReviewAnnotationTarget
        ) -> (resolved: ResolvedAnnotationAnchor?, status: ReviewAnchorStatus, canNavigate: Bool) {
            let resolved = resolutions[target]
            if let resolved {
                return (resolved, resolved.status, resolved.navigableRange != nil)
            }
            if isSurfacePending {
                return (nil, .attached(locationLabel: "Locating…"), false)
            }
            return (nil, .missing(detail: "We couldn’t find this passage in this version."), false)
        }

        for note in privateNotes {
            let target = ReviewAnnotationTarget(id: note.id, kind: .privateNote)
            let anchor = resolveAnchorStatus(for: target)

            let item = ReviewPrivateNoteItem(
                id: note.id,
                quote: note.anchor.quote,
                body: note.body,
                anchorStatus: anchor.status,
                timestampLabel: DocumentReviewFormatting.formatTimestamp(note.updatedAt, relativeTo: now),
                canNavigate: anchor.canNavigate,
                canReattach: canReattachOnSurface
            )

            entries.append(
                SortableEntry(
                    location: anchor.resolved?.navigableRange?.location ?? note.anchor.utf16Range.location,
                    createdAt: note.createdAt,
                    idString: note.id.uuidString,
                    item: .privateNote(item)
                )
            )
        }

        for thread in sharedThreads {
            let target = ReviewAnnotationTarget(id: thread.id, kind: .sharedComment)
            let anchor = resolveAnchorStatus(for: target)

            let messages = thread.messages.map { message in
                ReviewThreadMessageItem(
                    id: message.id,
                    author: message.author == .human ? .human : .agent,
                    body: message.body,
                    timestampLabel: DocumentReviewFormatting.formatTimestamp(message.createdAt, relativeTo: now)
                )
            }

            let item = ReviewSharedThreadItem(
                id: thread.id,
                quote: thread.anchor.quote,
                messages: messages,
                anchorStatus: anchor.status,
                isResolved: thread.isResolved,
                updatedAtLabel: DocumentReviewFormatting.formatTimestamp(thread.updatedAt, relativeTo: now),
                canNavigate: anchor.canNavigate,
                canReattach: canReattachOnSurface
            )

            entries.append(
                SortableEntry(
                    location: anchor.resolved?.navigableRange?.location ?? thread.anchor.utf16Range.location,
                    createdAt: thread.createdAt,
                    idString: thread.id.uuidString,
                    item: .sharedThread(item)
                )
            )
        }

        entries.sort { lhs, rhs in
            if lhs.location != rhs.location {
                return lhs.location < rhs.location
            }
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.idString < rhs.idString
        }

        return entries.map(\.item)
    }

    private static func buildSharedAudienceNotice(
        store: AppStore,
        libraryID: UUID,
        loaded: LoadedDocument,
        anchorSurface: AnchorSurfaceKind?
    ) -> String? {
        if loaded.isTruncatedExcerpt {
            return "Annotations are unavailable for truncated preview excerpts."
        }
        if anchorSurface == nil {
            return "Switch to HTML Preview to anchor notes or comments to visible passages."
        }
        if store.mcpAccessStoreError != nil {
            return "Agent sharing settings are locked. Shared comments stay local until sharing is reset."
        }
        switch store.mcpAccessLevel(for: libraryID) {
        case .off:
            return "Agents can’t read this library. They’ll see saved comments only if you turn on access later."
        case .readOnly:
            return "Once you save, agents with access to this library can read this comment."
        case .readWrite:
            return "Once you save, agents with access to this library can read this comment and reply."
        }
    }
}
