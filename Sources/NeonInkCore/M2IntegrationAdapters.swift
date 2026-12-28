import Foundation

// MARK: - Watcher Snapshot -> Review Inbox Boundary Adapter

/// Bridges successful `LibrarySnapshot` / `LibraryReconciliation` outputs from `LibraryChangeMonitor`
/// into `ReviewLibrarySnapshot` inputs for `ReviewInboxStore.reconcile(_:)`.
public enum ReviewSnapshotAdapter {
    private static func document(_ doc: DocumentSnapshot) -> ReviewSnapshotDocument {
        let item = doc.item
        return ReviewSnapshotDocument(
            id: item.id, title: item.title, format: item.format, contentRevision: doc.revision,
            fileSize: item.fileSize, modifiedAt: item.modifiedAt, filesystemIdentity: doc.filesystemIdentity
        )
    }

    /// Only for `reconcileChanges`. A partial snapshot carries no lifecycle instructions.
    package static func replacements(in snapshot: LibrarySnapshot, ids: Set<DocumentID>) -> ReviewLibrarySnapshot {
        ReviewLibrarySnapshot(
            libraryID: snapshot.libraryID,
            documents: ids.compactMap { snapshot.documents[$0].map(document) },
            capturedAt: snapshot.capturedAt
        )
    }

    public static func makeReviewLibrarySnapshot(
        from snapshot: LibrarySnapshot,
        reconciliation: LibraryReconciliation? = nil,
        activeExclusions: [String]? = nil
    ) -> ReviewLibrarySnapshot {
        Prepared(snapshot, sortedItems: snapshot.sortedItems, reconciliation: reconciliation)
            .snapshot(cleanReplacement: false, activeExclusions: activeExclusions)
    }

    /// Hold scan-derived rows until root validation determines whether this
    /// scan continues the previous library or establishes a clean baseline.
    package struct Prepared: Sendable {
        private let libraryID: UUID
        private let capturedAt: Date
        private let documents: [ReviewSnapshotDocument]
        private let pending: Set<DocumentID>
        private let unlistedFolders: Set<String>
        private let downloaded: Set<DocumentID>
        private let renames: [DocumentID: DocumentID]

        package init(_ snapshot: LibrarySnapshot, sortedItems: [DocumentItem], reconciliation: LibraryReconciliation?) {
            libraryID = snapshot.libraryID
            capturedAt = snapshot.capturedAt
            documents = sortedItems.compactMap { snapshot.documents[$0.id].map(ReviewSnapshotAdapter.document) }
            pending = Set(snapshot.pendingPaths.keys.map { DocumentID(libraryID: snapshot.libraryID, relativePath: $0) })
            unlistedFolders = snapshot.unlistedFolders
            downloaded = (reconciliation?.availabilityChanged ?? []).filter { snapshot.documents[$0] != nil }
            if let reconciliation, reconciliation.libraryID == snapshot.libraryID {
                renames = reconciliation.renamed
            } else {
                renames = [:]
            }
        }

        package func snapshot(cleanReplacement: Bool, activeExclusions: [String]?,
                              remainingRenames: [DocumentID: DocumentID]? = nil) -> ReviewLibrarySnapshot {
            ReviewLibrarySnapshot(
                libraryID: libraryID,
                documents: documents,
                renames: cleanReplacement ? [:] : remainingRenames ?? renames,
                pendingDocumentIDs: pending,
                unlistedFolders: unlistedFolders,
                downloadedDocumentIDs: cleanReplacement ? [] : downloaded,
                activeExclusions: activeExclusions,
                capturedAt: capturedAt
            )
        }
    }
}

// MARK: - Durable ReviewDocumentState -> Presentation Row Adapter

/// Maps durable `ReviewDocumentState` records from `ReviewInboxStore` into themed
/// `ReviewInboxRowItem` presentation models while keeping per-revision reading and
/// Inbox review strictly independent.
public enum ReviewInboxPresentationAdapter {
    /// Converts `ReviewInboxStore` documents into Inbox presentation rows.
    /// Baseline documents (`status == .baseline`, including filesystem-only edits that
    /// were not submitted) and non-present records are omitted from Inbox.
    /// Rows are ordered newest-first, preferring submission timestamps (`lastReviewRequestedAt`).
    public static func makeRowItems(
        from states: [ReviewDocumentState],
        libraryNamesByID: [UUID: String]
    ) -> [ReviewInboxRowItem] {
        let inboxStates = states.filter { state in
            state.presence == .present && state.status != .baseline
        }

        let sortedStates = inboxStates.sorted { lhs, rhs in
            let lhsDate = lhs.lastReviewRequestedAt ?? lhs.lastChangedAt ?? lhs.firstSeenAt
            let rhsDate = rhs.lastReviewRequestedAt ?? rhs.lastChangedAt ?? rhs.firstSeenAt
            if lhsDate != rhsDate {
                return lhsDate > rhsDate
            }
            if lhs.id.libraryID.uuidString != rhs.id.libraryID.uuidString {
                return lhs.id.libraryID.uuidString < rhs.id.libraryID.uuidString
            }
            return lhs.id.relativePath.localizedStandardCompare(rhs.id.relativePath) == .orderedAscending
        }

        var fileNameCounts: [String: Int] = [:]
        for state in sortedStates {
            fileNameCounts[state.id.fileName.lowercased(), default: 0] += 1
        }

        return sortedStates.map { state in
            let libraryName = libraryNamesByID[state.id.libraryID] ?? "Library"
            let isDuplicate = (fileNameCounts[state.id.fileName.lowercased()] ?? 0) > 1
            return makeRowItem(
                fromSource: state,
                libraryName: libraryName,
                isDuplicateFileName: isDuplicate
            )
        }
    }

    /// Maps a single `ReviewDocumentState` into a `ReviewInboxRowItem`.
    public static func makeRowItem(
        fromSource state: ReviewDocumentState,
        libraryName: String,
        isDuplicateFileName: Bool = false
    ) -> ReviewInboxRowItem {
        let changeKind = makeChangeKind(from: state)
        let metadata = state.submissionMetadata
        let submittedTitle = metadata?.title
        let documentTitle = ReviewSubmissionMetadata.sanitizeText(
            state.title,
            maxUTF8Bytes: ReviewSubmissionMetadata.maxTitleUTF8Bytes,
            allowNewlines: false
        ) ?? state.id.fileName
        let displayTitle = submittedTitle ?? documentTitle
        let submissionTimestamp = state.lastReviewRequestedAt
        let effectiveTimestamp = submissionTimestamp ?? state.lastChangedAt ?? state.firstSeenAt

        return ReviewInboxRowItem(
            documentID: state.id,
            title: displayTitle,
            fileName: state.id.fileName,
            relativePath: state.id.relativePath,
            libraryName: libraryName,
            format: state.format,
            target: state.inboxTarget,
            readState: state.isCurrentRevisionRead ? .read : .unread,
            reviewState: state.status == .reviewed ? .reviewed : .needsReview,
            hasChangesSinceLastRead: state.hasChangesSinceLastRead,
            changeKind: changeKind,
            revisionLabel: shortRevisionLabel(state.currentRevision),
            changeSummary: makeChangeSummary(from: state),
            detectedAt: effectiveTimestamp,
            isDuplicateFileName: isDuplicateFileName,
            isReviewRequested: state.isCurrentRevisionReviewRequested,
            documentTitle: documentTitle,
            submittedTitle: submittedTitle,
            submissionMessage: metadata?.message,
            agentName: metadata?.agent,
            session: metadata?.session,
            isAutomaticSubmission: state.isAutomaticSubmission,
            isModifiedSinceSubmission: state.isModifiedSinceSubmission,
            submittedAt: submissionTimestamp,
            submittedRevision: state.lastReviewRequestedRevision
        )
    }

