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
        let docs = snapshot.sortedItems.compactMap { item -> ReviewSnapshotDocument? in
            guard let docSnapshot = snapshot.documents[item.id] else { return nil }
            return ReviewSnapshotDocument(
                id: item.id,
                title: item.title,
                format: item.format,
                contentRevision: docSnapshot.revision,
                fileSize: item.fileSize,
                modifiedAt: item.modifiedAt,
                filesystemIdentity: docSnapshot.filesystemIdentity
            )
        }

        let renames: [DocumentID: DocumentID]
        if let reconciliation, reconciliation.libraryID == snapshot.libraryID {
            renames = reconciliation.renamed
        } else {
            renames = [:]
        }

        return ReviewLibrarySnapshot(
            libraryID: snapshot.libraryID,
            documents: docs,
            renames: renames,
            excludedDocumentIDs: [],
            activeExclusions: activeExclusions,
            capturedAt: snapshot.capturedAt
        )
    }
}

// MARK: - Durable ReviewDocumentState -> Presentation Row Adapter

/// Maps durable `ReviewDocumentState` records from `ReviewInboxStore` into themed
/// `ReviewInboxRowItem` presentation models while keeping per-revision reading and
/// inbox review strictly independent.
public enum ReviewInboxPresentationAdapter {
    /// Converts `ReviewInboxStore` documents into presentation rows.
    /// Silent baseline documents (`status == .baseline`) and non-present records are omitted
    /// from the active inbox list.
    public static func makeRowItems(
        from states: [ReviewDocumentState],
        libraryNamesByID: [UUID: String]
    ) -> [ReviewInboxRowItem] {
        let inboxStates = states.filter { state in
            state.presence == .present && state.status != .baseline
        }

        var fileNameCounts: [String: Int] = [:]
        for state in inboxStates {
            fileNameCounts[state.id.fileName.lowercased(), default: 0] += 1
        }

        return inboxStates.map { state in
            let revisionState = makeRevisionState(from: state)
            let changeKind = makeChangeKind(from: state)
            let libraryName = libraryNamesByID[state.id.libraryID] ?? "Library"
            let isDuplicate = (fileNameCounts[state.id.fileName.lowercased()] ?? 0) > 1

            return ReviewInboxRowItem(
                id: "\(state.id.libraryID.uuidString)::\(state.id.relativePath)::\(state.currentRevision)::\(state.revisionGeneration)",
                documentID: state.id,
                title: state.title,
                fileName: state.id.fileName,
                relativePath: state.id.relativePath,
                libraryName: libraryName,
                format: state.format,
                revisionState: revisionState,
                changeKind: changeKind,
                revisionLabel: shortRevisionLabel(state.currentRevision),
                changeSummary: makeChangeSummary(from: state),
                detectedAt: state.lastChangedAt ?? state.firstSeenAt,
                isDuplicateFileName: isDuplicate
            )
        }
    }

    public static func makeRevisionState(from state: ReviewDocumentState) -> ReviewInboxRevisionState {
        // Guard against content-revert cases where `lastReadRevision == currentRevision`
        // across different `revisionGeneration` values: `isCurrentRevisionRead` and
        // `isCurrentRevisionReviewed` from `ReviewDocumentState` are authoritative.
        let effectiveLastReadID: String? = {
            if state.isCurrentRevisionRead {
                return state.currentRevision
            }
            guard let prior = state.lastReadRevision else { return nil }
            return prior == state.currentRevision ? "\(prior)#prior-read" : prior
        }()

        let effectiveLastReviewedID: String? = {
            if state.isCurrentRevisionReviewed {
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
        case nil:
            return .modified
        }
    }

    private static func makeChangeSummary(from state: ReviewDocumentState) -> String? {
        if let renamedFrom = state.renamedFrom, renamedFrom.relativePath != state.id.relativePath {
            if state.inboxReason == .changed {
                return "Renamed from \(renamedFrom.relativePath) and updated"
            }
            return "Renamed from \(renamedFrom.relativePath)"
        }
        switch state.inboxReason {
        case .newDocument:
            return "New document added after baseline"
        case .recreated:
            return "Recreated after previous removal"
        case .changed:
            if state.hasChangesSinceLastRead {
                return state.canDiffSinceLastRead
                    ? "Changed since last read · diff available"
                    : "Changed since last read"
            }
            if state.lastReviewedRevision != nil && !state.isCurrentRevisionReviewed {
                return "Updated since last inbox review"
            }
            return "Updated on disk"
        case nil:
            return nil
        }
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

        return results.map { result in
            let docID = result.documentID
            let fileName = docID.fileName
            let isDuplicate = (fileNameCounts[fileName.lowercased()] ?? 0) > 1
            let title = result.title.trimmingCharacters(in: .whitespacesAndNewlines)

            return BacklinkRowItem(
                id: "\(docID.libraryID.uuidString)::\(docID.relativePath)",
                sourceDocumentID: docID,
                sourceTitle: title.isEmpty ? fileName : title,
                sourceFileName: fileName,
                sourceRelativePath: docID.relativePath,
                libraryName: libraryNamesByID[docID.libraryID] ?? "Library",
                sourceFormat: docID.format,
                linkText: nil,
                contextSnippet: nil,
                sourceHeading: nil,
                sourceHeadingSlug: nil,
                occurrenceCount: 1,
                isCrossLibrary: docID.libraryID != targetLibraryID,
                isDuplicateFileName: isDuplicate
            )
        }
    }
}
