import Foundation

// MARK: - Watcher Snapshot -> Review Inbox Boundary Adapter

/// Bridges successful `LibrarySnapshot` / `LibraryReconciliation` outputs from `LibraryChangeMonitor`
/// into `ReviewLibrarySnapshot` inputs for `ReviewInboxStore.reconcile(_:)`.
public enum ReviewSnapshotAdapter {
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
        private let downloaded: Set<DocumentID>
        private let renames: [DocumentID: DocumentID]

        package init(_ snapshot: LibrarySnapshot, sortedItems: [DocumentItem], reconciliation: LibraryReconciliation?) {
            libraryID = snapshot.libraryID
            capturedAt = snapshot.capturedAt
            documents = sortedItems.compactMap { item in
                guard let doc = snapshot.documents[item.id] else { return nil }
                return ReviewSnapshotDocument(
                    id: item.id,
                    title: item.title,
                    format: item.format,
                    contentRevision: doc.revision,
                    fileSize: item.fileSize,
                    modifiedAt: item.modifiedAt,
                    filesystemIdentity: doc.filesystemIdentity
                )
            }
            pending = Set(snapshot.pendingPaths.keys.map { DocumentID(libraryID: snapshot.libraryID, relativePath: $0) })
            downloaded = (reconciliation?.availabilityChanged ?? []).filter { snapshot.documents[$0] != nil }
            if let reconciliation, reconciliation.libraryID == snapshot.libraryID {
                renames = reconciliation.renamed
            } else {
                renames = [:]
            }
        }

        package func snapshot(cleanReplacement: Bool, activeExclusions: [String]?) -> ReviewLibrarySnapshot {
            ReviewLibrarySnapshot(
                libraryID: libraryID,
                documents: documents,
                renames: cleanReplacement ? [:] : renames,
                pendingDocumentIDs: pending,
                downloadedDocumentIDs: cleanReplacement ? [] : downloaded,
                activeExclusions: activeExclusions,
                capturedAt: capturedAt
            )
        }
    }
}

// MARK: - Durable ReviewDocumentState -> Presentation Row Adapter

/// Projection protocol satisfied by `ReviewDocumentState`, allowing presentation adapter
/// mapping to be exercised cleanly without coupling tests to `ReviewDocumentState.init`
/// parameter order.
public protocol ReviewInboxDocumentSource: Sendable {
    var id: DocumentID { get }
    var title: String { get }
    var format: DocumentFormat { get }
    var presence: ReviewDocumentPresence { get }
    var inboxReason: ReviewInboxReason? { get }
    var currentRevision: String { get }
    var revisionGeneration: UInt64 { get }
    var lastReadRevision: String? { get }
    var lastReadAt: Date? { get }
    var lastReviewedRevision: String? { get }
    var lastReviewedAt: Date? { get }
    var lastReviewRequestedRevision: String? { get }
    var lastReviewRequestedAt: Date? { get }
    var firstSeenAt: Date { get }
    var lastChangedAt: Date? { get }
    var renamedFrom: DocumentID? { get }
    var isCurrentRevisionRead: Bool { get }
    var isCurrentRevisionReviewed: Bool { get }
    var isCurrentRevisionReviewRequested: Bool { get }
    var hasChangesSinceLastRead: Bool { get }
    var canDiffSinceLastRead: Bool { get }
    var status: ReviewRevisionStatus { get }
    var submissionMetadata: ReviewSubmissionMetadata? { get }
    var isModifiedSinceSubmission: Bool { get }
    var isAutomaticSubmission: Bool { get }
}