    public static func shortRevisionLabel(_ revision: String) -> String {
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 7 else { return trimmed }
        return String(trimmed.prefix(7))
    }

    private static func makeChangeKind(from state: ReviewDocumentState) -> ReviewInboxChangeKind {
        if state.presence == .deleted {
            return .deleted
        }
        if let renamedFrom = state.renamedFrom, state.inboxReason == nil {
            return .renamed(previousRelativePath: renamedFrom.relativePath)
        }
        switch state.inboxReason {
        case .newDocument, .recreated:
            return .added
        case .changed:
            return .modified
        case .reviewRequested:
            return .reviewRequested
        case nil:
            return state.isCurrentRevisionReviewRequested ? .reviewRequested : .modified
        }
    }

    private static func makeChangeSummary(from state: ReviewDocumentState) -> String? {
        let baseSummary: String?
        if let renamedFrom = state.renamedFrom, renamedFrom.relativePath != state.id.relativePath {
            if state.inboxReason == .changed {
                baseSummary = "Renamed from \(renamedFrom.relativePath) and updated"
            } else {
                baseSummary = "Renamed from \(renamedFrom.relativePath)"
            }
        } else {
            switch state.inboxReason {
            case .newDocument:
                baseSummary = state.isAutomaticSubmission ? "Written by an agent through Neon Ink" : "New document submitted"
            case .recreated:
                baseSummary = "Recreated after previous removal"
            case .reviewRequested:
                return "Review requested"
            case .changed:
                if state.hasChangesSinceLastRead {
                    baseSummary = state.canDiffSinceLastRead
                        ? "Changed since last read · diff available"
                        : "Changed since last read"
                } else if state.lastReviewedRevision != nil && state.status != .reviewed {
                    baseSummary = "Updated since last Inbox review"
                } else if state.isAutomaticSubmission {
                    baseSummary = "Updated by an agent through Neon Ink"
                } else {
                    baseSummary = "Updated on disk"
                }
            case nil:
                baseSummary = state.isCurrentRevisionReviewRequested ? "Review requested" : nil
            }
        }

        guard let baseSummary else { return nil }
        if state.isCurrentRevisionReviewRequested && baseSummary != "Review requested" {
            return "\(baseSummary) · review requested"
        }
        return baseSummary
    }
}

// MARK: - Rename Path Carryover

/// Transfer folds and navigation across unambiguous document renames, including swaps.
/// Reading anchors move separately, with the durable rename receipt.
public enum LibraryRenameAnchorCarryover {
    public struct LibraryCarryoverResult: Equatable, Sendable {
        public let documentFolds: DocumentFolds?
        public let lastDocumentPath: String?
        public let changed: Bool

        public init(
            documentFolds: DocumentFolds? = nil,
            lastDocumentPath: String?,
            changed: Bool
        ) {
            self.documentFolds = documentFolds
            self.lastDocumentPath = lastDocumentPath
            self.changed = changed
        }
    }

    public static func carryOver(
        documentFolds: DocumentFolds? = nil,
        lastDocumentPath: String?,
        renamed: [DocumentID: DocumentID],
        libraryID: UUID
    ) -> LibraryCarryoverResult {
        let libraryRenames = renamed.filter {
            $0.key.libraryID == libraryID && $0.value.libraryID == libraryID && $0.key != $0.value
        }
        guard !libraryRenames.isEmpty else {
            return LibraryCarryoverResult(
                documentFolds: documentFolds,
                lastDocumentPath: lastDocumentPath,
                changed: false
            )
        }

        let nextLastDocumentPath: String?
        if let lastDocumentPath,
           let renamedTarget = libraryRenames[DocumentID(libraryID: libraryID, relativePath: lastDocumentPath)] {
            nextLastDocumentPath = renamedTarget.relativePath
        } else {
            nextLastDocumentPath = lastDocumentPath
        }

        var nextFolds = documentFolds
        nextFolds?.rename(Dictionary(uniqueKeysWithValues: libraryRenames.map { ($0.key.relativePath, $0.value.relativePath) }))
        let changed = nextFolds != documentFolds || (nextLastDocumentPath != lastDocumentPath)
        return LibraryCarryoverResult(
            documentFolds: nextFolds,
            lastDocumentPath: nextLastDocumentPath,
            changed: changed
        )
    }

    public static func remapDocumentID(
        _ documentID: DocumentID?,
        renamed: [DocumentID: DocumentID]
    ) -> DocumentID? {
        guard let documentID else { return nil }
        return renamed[documentID] ?? documentID
    }
}

// MARK: - Reader Comparison Context & Folder Suggestions

/// Captures a pre-advance comparison between the last-read revision and the currently displayed
/// revision so `DocumentChangesView` remains viewable even after the new revision is marked read.
public struct DocumentChangeComparisonContext: Equatable, Sendable {
    public let documentID: DocumentID
    public let title: String
    public let relativePath: String
    public let format: DocumentFormat
    public let priorRevision: String
    public let currentRevision: String
    public let priorText: String?
    public let currentText: String
    public let currentIsExcerpt: Bool
    public let priorCapturedAt: Date?
    public let unavailableReason: RetainedSourceUnavailableReason?
    public let detectedWhileOpen: Bool

    public var canDisplayDiff: Bool {
        !currentIsExcerpt && priorText != nil
    }

    public var priorRevisionShortLabel: String {
        ReviewInboxPresentationAdapter.shortRevisionLabel(priorRevision)
    }

    public var currentRevisionShortLabel: String {
        ReviewInboxPresentationAdapter.shortRevisionLabel(currentRevision)
    }

