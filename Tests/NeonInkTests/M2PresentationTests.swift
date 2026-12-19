import Foundation
import NeonInkCore
import XCTest

final class M2PresentationTests: XCTestCase {
    // MARK: - Keyboard Navigation

    func testKeyboardNavigationWrapsAndClampsSafely() {
        XCTAssertEqual(M2KeyboardNavigation.movedIndex(current: 0, delta: 1, count: 0), 0)
        XCTAssertEqual(M2KeyboardNavigation.movedIndex(current: 0, delta: -1, count: 0), 0)
        XCTAssertNil(M2KeyboardNavigation.clampedIndex(0, count: 0))

        XCTAssertEqual(M2KeyboardNavigation.movedIndex(current: 0, delta: 1, count: 4), 1)
        XCTAssertEqual(M2KeyboardNavigation.movedIndex(current: 3, delta: 1, count: 4), 0)
        XCTAssertEqual(M2KeyboardNavigation.movedIndex(current: 0, delta: -1, count: 4), 3)
        XCTAssertEqual(M2KeyboardNavigation.movedIndex(current: 2, delta: -5, count: 4), 1)

        XCTAssertEqual(M2KeyboardNavigation.clampedIndex(-2, count: 3), 0)
        XCTAssertEqual(M2KeyboardNavigation.clampedIndex(1, count: 3), 1)
        XCTAssertEqual(M2KeyboardNavigation.clampedIndex(99, count: 3), 2)
    }

    // MARK: - Full-Text Search Presentation

    func testSearchSnippetSegmentationMergesClampsAndHandlesUTF16Safely() {
        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "plans/migration.md")

        // Unsorted, overlapping, and out-of-bounds highlights
        let item = SearchResultRowItem(
            documentID: docID,
            title: "Migration Plan",
            libraryName: "Architecture",
            matchedHeading: "Rollback Steps",
            matchedHeadingSlug: "rollback-steps",
            snippet: "Verify rollback before running migration scripts.",
            highlights: [
                SearchSnippetHighlight(location: 31, length: 9), // "migration"
                SearchSnippetHighlight(location: 7, length: 8),  // "rollback"
                SearchSnippetHighlight(location: 11, length: 6), // overlaps "back b"
                SearchSnippetHighlight(location: 400, length: 5) // out of bounds
            ],
            matchCount: 3
        )

        let segments = item.snippetSegments()
        XCTAssertEqual(segments.map(\.text).joined(), item.snippet)
        XCTAssertEqual(segments, [
            SearchSnippetSegment(text: "Verify ", isHighlighted: false),
            SearchSnippetSegment(text: "rollback b", isHighlighted: true),
            SearchSnippetSegment(text: "efore running ", isHighlighted: false),
            SearchSnippetSegment(text: "migration", isHighlighted: true),
            SearchSnippetSegment(text: " scripts.", isHighlighted: false)
        ])

        // Multi-byte / surrogate-pair UTF-16 safety (emoji takes 2 UTF-16 code units)
        let emojiSnippet = "🚀 Rollback check 21.5°C"
        let emojiNS = emojiSnippet as NSString
        let rollbackRange = emojiNS.range(of: "Rollback")
        let emojiItem = SearchResultRowItem(
            documentID: docID,
            title: "Emoji Test",
            libraryName: "Architecture",
            snippet: emojiSnippet,
            highlights: [
                SearchSnippetHighlight(location: rollbackRange.location, length: rollbackRange.length)
            ]
        )
        let emojiSegments = emojiItem.snippetSegments()
        XCTAssertEqual(emojiSegments.map(\.text).joined(), emojiSnippet)
        XCTAssertEqual(emojiSegments, [
            SearchSnippetSegment(text: "🚀 ", isHighlighted: false),
            SearchSnippetSegment(text: "Rollback", isHighlighted: true),
            SearchSnippetSegment(text: " check 21.5°C", isHighlighted: false)
        ])

