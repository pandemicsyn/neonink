import Foundation

public struct SearchSyncSummary: Sendable, Equatable {
    public let libraryID: UUID
    public let indexedCount: Int
    public let unchangedCount: Int
    public let deletedCount: Int
    public let skippedCount: Int
    public let totalIndexedInLibrary: Int

    public init(
        libraryID: UUID,
        indexedCount: Int,
        unchangedCount: Int,
        deletedCount: Int,
        skippedCount: Int,
        totalIndexedInLibrary: Int
    ) {
        self.libraryID = libraryID
        self.indexedCount = indexedCount
        self.unchangedCount = unchangedCount
        self.deletedCount = deletedCount
        self.skippedCount = skippedCount
        self.totalIndexedInLibrary = totalIndexedInLibrary
    }
}

public struct SearchRebuildSummary: Sendable, Equatable {
    public let librarySummaries: [SearchSyncSummary]
    public let unavailableLibraryIDs: Set<UUID>
    public let totalIndexedDocuments: Int

    public init(
        librarySummaries: [SearchSyncSummary],
        unavailableLibraryIDs: Set<UUID>,
        totalIndexedDocuments: Int
    ) {
        self.librarySummaries = librarySummaries
        self.unavailableLibraryIDs = unavailableLibraryIDs
        self.totalIndexedDocuments = totalIndexedDocuments
    }
}

private enum BoundedDocumentReader {
    struct LoadedSource {
        let source: String
        let revisionData: Data
        let isTruncatedExcerpt: Bool
        let fileSizeBytes: Int64
        var scannedRevision: String?
        var currentModification: Date?
    }

    enum Source {
        case unchanged
        case loaded(LoadedSource)
    }

    static func read(
        fileURL: URL,
        maxFileBytes: Int,
        scanned: DocumentSnapshot? = nil,
        matching indexed: SearchIndex.IndexedDocument? = nil,
        onRead: () -> Void = {}
    ) -> Source? {
        try? ICloudDrive.withoutMaterializing {
            guard ICloudDrive.current.metadata(at: fileURL).isLocal else { return nil }
            return readLocal(fileURL, maxFileBytes: maxFileBytes, scanned: scanned, indexed: indexed, onRead: onRead)
        }
    }

    private static func readLocal(
        _ fileURL: URL, maxFileBytes: Int, scanned: DocumentSnapshot?, indexed: SearchIndex.IndexedDocument?,
        onRead: () -> Void
    ) -> Source? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }
        return try? read(handle: handle, maxFileBytes: maxFileBytes, scanned: scanned, indexed: indexed, onRead: onRead)
    }

    static func read(
        handle: FileHandle, maxFileBytes: Int, scanned: DocumentSnapshot?, indexed: SearchIndex.IndexedDocument?,
        onRead: () -> Void
    ) throws -> Source? {
        // Search runs asynchronously after the scan. Never attach an old hash to
        // different bytes if an editor saved or replaced the document in between.
        let verified = scanned.flatMap { document -> DocumentSnapshot? in
            guard document.fileVersion?.hasWriteGeneration == true,
                  DocumentFileStat.read(handle.fileDescriptor)?.matches(document) == true else { return nil }
            return document
        }
        if let verified, indexed?.matches(verified, maxFileBytes: maxFileBytes) == true {
            return .unchanged
        }
        onRead()
        guard var loaded = try read(handle: handle, maxFileBytes: maxFileBytes) else { return nil }
        let current = scanned == nil ? nil : DocumentFileStat.read(handle.fileDescriptor)
        if let verified, verified.item.fileSize == loaded.fileSizeBytes, current?.matches(verified) == true {
            loaded.scannedRevision = verified.revision
        } else if scanned != nil {
            // The scanner's date belongs to the old bytes too. A full pass may be reading a
            // newer save, including a revert to the exact revision already in SQLite.
            loaded.currentModification = current?.version.modifiedAt
        }
        return .loaded(loaded)
    }

    private static func read(handle: FileHandle, maxFileBytes: Int) throws -> LoadedSource? {
        let rawSize = try handle.seekToEnd()
        let fileSize = Int64(rawSize)
        try handle.seek(toOffset: 0)

        let effectiveExcerptBytes = max(0, min(maxFileBytes, DocumentLoader.fallbackExcerptBytes))

        if rawSize > UInt64(maxFileBytes) {
            let excerpt = try handle.read(upToCount: effectiveExcerptBytes) ?? Data()
            guard excerpt.count == effectiveExcerptBytes, let decoded = decodeUTF8Prefix(excerpt) else {
                return nil
            }
            var revisionBytes = Data("excerpt:\(fileSize):".utf8)
            revisionBytes.append(excerpt)
            return LoadedSource(
                source: decoded,
                revisionData: revisionBytes,
                isTruncatedExcerpt: true,
                fileSizeBytes: fileSize
            )
        }

        let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        if data.count > maxFileBytes {
            let excerpt = Data(data.prefix(effectiveExcerptBytes))
            guard let decoded = decodeUTF8Prefix(excerpt) else {
                return nil
            }
            var revisionBytes = Data("excerpt:\(data.count):".utf8)
            revisionBytes.append(excerpt)
            return LoadedSource(
                source: decoded,
                revisionData: revisionBytes,
                isTruncatedExcerpt: true,
                fileSizeBytes: Int64(data.count)
            )
        }

        guard let decoded = String(data: data, encoding: .utf8) else {
            return nil
        }
        return LoadedSource(
            source: decoded,
            revisionData: data,
            isTruncatedExcerpt: false,
            fileSizeBytes: Int64(data.count)
        )
    }

    /// Decodes a bounded byte prefix as valid UTF-8, trimming up to 3 trailing bytes if a
    /// multi-byte UTF-8 sequence was cut at the buffer boundary. Returns `nil` for binary/invalid UTF-8.
    private static func decodeUTF8Prefix(_ data: Data) -> String? {
        if let exact = String(data: data, encoding: .utf8) {
            return exact
        }
        let maxTrim = min(3, data.count)
        for trim in 1...maxTrim {
            let candidate = data.prefix(data.count - trim)
            if let decoded = String(data: candidate, encoding: .utf8) {
                return decoded
            }
        }
        return nil
    }
}