    public var unavailableDescription: String? {
        if currentIsExcerpt { return "Only part of the current file is available, so we can’t compare revisions." }
        guard priorText == nil else { return nil }
        switch unavailableReason {
        case .exceedsPerDocumentLimit:
            return "The earlier version was too large to keep for comparison."
        case .exceedsTotalBudget:
            return "Neon Ink didn’t have enough space to keep the earlier version for comparison."
        case .evictedForBudget:
            return "Neon Ink removed the earlier version to make room for newer versions."
        case .expired:
            return "Previous revision snapshot expired."
        case .clearedByUser:
            return "Previous revision snapshot was cleared."
        case .documentUnavailable:
            return "Previous revision is unavailable while the library is offline."
        case .missingFromStorage, .notCaptured, nil:
            return "Neon Ink doesn’t have the earlier version to compare."
        }
    }

    public init(
        documentID: DocumentID,
        title: String,
        relativePath: String,
        format: DocumentFormat,
        priorRevision: String,
        currentRevision: String,
        priorText: String?,
        currentText: String,
        currentIsExcerpt: Bool = false,
        priorCapturedAt: Date?,
        unavailableReason: RetainedSourceUnavailableReason?,
        detectedWhileOpen: Bool
    ) {
        self.documentID = documentID
        self.title = title
        self.relativePath = relativePath
        self.format = format
        self.priorRevision = priorRevision
        self.currentRevision = currentRevision
        self.priorText = priorText
        self.currentText = currentText
        self.currentIsExcerpt = currentIsExcerpt
        self.priorCapturedAt = priorCapturedAt
        self.unavailableReason = unavailableReason
        self.detectedWhileOpen = detectedWhileOpen
    }
}

public enum LibraryFolderSuggestionAdapter {
    /// Flattens discovered `FolderNode` trees into deterministic relative folder paths
    /// suitable for `LibraryExclusionsEditorView`'s suggested folder chips.
    public static func suggestedFolderPaths(from nodes: [FolderNode], maxDepth: Int = 2) -> [String] {
        var paths: [String] = []
        func visit(_ node: FolderNode, depth: Int) {
            paths.append(node.relativePath)
            guard depth < maxDepth else { return }
            for child in node.children {
                visit(child, depth: depth + 1)
            }
        }
        for node in nodes {
            visit(node, depth: 1)
        }
        return paths
    }
}

// MARK: - Search & Backlinks Presentation Adapters

/// Bridges SQLite `SearchIndex` query results into themed M2 presentation rows
/// (`SearchResultRowItem` and `BacklinkRowItem`) with accurate filename disambiguation.
public enum SearchPresentationAdapter {
    public static func makeSearchResultRowItems(
        from matches: [SearchSnippetResult],
        libraryNamesByID: [UUID: String],
        modifiedDatesByDocumentID: [DocumentID: Date] = [:]
    ) -> [SearchResultRowItem] {
        var fileNameCounts: [String: Int] = [:]
        for match in matches {
            let fileName = match.result.documentID.fileName.lowercased()
            fileNameCounts[fileName, default: 0] += 1
        }

        return matches.map { match in
            let docID = match.result.documentID
            let fileName = docID.fileName
            let isDuplicate = (fileNameCounts[fileName.lowercased()] ?? 0) > 1
            let title = match.result.title.trimmingCharacters(in: .whitespacesAndNewlines)

            return SearchResultRowItem(
                id: "\(docID.libraryID.uuidString)::\(docID.relativePath)::\(match.matchedHeadingSlug ?? "")",
                documentID: docID,
                title: title.isEmpty ? fileName : title,
                fileName: fileName,
                relativePath: docID.relativePath,
                libraryName: libraryNamesByID[docID.libraryID] ?? "Library",
                format: docID.format,
                matchedHeading: match.matchedHeading,
                matchedHeadingSlug: match.matchedHeadingSlug,
                evidence: match.evidence,
                snippet: match.snippet,
                highlights: match.highlights,
                matchCount: max(1, match.highlights.count),
                isDuplicateFileName: isDuplicate,
                modifiedAt: modifiedDatesByDocumentID[docID]
            )
        }
    }

    public static func makeBacklinkRowItems(
        from results: [SearchResult],
        libraryNamesByID: [UUID: String],
        targetLibraryID: UUID
    ) -> [BacklinkRowItem] {
        var fileNameCounts: [String: Int] = [:]
        for result in results {
            let fileName = result.documentID.fileName.lowercased()
            fileNameCounts[fileName, default: 0] += 1
        }

        return results.flatMap { result -> [BacklinkRowItem] in
            let docID = result.documentID
            let fileName = docID.fileName
            let isDuplicate = (fileNameCounts[fileName.lowercased()] ?? 0) > 1
            let title = result.title.trimmingCharacters(in: .whitespacesAndNewlines)

            let references = result.references.sorted { $0.reference.order < $1.reference.order }
            let keys = references.map { [$0.reference.heading, $0.reference.excerpt, $0.reference.label] }
            let totals = Dictionary(grouping: keys, by: { $0 }).mapValues(\.count)
            var seen: [[String?]: Int] = [:]
            let baseID = "\(docID.libraryID.uuidString)::\(docID.relativePath)"
            return (references.isEmpty ? [nil] : references.map(Optional.some)).enumerated().map { index, occurrence in
                let reference = occurrence?.reference
                var row = BacklinkRowItem(
                    id: reference.map { "\(baseID)::\($0.order)" } ?? baseID,
                    sourceDocumentID: docID,
                    sourceTitle: title.isEmpty ? fileName : title,
                    sourceFileName: fileName,
                    sourceRelativePath: docID.relativePath,
                    libraryName: libraryNamesByID[docID.libraryID] ?? "Library",
                    sourceFormat: docID.format,
                    linkText: reference?.label, linkOffset: reference?.labelOffset,
                    contextSnippet: reference?.excerpt,
                    sourceHeading: reference?.heading,
                    sourceHeadingSlug: reference?.slug,
                    isCrossLibrary: docID.libraryID != targetLibraryID,
                    isDuplicateFileName: isDuplicate
                )
                row.occurrence = occurrence
                if keys.indices.contains(index), let total = totals[keys[index]], total > 1 {
                    seen[keys[index], default: 0] += 1
                    row.repetition = "\(seen[keys[index], default: 0]) of \(total)"
                }
                return row
            }
        }
    }
}

// MARK: - Search Index Sync & Rebuild Coordinator