        // Empty snippet yields empty segments
        let emptyItem = SearchResultRowItem(
            documentID: docID,
            title: "Empty",
            libraryName: "Architecture",
            snippet: "",
            highlights: [SearchSnippetHighlight(location: 0, length: 3)]
        )
        XCTAssertTrue(emptyItem.snippetSegments().isEmpty)
    }

    func testFullTextSearchScopeResolutionEmptyStatesAndDisambiguation() {
        let alphaID = UUID()
        let betaID = UUID()
        let missingID = UUID()

        let alpha = SearchLibraryOption(id: alphaID, displayName: "Alpha Notes")
        let beta = SearchLibraryOption(id: betaID, displayName: "Beta Repo")
        let libraries = [alpha, beta]

        XCTAssertEqual(
            FullTextSearchPresentation.resolvedScope(.library(alphaID), availableLibraries: libraries),
            .library(alphaID)
        )
        XCTAssertEqual(
            FullTextSearchPresentation.resolvedScope(.library(missingID), availableLibraries: libraries),
            .allLibraries
        )

        // No libraries connected
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .allLibraries,
                libraries: [],
                state: .idle
            ),
            .noLibraries
        )

        // Idle
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "",
                scope: .library(alphaID),
                libraries: libraries,
                state: .idle
            ),
            .idle
        )

        // Indexing & searching & error
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .allLibraries,
                libraries: libraries,
                state: .indexing(progress: 0.4, message: "Indexing Alpha")
            ),
            .indexing(progress: 0.4, message: "Indexing Alpha")
        )
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .allLibraries,
                libraries: libraries,
                state: .searching
            ),
            .searching
        )
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .allLibraries,
                libraries: libraries,
                state: .error("Index schema mismatch")
            ),
            .error("Index schema mismatch")
        )

        // No matches: scoped to 1 of 2 libraries offers broaden action; scoped to all or single lib does not
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .library(alphaID),
                libraries: libraries,
                state: .results([])
            ),
            .noMatches(canBroadenToAllLibraries: true)
        )
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .allLibraries,
                libraries: libraries,
                state: .results([])
            ),
            .noMatches(canBroadenToAllLibraries: false)
        )
        XCTAssertEqual(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .library(alphaID),
                libraries: [alpha],
                state: .results([])
            ),
            .noMatches(canBroadenToAllLibraries: false)
        )

        // Non-empty results clear empty state and detect duplicate filenames
        let hitA = SearchResultRowItem(
            documentID: DocumentID(libraryID: alphaID, relativePath: "docs/README.md"),
            title: "Alpha README",
            libraryName: "Alpha Notes",
            snippet: "Rollback steps"
        )
        let hitB = SearchResultRowItem(
            documentID: DocumentID(libraryID: betaID, relativePath: "README.md"),
            title: "Beta README",
            libraryName: "Beta Repo",
            snippet: "Rollback check"
        )
        let hitC = SearchResultRowItem(
            documentID: DocumentID(libraryID: betaID, relativePath: "reports/bench.html"),
            title: "Benchmark",
            libraryName: "Beta Repo",
            snippet: "Latency table"
        )

        XCTAssertNil(
            FullTextSearchPresentation.emptyState(
                query: "rollback",
                scope: .allLibraries,
                libraries: libraries,
                state: .results([hitA, hitB, hitC])
            )
        )
        XCTAssertEqual(
            FullTextSearchPresentation.duplicateFileNames(in: [hitA, hitB, hitC]),
            ["readme.md"]
        )
        XCTAssertEqual(hitC.format, .html)
    }

    // MARK: - Backlinks Presentation

    func testBacklinksGroupingDisambiguationAndFiltering() {
        let libID = UUID()
        let otherLibID = UUID()

        let docA = DocumentID(libraryID: libID, relativePath: "docs/README.md")
        let docB = DocumentID(libraryID: libID, relativePath: "archive/README.md")
        let docC = DocumentID(libraryID: otherLibID, relativePath: "reports/summary.html")

        let mention1 = BacklinkRowItem(
            id: "m1",
            sourceDocumentID: docA,
            sourceTitle: "Active README",
            libraryName: "Project",
            linkText: "migration plan",
            contextSnippet: "See the migration plan before deploying.",
            sourceHeading: "Deployment",
            sourceHeadingSlug: "deployment"
        )
        let mention2 = BacklinkRowItem(
            id: "m2",
            sourceDocumentID: docA,
            sourceTitle: "Active README",
            libraryName: "Project",
            linkText: "rollback notes",
            contextSnippet: "Follow rollback notes if health checks fail.",
            sourceHeading: "Recovery",
            sourceHeadingSlug: "recovery"
        )
        let mention3 = BacklinkRowItem(
            id: "m3",
            sourceDocumentID: docB,
            sourceTitle: "Archived README",
            libraryName: "Project",
            linkText: "old plan",
            contextSnippet: "Replaced by the new migration plan."
        )
        let mention4 = BacklinkRowItem(
            id: "m4",
            sourceDocumentID: docC,
            sourceTitle: "Summary Report",
            libraryName: "Benchmarks",
            linkText: "plan",
            contextSnippet: "HTML benchmark reference.",
            isCrossLibrary: true
        )

        let groups = BacklinksPresentation.groupedSources(from: [mention1, mention2, mention3, mention4])
        XCTAssertEqual(groups.count, 3)
        XCTAssertEqual(groups.map(\.sourceDocumentID), [docA, docB, docC])

        // Grouped mentions preserve count and duplicate filename flag
        XCTAssertEqual(groups[0].mentions.count, 2)
        XCTAssertEqual(groups[0].totalOccurrences, 2)
        XCTAssertTrue(groups[0].isDuplicateFileName)
        XCTAssertTrue(groups[1].isDuplicateFileName)
        XCTAssertFalse(groups[2].isDuplicateFileName)
        XCTAssertTrue(groups[2].isCrossLibrary)
        XCTAssertEqual(groups[2].sourceFormat, .html)

        // Filtering matches across headings, snippets, paths, and library names
        XCTAssertEqual(BacklinksPresentation.filter([mention1, mention2, mention3, mention4], query: "").count, 4)
        XCTAssertEqual(
            BacklinksPresentation.filter([mention1, mention2, mention3, mention4], query: "recovery").map(\.id),
            ["m2"]
        )
        XCTAssertEqual(
            BacklinksPresentation.filter([mention1, mention2, mention3, mention4], query: "benchmarks").map(\.id),
            ["m4"]
        )
    }

    // MARK: - Library Exclusions Editor Draft

    func testLibraryExclusionsDraftNormalizationValidationAndDefaults() {
        var draft = LibraryExclusionsDraft(patterns: LibraryRecord.defaultExclusions)
        XCTAssertTrue(draft.matchesDefaults)
        XCTAssertFalse(draft.hasChanges(comparedTo: LibraryRecord.defaultExclusions))
        XCTAssertTrue(draft.customPatterns.isEmpty)
        XCTAssertTrue(draft.missingDefaultPatterns.isEmpty)

        // Normalization trims whitespace, leading "./", and trailing "/"
        XCTAssertEqual(LibraryExclusionsDraft.normalizePattern("  ./drafts/  "), "drafts")
        XCTAssertEqual(LibraryExclusionsDraft.normalizePattern("docs/generated/"), "docs/generated")

        // Validation rejects empty, absolute paths, traversal, and duplicates
        XCTAssertEqual(draft.addPattern("   "), .failure(.empty))
        XCTAssertEqual(draft.addPattern("."), .failure(.empty))
        XCTAssertEqual(draft.addPattern("/etc/passwd"), .failure(.absolutePathNotAllowed("/etc/passwd")))
        XCTAssertEqual(draft.addPattern("../outside"), .failure(.parentTraversalNotAllowed("../outside")))
        XCTAssertEqual(draft.addPattern("docs/../secret"), .failure(.parentTraversalNotAllowed("docs/../secret")))
        XCTAssertEqual(draft.addPattern("node_modules"), .failure(.duplicate("node_modules")))

        // Batch input adds valid items and reports invalid ones
        let batch = draft.addPatterns(fromBatchInput: " ./drafts/ , *.generated.html\nnode_modules ")
        XCTAssertEqual(batch.added, ["drafts", "*.generated.html"])
        XCTAssertEqual(batch.errors, [.duplicate("node_modules")])
        XCTAssertEqual(draft.customPatterns, ["drafts", "*.generated.html"])
        XCTAssertTrue(draft.hasChanges(comparedTo: LibraryRecord.defaultExclusions))
        XCTAssertFalse(draft.matchesDefaults)

        // Removing a default marks it missing; restoreMissingDefaults keeps custom patterns
        draft.removePattern(".git")
        XCTAssertEqual(draft.missingDefaultPatterns, [".git"])
        draft.restoreMissingDefaults()
        XCTAssertTrue(draft.missingDefaultPatterns.isEmpty)
        XCTAssertEqual(draft.customPatterns, ["drafts", "*.generated.html"])

        // Suggestions omit already-excluded and invalid paths
        let suggestions = draft.availableSuggestions(from: ["drafts/", "reports", "docs/notes", "../escape", "/tmp", "reports"])
        XCTAssertEqual(suggestions, ["reports", "docs/notes"])

        // Reset restores exact default list
        draft.resetToDefaults()
        XCTAssertTrue(draft.matchesDefaults)
        XCTAssertTrue(draft.customPatterns.isEmpty)
    }

    // MARK: - Review Inbox Presentation

    func testReviewInboxRevisionLifecycleReopenPreservesReadHistoryAndLaterRevisionResetsBoth() {
        let libA = UUID()
        let docID = DocumentID(libraryID: libA, relativePath: "plans/migration.md")
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)
        let t3 = Date(timeIntervalSince1970: 1_700_000_300)

        // 1. New revision rev-1 starts unread and needs review
        let rev1Initial = ReviewInboxRevisionState(currentRevisionID: "rev-1")
        XCTAssertEqual(rev1Initial.readState, .unread)
        XCTAssertEqual(rev1Initial.reviewState, .needsReview)
        XCTAssertTrue(rev1Initial.isUnreadPendingReview)
        XCTAssertFalse(rev1Initial.isReadPendingReview)
        XCTAssertFalse(rev1Initial.hasUpdatedSinceLastRead)
        XCTAssertFalse(rev1Initial.hasUpdatedSinceLastReview)

        // 2. Opening rev-1 marks it read without marking it reviewed
        let rev1Read = rev1Initial.markingCurrentRevisionRead(at: t1)
        XCTAssertEqual(rev1Read.readState, .read)
        XCTAssertEqual(rev1Read.reviewState, .needsReview)
        XCTAssertFalse(rev1Read.isUnread)
        XCTAssertTrue(rev1Read.isReadPendingReview)
        XCTAssertEqual(rev1Read.lastReadAt, t1)
        XCTAssertNil(rev1Read.lastReviewedAt)

        // 3. Explicit inbox review marks rev-1 reviewed while keeping reading history
        let rev1Reviewed = rev1Read.markingCurrentRevisionReviewed(at: t2)
        XCTAssertEqual(rev1Reviewed.readState, .read)
        XCTAssertEqual(rev1Reviewed.reviewState, .reviewed)
        XCTAssertFalse(rev1Reviewed.needsReview)
        XCTAssertEqual(rev1Reviewed.lastReadAt, t1)
        XCTAssertEqual(rev1Reviewed.lastReviewedAt, t2)

        // 4. Reopening review returns rev-1 to Needs Review WITHOUT erasing reading history
        let rev1Reopened = rev1Reviewed.reopeningCurrentRevisionReview()
        XCTAssertEqual(rev1Reopened.readState, .read)
        XCTAssertEqual(rev1Reopened.reviewState, .needsReview)
        XCTAssertTrue(rev1Reopened.isReadPendingReview)
        XCTAssertFalse(rev1Reopened.isUnread)
        XCTAssertEqual(rev1Reopened.lastReadRevisionID, "rev-1")
        XCTAssertEqual(rev1Reopened.lastReadAt, t1)
        XCTAssertNil(rev1Reopened.lastReviewedRevisionID)

        // 5. Reviewing again, then a later revision rev-2 arrives -> rev-2 is unread AND needs review
        let rev1ReviewedAgain = rev1Reopened.markingCurrentRevisionReviewed(at: t3)
        let rev2Arrived = rev1ReviewedAgain.advancing(toRevision: "rev-2")
        XCTAssertEqual(rev2Arrived.currentRevisionID, "rev-2")
        XCTAssertEqual(rev2Arrived.readState, .unread)
        XCTAssertEqual(rev2Arrived.reviewState, .needsReview)
        XCTAssertTrue(rev2Arrived.isUnreadPendingReview)
        XCTAssertFalse(rev2Arrived.isReadPendingReview)
        XCTAssertTrue(rev2Arrived.hasUpdatedSinceLastRead)
        XCTAssertTrue(rev2Arrived.hasUpdatedSinceLastReview)
        XCTAssertEqual(rev2Arrived.lastReadRevisionID, "rev-1")
        XCTAssertEqual(rev2Arrived.lastReviewedRevisionID, "rev-1")

        // Row item updating to rev-2 produces a distinct revision-scoped identity
        let rowRev1 = ReviewInboxRowItem(
            documentID: docID,
            title: "Migration Plan",
            libraryName: "Project",
            revisionState: rev1ReviewedAgain,
            revisionLabel: "rev-1"
        )
        let rowRev2 = rowRev1.updatingRevisionState(rev2Arrived, revisionLabel: "rev-2")
        XCTAssertNotEqual(rowRev1.id, rowRev2.id)
        XCTAssertTrue(rowRev2.isUnread)
        XCTAssertTrue(rowRev2.needsReview)

        // 6. Explicitly reviewing an unopened revision preserves unread state; reopening keeps it unread
        let unopenedReviewed = rev1Initial.markingCurrentRevisionReviewed(at: t2)
        XCTAssertEqual(unopenedReviewed.readState, .unread)
        XCTAssertEqual(unopenedReviewed.reviewState, .reviewed)
        let unopenedReopened = unopenedReviewed.reopeningCurrentRevisionReview()
        XCTAssertEqual(unopenedReopened.readState, .unread)
        XCTAssertEqual(unopenedReopened.reviewState, .needsReview)
    }

    func testReviewInboxIndependentFilteringCountsScopedBulkActionsAndEmptyStates() {
        XCTAssertEqual(ReviewInboxPresentationFilter.defaultFilter, .needsReview)

        let libA = UUID()
        let libB = UUID()

        let unreadPending = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libA, relativePath: "plans/migration.md"),
            title: "Migration Plan",
            libraryName: "Project",
            revisionID: "rev-1",
            readState: .unread,
            reviewState: .needsReview,
            changeKind: .added,
            revisionLabel: "rev-1",
            changeSummary: "Added by agent"
        )
        let readPending = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libA, relativePath: "reports/bench.html"),
            title: "Benchmark Report",
            libraryName: "Project",
            revisionID: "rev-2",
            readState: .read,
            reviewState: .needsReview,
            changeKind: .modified,
            revisionLabel: "rev-2",
            changeSummary: "Opened and still awaiting explicit review"
        )
        let readReviewed = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libB, relativePath: "plans/migration.md"),
            title: "Migration Plan",
            libraryName: "Personal",
            revisionID: "rev-4",
            readState: .read,
            reviewState: .reviewed,
            changeKind: .modified,
            revisionLabel: "rev-4"
        )
        let unreadReviewed = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libB, relativePath: "notes/changelog.md"),
            title: "Changelog",
            libraryName: "Personal",
            revisionID: "rev-3",
            readState: .unread,
            reviewState: .reviewed,
            changeKind: .modified,
            revisionLabel: "rev-3"
        )
        let deletedUnreadPending = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libB, relativePath: "old/draft.md"),
            title: "Old Draft",
            libraryName: "Personal",
            revisionID: "rev-del",
            readState: .unread,
            reviewState: .needsReview,
            changeKind: .deleted
        )

        let entries = [unreadPending, readPending, readReviewed, unreadReviewed, deletedUnreadPending]

        // Counts distinguish unopened from read-but-pending accurately
        let allCounts = ReviewInboxPresentation.counts(for: entries)
        XCTAssertEqual(
            allCounts,
            ReviewInboxPresentationCounts(
                needsReview: 3,       // unreadPending + readPending + deletedUnreadPending
                unread: 3,            // unreadPending + unreadReviewed + deletedUnreadPending (NOT readPending!)
                unreadNeedsReview: 2, // unreadPending + deletedUnreadPending
                readNeedsReview: 1,   // readPending
                reviewed: 2           // readReviewed + unreadReviewed
            )
        )
        XCTAssertEqual(allCounts.total, 5)

        // Default filter (.needsReview) includes BOTH unread pending and read-but-pending
        let needsReviewVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .needsReview)
        XCTAssertEqual(needsReviewVisible.map(\.id), [unreadPending.id, readPending.id, deletedUnreadPending.id])

        // .unread excludes opened/read-but-pending entries!
        let unreadVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .unread)
        XCTAssertEqual(unreadVisible.map(\.id), [unreadPending.id, unreadReviewed.id, deletedUnreadPending.id])
        XCTAssertFalse(unreadVisible.contains(where: { $0.id == readPending.id }))

        // .readPending shows ONLY opened/read entries still needing review
        let readPendingVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .readPending)
        XCTAssertEqual(readPendingVisible.map(\.id), [readPending.id])

        // .reviewed shows all explicitly reviewed entries
        let reviewedVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .reviewed)
        XCTAssertEqual(reviewedVisible.map(\.id), [readReviewed.id, unreadReviewed.id])

        // Per-library scoping
        XCTAssertEqual(
            ReviewInboxPresentation.counts(for: entries, scopeLibraryID: libA),
            ReviewInboxPresentationCounts(needsReview: 2, unread: 1, unreadNeedsReview: 1, readNeedsReview: 1, reviewed: 0)
        )
        XCTAssertEqual(
            ReviewInboxPresentation.counts(for: entries, scopeLibraryID: libB),
            ReviewInboxPresentationCounts(needsReview: 1, unread: 2, unreadNeedsReview: 1, readNeedsReview: 0, reviewed: 2)
        )

        // Scoped bulk review actions only target currently visible pending entries
        let bulkAllNeedsReview = ReviewInboxPresentation.bulkReviewAction(
            entries: entries,
            filter: .needsReview
        )
        XCTAssertEqual(bulkAllNeedsReview?.targets.map(\.id), [unreadPending.id, readPending.id, deletedUnreadPending.id])
        XCTAssertEqual(bulkAllNeedsReview?.buttonTitle, "Mark All Reviewed")
        XCTAssertTrue(bulkAllNeedsReview?.helpText.contains("approve") == true)

        let bulkLibANeedsReview = ReviewInboxPresentation.bulkReviewAction(
            entries: entries,
            filter: .needsReview,
            scopeLibraryID: libA,
            scopeLibraryName: "Project"
        )
        XCTAssertEqual(bulkLibANeedsReview?.targets.map(\.id), [unreadPending.id, readPending.id])
        XCTAssertEqual(bulkLibANeedsReview?.buttonTitle, "Mark Library Reviewed")

        // Under .unread filter, bulk review targets ONLY unread pending (excludes readPending AND unreadReviewed)
        let bulkUnread = ReviewInboxPresentation.bulkReviewAction(
            entries: entries,
            filter: .unread
        )
        XCTAssertEqual(bulkUnread?.targets.map(\.id), [unreadPending.id, deletedUnreadPending.id])
        XCTAssertEqual(bulkUnread?.buttonTitle, "Mark Unread Reviewed")

        // Under .readPending filter, bulk review targets ONLY read pending
        let bulkReadPending = ReviewInboxPresentation.bulkReviewAction(
            entries: entries,
            filter: .readPending
        )
        XCTAssertEqual(bulkReadPending?.targets.map(\.id), [readPending.id])
        XCTAssertEqual(bulkReadPending?.buttonTitle, "Mark Read Reviewed")

        // Under .reviewed filter, no mark-reviewed bulk action is offered
        XCTAssertNil(ReviewInboxPresentation.bulkReviewAction(entries: entries, filter: .reviewed))

        // Openability, format, and duplicate filename disambiguation
        XCTAssertTrue(unreadPending.canOpenDocument)
        XCTAssertTrue(readPending.canOpenDocument)
        XCTAssertEqual(readPending.format, .html)
        XCTAssertFalse(deletedUnreadPending.canOpenDocument)
        XCTAssertEqual(ReviewInboxPresentation.duplicateFileNames(in: entries), ["migration.md"])

        // Empty state classification across all filters
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: false,
                baselineEstablished: false,
                allEntries: [],
                visibleEntries: [],
                filter: .needsReview
            ),
            .noLibraries
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: false,
                allEntries: [],
                visibleEntries: [],
                filter: .needsReview
            ),
            .awaitingBaseline
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [],
                visibleEntries: [],
                filter: .needsReview
            ),
            .emptyInbox
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [readReviewed],
                visibleEntries: [],
                filter: .needsReview
            ),
            .allCaughtUp(reviewedCount: 1)
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [readPending, readReviewed],
                visibleEntries: [],
                filter: .unread
            ),
            .noUnreadItems(readPendingCount: 1, reviewedCount: 1)
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [unreadPending, readReviewed],
                visibleEntries: [],
                filter: .readPending
            ),
            .noReadPendingItems(unreadPendingCount: 1, reviewedCount: 1)
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [unreadPending, readPending],
                visibleEntries: [],
                filter: .reviewed
            ),
            .noReviewedItems(needsReviewCount: 2)
        )
        XCTAssertNil(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: entries,
                visibleEntries: needsReviewVisible,
                filter: .needsReview
            )
        )
    }
}
