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

    func testReviewInboxUnreadVsReviewedSeparationAndEmptyStates() {
        let libA = UUID()
        let libB = UUID()

        let unreadNew = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libA, relativePath: "plans/migration.md"),
            title: "Migration Plan",
            libraryName: "Project",
            status: .unread,
            hasOpenedCurrentRevision: false,
            changeKind: .added,
            revisionLabel: "rev-1",
            changeSummary: "Added by agent"
        )
        let openedButUnreviewed = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libA, relativePath: "reports/bench.html"),
            title: "Benchmark Report",
            libraryName: "Project",
            status: .unread,
            hasOpenedCurrentRevision: true,
            changeKind: .modified,
            revisionLabel: "rev-2",
            changeSummary: "Updated while app was closed"
        )
        let reviewedNote = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libB, relativePath: "plans/migration.md"),
            title: "Migration Plan",
            libraryName: "Personal",
            status: .reviewed,
            hasOpenedCurrentRevision: true,
            changeKind: .modified,
            revisionLabel: "rev-4"
        )
        let deletedNote = ReviewInboxRowItem(
            documentID: DocumentID(libraryID: libB, relativePath: "old/draft.md"),
            title: "Old Draft",
            libraryName: "Personal",
            status: .unread,
            changeKind: .deleted
        )

        let entries = [unreadNew, openedButUnreviewed, reviewedNote, deletedNote]

        // Opening a document does NOT move it out of unread
        let allCounts = ReviewInboxPresentation.counts(for: entries)
        XCTAssertEqual(allCounts, ReviewInboxCounts(unread: 3, reviewed: 1))
        XCTAssertEqual(allCounts.total, 4)

        let unreadVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .unread)
        XCTAssertEqual(unreadVisible.map(\.id), [unreadNew.id, openedButUnreviewed.id, deletedNote.id])
        XCTAssertTrue(unreadVisible.contains(where: { $0.id == openedButUnreviewed.id && $0.hasOpenedCurrentRevision }))

        let reviewedVisible = ReviewInboxPresentation.filteredEntries(entries, filter: .reviewed)
        XCTAssertEqual(reviewedVisible.map(\.id), [reviewedNote.id])

        // Per-library scoping
        XCTAssertEqual(ReviewInboxPresentation.counts(for: entries, scopeLibraryID: libA), ReviewInboxCounts(unread: 2, reviewed: 0))
        XCTAssertEqual(ReviewInboxPresentation.counts(for: entries, scopeLibraryID: libB), ReviewInboxCounts(unread: 1, reviewed: 1))

        // Openability and format
        XCTAssertTrue(unreadNew.canOpenDocument)
        XCTAssertTrue(openedButUnreviewed.canOpenDocument)
        XCTAssertEqual(openedButUnreviewed.format, .html)
        XCTAssertFalse(deletedNote.canOpenDocument)

        // Duplicate filename disambiguation across libraries
        XCTAssertEqual(ReviewInboxPresentation.duplicateFileNames(in: entries), ["migration.md"])

        // Empty state classification
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: false,
                baselineEstablished: false,
                allEntries: [],
                visibleEntries: [],
                filter: .unread
            ),
            .noLibraries
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: false,
                allEntries: [],
                visibleEntries: [],
                filter: .unread
            ),
            .awaitingBaseline
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [],
                visibleEntries: [],
                filter: .unread
            ),
            .emptyInbox
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [reviewedNote],
                visibleEntries: [],
                filter: .unread
            ),
            .allCaughtUp(reviewedCount: 1)
        )
        XCTAssertEqual(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: [unreadNew, openedButUnreviewed],
                visibleEntries: [],
                filter: .reviewed
            ),
            .noReviewedItems(unreadCount: 2)
        )
        XCTAssertNil(
            ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true,
                baselineEstablished: true,
                allEntries: entries,
                visibleEntries: unreadVisible,
                filter: .unread
            )
        )
    }
}