/// Workers only see the immutable inventory and the rows read at the start
/// of the transaction. No SQLite handle or mutable index state crosses threads.
private struct SearchDocumentPreparation: Sendable {
    enum Result: Sendable {
        case unavailable
        case unchanged(excerptSource: String? = nil, currentModification: Date? = nil)
        case replace(SearchRecord, excerptSource: String?)
    }

    let library: LibraryRecord
    let root: URL
    let paths: Set<String>
    let inventory: [DocumentID: DocumentSnapshot]?
    let existing: [String: SearchIndex.IndexedDocument]
    let maxFileBytes: Int
    let forceReindex: Bool
    let revisionProvider: (@Sendable (DocumentItem, Data) -> String)?
    let activity: (@Sendable (SearchIndex.SyncActivity) -> Void)?
    let replacements: SearchReplacementBatch?

    func prepare(_ item: DocumentItem) throws -> Result {
        let path = item.relativePath
        let stored = existing[path]
        let source: BoundedDocumentReader.Source?
        if let replacements {
            source = try replacements.withFile(at: path) { handle in
                try BoundedDocumentReader.read(
                    handle: handle, maxFileBytes: maxFileBytes, scanned: inventory?[item.id], indexed: stored,
                    onRead: { activity?(.read(path)) }
                )
            }
        } else {
            guard let fileURL = LibraryFileSystem.resolveDocumentURL(relativePath: path, in: root),
                  fileURL.path == root.appendingPathComponent(path, isDirectory: false).path else { return .unavailable }
            source = BoundedDocumentReader.read(
                fileURL: fileURL, maxFileBytes: maxFileBytes, scanned: inventory?[item.id],
                matching: forceReindex ? nil : stored, onRead: { activity?(.read(path)) }
            )
        }
        guard let source else { return .unavailable }
        guard case .loaded(let loaded) = source else { return .unchanged() }
        if replacements != nil, loaded.fileSizeBytes != item.fileSize { throw SearchReplacementBatch.NeedsDiscovery() }

        let revision: String
        if let revisionProvider {
            revision = revisionProvider(item, loaded.revisionData)
        } else if !loaded.isTruncatedExcerpt, let verified = loaded.scannedRevision {
            revision = verified
        } else {
            activity?(.hash(path))
            revision = DocumentRevisionHasher.sha256Hex(data: loaded.revisionData)
        }

        let excerptSource = loaded.isTruncatedExcerpt ? loaded.scannedRevision : nil
        if !forceReindex, stored?.revision == revision {
            return .unchanged(excerptSource: excerptSource, currentModification: loaded.currentModification)
        }
        var record = SearchRecord.make(
            item: item, library: library, revision: revision,
            source: loaded.source, discoveredPaths: paths, truncated: loaded.isTruncatedExcerpt
        )
        if let current = loaded.currentModification { record.modifiedAt = current }
        return .replace(record, excerptSource: excerptSource)
    }
}