extension ReviewDocumentState: ReviewInboxDocumentSource {}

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
        makeRowItems(fromSources: states, libraryNamesByID: libraryNamesByID)
    }

    /// Generic source overload used by `makeRowItems(from:libraryNamesByID:)` and unit tests.
    public static func makeRowItems(
        fromSources states: [some ReviewInboxDocumentSource],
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
        from state: ReviewDocumentState,
        libraryName: String,
        isDuplicateFileName: Bool = false
    ) -> ReviewInboxRowItem {
        makeRowItem(fromSource: state, libraryName: libraryName, isDuplicateFileName: isDuplicateFileName)
    }

    /// Maps a single `ReviewInboxDocumentSource` into a `ReviewInboxRowItem`.
    public static func makeRowItem(
        fromSource state: some ReviewInboxDocumentSource,
        libraryName: String,
        isDuplicateFileName: Bool = false
    ) -> ReviewInboxRowItem {
        let revisionState = makeRevisionState(fromSource: state)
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
            id: "\(state.id.libraryID.uuidString)::\(state.id.relativePath)::\(state.currentRevision)::\(state.revisionGeneration)",
            documentID: state.id,
            title: displayTitle,
            fileName: state.id.fileName,
            relativePath: state.id.relativePath,
            libraryName: libraryName,
            format: state.format,
            revisionState: revisionState,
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

    public static func makeRevisionState(from state: ReviewDocumentState) -> ReviewInboxRevisionState {
        makeRevisionState(fromSource: state)
    }

    public static func makeRevisionState(fromSource state: some ReviewInboxDocumentSource) -> ReviewInboxRevisionState {
        // Guard against content-revert cases where `lastReadRevision == currentRevision`
        // across different `revisionGeneration` values: `isCurrentRevisionRead` is authoritative
        // for read state, while `state.status == .reviewed` is authoritative for Inbox review
        // state so later unsent personal edits on disk never falsely reopen a reviewed submission.
        let effectiveLastReadID: String? = {
            if state.isCurrentRevisionRead {
                return state.currentRevision
            }
            guard let prior = state.lastReadRevision else { return nil }
            return prior == state.currentRevision ? "\(prior)#prior-read" : prior
        }()

        let effectiveLastReviewedID: String? = {
            if state.status == .reviewed {
                return state.currentRevision
            }
            guard let prior = state.lastReviewedRevision else { return nil }
            return prior == state.currentRevision ? "\(prior)#prior-review" : prior
        }()

        return ReviewInboxRevisionState(
            currentRevisionID: state.currentRevision,
            lastReadRevisionID: effectiveLastReadID,
            lastReviewedRevisionID: effectiveLastReviewedID,
            lastReadAt: state.lastReadAt,
            lastReviewedAt: state.lastReviewedAt
        )
    }

    public static func shortRevisionLabel(_ revision: String) -> String {
        let trimmed = revision.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 7 else { return trimmed }
        return String(trimmed.prefix(7))
    }

    private static func makeChangeKind(from state: some ReviewInboxDocumentSource) -> ReviewInboxChangeKind {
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

    private static func makeChangeSummary(from state: some ReviewInboxDocumentSource) -> String? {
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

// MARK: - Rename Anchor & Path Carryover

/// Pure carryover helpers for transferring reading anchors, last-document pointers,
/// and navigation history across unambiguous document renames (including two-file swaps).
public enum LibraryRenameAnchorCarryover {
    public struct LibraryCarryoverResult: Equatable, Sendable {
        public let readingPositions: [String: ReadingAnchor]
        public let lastDocumentPath: String?
        public let changed: Bool

        public init(
            readingPositions: [String: ReadingAnchor],
            lastDocumentPath: String?,
            changed: Bool
        ) {
            self.readingPositions = readingPositions
            self.lastDocumentPath = lastDocumentPath
            self.changed = changed
        }
    }

    public static func carryOver(
        readingPositions: [String: ReadingAnchor],
        lastDocumentPath: String?,
        renamed: [DocumentID: DocumentID],
        libraryID: UUID
    ) -> LibraryCarryoverResult {
        let libraryRenames = renamed.filter {
            $0.key.libraryID == libraryID && $0.value.libraryID == libraryID && $0.key != $0.value
        }
        guard !libraryRenames.isEmpty else {
            return LibraryCarryoverResult(
                readingPositions: readingPositions,
                lastDocumentPath: lastDocumentPath,
                changed: false
            )
        }

        // Snapshot original positions so swaps (A <-> B) and chains (A -> B -> C) never clobber each other.
        var nextPositions = readingPositions
        let sourcePaths = Set(libraryRenames.keys.map(\.relativePath))
        let destinationPaths = Set(libraryRenames.values.map(\.relativePath))

        for oldPath in sourcePaths where !destinationPaths.contains(oldPath) {
            nextPositions.removeValue(forKey: oldPath)
        }
        for (oldID, newID) in libraryRenames {
            if let carriedAnchor = readingPositions[oldID.relativePath] {
                nextPositions[newID.relativePath] = carriedAnchor
            } else if destinationPaths.contains(newID.relativePath) && sourcePaths.contains(newID.relativePath) {
                nextPositions.removeValue(forKey: newID.relativePath)
            }
        }

        let nextLastDocumentPath: String?
        if let lastDocumentPath,
           let renamedTarget = libraryRenames[DocumentID(libraryID: libraryID, relativePath: lastDocumentPath)] {
            nextLastDocumentPath = renamedTarget.relativePath
        } else {
            nextLastDocumentPath = lastDocumentPath
        }

        let changed = (nextPositions != readingPositions) || (nextLastDocumentPath != lastDocumentPath)
        return LibraryCarryoverResult(
            readingPositions: nextPositions,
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
    public let priorCapturedAt: Date?
    public let unavailableReason: RetainedSourceUnavailableReason?
    public let detectedWhileOpen: Bool

    public var canDisplayDiff: Bool {
        priorText != nil
    }

    public var priorRevisionShortLabel: String {
        ReviewInboxPresentationAdapter.shortRevisionLabel(priorRevision)
    }

    public var currentRevisionShortLabel: String {
        ReviewInboxPresentationAdapter.shortRevisionLabel(currentRevision)
    }

    public var unavailableDescription: String? {
        guard priorText == nil else { return nil }
        switch unavailableReason {
        case .exceedsPerDocumentLimit(let actual, let limit):
            let actualKB = actual / 1024
            let limitKB = limit / 1024
            return "Previous revision (\(actualKB) KiB) exceeded the \(limitKB) KiB retained diff limit."
        case .exceedsTotalBudget, .evictedForBudget:
            return "Previous revision snapshot was evicted under local diff retention budget."
        case .expired:
            return "Previous revision snapshot expired."
        case .clearedByUser:
            return "Previous revision snapshot was cleared."
        case .documentUnavailable:
            return "Previous revision is unavailable while the library is offline."
        case .missingFromStorage, .notCaptured, nil:
            return "Previous revision text was not retained for inline diff."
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
                tagReason: match.tagReason,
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
                    occurrenceCount: 1,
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
    public nonisolated let databaseURL: URL
    public nonisolated let incrementalBatchLimit: Int
    private let onProgress: SearchIndexProgress.Handler?

    private struct PendingLibraryWork {
        var library: LibraryRecord
        var requiresFullSync: Bool
        var dirtyPaths: Set<String>
        var snapshot: LibrarySnapshot?
    }

    private struct PendingRebuildRequest {
        let waiterID: UUID
        let libraries: [LibraryRecord]
    }

    private var index: SearchIndex?
    private var openedDatabaseIdentity: FilesystemIdentity?
    private var didReportInitialRecovery: Bool = false
    private var requiresRebuildAfterRecovery: Bool = false

    private var isRebuilding: Bool = false
    private var isRunningRebuildPass: Bool = false
    private var rebuildGeneration: UInt64 = 0
    private var pendingRebuildRequests: [PendingRebuildRequest] = []
    private var rebuildWaiters: [UUID: CheckedContinuation<SearchRebuildSummary, Error>] = [:]
    private var lastRebuildResult: Result<SearchRebuildSummary, Error>?

    private var pendingWorkByLibrary: [UUID: PendingLibraryWork] = [:]
    private var activeLibraryWorkers: Set<UUID> = []
    private var workerWaitersByLibrary: [UUID: [CheckedContinuation<Void, Never>]] = [:]
    private var removedLibraryIDs: Set<UUID> = []

    /// Test/diagnostics hook invoked after a library sync finishes.
    private var onLibrarySyncCompleted: (@Sendable (UUID) -> Void)?
    /// Test/diagnostics hook invoked when a rebuild pass starts (before scanning disk).
    private var onRebuildDidStart: (@Sendable () async -> Void)?
    /// Test/diagnostics hook invoked after a rebuild pass finishes scanning disk (while `isRebuilding` is still true).
    private var onRebuildDidScanDisk: (@Sendable () async -> Void)?
    /// Test/diagnostics hook invoked right after refreshing post-drain summary counts (while `isRebuilding` is still true).
    private var onRebuildDidRefreshSummary: (@Sendable () async -> Void)?

    public init(
        databaseURL: URL,
        initialIndex: SearchIndex? = nil,
        incrementalBatchLimit: Int = 20,
        onProgress: SearchIndexProgress.Handler? = nil
    ) {
        self.databaseURL = databaseURL
        self.index = initialIndex
        self.openedDatabaseIdentity = initialIndex != nil ? LibraryFileSystem.fileIdentity(of: databaseURL) : nil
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
        openedDatabaseIdentity = LibraryFileSystem.fileIdentity(of: databaseURL)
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
    /// Merges dirty paths and `requiresFullSync` with any already-queued work so events arriving
    /// during an active sync or rebuild are never dropped.
    public func enqueueSync(
        for library: LibraryRecord,
        reconciliation: LibraryReconciliation?,
        forceFullSync: Bool,
        snapshot: LibrarySnapshot? = nil
    ) async throws {
        guard !removedLibraryIDs.contains(library.id) else { return }

        let incomingPaths: Set<String>
        let needsFull: Bool
        if forceFullSync || reconciliation == nil {
            incomingPaths = []
            needsFull = true
        } else if let reconciliation {
            if !reconciliation.hasChanges, reconciliation.availabilityChanged.isEmpty {
                return
            }
            var paths = Set(reconciliation.availabilityChanged.map(\.relativePath))
            for id in reconciliation.removed { paths.insert(id.relativePath) }
            for id in reconciliation.renamed.keys { paths.insert(id.relativePath) }
            for id in reconciliation.added { paths.insert(id.relativePath) }
            for id in reconciliation.modified { paths.insert(id.relativePath) }
            for id in reconciliation.renamed.values { paths.insert(id.relativePath) }
            incomingPaths = paths
            needsFull = paths.count > incrementalBatchLimit
        } else {
            incomingPaths = []
            needsFull = true
        }

        if var existing = pendingWorkByLibrary[library.id] {
            existing.library = library
            existing.snapshot = nil
            existing.requiresFullSync = existing.requiresFullSync || needsFull
            if !existing.requiresFullSync {
                existing.dirtyPaths.formUnion(incomingPaths)
                if existing.dirtyPaths.count > incrementalBatchLimit {
                    existing.requiresFullSync = true
                    existing.dirtyPaths.removeAll()
                }
            } else {
                existing.dirtyPaths.removeAll()
            }
            pendingWorkByLibrary[library.id] = existing
        } else {
            pendingWorkByLibrary[library.id] = PendingLibraryWork(
                library: library,
                requiresFullSync: needsFull,
                dirtyPaths: needsFull ? [] : incomingPaths,
                // Queued and coalesced work must observe edits made after the scan.
                snapshot: needsFull && !isRebuilding && !activeLibraryWorkers.contains(library.id) ? snapshot : nil
            )
        }

        // If a rebuild or another drain worker for this library is running, the queued work
        // stays preserved in `pendingWorkByLibrary` and will be drained automatically.
        if isRebuilding || activeLibraryWorkers.contains(library.id) {
            return
        }

        try await drainLibrary(library.id, allowDuringRebuildDrain: false)
    }

    /// Removes a library from the index and discards any queued work for it.
    public func removeLibrary(_ libraryID: UUID) async throws {
        removedLibraryIDs.insert(libraryID)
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
        for libraryID in Array(pendingWorkByLibrary.keys) where !allowedLibraryIDs.contains(libraryID) {
            pendingWorkByLibrary.removeValue(forKey: libraryID)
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
        rebuildGeneration &+= 1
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
                        targetIndex = nil
                        invalidateCorruptIndex()
                        let recreated = try SearchIndex.recreate(databaseURL: databaseURL)
                        self.index = recreated
                        self.openedDatabaseIdentity = LibraryFileSystem.fileIdentity(of: databaseURL)
                        self.didReportInitialRecovery = true
                        let retryLibraries = librariesToBuild.filter { !removedLibraryIDs.contains($0.id) }
                        lastSummary = try await recreated.rebuild(libraries: retryLibraries, onProgress: onProgress)
                        self.requiresRebuildAfterRecovery = false
                    }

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
                        let updatedTotal = await (try? activeIndex.documentCount()) ?? lastSummary.totalIndexedDocuments
                        lastSummary = SearchRebuildSummary(
                            librarySummaries: lastSummary.librarySummaries.filter { !removedLibraryIDs.contains($0.libraryID) },
                            unavailableLibraryIDs: lastSummary.unavailableLibraryIDs.subtracting(removedLibraryIDs),
                            totalIndexedDocuments: updatedTotal
                        )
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

                while true {
                    var drainedAnyLibraryInCycle = false
                    var needsCorruptionRetry = false

                    while !pendingWorkByLibrary.isEmpty && pendingRebuildRequests.isEmpty {
                        let queuedLibraryIDs = Array(pendingWorkByLibrary.keys).sorted { $0.uuidString < $1.uuidString }
                        for libID in queuedLibraryIDs {
                            if !pendingRebuildRequests.isEmpty {
                                break
                            }
                            if removedLibraryIDs.contains(libID) {
                                pendingWorkByLibrary.removeValue(forKey: libID)
                                continue
                            }
                            if activeLibraryWorkers.contains(libID) {
                                await waitForActiveWorker(libID)
                                if !pendingRebuildRequests.isEmpty {
                                    break
                                }
                                if removedLibraryIDs.contains(libID) {
                                    pendingWorkByLibrary.removeValue(forKey: libID)
                                    continue
                                }
                                if pendingWorkByLibrary[libID] == nil {
                                    continue
                                }
                            }

                            do {
                                try await drainLibrary(libID, allowDuringRebuildDrain: true)
                                drainedAnyLibraryInCycle = true
                            } catch let scanError as LibraryScanError {
                                switch scanError {
                                case .folderUnavailable, .notADirectory, .unreadable:
                                    pendingWorkByLibrary.removeValue(forKey: libID)
                                    drainUnavailableIDs.insert(libID)
                                    drainedAnyLibraryInCycle = true
                                case .cancelled:
                                    throw scanError
                                }
                            } catch let dbError as SearchDatabaseError where dbError.isCorruption && drainCorruptionRecoveriesRemaining > 0 {
                                drainCorruptionRecoveriesRemaining -= 1
                                invalidateCorruptIndex()
                                try SearchDatabase.discardCorruptDatabase(at: databaseURL)
                                needsCorruptionRetry = true
                                break
                            }
                        }
                        if needsCorruptionRetry {
                            break
                        }
                    }

                    if needsCorruptionRetry {
                        needsFullRebuildPass = true
                        break
                    }

                    if let coalescedLibraries = consumeCoalescedRebuildLibraries() {
                        latestLibraries = coalescedLibraries
                        needsFullRebuildPass = true
                        break
                    }

                    if drainedAnyLibraryInCycle, let activeIndex = self.index {
                        let updatedTotal = await (try? activeIndex.documentCount()) ?? lastSummary.totalIndexedDocuments
                        if let onRebuildDidRefreshSummary {
                            await onRebuildDidRefreshSummary()
                        }
                        lastSummary = SearchRebuildSummary(
                            librarySummaries: lastSummary.librarySummaries.filter { !removedLibraryIDs.contains($0.libraryID) },
                            unavailableLibraryIDs: drainUnavailableIDs.subtracting(removedLibraryIDs),
                            totalIndexedDocuments: updatedTotal
                        )
                    }

                    // Final synchronous quiescence check: no suspension occurs after this point before `isRebuilding = false`.
                    if let coalescedLibraries = consumeCoalescedRebuildLibraries() {
                        latestLibraries = coalescedLibraries
                        needsFullRebuildPass = true
                        break
                    }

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

            isRunningRebuildPass = false
            isRebuilding = false
            pendingRebuildRequests.removeAll()
            lastRebuildResult = .success(lastSummary)
            resumeRebuildWaiters(with: .success(lastSummary))
            return lastSummary
        } catch {
            isRunningRebuildPass = false
            isRebuilding = false
            pendingRebuildRequests.removeAll()
            pendingWorkByLibrary.removeAll()
            lastRebuildResult = .failure(error)
            resumeRebuildWaiters(with: .failure(error))
            throw error
        }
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
        limit: Int = 100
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
                limit: limit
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

    private func invalidateOpenIndex() {
        self.index = nil
        self.openedDatabaseIdentity = nil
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
            if !activeLibraryWorkers.contains(libraryID) {
                continuation.resume()
                return
            }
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
           currentIdentity == openedDatabaseIdentity {
            // Keep existing live connection and rebuild transactionally without unlinking!
            return existing
        }
        // Database file was deleted/replaced externally or not yet opened: release any stale handle first, then open fresh.
        invalidateOpenIndex()
        return try openIndex().index
    }

    private func drainLibrary(_ libraryID: UUID, allowDuringRebuildDrain: Bool) async throws {
        guard !activeLibraryWorkers.contains(libraryID) else { return }
        activeLibraryWorkers.insert(libraryID)
        defer {
            activeLibraryWorkers.remove(libraryID)
            resumeWorkerWaiters(for: libraryID)
        }

        let startRebuildGeneration = rebuildGeneration

        func shouldContinueDraining() -> Bool {
            if allowDuringRebuildDrain {
                return !isRunningRebuildPass && pendingRebuildRequests.isEmpty
            }
            return !isRebuilding && rebuildGeneration == startRebuildGeneration
        }

        do {
            while shouldContinueDraining(), let work = pendingWorkByLibrary.removeValue(forKey: libraryID) {
                guard !removedLibraryIDs.contains(libraryID) else {
                    pendingWorkByLibrary.removeValue(forKey: libraryID)
                    break
                }
                let activeIndex = try openIndex().index
                if !allowDuringRebuildDrain && requiresRebuildAfterRecovery {
                    throw SearchDatabaseError.recoveryRequired
                }

                if work.requiresFullSync {
                    _ = try await activeIndex.syncLibrary(work.library, snapshot: work.snapshot, onProgress: onProgress)
                    if removedLibraryIDs.contains(libraryID) {
                        pendingWorkByLibrary.removeValue(forKey: libraryID)
                        try? await activeIndex.removeLibrary(libraryID)
                        break
                    }
                } else {
                    for path in work.dirtyPaths.sorted() {
                        if !shouldContinueDraining() {
                            if !removedLibraryIDs.contains(libraryID),
                               isRebuilding || isRunningRebuildPass || !pendingRebuildRequests.isEmpty {
                                // Put remaining work back so it runs right after rebuild completes.
                                var remaining = pendingWorkByLibrary[libraryID] ?? PendingLibraryWork(
                                    library: work.library,
                                    requiresFullSync: true,
                                    dirtyPaths: []
                                )
                                remaining.requiresFullSync = true
                                remaining.dirtyPaths.removeAll()
                                pendingWorkByLibrary[libraryID] = remaining
                            }
                            return
                        }
                        if removedLibraryIDs.contains(libraryID) {
                            pendingWorkByLibrary.removeValue(forKey: libraryID)
                            try? await activeIndex.removeLibrary(libraryID)
                            return
                        }
                        _ = try await activeIndex.syncDocument(relativePath: path, in: work.library)
                        if removedLibraryIDs.contains(libraryID) {
                            pendingWorkByLibrary.removeValue(forKey: libraryID)
                            try? await activeIndex.removeLibrary(libraryID)
                            return
                        }
                    }
                }
                onLibrarySyncCompleted?(libraryID)
            }
        } catch let dbError as SearchDatabaseError where dbError.isCorruption {
            if !requiresRebuildAfterRecovery {
                invalidateOpenIndex()
            }
            if !allowDuringRebuildDrain && !isRebuilding {
                pendingWorkByLibrary.removeValue(forKey: libraryID)
            }
            throw dbError
        } catch {
            if !allowDuringRebuildDrain && !isRebuilding {
                pendingWorkByLibrary.removeValue(forKey: libraryID)
            }
            throw error
        }
    }
}
