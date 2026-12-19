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

// MARK: - Search Index Sync & Rebuild Coordinator

/// Actor that serializes and coalesces per-library incremental syncs and full index rebuilds
/// so rapid watcher bursts or edits arriving during a sync or rebuild are NEVER dropped,
/// overlapping rebuild requests coalesce cleanly, and normal rebuilds run transactionally
/// without unlinking a live SQLite database handle.
public actor SearchIndexCoordinator {
    public nonisolated let databaseURL: URL
    public nonisolated let incrementalBatchLimit: Int

    private struct PendingLibraryWork {
        var library: LibraryRecord
        var requiresFullSync: Bool
        var dirtyPaths: Set<String>
    }

    private var index: SearchIndex?
    private var isRebuilding: Bool = false
    private var pendingRebuildLibraries: [LibraryRecord]?
    private var pendingWorkByLibrary: [UUID: PendingLibraryWork] = [:]
    private var activeLibraryWorkers: Set<UUID> = []
    private var removedLibraryIDs: Set<UUID> = []

    /// Test/diagnostics hook invoked after a library sync finishes.
    private var onLibrarySyncCompleted: (@Sendable (UUID) -> Void)?
    /// Test/diagnostics hook invoked when a rebuild starts (after `isRebuilding` is set).
    private var onRebuildDidStart: (@Sendable () async -> Void)?

    public init(
        databaseURL: URL,
        initialIndex: SearchIndex? = nil,
        incrementalBatchLimit: Int = 20
    ) {
        self.databaseURL = databaseURL
        self.index = initialIndex
        self.incrementalBatchLimit = max(1, incrementalBatchLimit)
    }

    public func setHooks(
        onLibrarySyncCompleted: (@Sendable (UUID) -> Void)? = nil,
        onRebuildDidStart: (@Sendable () async -> Void)? = nil
    ) {
        self.onLibrarySyncCompleted = onLibrarySyncCompleted
        self.onRebuildDidStart = onRebuildDidStart
    }

    /// Opens (or returns the already-opened) `SearchIndex` off the main thread.
    public func openIndex() throws -> (index: SearchIndex, didRecoverFromCorruption: Bool) {
        if let index {
            return (index, false)
        }
        let opened = try SearchIndex(databaseURL: databaseURL)
        self.index = opened
        return (opened, opened.didRecoverFromCorruption)
    }

    public func currentIndex() -> SearchIndex? {
        index
    }

    public func hasPendingWork(for libraryID: UUID? = nil) -> Bool {
        if let libraryID {
            return pendingWorkByLibrary[libraryID] != nil || activeLibraryWorkers.contains(libraryID)
        }
        return isRebuilding || pendingRebuildLibraries != nil || !pendingWorkByLibrary.isEmpty || !activeLibraryWorkers.isEmpty
    }

    /// Enqueues an incremental or full sync for `library`.
    /// Merges dirty paths and `requiresFullSync` with any already-queued work so events arriving
    /// during an active sync or rebuild are never dropped.
    public func enqueueSync(
        for library: LibraryRecord,
        reconciliation: LibraryReconciliation?,
        forceFullSync: Bool
    ) async throws {
        removedLibraryIDs.remove(library.id)

        let incomingPaths: Set<String>
        let needsFull: Bool
        if forceFullSync || reconciliation == nil {
            incomingPaths = []
            needsFull = true
        } else if let reconciliation {
            if !reconciliation.hasChanges {
                return
            }
            var paths = Set<String>()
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
                dirtyPaths: needsFull ? [] : incomingPaths
            )
        }

        // If a rebuild or another drain worker for this library is running, the queued work
        // stays preserved in `pendingWorkByLibrary` and will be drained automatically.
        if isRebuilding || activeLibraryWorkers.contains(library.id) {
            return
        }

        try await drainLibrary(library.id)
    }

    /// Removes a library from the index and discards any queued work for it.
    public func removeLibrary(_ libraryID: UUID) async throws {
        removedLibraryIDs.insert(libraryID)
        pendingWorkByLibrary.removeValue(forKey: libraryID)
        let (activeIndex, _) = try openIndex()
        try await activeIndex.removeLibrary(libraryID)
    }

    /// Prunes indexed documents belonging to libraries outside `allowedLibraryIDs`.
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) async throws {
        let (activeIndex, _) = try openIndex()
        try await activeIndex.pruneLibraries(keeping: allowedLibraryIDs)
    }

    /// Runs a transactional rebuild across `libraries` without unlinking the live SQLite database
    /// (unless the file is missing or corrupted, in which case the live handle is released first).
    /// Overlapping rebuild requests are coalesced rather than running concurrently, and any
    /// watcher syncs enqueued during the rebuild are drained immediately afterward.
    @discardableResult
    public func rebuild(libraries: [LibraryRecord]) async throws -> SearchRebuildSummary {
        if isRebuilding {
            pendingRebuildLibraries = libraries
            // Wait until the active rebuild (and any coalesced follow-up) finishes.
            while isRebuilding {
                await Task.yield()
                try? await Task.sleep(for: .milliseconds(10))
            }
            let (activeIndex, _) = try openIndex()
            let total = (try? await activeIndex.documentCount()) ?? 0
            return SearchRebuildSummary(
                librarySummaries: [],
                unavailableLibraryIDs: [],
                totalIndexedDocuments: total
            )
        }

        isRebuilding = true
        defer { isRebuilding = false }

        var latestLibraries = libraries
        var lastSummary = SearchRebuildSummary(
            librarySummaries: [],
            unavailableLibraryIDs: [],
            totalIndexedDocuments: 0
        )

        while true {
            pendingRebuildLibraries = nil

            // Notify hook (used in tests to inject file changes mid-rebuild).
            if let onRebuildDidStart {
                await onRebuildDidStart()
            }

            let targetIndex = try prepareIndexForTransactionalRebuild()
            do {
                lastSummary = try await targetIndex.rebuild(libraries: latestLibraries)
            } catch let dbError as SearchDatabaseError where dbError.isCorruption {
                // Only unlink & recreate when SQLite actually reports corruption, releasing the live handle first.
                self.index = nil
                let recreated = try SearchIndex.recreate(databaseURL: databaseURL)
                self.index = recreated
                lastSummary = try await recreated.rebuild(libraries: latestLibraries)
            }

            if let coalescedLibraries = pendingRebuildLibraries {
                latestLibraries = coalescedLibraries
                continue
            }
            break
        }

        // Drain any per-library syncs that arrived while the rebuild was executing!
        let interruptedLibraryIDs = Array(pendingWorkByLibrary.keys).sorted { $0.uuidString < $1.uuidString }
        for libID in interruptedLibraryIDs {
            if !removedLibraryIDs.contains(libID) {
                try await drainLibrary(libID)
            } else {
                pendingWorkByLibrary.removeValue(forKey: libID)
            }
        }

        return lastSummary
    }

    public func searchWithSnippets(
        _ query: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil,
        limit: Int = 100
    ) async throws -> [SearchSnippetResult] {
        let (activeIndex, _) = try openIndex()
        return try await activeIndex.searchWithSnippets(
            query,
            in: libraries,
            allowedLibraryIDs: allowedLibraryIDs,
            limit: limit
        )
    }

    public func backlinks(
        libraryID: UUID,
        relativePath: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil
    ) async throws -> [SearchResult] {
        let (activeIndex, _) = try openIndex()
        return try await activeIndex.backlinks(
            libraryID: libraryID,
            relativePath: relativePath,
            in: libraries,
            allowedLibraryIDs: allowedLibraryIDs
        )
    }

    // MARK: - Private Helpers

    private func prepareIndexForTransactionalRebuild() throws -> SearchIndex {
        let dbExists = FileManager.default.fileExists(atPath: databaseURL.path)
        if let existing = index, dbExists {
            // Keep existing live connection and rebuild transactionally without unlinking!
            return existing
        }
        // Database file was deleted externally or not yet opened: release any stale handle first, then open fresh.
        self.index = nil
        let fresh = try SearchIndex(databaseURL: databaseURL)
        self.index = fresh
        return fresh
    }

    private func drainLibrary(_ libraryID: UUID) async throws {
        guard !activeLibraryWorkers.contains(libraryID) else { return }
        activeLibraryWorkers.insert(libraryID)
        defer { activeLibraryWorkers.remove(libraryID) }

        while !isRebuilding, let work = pendingWorkByLibrary.removeValue(forKey: libraryID) {
            guard !removedLibraryIDs.contains(libraryID) else { break }
            let (activeIndex, _) = try openIndex()

            if work.requiresFullSync {
                _ = try await activeIndex.syncLibrary(work.library)
            } else {
                for path in work.dirtyPaths.sorted() {
                    if isRebuilding {
                        // Put remaining work back so it runs right after rebuild completes.
                        var remaining = pendingWorkByLibrary[libraryID] ?? PendingLibraryWork(
                            library: work.library,
                            requiresFullSync: true,
                            dirtyPaths: []
                        )
                        remaining.requiresFullSync = true
                        pendingWorkByLibrary[libraryID] = remaining
                        return
                    }
                    guard !removedLibraryIDs.contains(libraryID) else { break }
                    _ = try await activeIndex.syncDocument(relativePath: path, in: work.library)
                }
            }
            onLibrarySyncCompleted?(libraryID)
        }
    }
}
