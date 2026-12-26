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

    func testSearchSnippetExpandsMidCharacterFTSMatchesWithoutHighlightingTheTail() {
        let id = DocumentID(libraryID: UUID(), relativePath: "Notes.md")
        let item = SearchResultRowItem(
            documentID: id, title: "Notes", libraryName: "Library",
            snippet: "हिन्दी नोट हिन्दी अंत",
            highlights: [.init(location: 4, length: 1), .init(location: 15, length: 1)]
        )
        XCTAssertEqual(item.snippetSegments(), [
            .init(text: "हि", isHighlighted: false),
            .init(text: "न्दी", isHighlighted: true),
            .init(text: " नोट हि", isHighlighted: false),
            .init(text: "न्दी", isHighlighted: true),
            .init(text: " अंत", isHighlighted: false)
        ])

        let keycap = SearchResultRowItem(
            documentID: id, title: "Notes", libraryName: "Library",
            snippet: "1️⃣ step", highlights: [.init(location: 0, length: 1)]
        )
        XCTAssertEqual(keycap.snippetSegments(), [
            .init(text: "1️⃣", isHighlighted: true),
            .init(text: " step", isHighlighted: false)
        ])
    }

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

        // Counts scope unread strictly to pending review items (matching store Inbox unread counts)
        let allCounts = ReviewInboxPresentation.counts(for: entries)
        XCTAssertEqual(
            allCounts,
            ReviewInboxPresentationCounts(
                needsReview: 3,       // unreadPending + readPending + deletedUnreadPending
                unread: 2,            // unreadPending + deletedUnreadPending (excludes readPending AND unreadReviewed)
                unreadNeedsReview: 2, // unreadPending + deletedUnreadPending
                readNeedsReview: 1,   // readPending
                reviewed: 2           // readReviewed + unreadReviewed
            )
        )
        XCTAssertEqual(allCounts.total, 5)

        // Default filter (.needsReview) includes BOTH unread pending and read-but-pending
        let needsReviewVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .needsReview)
        XCTAssertEqual(needsReviewVisible.map(\.id), [unreadPending.id, readPending.id, deletedUnreadPending.id])

        // .unread excludes opened/read-but-pending AND reviewed entries (even unopened reviewed)
        let unreadVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .unread)
        XCTAssertEqual(unreadVisible.map(\.id), [unreadPending.id, deletedUnreadPending.id])
        XCTAssertFalse(unreadVisible.contains(where: { $0.id == readPending.id }))
        XCTAssertFalse(unreadVisible.contains(where: { $0.id == unreadReviewed.id }))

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
            ReviewInboxPresentationCounts(needsReview: 1, unread: 1, unreadNeedsReview: 1, readNeedsReview: 0, reviewed: 2)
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
                allEntries: [readPending, readReviewed, unreadReviewed],
                visibleEntries: [],
                filter: .unread
            ),
            .noUnreadItems(readPendingCount: 1, reviewedCount: 2)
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

    func testReviewedSubmissionAfterPersonalEditDoesNotInflateUnreadOrClaimNeverOpened() {
        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "plans/rollout.md")
        let t1 = Date(timeIntervalSince1970: 1_765_000_100)
        let t2 = Date(timeIntervalSince1970: 1_765_000_200)

        // Opened & reviewed at rev-1, then personally edited on disk to rev-2:
        // currentRevisionID != lastReadRevisionID (hasUpdatedSinceLastRead == true),
        // status stays reviewed (lastReviewedRevisionID == currentRevisionID), modified flag true.
        let reviewedThenEdited = ReviewInboxRowItem(
            documentID: docID,
            title: "Rollout Plan",
            libraryName: "Platform",
            revisionState: ReviewInboxRevisionState(
                currentRevisionID: "rev-2",
                lastReadRevisionID: "rev-1",
                lastReviewedRevisionID: "rev-2",
                lastReadAt: t1,
                lastReviewedAt: t2
            ),
            isModifiedSinceSubmission: true,
            submittedAt: t1,
            submittedRevision: "rev-1"
        )

        let counts = ReviewInboxPresentation.counts(for: [reviewedThenEdited])
        XCTAssertEqual(
            counts,
            ReviewInboxPresentationCounts(
                needsReview: 0,
                unread: 0,
                unreadNeedsReview: 0,
                readNeedsReview: 0,
                reviewed: 1
            )
        )
        XCTAssertTrue(ReviewInboxPresentation.filteredEntries([reviewedThenEdited], filter: .needsReview).isEmpty)
        XCTAssertTrue(ReviewInboxPresentation.filteredEntries([reviewedThenEdited], filter: .unread).isEmpty)
        XCTAssertEqual(
            ReviewInboxPresentation.filteredEntries([reviewedThenEdited], filter: .reviewed).map(\.id),
            [reviewedThenEdited.id]
        )
        XCTAssertNil(ReviewInboxPresentation.bulkReviewAction(entries: [reviewedThenEdited], filter: .unread))
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [reviewedThenEdited],
                visibleEntries: [],
                filter: .unread
            ),
            .noUnreadItems(readPendingCount: 0, reviewedCount: 1)
        )

        // Tooltip and VoiceOver must NEVER claim this previously opened document was never opened
        XCTAssertFalse(reviewedThenEdited.statusIndicatorHelpText.localizedCaseInsensitiveContains("without opening"))
        XCTAssertFalse(reviewedThenEdited.statusIndicatorHelpText.localizedCaseInsensitiveContains("never opened"))
        XCTAssertTrue(reviewedThenEdited.statusIndicatorHelpText.contains("newer edits"))

        XCTAssertFalse(reviewedThenEdited.accessibleStatusDescription.localizedCaseInsensitiveContains("without opening"))
        XCTAssertFalse(reviewedThenEdited.accessibleStatusDescription.localizedCaseInsensitiveContains("never opened"))
        XCTAssertTrue(reviewedThenEdited.accessibleStatusDescription.contains("previously read"))
        XCTAssertTrue(reviewedThenEdited.accessibleStatusDescription.contains("Reviewed in Inbox"))

        // Modified-since-submission reviewed row without prior read history also avoids claiming "without opening"
        let reviewedUnopenedThenEdited = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libID, relativePath: "plans/draft.md"),
            title: "Draft Plan",
            libraryName: "Platform",
            revisionID: "rev-2",
            readState: .unread,
            reviewState: .reviewed,
            isModifiedSinceSubmission: true
        )
        XCTAssertFalse(reviewedUnopenedThenEdited.statusIndicatorHelpText.localizedCaseInsensitiveContains("without opening"))
        XCTAssertFalse(reviewedUnopenedThenEdited.accessibleStatusDescription.localizedCaseInsensitiveContains("without opening"))

        // Contrast: genuinely unopened reviewed submission (not modified since submission) still reports "without opening"
        let genuinelyUnopenedReviewed = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libID, relativePath: "notes/summary.md"),
            title: "Summary",
            libraryName: "Platform",
            revisionID: "rev-1",
            readState: .unread,
            reviewState: .reviewed,
            isModifiedSinceSubmission: false
        )
        XCTAssertEqual(genuinelyUnopenedReviewed.statusIndicatorHelpText, "Marked reviewed in Inbox without opening")
        XCTAssertEqual(genuinelyUnopenedReviewed.accessibleStatusDescription, "Reviewed in Inbox without opening")
    }

    func testInboxRowMetadataUsesCoreNormalizationPreservesFullPermittedLengthsAndSingleLinePreviews() {
        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "plans/migration.md")

        // 1. Core sanitization strips controls/bidi/spoofing, preserves plain-text Markdown verbatim,
        //    and single-line previews collapse internal whitespace without discarding characters.
        let dirtyRow = ReviewInboxRowItem(
            documentID: docID,
            title: "Document Title",
            libraryName: "Architecture",
            revisionID: "rev-1",
            readState: .unread,
            reviewState: .needsReview,
            documentTitle: "  \u{202E}Doc\tTitle\u{0007}  ",
            submittedTitle: "  \u{202E}Rollback\tplan\n\nfor **staging**\u{0007}  ",
            submissionMessage: "  First line\r\n\r\nSecond\tline with `code`\u{2066}\u{3164}  ",
            agentName: "  Codex\nCLI\u{200F}\u{00AD}  "
        )
        XCTAssertEqual(dirtyRow.documentTitle, "Doc Title")
        XCTAssertEqual(dirtyRow.submittedTitle, "Rollback plan  for **staging**")
        XCTAssertEqual(dirtyRow.title, "Rollback plan  for **staging**")
        XCTAssertEqual(dirtyRow.titlePreview, "Rollback plan for **staging**")
        XCTAssertEqual(dirtyRow.submissionMessage, "First line\n\nSecond line with `code`")
        XCTAssertEqual(dirtyRow.submissionMessagePreview, "First line Second line with `code`")
        XCTAssertEqual(dirtyRow.agentName, "Codex CLI")
        XCTAssertEqual(dirtyRow.agentNamePreview, "Codex CLI")

        // 2. Empty / control-only metadata collapses to nil and display title falls back cleanly.
        let emptyMetadataRow = ReviewInboxRowItem(
            documentID: docID,
            title: "   \n\t\u{202E}   ",
            libraryName: "Architecture",
            revisionID: "rev-1",
            readState: .unread,
            reviewState: .needsReview,
            documentTitle: "   \u{0000}\u{202E}   ",
            submittedTitle: "  \n\t\u{202E}  ",
            submissionMessage: "   \r\n\u{200B}   ",
            agentName: "  \u{0007}  "
        )
        XCTAssertEqual(emptyMetadataRow.documentTitle, "migration.md")
        XCTAssertEqual(emptyMetadataRow.title, "migration.md")
        XCTAssertNil(emptyMetadataRow.submittedTitle)
        XCTAssertNil(emptyMetadataRow.submissionMessage)
        XCTAssertNil(emptyMetadataRow.submissionMessagePreview)
        XCTAssertNil(emptyMetadataRow.agentName)
        XCTAssertNil(emptyMetadataRow.agentNamePreview)

        // 3. Full permitted core UTF-8 byte lengths (160/80/1000/64/256) are preserved without
        //    being truncated by old 140/60/280/40 character caps.
        let title160 = String(repeating: "t", count: 160)
        let docTitle160 = String(repeating: "d", count: 160)
        let agent80 = String(repeating: "a", count: 80)
        let message1000 = String(repeating: "m", count: 499) + "\n\n" + String(repeating: "n", count: 499)
        let provider64 = String(repeating: "p", count: 64)
        let sessionID256 = String(repeating: "s", count: 256)

        XCTAssertEqual(title160.utf8.count, 160)
        XCTAssertEqual(docTitle160.utf8.count, 160)
        XCTAssertEqual(agent80.utf8.count, 80)
        XCTAssertEqual(message1000.utf8.count, 1000)
        XCTAssertEqual(provider64.utf8.count, 64)
        XCTAssertEqual(sessionID256.utf8.count, 256)

        let fullLengthRow = ReviewInboxRowItem(
            documentID: docID,
            title: docTitle160,
            libraryName: "Architecture",
            revisionID: "rev-max",
            readState: .unread,
            reviewState: .needsReview,
            documentTitle: docTitle160,
            submittedTitle: title160,
            submissionMessage: message1000,
            agentName: agent80,
            session: ReviewSessionReference(provider: provider64, id: sessionID256)
        )

        XCTAssertEqual(fullLengthRow.submittedTitle, title160)
        XCTAssertEqual(fullLengthRow.title, title160)
        XCTAssertEqual(fullLengthRow.titlePreview, title160)
        XCTAssertEqual(fullLengthRow.documentTitle, docTitle160)
        XCTAssertEqual(fullLengthRow.agentName, agent80)
        XCTAssertEqual(fullLengthRow.agentNamePreview, agent80)
        XCTAssertEqual(fullLengthRow.submissionMessage, message1000)
        XCTAssertEqual(
            fullLengthRow.submissionMessagePreview,
            String(repeating: "m", count: 499) + " " + String(repeating: "n", count: 499)
        )
        XCTAssertEqual(fullLengthRow.conversationAction?.kind, .copySessionID(sessionID: sessionID256))
        XCTAssertEqual(fullLengthRow.conversationAction?.providerLabel, provider64)
        XCTAssertEqual(fullLengthRow.conversationAction?.safeSessionID, sessionID256)
        XCTAssertEqual(fullLengthRow.conversationAction?.directCopyValue, sessionID256)
        XCTAssertTrue(fullLengthRow.conversationAction?.primaryHelpText.contains(provider64) == true)
        XCTAssertTrue(fullLengthRow.conversationAction?.primaryAccessibilityLabel.contains(provider64) == true)

        // 4. Multi-byte UTF-8 over-limit text respects exact core byte caps on Character boundaries.
        let overTitle = String(repeating: "あ", count: 60) // 180 bytes -> 53 * 3 = 159 bytes
        let overAgent = String(repeating: "é", count: 60) // 120 bytes -> 40 * 2 = 80 bytes
        let overMessage = String(repeating: "🚀", count: 300) // 1200 bytes -> 250 * 4 = 1000 bytes
        let boundedRow = ReviewInboxRowItem(
            documentID: docID,
            title: "Fallback",
            libraryName: "Architecture",
            revisionID: "rev-bounded",
            readState: .unread,
            reviewState: .needsReview,
            submittedTitle: overTitle,
            submissionMessage: overMessage,
            agentName: overAgent,
            session: ReviewSessionReference(
                provider: String(repeating: "p", count: 65),
                id: String(repeating: "s", count: 257)
            )
        )
        XCTAssertEqual(boundedRow.submittedTitle?.utf8.count, 159)
        XCTAssertEqual(boundedRow.agentName?.utf8.count, 80)
        XCTAssertEqual(boundedRow.submissionMessage?.utf8.count, 1000)
        XCTAssertNil(boundedRow.conversationAction, "Over-limit machine identifiers must be rejected, never truncated.")
    }

    func testInboxConversationActionResolutionForCodexClaudeOtherAndUnsafeSessions() {
        let codexUUID = "22222222-2222-4222-8222-222222222222"
        let claudeUUID = "550e8400-e29b-41d4-a716-446655440000"

        // 1. Validated Codex URL resolves to Open in Codex with Copy Codex Link fallback and safe ID
        let codexSession = ReviewSessionReference(
            provider: "codex",
            id: codexUUID,
            url: "codex://threads/\(codexUUID)"
        )
        let codexAction = ReviewInboxConversationAction.resolve(from: codexSession)
        XCTAssertEqual(
            codexAction?.kind,
            .openInCodex(url: URL(string: "codex://threads/\(codexUUID)")!)
        )
        XCTAssertEqual(codexAction?.primaryTitle, "Open in Codex")
        XCTAssertEqual(codexAction?.unavailableFallbackTitle, "Copy Codex Link")
        XCTAssertEqual(codexAction?.unavailableFallbackCopyValue, "codex://threads/\(codexUUID)")
        XCTAssertNotNil(codexAction?.unavailableHelpText)
        XCTAssertEqual(codexAction?.unavailableAccessibilityLabel, "Copy Codex link")
        XCTAssertNotNil(codexAction?.unavailableAccessibilityHint)
        XCTAssertEqual(codexAction?.safeSessionID, codexUUID)
        XCTAssertEqual(codexAction?.primaryAccessibilityLabel, "Open in Codex")

        // 2. Codex provider with arbitrary or tampered URLs is rejected completely (never opens arbitrary URLs)
        let maliciousCodexURLs = [
            "https://evil.example/threads/\(codexUUID)",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "codex://threads/\(codexUUID)?inject=1",
            "codex://threads/\(codexUUID)#frag",
            "codex://threads/new",
            "codex://settings",
            "CODEX://threads/\(codexUUID)",
            "codex://threads/\(codexUUID)\u{202E}"
        ]
        for badURL in maliciousCodexURLs {
            let spoofedCodex = ReviewSessionReference(provider: "codex", id: codexUUID, url: badURL)
            XCTAssertNil(
                ReviewInboxConversationAction.resolve(from: spoofedCodex),
                "Malicious or non-canonical URL must be rejected: \(badURL)"
            )
        }

        // 3. Validated Claude Code UUID resolves to copy-only Resume Command (never executes)
        let claudeSession = ReviewSessionReference(
            provider: "claude-code",
            id: claudeUUID
        )
        let claudeAction = ReviewInboxConversationAction.resolve(from: claudeSession)
        XCTAssertEqual(
            claudeAction?.kind,
            .copyClaudeResumeCommand(command: "claude --resume \(claudeUUID)")
        )
        XCTAssertEqual(claudeAction?.primaryTitle, "Copy Resume Command")
        XCTAssertEqual(claudeAction?.directCopyValue, "claude --resume \(claudeUUID)")
        XCTAssertEqual(claudeAction?.safeSessionID, claudeUUID)
        XCTAssertEqual(claudeAction?.primaryAccessibilityLabel, "Copy Claude Code resume command")

        // 4. Claude Code & Codex with non-UUID safe ID stay copy-only (no resume command or deep link)
        let claudeOpaqueID = ReviewSessionReference(
            provider: "claude-code",
            id: "session_non_uuid_42"
        )
        let claudeFallback = ReviewInboxConversationAction.resolve(from: claudeOpaqueID)
        XCTAssertEqual(claudeFallback?.kind, .copySessionID(sessionID: "session_non_uuid_42"))
        XCTAssertEqual(claudeFallback?.primaryTitle, "Copy Session ID")

        let codexOpaqueID = ReviewSessionReference(
            provider: "codex",
            id: "thread_opaque_42"
        )
        let codexOpaqueFallback = ReviewInboxConversationAction.resolve(from: codexOpaqueID)
        XCTAssertEqual(codexOpaqueFallback?.kind, .copySessionID(sessionID: "thread_opaque_42"))
        XCTAssertEqual(codexOpaqueFallback?.primaryTitle, "Copy Session ID")

        // 5. Other / unavailable providers: safe ID resolves to Copy Session ID; arbitrary URL is ignored
        let otherSafeSession = ReviewSessionReference(
            provider: "cursor",
            id: "chat_abc-99",
            url: "https://cursor.example/chats/abc-99"
        )
        let otherAction = ReviewInboxConversationAction.resolve(from: otherSafeSession)
        XCTAssertEqual(otherAction?.kind, .copySessionID(sessionID: "chat_abc-99"))
        XCTAssertEqual(otherAction?.primaryTitle, "Copy Session ID")
        XCTAssertEqual(otherAction?.providerLabel, "cursor")
        XCTAssertEqual(otherAction?.primaryAccessibilityLabel, "Copy cursor session ID")

        // Absent provider with bare UUID never guesses Codex or Claude
        let bareUUIDAction = ReviewInboxConversationAction.resolve(from: ReviewSessionReference(id: claudeUUID))
        XCTAssertEqual(bareUUIDAction?.kind, .copySessionID(sessionID: claudeUUID))
        XCTAssertNil(bareUUIDAction?.providerLabel)
        XCTAssertEqual(bareUUIDAction?.primaryAccessibilityLabel, "Copy session ID")
        XCTAssertEqual(bareUUIDAction?.primaryHelpText, "Copy the self-reported session ID to the clipboard")

        // Provider-only stub without safe ID or canonical Codex link yields nil
        XCTAssertNil(ReviewInboxConversationAction.resolve(from: ReviewSessionReference(provider: "unknown-agent")))

        // 6. Malicious providers, unsafe IDs, arbitrary URL without safe ID, and nil session
        let maliciousProviders = [
            "bad provider!",
            "-codex",
            ".hidden",
            "codex; rm -rf /",
            "cod\u{202E}ex",
            "codex\nexec",
            String(repeating: "p", count: 65)
        ]
        for badProvider in maliciousProviders {
            // Paired with a Codex link, invalid provider rejects the entire session
            let withCodexLink = ReviewSessionReference(
                provider: badProvider,
                url: "codex://threads/\(codexUUID)"
            )
            XCTAssertNil(
                ReviewInboxConversationAction.resolve(from: withCodexLink),
                "Invalid provider paired with Codex link must be rejected: \(badProvider)"
            )

            // Paired with a valid opaque ID, invalid provider is dropped while copy-only ID remains safe
            let withSafeID = ReviewSessionReference(provider: badProvider, id: "ses_safe_1")
            let action = ReviewInboxConversationAction.resolve(from: withSafeID)
            XCTAssertEqual(action?.kind, .copySessionID(sessionID: "ses_safe_1"))
            XCTAssertNil(action?.providerLabel)
            XCTAssertEqual(action?.primaryAccessibilityLabel, "Copy session ID")
        }

        let unsafeIDs = [
            "bad; rm -rf /",
            "\(claudeUUID) && whoami",
            "-rf",
            "--exec=evil",
            "../secret",
            "ses:colon",
            "line1\nline2",
            "id\u{202E}spoof",
            "https://evil.example/session",
            String(repeating: "x", count: 257)
        ]
        for badID in unsafeIDs {
            let unsafeSession = ReviewSessionReference(provider: "claude-code", id: badID)
            XCTAssertNil(
                ReviewInboxConversationAction.resolve(from: unsafeSession),
                "Unsafe session ID must be rejected: \(badID)"
            )
        }

        let urlOnlySession = ReviewSessionReference(provider: "custom", url: "https://example.com/chat/1")
        XCTAssertNil(ReviewInboxConversationAction.resolve(from: urlOnlySession))

        XCTAssertNil(ReviewInboxConversationAction.resolve(from: nil))
    }

    func testInboxRowItemPreservesSubmissionMetadataAndCompactTimestamps() {
        let libID = UUID()
        let docID = DocumentID(libraryID: libID, relativePath: "plans/migration.md")
        let submittedDate = Date(timeIntervalSince1970: 1_765_000_000)
        let earlierDiskDate = submittedDate.addingTimeInterval(-3_600)
        let claudeUUID = "550e8400-e29b-41d4-a716-446655440000"

        let row = ReviewInboxRowItem(
            documentID: docID,
            title: "Migration Plan",
            libraryName: "Architecture",
            revisionID: "rev-1",
            readState: .unread,
            reviewState: .needsReview,
            detectedAt: earlierDiskDate,
            documentTitle: "Migration Plan",
            submittedTitle: "  Rollback verification steps  ",
            submissionMessage: "Added staging rollback checklist\nand latency checks.",
            agentName: "Claude Code",
            session: ReviewSessionReference(provider: "claude-code", id: claudeUUID),
            isAutomaticSubmission: false,
            isModifiedSinceSubmission: true,
            submittedAt: submittedDate,
            submittedRevision: "rev-1"
        )

        // Prefers optional submitted title while preserving real file, library, and document title
        XCTAssertEqual(row.title, "Rollback verification steps")
        XCTAssertEqual(row.documentTitle, "Migration Plan")
        XCTAssertEqual(row.submittedTitle, "Rollback verification steps")
        XCTAssertEqual(row.fileName, "migration.md")
        XCTAssertEqual(row.relativePath, "plans/migration.md")
        XCTAssertEqual(row.libraryName, "Architecture")
        XCTAssertEqual(row.submissionMessage, "Added staging rollback checklist\nand latency checks.")
        XCTAssertEqual(row.submissionMessagePreview, "Added staging rollback checklist and latency checks.")
        XCTAssertEqual(row.agentName, "Claude Code")
        XCTAssertEqual(row.activityTimestamp, submittedDate)
        XCTAssertTrue(row.isModifiedSinceSubmission)
        XCTAssertFalse(row.isAutomaticSubmission)
        XCTAssertEqual(
            row.conversationAction?.kind,
            .copyClaudeResumeCommand(command: "claude --resume \(claudeUUID)")
        )

        // Updating revision state preserves submission metadata & flags
        let readRow = row.updatingRevisionState(row.revisionState.markingCurrentRevisionRead())
        XCTAssertEqual(readRow.title, "Rollback verification steps")
        XCTAssertEqual(readRow.documentTitle, "Migration Plan")
        XCTAssertEqual(readRow.submissionMessage, row.submissionMessage)
        XCTAssertEqual(readRow.agentName, "Claude Code")
        XCTAssertEqual(readRow.conversationAction, row.conversationAction)
        XCTAssertTrue(readRow.isModifiedSinceSubmission)
        XCTAssertEqual(readRow.submittedAt, submittedDate)
        XCTAssertEqual(readRow.submittedRevision, "rev-1")

        // Compact timestamp formatting covers all ranges cleanly
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let enLocale = Locale(identifier: "en_US_POSIX")
        let anchor = Date(timeIntervalSince1970: 1_765_000_000)

        XCTAssertEqual(
            ReviewInboxPresentation.compactTimestamp(anchor.addingTimeInterval(-15), relativeTo: anchor, calendar: utcCalendar, locale: enLocale),
            "Just now"
        )
        XCTAssertEqual(
            ReviewInboxPresentation.compactTimestamp(anchor.addingTimeInterval(-12 * 60), relativeTo: anchor, calendar: utcCalendar, locale: enLocale),
            "12m ago"
        )
        XCTAssertEqual(
            ReviewInboxPresentation.compactTimestamp(anchor.addingTimeInterval(-3 * 3_600), relativeTo: anchor, calendar: utcCalendar, locale: enLocale),
            "3h ago"
        )
        XCTAssertEqual(
            ReviewInboxPresentation.compactTimestamp(anchor.addingTimeInterval(-25 * 3_600), relativeTo: anchor, calendar: utcCalendar, locale: enLocale),
            "Yesterday"
        )
        XCTAssertEqual(
            ReviewInboxPresentation.compactTimestamp(anchor.addingTimeInterval(-4 * 86_400), relativeTo: anchor, calendar: utcCalendar, locale: enLocale),
            "4d ago"
        )
        let olderDate = anchor.addingTimeInterval(-20 * 86_400)
        let formattedOlder = ReviewInboxPresentation.compactTimestamp(olderDate, relativeTo: anchor, calendar: utcCalendar, locale: enLocale)
        XCTAssertFalse(formattedOlder.isEmpty)
        XCTAssertFalse(formattedOlder.contains("ago"))
    }
}