/// Actor that serializes and coalesces per-library incremental syncs and full index rebuilds
/// so rapid watcher bursts or edits arriving during a sync or rebuild are NEVER dropped,
/// overlapping rebuild requests coalesce cleanly, and normal rebuilds run transactionally
/// without unlinking a live SQLite database handle.
public actor SearchIndexCoordinator {
    public typealias QueuedSyncCompletion = @Sendable (_ needsPublication: Bool) async -> Void

    public nonisolated let databaseURL: URL
    /// The default (.max) selects by library size. A finite limit overrides only the cost
    /// estimate, so callers can compare strategies without bypassing verification.
    public nonisolated let incrementalBatchLimit: Int
    private let onProgress: SearchIndexProgress.Handler?

    private struct PendingLibraryWork {
        var library: LibraryRecord
        /// A nil delta means a full sync. Once needed, later edits cannot narrow that work.
        var delta: SearchIndexDelta?
        var snapshot: LibrarySnapshot?
        var expectedRoot: FilesystemIdentity?
        /// A caller has already returned, so the next worker cannot cancel this work.
        var includesQueuedRequest: Bool
        var onQueuedSyncCompleted: SearchIndexCoordinator.QueuedSyncCompletion?

        var advancesGenerationOnly: Bool { delta?.paths.isEmpty == true }

        mutating func append(_ next: Self) {
            let sameRoot = library.rootPath == next.library.rootPath && library.rootIdentity == next.library.rootIdentity
            let sameScope = sameRoot && LibraryFileSystem.sameExclusions(library.exclusions, next.library.exclusions) &&
                library.pendingCollectionIndex == next.library.pendingCollectionIndex &&
                (expectedRoot == nil || next.expectedRoot == nil || expectedRoot == next.expectedRoot)
            if advancesGenerationOnly || next.advancesGenerationOnly {
                // Only join a folder-only scan to a continuous chain. Otherwise keep
                // the request with actual work. A full sync will verify its snapshot on disk.
                let pending = delta == nil ? snapshot?.inventoryGeneration : delta?.generation
                guard sameScope, let incoming = next.delta, incoming.generation != nil, incoming.follows(pending) else {
                    if !next.advancesGenerationOnly { self = next }
                    return
                }
            }
            if !sameScope || delta?.append(next.delta) != true { delta = nil }
            library = next.library
            // A path-only request can still use the preceding scan's per-file
            // evidence. Queued work always confirms full membership on disk.
            snapshot = next.snapshot ?? (sameScope ? snapshot : nil)
            expectedRoot = next.expectedRoot ?? (sameRoot ? expectedRoot : nil)
            onQueuedSyncCompleted = next.onQueuedSyncCompleted ?? (sameScope ? onQueuedSyncCompleted : nil)
            includesQueuedRequest = true
        }
    }

    private struct PendingRebuildRequest {
        let waiterID: UUID
        let libraries: [LibraryRecord]
    }

    private var index: SearchIndex?
    private var didReportInitialRecovery: Bool = false
    private var requiresRebuildAfterRecovery: Bool = false

    private var isRebuilding: Bool = false
    private var isRunningRebuildPass: Bool = false
    private var pendingRebuildRequests: [PendingRebuildRequest] = []
    private var rebuildWaiters: [UUID: CheckedContinuation<SearchRebuildSummary, Error>] = [:]
    private var lastRebuildResult: Result<SearchRebuildSummary, Error>?

    private var pendingWorkByLibrary: [UUID: PendingLibraryWork] = [:]
    private var activeLibraryWorkers: Set<UUID> = []
    private var failedLibrarySyncs: Set<UUID> = []
    private var workerWaitersByLibrary: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var removedLibraryIDs: Set<UUID> = []
    /// Pruning must also cover rebuild participants whose workers already finished.
    private var rebuildLibraryIDs: Set<UUID> = []

    /// Test/diagnostics hook invoked after a library sync finishes.
    private var onLibrarySyncCompleted: (@Sendable (UUID) -> Void)?
    /// Test/diagnostics hook invoked when a rebuild pass starts (before scanning disk).
    private var onRebuildDidStart: (@Sendable () async -> Void)?
    /// Test/diagnostics hook invoked after a rebuild pass finishes scanning disk (while `isRebuilding` is still true).
    private var onRebuildDidScanDisk: (@Sendable () async -> Void)?
    /// Test/diagnostics hook invoked right after refreshing post-drain summary counts (while `isRebuilding` is still true).
    private var onRebuildDidRefreshSummary: (@Sendable () async -> Void)?
    private var beforeSummaryCount: (@Sendable () async throws -> Void)?

    func beforeNextSummaryCountForTesting(_ hook: @escaping @Sendable () async throws -> Void) {
        beforeSummaryCount = hook
    }

    private var beforeDrainSync: (@Sendable () async throws -> Void)?

    func beforeNextDrainSyncForTesting(_ hook: @escaping @Sendable () async throws -> Void) {
        beforeDrainSync = hook
    }

    private var beforeRetry: (@Sendable () async -> Void)?

    func beforeRetryForTesting(_ hook: @escaping @Sendable () async -> Void) {
        beforeRetry = hook
    }

    public init(
        databaseURL: URL,
        initialIndex: SearchIndex? = nil,
        incrementalBatchLimit: Int = .max,
        onProgress: SearchIndexProgress.Handler? = nil
    ) {
        self.databaseURL = databaseURL
        self.index = initialIndex
        self.requiresRebuildAfterRecovery = initialIndex?.didRecoverFromCorruption ?? false
        self.incrementalBatchLimit = max(1, incrementalBatchLimit)
        self.onProgress = onProgress
    }

    public func setHooks(
        onLibrarySyncCompleted: (@Sendable (UUID) -> Void)? = nil,
        onRebuildDidStart: (@Sendable () async -> Void)? = nil,
        onRebuildDidScanDisk: (@Sendable () async -> Void)? = nil,
        onRebuildDidRefreshSummary: (@Sendable () async -> Void)? = nil
    ) {
        self.onLibrarySyncCompleted = onLibrarySyncCompleted
        self.onRebuildDidStart = onRebuildDidStart
        self.onRebuildDidScanDisk = onRebuildDidScanDisk
        self.onRebuildDidRefreshSummary = onRebuildDidRefreshSummary
    }

    /// Opens (or returns the already-opened) `SearchIndex` off the main thread.
    public func openIndex() throws -> (index: SearchIndex, didRecoverFromCorruption: Bool) {
        let opened = try loadIndex()
        let recovered = !didReportInitialRecovery && opened.didRecoverFromCorruption
        didReportInitialRecovery = true
        return (opened, recovered)
    }

    /// Suggestions can arrive before launch finishes. Opening the database for
    /// them must leave any recovery notification for the coordinator's caller.
    private func loadIndex() throws -> SearchIndex {
        if let index { return index }
        let opened = try SearchIndex(databaseURL: databaseURL)
        index = opened
        if opened.didRecoverFromCorruption { requiresRebuildAfterRecovery = true }
        return opened
    }

    /// The database was replaced after corruption, and no rebuild has begun to refill it.
    package var awaitsRecoveryRebuild: Bool { requiresRebuildAfterRecovery && !isRebuilding }

    public func currentIndex() -> SearchIndex? {
        index
    }

    public func hasPendingWork(for libraryID: UUID? = nil) -> Bool {
        if let libraryID {
            return pendingWorkByLibrary[libraryID] != nil || activeLibraryWorkers.contains(libraryID)
        }
        return isRebuilding
            || !pendingRebuildRequests.isEmpty
            || !pendingWorkByLibrary.isEmpty
            || !activeLibraryWorkers.isEmpty
    }

    var pendingRebuildRequestCount: Int {
        pendingRebuildRequests.count
    }

    /// Enqueues an incremental or full sync for `library`.
    /// Keep the union of dirty paths and the latest scan for verifying individual files.
    /// A queued scan alone cannot authorize deleting rows from a newer inventory.
    /// The latest completion supplied for coalesced work follows it through retries and runs only after commit.
    /// A retry can finish after its original caller has already published the failure.
    public func enqueueSync(
        for library: LibraryRecord,
        reconciliation: LibraryReconciliation?,
        forceFullSync: Bool,
        snapshot: LibrarySnapshot? = nil,
        onQueuedSyncCompleted: SearchIndexCoordinator.QueuedSyncCompletion? = nil
    ) async throws {
        guard !removedLibraryIDs.contains(library.id) else { return }

        let retry = failedLibrarySyncs.contains(library.id)
        var delta: SearchIndexDelta?
        if !forceFullSync, let reconciliation {
            if !retry, reconciliation.libraryID == library.id,
               snapshot.map({ $0.libraryID == library.id && LibraryFileSystem.sameExclusions($0.scannedExclusions, library.exclusions) }) ?? true {
                delta = SearchIndexDelta(reconciliation, snapshot: snapshot)
            }
            // A folder-only update still connects two published inventories. Ignore
            // unproven transitions instead of turning them into a full sync.
            if reconciliation.isEmpty, !reconciliation.isReplacement,
               reconciliation.modificationDateChanged.isEmpty, reconciliation.availabilityChanged.isEmpty {
                guard delta?.generation != nil, snapshot != nil, index != nil || pendingWorkByLibrary[library.id] != nil else { return }
            }
        }

        if isRebuilding { rebuildLibraryIDs.insert(library.id) }
        let queued = isRebuilding || activeLibraryWorkers.contains(library.id)
        let root = snapshot?.libraryID == library.id ? snapshot?.scannedRootIdentity : nil
        let hasPending = pendingWorkByLibrary[library.id] != nil
        let work = PendingLibraryWork(
            library: library, delta: delta, snapshot: snapshot, expectedRoot: root,
            includesQueuedRequest: queued, onQueuedSyncCompleted: queued || hasPending || retry ? onQueuedSyncCompleted : nil
        )
        if hasPending {
            pendingWorkByLibrary[library.id]?.append(work)
        } else {
            pendingWorkByLibrary[library.id] = work
        }

        // If a rebuild or another drain worker for this library is running, the queued work
        // stays preserved in `pendingWorkByLibrary` and will be drained automatically.
        if queued {
            return
        }

        try await drainLibrary(library.id, allowDuringRebuildDrain: false)
    }

    /// Removes a library from the index and discards any queued work for it.
    public func removeLibrary(_ libraryID: UUID) async throws {
        removedLibraryIDs.insert(libraryID)
        failedLibrarySyncs.remove(libraryID)
        pendingWorkByLibrary.removeValue(forKey: libraryID)
        do {
            let (activeIndex, _) = try openIndex()
            try await activeIndex.removeLibrary(libraryID)
        } catch let dbError as SearchDatabaseError where dbError.isCorruption {
            invalidateOpenIndex()
            throw dbError
        }
    }

    /// Prunes indexed documents belonging to libraries outside `allowedLibraryIDs`.
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) async throws {
        var participants = activeLibraryWorkers.union(pendingWorkByLibrary.keys).union(rebuildLibraryIDs)
        for request in pendingRebuildRequests { participants.formUnion(request.libraries.map(\.id)) }
        for libraryID in participants where !allowedLibraryIDs.contains(libraryID) {
            pendingWorkByLibrary.removeValue(forKey: libraryID)
            failedLibrarySyncs.remove(libraryID)
            removedLibraryIDs.insert(libraryID)
        }
        do {
            let (activeIndex, _) = try openIndex()
            try await activeIndex.pruneLibraries(keeping: allowedLibraryIDs)
        } catch let dbError as SearchDatabaseError where dbError.isCorruption {
            invalidateOpenIndex()
            throw dbError
        }
    }

    /// Runs a transactional rebuild across `libraries` without unlinking the live SQLite database
    /// (unless the file is missing, externally replaced, or corrupted, in which case the live handle is released first).
    /// Overlapping rebuild requests are coalesced via continuations rather than polling, and any
    /// watcher syncs enqueued during the rebuild are drained immediately before returning.
    @discardableResult
    public func rebuild(libraries: [LibraryRecord]) async throws -> SearchRebuildSummary {
        try Task.checkCancellation()

        if isRebuilding {
            let waiterID = UUID()
            pendingRebuildRequests.append(PendingRebuildRequest(waiterID: waiterID, libraries: libraries))
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    registerRebuildWaiter(waiterID: waiterID, continuation: continuation)
                }
            } onCancel: {
                Task {
                    await self.cancelRebuildWaiter(waiterID)
                }
            }
        }

        isRebuilding = true
        defer { rebuildLibraryIDs.removeAll() }
        lastRebuildResult = nil

        var latestLibraries = libraries
        var lastSummary = SearchRebuildSummary(
            librarySummaries: [],
            unavailableLibraryIDs: [],
            totalIndexedDocuments: 0
        )
        var drainCorruptionRecoveriesRemaining = 1

        do {
            while true {
                // Phase 1: Run transactional disk rebuild pass(es), coalescing overlapping rebuild requests.
                while true {
                    try Task.checkCancellation()
                    pendingRebuildRequests.removeAll()
                    isRunningRebuildPass = true
                    // A worker may already have claimed its request but still be
                    // waiting for the index actor when the rebuild starts.
                    rebuildLibraryIDs = Set(latestLibraries.map(\.id)).union(pendingWorkByLibrary.keys).union(activeLibraryWorkers)

                    if let onRebuildDidStart {
                        await onRebuildDidStart()
                    }
                    try Task.checkCancellation()

                    let librariesToBuild = latestLibraries.filter { !removedLibraryIDs.contains($0.id) }
                    var targetIndex: SearchIndex? = try prepareIndexForTransactionalRebuild()
                    do {
                        guard let activeTarget = targetIndex else {
                            throw SearchDatabaseError(code: 1, message: "Search index unavailable for rebuild.")
                        }
                        lastSummary = try await activeTarget.rebuild(libraries: librariesToBuild, onProgress: onProgress)
                        self.requiresRebuildAfterRecovery = false
                    } catch let dbError as SearchDatabaseError where dbError.isCorruption {
                        // Release every reference to the live handle before unlinking & recreating.
                        guard let identity = targetIndex?.databaseIdentity else { throw dbError }
                        targetIndex = nil
                        invalidateCorruptIndex()
                        try SearchDatabase.discardCorruptDatabase(at: databaseURL, expecting: identity)
                        let recreated = try SearchIndex(databaseURL: databaseURL)
                        self.index = recreated
                        self.didReportInitialRecovery = true
                        let retryLibraries = librariesToBuild.filter { !removedLibraryIDs.contains($0.id) }
                        lastSummary = try await recreated.rebuild(libraries: retryLibraries, onProgress: onProgress)
                        self.requiresRebuildAfterRecovery = false
                    }

                    failedLibrarySyncs.subtract(lastSummary.librarySummaries.map(\.libraryID))
                    if let onRebuildDidScanDisk {
                        await onRebuildDidScanDisk()
                    }

                    // Ensure any library removed while the pass was in flight is not left behind in the index.
                    let removedDuringPass = librariesToBuild
                        .map(\.id)
                        .filter { removedLibraryIDs.contains($0) }
                    if !removedDuringPass.isEmpty, let activeIndex = self.index {
                        for removedID in removedDuringPass {
                            try await activeIndex.removeLibrary(removedID)
                        }
                    }

                    isRunningRebuildPass = false

                    if let coalescedLibraries = consumeCoalescedRebuildLibraries() {
                        latestLibraries = coalescedLibraries
                        continue
                    }
                    break
                }

                // Phase 2: Drain any per-library syncs that arrived during the rebuild pass,
                // refresh summary counts, and re-check quiescence synchronously with ZERO
                // suspensions between the final quiescence check and clearing `isRebuilding`.
                // Normal syncs arriving during the summary refresh loop only within Phase 2
                // (avoiding an unnecessary Phase 1 full disk rescan); coalesced rebuilds or
                // corruption retries loop back to Phase 1.
                var drainUnavailableIDs = lastSummary.unavailableLibraryIDs
                var needsFullRebuildPass = false
                var needsRecount = !rebuildLibraryIDs.isDisjoint(with: removedLibraryIDs)

                while true {
                    try Task.checkCancellation()
                    var corruptIdentity: FilesystemIdentity?

                    while !pendingWorkByLibrary.isEmpty && pendingRebuildRequests.isEmpty && !requiresRebuildAfterRecovery {
                        let queuedLibraryIDs = Array(pendingWorkByLibrary.keys).sorted { $0.uuidString < $1.uuidString }
                        for libID in queuedLibraryIDs {
                            if !pendingRebuildRequests.isEmpty || requiresRebuildAfterRecovery {
                                break
                            }
                            if removedLibraryIDs.contains(libID) {
                                continue
                            }
                            if activeLibraryWorkers.contains(libID) {
                                needsRecount = true
                                await waitForActiveWorker(libID)
                                if !pendingRebuildRequests.isEmpty {
                                    break
                                }
                                if pendingWorkByLibrary[libID] == nil {
                                    continue
                                }
                            }

                            do {
                                try await drainLibrary(libID, allowDuringRebuildDrain: true)
                                needsRecount = true
                            } catch let scanError as LibraryScanError {
                                switch scanError {
                                case .folderUnavailable, .notADirectory, .unreadable:
                                    drainUnavailableIDs.insert(libID)
                                    needsRecount = true
                                case .cancelled:
                                    throw scanError
                                }
                            } catch let failure as RebuildDrainCorruption {
                                guard drainCorruptionRecoveriesRemaining > 0, let identity = failure.identity else {
                                    invalidateCorruptIndex()
                                    throw failure.error
                                }
                                corruptIdentity = identity
                                break
                            }
                        }
                        if corruptIdentity != nil {
                            break
                        }
                    }

                    if needsRecount, corruptIdentity == nil, !requiresRebuildAfterRecovery, pendingRebuildRequests.isEmpty {
                        var countIdentity: FilesystemIdentity?
                        do {
                            var notify = true
                            while true {
                                try Task.checkCancellation()
                                guard let activeIndex = index else { needsFullRebuildPass = true; break }
                                countIdentity = activeIndex.databaseIdentity
                                let removals = removedLibraryIDs
                                if let hook = beforeSummaryCount {
                                    beforeSummaryCount = nil
                                    try await hook()
                                }
                                let total = try await Self.rebuildCount(on: activeIndex, excluding: removals.intersection(rebuildLibraryIDs))
                                if notify, let onRebuildDidRefreshSummary {
                                    notify = false
                                    await onRebuildDidRefreshSummary()
                                }
                                try Task.checkCancellation()
                                // An invalidated handle cannot describe the current database.
                                // Reopen in phase one without discarding a possible replacement.
                                guard index === activeIndex else { needsFullRebuildPass = true; break }
                                guard removals.count == removedLibraryIDs.count else { continue }
                                lastSummary = SearchRebuildSummary(
                                    librarySummaries: lastSummary.librarySummaries.filter { !removals.contains($0.libraryID) },
                                    unavailableLibraryIDs: drainUnavailableIDs.subtracting(removals),
                                    totalIndexedDocuments: total
                                )
                                needsRecount = false
                                break
                            }
                        } catch let dbError as SearchDatabaseError where dbError.isCorruption {
                            guard drainCorruptionRecoveriesRemaining > 0, let countIdentity else {
                                invalidateCorruptIndex()
                                throw dbError
                            }
                            corruptIdentity = countIdentity
                        }
                    }

                    if let corruptIdentity {
                        invalidateCorruptIndex()
                        try SearchDatabase.discardCorruptDatabase(at: databaseURL, expecting: corruptIdentity)
                    }
                    if requiresRebuildAfterRecovery {
                        // An open during phase two may already have replaced the database. Refill it in place.
                        guard drainCorruptionRecoveriesRemaining > 0 else { throw SearchDatabaseError.recoveryRequired }
                        drainCorruptionRecoveriesRemaining -= 1
                        needsFullRebuildPass = true
                        // No pending patch can rely on rows from the discarded database.
                        for id in pendingWorkByLibrary.keys { pendingWorkByLibrary[id]?.delta = nil }
                    }

                    // Final synchronous quiescence check: no suspension occurs after this point before `isRebuilding = false`.
                    if let coalescedLibraries = consumeCoalescedRebuildLibraries() {
                        latestLibraries = coalescedLibraries
                        needsFullRebuildPass = true
                        break
                    }

                    if needsFullRebuildPass { break }
                    if !pendingWorkByLibrary.isEmpty {
                        // Drain late incremental syncs without triggering an unnecessary Phase 1 full rescan.
                        continue
                    }

                    break
                }

                if needsFullRebuildPass {
                    continue
                }

                break
            }

            isRebuilding = false
            lastRebuildResult = .success(lastSummary)
            resumeRebuildWaiters(with: .success(lastSummary))
            return lastSummary
        } catch {
            isRunningRebuildPass = false
            isRebuilding = false
            pendingRebuildRequests.removeAll()
            for libraryID in Array(pendingWorkByLibrary.keys) {
                resumePendingSyncAfterFailure(libraryID)
            }
            lastRebuildResult = .failure(error)
            resumeRebuildWaiters(with: .failure(error))
            throw error
        }
    }

    /// A removal can be waiting for its turn on SearchIndex. Count all rows and
    /// subtract tombstoned rows in one actor turn, regardless of DELETE ordering.
    static func rebuildCount(on index: isolated SearchIndex, excluding removed: Set<UUID>) throws -> Int {
        var total = try index.documentCount()
        for id in removed { total -= try index.documentCount(for: id) }
        return total
    }

    /// Short syncs may never publish progress. Check every relevant worker
    /// and the rebuild flag in one actor turn before trusting a count.
    package func isUpdatingCollections(in libraryIDs: [UUID]) -> Bool {
        isRebuilding || libraryIDs.contains { hasPendingWork(for: $0) }
    }

    /// Returns nil while the index still holds a revision in `replacing`.
    package func collectionMatches(_ query: String, in libraries: [LibraryRecord], replacing: [DocumentID: Set<String>] = [:],
                                   time: SearchTime = .live) async throws -> Set<DocumentID>? {
        try Task.checkCancellation()
        let activeIndex = try loadIndex()
        guard !requiresRebuildAfterRecovery else { throw SearchDatabaseError.recoveryRequired }
        do {
            let matches = try await Self.collectionMatches(on: activeIndex, query: query, libraries: libraries,
                                                           replacing: replacing, time: time)
            try Task.checkCancellation()
            guard activeIndex === index, !requiresRebuildAfterRecovery else { throw SearchDatabaseError.recoveryRequired }
            return matches
        } catch let error as SearchDatabaseError where error.isCorruption {
            if activeIndex === index, !requiresRebuildAfterRecovery { invalidateOpenIndex() }
            throw error
        }
    }

    /// Check replaced revisions and read membership in the same index turn.
    /// A queued sync must not change the answer in between.
    private static func collectionMatches(on index: isolated SearchIndex, query: String, libraries: [LibraryRecord],
                                          replacing: [DocumentID: Set<String>], time: SearchTime) throws -> Set<DocumentID>? {
        try Task.checkCancellation()
        let scope = SearchIndex.MatchScope(libraries)
        if !replacing.isEmpty, try index.stillHolds(replacing, in: scope) { return nil }
        return try index.matchingIDs(query, in: scope, time: time)
    }

    /// Whether the open note still has checked tasks and no unfinished ones.
    package func finishedTasks(_ query: String, document: DocumentID, in library: LibraryRecord, time: SearchTime = .live) async throws -> Bool {
        try Task.checkCancellation()
        let activeIndex = try loadIndex()
        guard !requiresRebuildAfterRecovery else { return false }
        return try await activeIndex.finishedTasks(query, document: document, in: library, time: time)
    }

    func matchCount(_ query: String, in libraries: [LibraryRecord], allowedLibraryIDs: Set<UUID>, time: SearchTime) async throws -> Int {
        let activeIndex = try loadIndex()
        guard !requiresRebuildAfterRecovery else { throw SearchDatabaseError.recoveryRequired }
        return try await activeIndex.matchCount(query, in: libraries, allowedLibraryIDs: allowedLibraryIDs, time: time)
    }

    public func tagDocuments(in libraries: [LibraryRecord]) async throws -> [String: [DocumentID]] {
        guard !libraries.isEmpty, !isRebuilding else { return [:] }
        do {
            let activeIndex = try loadIndex()
            guard !requiresRebuildAfterRecovery else { throw SearchDatabaseError.recoveryRequired }
            return try await activeIndex.tagDocuments(in: libraries)
        } catch let error as SearchDatabaseError where error.isCorruption {
            if !requiresRebuildAfterRecovery { invalidateOpenIndex() }
            throw error
        }
    }

    public func tagSuggestions(in libraries: [LibraryRecord]) async throws -> [TagSuggestion] {
        guard !libraries.isEmpty, !isRebuilding else { return [] }
        let activeIndex = try loadIndex()
        guard !requiresRebuildAfterRecovery else { return [] }
        return try await activeIndex.tagSuggestions(in: libraries)
    }

    public func searchWithSnippets(
        _ query: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil,
        limit: Int = 100, time: SearchTime = .live
    ) async throws -> [SearchSnippetResult] {
        do {
            let activeIndex = try openIndex().index
            if requiresRebuildAfterRecovery {
                throw SearchDatabaseError.recoveryRequired
            }
            return try await activeIndex.searchWithSnippets(
                query,
                in: libraries,
                allowedLibraryIDs: allowedLibraryIDs,
                limit: limit, time: time
            )
        } catch let dbError as SearchDatabaseError where dbError.isCorruption {
            if !requiresRebuildAfterRecovery {
                invalidateOpenIndex()
            }
            throw dbError
        }
    }

    public func backlinks(
        libraryID: UUID,
        relativePath: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil
    ) async throws -> [SearchResult] {
        do {
            let activeIndex = try openIndex().index
            if requiresRebuildAfterRecovery {
                throw SearchDatabaseError.recoveryRequired
            }
            return try await activeIndex.backlinks(
                libraryID: libraryID,
                relativePath: relativePath,
                in: libraries,
                allowedLibraryIDs: allowedLibraryIDs
            )
        } catch let dbError as SearchDatabaseError where dbError.isCorruption {
            if !requiresRebuildAfterRecovery {
                invalidateOpenIndex()
            }
            throw dbError
        }
    }

    // MARK: - Private Helpers

    func invalidateOpenIndexForTesting() { invalidateOpenIndex() }

    private func invalidateOpenIndex() {
        self.index = nil
    }

    private func invalidateCorruptIndex() {
        // Deleting the damaged database erases the evidence of corruption. A fresh
        // connection must stay gated even if the retry is cancelled before scanning.
        requiresRebuildAfterRecovery = true
        invalidateOpenIndex()
    }

    private func registerRebuildWaiter(
        waiterID: UUID,
        continuation: CheckedContinuation<SearchRebuildSummary, Error>
    ) {
        if Task.isCancelled {
            pendingRebuildRequests.removeAll { $0.waiterID == waiterID }
            continuation.resume(throwing: CancellationError())
            return
        }
        if !isRebuilding {
            pendingRebuildRequests.removeAll { $0.waiterID == waiterID }
            if let lastRebuildResult {
                continuation.resume(with: lastRebuildResult)
            } else {
                continuation.resume(throwing: CancellationError())
            }
            return
        }
        rebuildWaiters[waiterID] = continuation
    }

    private func cancelRebuildWaiter(_ waiterID: UUID) {
        pendingRebuildRequests.removeAll { $0.waiterID == waiterID }
        if let continuation = rebuildWaiters.removeValue(forKey: waiterID) {
            continuation.resume(throwing: CancellationError())
        }
    }

    private func consumeCoalescedRebuildLibraries() -> [LibraryRecord]? {
        guard let latest = pendingRebuildRequests.last?.libraries else {
            return nil
        }
        pendingRebuildRequests.removeAll()
        return latest
    }

    private func resumeRebuildWaiters(with result: Result<SearchRebuildSummary, Error>) {
        let waiters = rebuildWaiters
        rebuildWaiters.removeAll()
        for continuation in waiters.values {
            continuation.resume(with: result)
        }
    }

    private func waitForActiveWorker(_ libraryID: UUID) async {
        guard activeLibraryWorkers.contains(libraryID) else { return }
        await withCheckedContinuation { continuation in
            workerWaitersByLibrary[libraryID, default: []].append(continuation)
        }
    }

    private func resumeWorkerWaiters(for libraryID: UUID) {
        guard let waiters = workerWaitersByLibrary.removeValue(forKey: libraryID) else { return }
        for continuation in waiters {
            continuation.resume()
        }
    }

    private func prepareIndexForTransactionalRebuild() throws -> SearchIndex {
        let currentIdentity = LibraryFileSystem.fileIdentity(of: databaseURL)
        if let existing = index,
           let currentIdentity,
           currentIdentity == existing.databaseIdentity {
            // Keep existing live connection and rebuild transactionally without unlinking!
            return existing
        }
        // Database file was deleted/replaced externally or not yet opened: release any stale handle first, then open fresh.
        invalidateOpenIndex()
        return try openIndex().index
    }

    private struct RebuildDrainCorruption: Error {
        let error: SearchDatabaseError
        let identity: FilesystemIdentity?
    }

    private func drainLibrary(_ libraryID: UUID, allowDuringRebuildDrain: Bool, backgroundRetry: Bool = false) async throws {
        guard !activeLibraryWorkers.contains(libraryID) else { return }
        activeLibraryWorkers.insert(libraryID)
        defer {
            activeLibraryWorkers.remove(libraryID)
            resumeWorkerWaiters(for: libraryID)
        }

        func shouldContinueDraining() -> Bool {
            if allowDuringRebuildDrain {
                return !isRunningRebuildPass && pendingRebuildRequests.isEmpty
            }
            // A whole sync is one actor call. If a rebuild has already finished or was
            // cancelled while we waited, this worker still owns any pending requests.
            return !isRebuilding
        }

        func requeueForRecovery(_ work: PendingLibraryWork) {
            var retry = work
            if let newer = pendingWorkByLibrary[libraryID] { retry.append(newer) }
            retry.delta = nil
            pendingWorkByLibrary[libraryID] = retry
        }

        var claimed: PendingLibraryWork?
        var syncIdentity: FilesystemIdentity?
        do {
            while shouldContinueDraining(), let work = pendingWorkByLibrary.removeValue(forKey: libraryID) {
                claimed = work
                syncIdentity = nil
                let activeIndex = try openIndex().index
                if requiresRebuildAfterRecovery {
                    guard allowDuringRebuildDrain else { throw SearchDatabaseError.recoveryRequired }
                    pendingWorkByLibrary[libraryID] = work
                    return
                }
                // A hook or sync can suspend while another caller replaces the coordinator's handle.
                syncIdentity = activeIndex.databaseIdentity

                if let hook = beforeDrainSync {
                    beforeDrainSync = nil
                    try await hook()
                }
                try await activeIndex.syncChanges(
                    in: work.library, delta: work.delta, snapshot: work.snapshot,
                    verifyMembership: work.includesQueuedRequest || failedLibrarySyncs.contains(libraryID),
                    expectedRoot: work.expectedRoot, batchLimit: incrementalBatchLimit, onProgress: onProgress
                )
                if allowDuringRebuildDrain, requiresRebuildAfterRecovery, !removedLibraryIDs.contains(libraryID) {
                    requeueForRecovery(work)
                    return
                }
                claimed = nil
                if removedLibraryIDs.contains(libraryID) {
                    try await activeIndex.removeLibrary(libraryID)
                    break
                }
                let recovered = failedLibrarySyncs.remove(libraryID) != nil
                if let completed = work.onQueuedSyncCompleted {
                    // No publication waits for this worker after a failed drain.
                    // An edit joining it can settle before its own commit too.
                    Task { await completed(backgroundRetry || recovered) }
                }
                onLibrarySyncCompleted?(libraryID)
            }
        } catch {
            if allowDuringRebuildDrain, let dbError = error as? SearchDatabaseError, dbError.isCorruption {
                if let claimed, !removedLibraryIDs.contains(libraryID) { requeueForRecovery(claimed) }
                resumePendingSyncAfterFailure(libraryID)
                throw RebuildDrainCorruption(error: dbError, identity: syncIdentity)
            }
            // Preserve another caller's edit when its worker is cancelled.
            // A queued folder-only scan cannot recover rolled-back document work.
            if Task.isCancelled, let claimed, claimed.includesQueuedRequest, !removedLibraryIDs.contains(libraryID),
               pendingWorkByLibrary[libraryID]?.advancesGenerationOnly != false {
                pendingWorkByLibrary[libraryID] = claimed
            }
            if let dbError = error as? SearchDatabaseError, dbError.isCorruption, !requiresRebuildAfterRecovery {
                invalidateOpenIndex()
            }
            resumePendingSyncAfterFailure(libraryID)
            throw error
        }
    }

    private func resumePendingSyncAfterFailure(_ libraryID: UUID) {
        guard !removedLibraryIDs.contains(libraryID) else { return }
        failedLibrarySyncs.insert(libraryID)
        guard let pending = pendingWorkByLibrary[libraryID] else { return }
        // A folder-only publication has no dirty paths to recover after a failed
        // predecessor. Leave recovery pending for the next document update.
        if pending.advancesGenerationOnly {
            pendingWorkByLibrary[libraryID] = nil
            return
        }
        // A failed pass invalidates the base of the following patch. Only retry if another
        // request actually arrived. Its worker must not inherit the first caller's cancellation.
        pendingWorkByLibrary[libraryID]?.delta = nil
        guard !isRebuilding else { return }
        if requiresRebuildAfterRecovery {
            // The recovery gate only permits a complete rebuild from disk.
            pendingWorkByLibrary[libraryID] = nil
            return
        }
        Task {
            await beforeRetry?()
            guard !isRebuilding else { return }
            try? await drainLibrary(libraryID, allowDuringRebuildDrain: false, backgroundRetry: true)
        }
    }
}
