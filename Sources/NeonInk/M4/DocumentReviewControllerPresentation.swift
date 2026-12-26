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
            let shortLive = DocumentReviewFormatting.shortRevision(liveDiskRevision)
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
                    .staleOnDisk(detail: "Review state is still syncing with the latest revision on disk."),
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
            availability: availability,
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
            agentAccessEnabled: store.mcpAccessStoreError == nil && store.mcpGrantStatus(for: docID.libraryID).effectiveLevel != .off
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
        let canApprove: Bool

        switch availability {
        case .staleOnDisk(let detail):
            approval = .staleRevision(detail: detail)
            canApprove = false
        case .unavailable(let reason):
            approval = .unavailable(reason: reason)
            canApprove = false
        case .available:
            if store.revisionReviewStore == nil {
                approval = .unavailable(reason: "Revision approval storage is unavailable.")
                canApprove = false
            } else if store.reviewInboxStore == nil {
                approval = .unavailable(reason: "Review store is unavailable.")
                canApprove = false
            } else if reviewState == nil {
                approval = .unavailable(reason: "Waiting for review store to index this document’s revision.")
                canApprove = false
            } else if !authoritySynced {
                approval = .staleRevision(detail: "Review store is still syncing with the latest revision on disk.")
                canApprove = false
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
                    canApprove = false

                case .notApproved:
                    approval = .notApproved
                    canApprove = true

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
                    canApprove = true

                case .staleAuthority(_, let lastObserved):
                    approval = .staleRevision(
                        detail: "A newer revision (\(DocumentReviewFormatting.shortRevision(lastObserved.revision))) has already been observed."
                    )
                    canApprove = false

                case .documentUnavailable(let presence):
                    approval = .unavailable(reason: DocumentReviewFormatting.presenceMessage(presence))
                    canApprove = false
                }
            } else {
                approval = .notApproved
                canApprove = true
            }
        }

        // 2. Pinned review baseline (independent of M2 last-read diff).
        let isStaleInRevisionStore: Bool
        if case .staleAuthority = revisionSnapshot?.approvalStatus {
            isStaleInRevisionStore = true
        } else {
            isStaleInRevisionStore = false
        }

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
            let capturedLabel = DocumentReviewFormatting.formatTimestamp(baselineMeta.capturedAt, relativeTo: now)

            let comparisonUnavailableReason: String?
            if !availability.isAvailable {
                comparisonUnavailableReason = availability.bannerMessage
            } else if !authoritySynced {
                comparisonUnavailableReason = "Review store is syncing with the latest revision on disk."
            } else if isStaleInRevisionStore {
                comparisonUnavailableReason = "A newer revision has already been observed."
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
                capturedAtLabel: capturedLabel,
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
                    detail: capturedLabel,
                    isSelected: true,
                    canSelect: false
                )
            ]
            canAdvanceBaseline = availability.isAvailable
                && authoritySynced
                && !isStaleInRevisionStore
                && store.revisionReviewStore != nil
                && snapshot.hasChangesSinceBaseline
        } else {
            baselineSummary = nil
            baselineOptions = []
            canAdvanceBaseline = availability.isAvailable
                && authoritySynced
                && !isStaleInRevisionStore
                && store.revisionReviewStore != nil
        }

        // 3. Per-revision reading status (distinct from inbox review & approval).
        let readingStatus: ReviewReadingStatus
        let canMarkRead: Bool
        if let reviewState, reviewState.presence == .present, authoritySynced {
            if reviewState.isCurrentRevisionRead {
                readingStatus = .read
                canMarkRead = false
            } else {
                readingStatus = .unread
                canMarkRead = availability.isAvailable
            }
        } else {
            readingStatus = .untracked
            canMarkRead = false
        }

        // 4. Inbox review status (distinct from reading status, thread resolution & approval).
        let inboxStatus: ReviewInboxStatus
        let canMarkInboxReviewed: Bool
        let canReopenInboxReview: Bool
        if let reviewState, reviewState.presence == .present, authoritySynced {
            switch reviewState.status {
            case .baseline:
                inboxStatus = .untracked
                canMarkInboxReviewed = false
                canReopenInboxReview = false
            case .unread, .readPendingReview:
                inboxStatus = .pendingReview
                canMarkInboxReviewed = availability.isAvailable
                canReopenInboxReview = false
            case .reviewed:
                inboxStatus = .reviewed
                canMarkInboxReviewed = false
                canReopenInboxReview = availability.isAvailable
            }
        } else {
            inboxStatus = .untracked
            canMarkInboxReviewed = false
            canReopenInboxReview = false
        }

        return ReviewVersionSummary(
            currentRevision: revisionToken,
            baseline: baselineSummary,
            baselineOptions: baselineOptions,
            canAdvanceBaselineToCurrent: canAdvanceBaseline,
            approval: approval,
            canApproveCurrentRevision: canApprove,
            readingStatus: readingStatus,
            inboxReviewStatus: inboxStatus,
            canMarkRead: canMarkRead,
            canMarkInboxReviewed: canMarkInboxReviewed,
            canReopenInboxReview: canReopenInboxReview
        )
    }

    private static func buildAnnotationItems(
        privateNotes: [PrivateNote],
        sharedThreads: [SharedCommentThread],
        resolutions: [ReviewAnnotationTarget: ResolvedAnnotationAnchor],
        isSurfacePending: Bool,
        availability: ReviewDocumentAvailability,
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

        for note in privateNotes {
            let target = ReviewAnnotationTarget(id: note.id, kind: .privateNote)
            let resolved = resolutions[target]
            let anchorStatus: ReviewAnchorStatus
            let canNavigate: Bool
            if let resolved {
                anchorStatus = resolved.status
                canNavigate = resolved.navigableRange != nil
            } else if isSurfacePending {
                anchorStatus = .attached(locationLabel: "Locating…")
                canNavigate = false
            } else {
                anchorStatus = .missing(detail: "We couldn’t find this passage in this version.")
                canNavigate = false
            }

            let item = ReviewPrivateNoteItem(
                id: note.id,
                quote: note.anchor.quote,
                body: note.body,
                anchorStatus: anchorStatus,
                anchoredRevisionLabel: DocumentReviewFormatting.shortRevision(note.anchor.anchoredRevision),
                timestampLabel: DocumentReviewFormatting.formatTimestamp(note.updatedAt, relativeTo: now),
                canNavigate: canNavigate,
                canEdit: availability.isAvailable,
                canReattach: canReattachOnSurface,
                canDelete: availability.isAvailable
            )

            entries.append(
                SortableEntry(
                    location: resolved?.navigableRange?.location ?? note.anchor.utf16Range.location,
                    createdAt: note.createdAt,
                    idString: note.id.uuidString,
                    item: .privateNote(item)
                )
            )
        }

        for thread in sharedThreads {
            let target = ReviewAnnotationTarget(id: thread.id, kind: .sharedComment)
            let resolved = resolutions[target]
            let anchorStatus: ReviewAnchorStatus
            let canNavigate: Bool
            if let resolved {
                anchorStatus = resolved.status
                canNavigate = resolved.navigableRange != nil
            } else if isSurfacePending {
                anchorStatus = .attached(locationLabel: "Locating…")
                canNavigate = false
            } else {
                anchorStatus = .missing(detail: "We couldn’t find this passage in this version.")
                canNavigate = false
            }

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
                anchorStatus: anchorStatus,
                anchoredRevisionLabel: DocumentReviewFormatting.shortRevision(thread.anchor.anchoredRevision),
                isResolved: thread.isResolved,
                resolvedAtLabel: thread.resolvedAt.map {
                    DocumentReviewFormatting.formatTimestamp($0, relativeTo: now)
                },
                updatedAtLabel: DocumentReviewFormatting.formatTimestamp(thread.updatedAt, relativeTo: now),
                canNavigate: canNavigate,
                canReply: availability.isAvailable,
                canToggleResolution: availability.isAvailable,
                canReattach: canReattachOnSurface,
                canDelete: availability.isAvailable
            )

            entries.append(
                SortableEntry(
                    location: resolved?.navigableRange?.location ?? thread.anchor.utf16Range.location,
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
            return "Library sharing is Off. Saved as shared feedback, visible to agents only if you share this library."
        case .readOnly:
            return "Visible to authorized agents with read-only access on this library."
        case .readWrite:
            return "Shared with authorized agents on this library (agents can read and reply)."
        }
    }
}