public extension SearchIndex {
    /// Whether a note passes the rest of `query` now that all of its tasks are checked.
    func finishedTasks(_ query: String, document: DocumentID, in library: LibraryRecord, time: SearchTime) throws -> Bool {
        guard try matchesWithoutTasks(query, document: document, time: time) else { return false }
        // The index records only unfinished tasks. Read the note to tell a checked list from a deleted one.
        guard let url = LibraryFileSystem.resolveDocumentURL(relativePath: document.relativePath, in: library.rootURL),
              case .loaded(let loaded)? = BoundedDocumentReader.read(fileURL: url, maxFileBytes: DocumentLoader.defaultMaxRenderBytes) else { return false }
        return MarkdownRecordExtractor.hasCheckedTask(loaded.source)
    }

    /// Incrementally updates or deletes a single document inside `library`, converging backlinks
    /// from unchanged referring documents when target membership changes (appears, disappears,
    /// moves, or is excluded/reincluded) without reparsing referring documents.
    ///
    /// Returns `true` if the document was inserted/updated, or `false` if it was unchanged,
    /// skipped, excluded, or deleted.
    @discardableResult
    func syncDocument(
        relativePath: String,
        in library: LibraryRecord,
        maxFileBytes: Int = DocumentLoader.defaultMaxRenderBytes,
        forceReindex: Bool = false,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)? = nil
    ) throws -> Bool {
        synchronizedLibraries[library.id] = nil
        let normalizedInputPath = normalizeRelativePath(relativePath)

        func deleteAndRefreshBacklinks(_ targetPath: String) throws -> Bool {
            try performTransaction {
                try eraseInTransaction(libraryID: library.id, relativePath: targetPath)
                if targetPath != relativePath {
                    try eraseInTransaction(libraryID: library.id, relativePath: relativePath)
                }
                try refreshBacklinksInTransaction(
                    in: library,
                    changedTargetPaths: Set([targetPath, relativePath].filter { !$0.isEmpty }),
                    excludingSourcePaths: []
                )
            }
            return false
        }

        if SearchExclusions.isExcluded(relativePath: normalizedInputPath, in: library) {
            return try deleteAndRefreshBacklinks(normalizedInputPath)
        }

        let ext = (normalizedInputPath as NSString).pathExtension
        guard let format = DocumentFormat.from(fileExtension: ext) else {
            return try deleteAndRefreshBacklinks(normalizedInputPath)
        }

        // Match `LibraryFileSystem.scanLibrary`: never index symbolic links directly.
        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        let directCandidateURL = canonicalRoot.appendingPathComponent(normalizedInputPath).standardizedFileURL
        guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: directCandidateURL) else {
            return try deleteAndRefreshBacklinks(normalizedInputPath)
        }
        if let directValues = try? directCandidateURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
           directValues.isSymbolicLink == true {
            return try deleteAndRefreshBacklinks(normalizedInputPath)
        }

        guard let fileURL = LibraryFileSystem.resolveDocumentURL(
            relativePath: normalizedInputPath,
            in: library.rootURL
        ) else {
            return try deleteAndRefreshBacklinks(normalizedInputPath)
        }

        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey])
        if values?.isSymbolicLink == true {
            return try deleteAndRefreshBacklinks(normalizedInputPath)
        }

        let canonicalPath = LibraryFileSystem.relativePath(from: library.rootURL, to: fileURL) ?? normalizedInputPath
        if SearchExclusions.isExcluded(relativePath: canonicalPath, in: library) {
            return try deleteAndRefreshBacklinks(canonicalPath)
        }

        guard case .loaded(let loaded)? = BoundedDocumentReader.read(fileURL: fileURL, maxFileBytes: maxFileBytes) else {
            return try deleteAndRefreshBacklinks(canonicalPath)
        }

        let docID = DocumentID(libraryID: library.id, relativePath: canonicalPath)
        let fileName = docID.fileName
        let stem = (fileName as NSString).deletingPathExtension
        let item = DocumentItem(
            id: docID,
            title: stem.isEmpty ? fileName : stem,
            fileName: fileName,
            relativePath: canonicalPath,
            directoryPath: docID.directoryPath,
            format: format,
            fileSize: loaded.fileSizeBytes,
            modifiedAt: values?.contentModificationDate
        )

        let revision = revisionProvider?(item, loaded.revisionData)
            ?? DocumentRevisionHasher.sha256Hex(data: loaded.revisionData)

        let existingRevision = try indexedRevision(libraryID: library.id, relativePath: canonicalPath)
        if !forceReindex, existingRevision == revision {
            try updateModification(item.id, to: item.modifiedAt)
            return false
        }

        let extracted = SearchRecord.make(
            item: item,
            library: library,
            revision: revision,
            source: loaded.source, discoveredPaths: [], truncated: loaded.isTruncatedExcerpt
        )
        let wasNewlyAdded = (existingRevision == nil)

        try performTransaction {
            try replaceInTransaction(extracted)
            if wasNewlyAdded || forceReindex {
                try refreshBacklinksInTransaction(
                    in: library,
                    changedTargetPaths: [canonicalPath],
                    excludingSourcePaths: [canonicalPath]
                )
            }
        }
        return true
    }

    /// Called once for a coalesced unit of work. A nil path set means membership needs verification.
    /// Queued work keeps its dirty paths and root identity, but always reads the current files.
    internal func syncChanges(
        in library: LibraryRecord, replacing paths: Set<String>?, snapshot: LibrarySnapshot?,
        expectedRoot: FilesystemIdentity?, batchLimit: Int, onProgress: SearchIndexProgress.Handler?
    ) throws {
        if Task.isCancelled { throw LibraryScanError.cancelled }
        let previous = synchronizedLibraries[library.id]
        // Preserve a verified root even for a queued legacy registration without a snapshot.
        let priorRoot = library.rootIdentity == nil && previous?.rootPath == library.rootPath ? previous?.root : nil
        let root = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: expectedRoot ?? priorRoot)
        var boundLibrary = library
        if boundLibrary.rootIdentity == nil { boundLibrary.rootIdentity = LibraryRootIdentity(filesystemIdentity: root) }
        let fresh = snapshot.flatMap { scan -> LibrarySnapshot? in
            guard scan.libraryID == library.id, scan.scannedExclusions == library.exclusions,
                  scan.scannedRootIdentity == root,
                  scan.rootPath == LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).path,
                  previous.map({ scan.capturedAt >= $0.synchronizedAt }) ?? true else { return nil }
            return scan
        }
        guard let paths, var coverage = previous, coverage.root == root,
              coverage.rootPath == library.rootPath, coverage.exclusions == library.exclusions,
              SearchLibraryCoverage.prefersBatch(changes: paths.count, documents: coverage.documentCount,
                                                 hasSnapshot: fresh != nil, limit: batchLimit),
              snapshot == nil || fresh != nil,
              fresh.map({ $0.documents.count == coverage.documentCount && !$0.isICloudDrive &&
                      $0.pendingPaths.isEmpty && $0.unlistedFolders.isEmpty }) ?? true else {
            _ = try syncLibrary(boundLibrary, snapshot: fresh, onProgress: onProgress)
            return
        }

        do {
            guard let pinned = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity) else {
                throw SearchReplacementBatch.NeedsDiscovery()
            }
            defer { pinned.close() }
            guard PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: pinned.fd)?.filesystemIdentity == root else {
                throw LibraryScanError.folderUnavailable(library.rootPath)
            }
            let batch = try SearchReplacementBatch(
                paths: paths, library: library, root: pinned, coverage: coverage, snapshot: fresh
            )
            var progress = SearchIndexProgressReporter(onProgress)
            defer { progress.finish() }
            try performTransaction {
                _ = try indexDocuments(
                    batch.items, in: library, inventory: fresh?.documents,
                    maxFileBytes: DocumentLoader.defaultMaxRenderBytes, forceReindex: false,
                    progress: &progress, revisionProvider: nil, replacements: batch
                )
                try batch.verifyBeforeCommit()
                _ = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: root)
                if Task.isCancelled { throw LibraryScanError.cancelled }
            }
            coverage.synchronizedAt = Date()
            synchronizedLibraries[library.id] = coverage
        } catch is SearchReplacementBatch.NeedsDiscovery {
            // Something changed since discovery. Never treat the old inventory as authoritative.
            _ = try syncLibrary(boundLibrary, onProgress: onProgress)
        }
    }

    /// Incrementally synchronizes one connected library against its current files and exclusions.
    /// - A fresh scanner snapshot supplies the inventory and whole-file revisions on launch.
    /// - Prepares bounded batches of changed files and commits in a single SQLite transaction.
    /// - Skips parsing unchanged documents whose revision matches the indexed revision (unless `forceReindex` is true).
    /// - Removes deleted or newly excluded documents and converges backlinks for unchanged referring
    ///   documents whose targets appeared, disappeared, moved, or changed exclusion status.
    func syncLibrary(
        _ library: LibraryRecord,
        snapshot: LibrarySnapshot? = nil,
        maxFileBytes: Int = DocumentLoader.defaultMaxRenderBytes,
        forceReindex: Bool = false,
        onProgress: SearchIndexProgress.Handler? = nil,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)? = nil
    ) throws -> SearchSyncSummary {
        let rootIdentity = try SearchLibraryCoverage.verifiedRoot(of: library)
        var progress = SearchIndexProgressReporter(onProgress)
        defer { progress.finish() }
        let inventory: LibrarySnapshot?
        let allowedItems: [DocumentItem]
        if let snapshot, !forceReindex, revisionProvider == nil,
           maxFileBytes == DocumentLoader.defaultMaxRenderBytes,
           snapshot.libraryID == library.id, snapshot.scannedExclusions == library.exclusions,
           let root = snapshot.scannedRootIdentity {
            // The library can be disconnected or replaced while waiting for the index.
            guard snapshot.rootPath == LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).path,
                  root == rootIdentity else {
                throw LibraryScanError.folderUnavailable(library.rootPath)
            }
            inventory = snapshot
            allowedItems = snapshot.documents.values.map(\.item)
        } else {
            inventory = nil
            allowedItems = try LibraryFileSystem.scanLibrary(library).get().filter {
                !$0.isCloudOnly && !SearchExclusions.isExcluded(relativePath: $0.relativePath, in: library)
            }
        }
        let committed = try performTransaction {
            let summary = try indexDocuments(
                allowedItems, in: library, inventory: inventory?.documents,
                maxFileBytes: maxFileBytes, forceReindex: forceReindex,
                progress: &progress, revisionProvider: revisionProvider
            )
            // A folder can be unmounted or replaced while the workers are running.
            // Roll back the whole snapshot instead of committing a partial library.
            _ = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: rootIdentity)
            if Task.isCancelled { throw LibraryScanError.cancelled }
            return summary
        }
        if revisionProvider == nil, maxFileBytes == DocumentLoader.defaultMaxRenderBytes {
            synchronizedLibraries[library.id] = SearchLibraryCoverage(
                library: library, root: rootIdentity, documentCount: committed.totalIndexedInLibrary
            )
        } else {
            synchronizedLibraries[library.id] = nil
        }
        return committed
    }

    private func indexDocuments(
        _ items: [DocumentItem], in library: LibraryRecord,
        inventory: [DocumentID: DocumentSnapshot]?,
        maxFileBytes: Int, forceReindex: Bool,
        progress: inout SearchIndexProgressReporter,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)?,
        replacements: SearchReplacementBatch? = nil
    ) throws -> SearchSyncSummary {
        progress.update(libraryID: library.id, completed: 0, total: items.count)
        let paths = Set(items.map(\.relativePath))
        let existing = try indexedDocuments(for: library.id, paths: replacements == nil ? nil : items.map(\.relativePath))
        onSyncMetadataRead?(existing.count)
        if replacements != nil, existing.count != paths.count { throw SearchReplacementBatch.NeedsDiscovery() }
        let preparation = SearchDocumentPreparation(
            library: library, root: LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL),
            paths: paths, inventory: inventory, existing: existing,
            maxFileBytes: maxFileBytes, forceReindex: forceReindex,
            revisionProvider: revisionProvider, activity: onSyncActivity, replacements: replacements
        )
        var changedMembership = Set(existing.keys).subtracting(paths)
        var upserted = Set<String>()
        var unavailable = Set<String>()
        var deleted = changedMembership.count
        var unchanged = 0

        for path in changedMembership.sorted() {
            try eraseInTransaction(libraryID: library.id, relativePath: path)
        }

        var completed = 0
        try SearchDocumentBatches.process(
            items, serial: revisionProvider != nil, prepare: { item in Result { try preparation.prepare(item) } }
        ) { item, result in
            let path = item.relativePath
            switch try result.get() {
            case .unavailable:
                if replacements != nil { throw SearchReplacementBatch.NeedsDiscovery() }
                unavailable.insert(path)
                if existing[path] != nil {
                    try eraseInTransaction(libraryID: library.id, relativePath: path)
                    deleted += 1
                }
            case .unchanged(let source, let current):
                let modified = current ?? item.modifiedAt
                if existing[path]?.modified != SQLiteBinding.seconds(modified) {
                    try updateModification(item.id, to: modified)
                }
                unchanged += 1
                if let source { try setExcerptSourceRevision(source, for: item.id) }
            case .replace(let record, let source):
                try replaceInTransaction(record)
                if let source { try setExcerptSourceRevision(source, for: item.id) }
                upserted.insert(path)
                if existing[path] == nil { changedMembership.insert(path) }
            }
            completed += 1
            progress.update(libraryID: library.id, completed: completed, total: items.count)
        }

        if unchanged > 0, !changedMembership.isEmpty {
            try refreshBacklinksInTransaction(
                in: library, changedTargetPaths: changedMembership, excludingSourcePaths: upserted
            )
        }
        // A target may have disappeared since discovery. Recheck even freshly
        // extracted sources that matched it in the inventory.
        if !unavailable.isEmpty {
            try refreshBacklinksInTransaction(
                in: library, changedTargetPaths: unavailable, excludingSourcePaths: []
            )
        }
        if Task.isCancelled { throw LibraryScanError.cancelled }
        return SearchSyncSummary(
            libraryID: library.id, indexedCount: upserted.count, unchangedCount: unchanged,
            deletedCount: deleted, skippedCount: unavailable.count,
            totalIndexedInLibrary: try replacements?.documentCount ?? documentCount(for: library.id)
        )
    }

    /// Rebuilds the entire search index from scratch across all currently available libraries.
    /// Processes bounded batches inside a single atomic SQLite transaction so large
    /// libraries do not accumulate all document bodies in memory, while rolling back cleanly
    /// if any write or cancellation error occurs.
    ///
    /// Unavailable (disconnected) libraries are reported in `unavailableLibraryIDs` rather than failing the rebuild.
    func rebuild(
        libraries: [LibraryRecord],
        maxFileBytes: Int = DocumentLoader.defaultMaxRenderBytes,
        onProgress: SearchIndexProgress.Handler? = nil,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)? = nil
    ) throws -> SearchRebuildSummary {
        var progress = SearchIndexProgressReporter(onProgress)
        defer { progress.finish() }
        var summaries: [SearchSyncSummary] = []
        var unavailable = Set<UUID>()
        var totalIndexedDocuments = 0
        var coverage: [UUID: SearchLibraryCoverage] = [:]

        try performRebuild {
            for library in libraries {
                if Task.isCancelled {
                    throw LibraryScanError.cancelled
                }
                guard LibraryFileSystem.isDirectoryAvailable(library.rootURL),
                      let root = try? SearchLibraryCoverage.verifiedRoot(of: library) else {
                    unavailable.insert(library.id)
                    continue
                }

                let scannedItems: [DocumentItem]
                switch LibraryFileSystem.scanLibrary(library) {
                case .success(let items):
                    scannedItems = items
                case .failure(.folderUnavailable), .failure(.notADirectory), .failure(.unreadable):
                    unavailable.insert(library.id)
                    continue
                case .failure(let error):
                    throw error
                }

                let allowedItems = scannedItems.filter {
                    !$0.isCloudOnly && !SearchExclusions.isExcluded(relativePath: $0.relativePath, in: library)
                }

                let summary = try indexDocuments(
                    allowedItems, in: library, inventory: nil,
                    maxFileBytes: maxFileBytes, forceReindex: true,
                    progress: &progress, revisionProvider: revisionProvider
                )
                _ = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: root)
                summaries.append(summary)
                if revisionProvider == nil, maxFileBytes == DocumentLoader.defaultMaxRenderBytes {
                    coverage[library.id] = SearchLibraryCoverage(
                        library: library, root: root, documentCount: summary.totalIndexedInLibrary
                    )
                }
            }

            totalIndexedDocuments = try documentCount()
            if Task.isCancelled { throw LibraryScanError.cancelled }
        }
        synchronizedLibraries = coverage

        return SearchRebuildSummary(
            librarySummaries: summaries,
            unavailableLibraryIDs: unavailable,
            totalIndexedDocuments: totalIndexedDocuments
        )
    }

    private func normalizeRelativePath(_ relativePath: String) -> String {
        let components = relativePath
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." }
        return components.joined(separator: "/")
    }
}
