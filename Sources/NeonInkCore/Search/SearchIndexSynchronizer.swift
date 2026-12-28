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
    struct InvalidByteLimit: Error {}

    static func validate(_ limit: Int) throws {
        // A full read probes one extra byte to detect growth after seekToEnd.
        guard limit >= 0, limit < Int.max else { throw InvalidByteLimit() }
    }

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
        // Only discard a prefix of a legal scalar. Complete the sequence
        // with the smallest valid continuation bytes and let UTF-8 validation
        // reject malformed input, overlong encodings and surrogates.
        let maxTrim = min(3, data.count)
        for trim in 1...maxTrim {
            var suffix = Array(data.suffix(trim))
            let lead = suffix[0]
            let width: Int
            switch lead {
            case 0xC2...0xDF: width = 2
            case 0xE0...0xEF: width = 3
            case 0xF0...0xF4: width = 4
            default: continue
            }
            guard trim < width else { continue }
            if trim == 1 {
                suffix.append(lead == 0xE0 ? 0xA0 : lead == 0xF0 ? 0x90 : 0x80)
            }
            suffix.append(contentsOf: repeatElement(0x80, count: width - suffix.count))
            guard String(validating: suffix, as: UTF8.self) != nil else { return nil }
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
        if replacements != nil, loaded.fileSizeBytes != item.fileSize { throw SearchReplacementBatch.FileChanged() }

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
        guard document.libraryID == library.id, SearchLibraryScope(library).isReachable,
              !SearchExclusions.isExcluded(relativePath: document.relativePath, in: library),
              let revision = try revisionWithoutUnfinishedTasks(query, document: document, time: time) else { return false }
        // The index records only unfinished tasks. Read the note to tell a checked list from a deleted one.
        guard let url = LibraryFileSystem.resolveDocumentURL(relativePath: document.relativePath, in: library.rootURL),
              case .loaded(let loaded)? = BoundedDocumentReader.read(fileURL: url, maxFileBytes: DocumentLoader.defaultMaxRenderBytes),
              !loaded.isTruncatedExcerpt, DocumentRevisionHasher.sha256Hex(data: loaded.revisionData) == revision else { return false }
        return MarkdownRecordExtractor.hasCheckedTask(loaded.source)
    }

    /// A mix of composed and decomposed components can differ from both
    /// whole-path spellings. Probe the partial index once per Unicode name.
    private func alternateSpellings(of paths: Set<String>, in libraryID: UUID) throws -> [String] {
        var alternatives: [String] = []
        for path in paths {
            guard let key = Self.unicodePathKey(path) else { continue }
            try database.run("SELECT path FROM documents WHERE library = ? AND unicode_path = ? AND path <> ?",
                             [libraryID.uuidString, key, path]) { row in
                alternatives.append(SearchDatabase.text(row, 0))
            }
        }
        return alternatives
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
        try BoundedDocumentReader.validate(maxFileBytes)
        let root = try SearchLibraryCoverage.verifiedRoot(of: library)
        let normalizedInputPath = normalizeRelativePath(relativePath)

        func commit(_ write: () throws -> Void) throws {
            try performTransaction {
                try write()
                _ = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: root)
            }
            synchronizedLibraries[library.id] = nil
        }

        func deleteAndRefreshBacklinks(_ targetPath: String) throws -> Bool {
            try commit {
                try eraseInTransaction(libraryID: library.id, relativePath: targetPath)
                let obsolete = try alternateSpellings(of: [targetPath], in: library.id)
                for spelling in obsolete {
                    try eraseInTransaction(libraryID: library.id, relativePath: spelling)
                }
                if targetPath != relativePath {
                    try eraseInTransaction(libraryID: library.id, relativePath: relativePath)
                }
                try refreshBacklinksInTransaction(
                    in: library,
                    changedTargetPaths: Set([targetPath, relativePath].filter { !$0.isEmpty }),
                    obsoleteSpellings: obsolete,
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
        // Discovery skips hidden files, symlinks and package descendants.
        var candidate = canonicalRoot
        for component in directCandidateURL.pathComponents.dropFirst(canonicalRoot.pathComponents.count) {
            candidate.appendPathComponent(component)
            guard let values = try? candidate.resourceValues(forKeys: [.isSymbolicLinkKey, .isHiddenKey, .isPackageKey]),
                  values.isSymbolicLink == false, values.isHidden == false,
                  candidate.path == directCandidateURL.path || values.isPackage == false else {
                return try deleteAndRefreshBacklinks(normalizedInputPath)
            }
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
            try commit { try updateModification(item.id, to: item.modifiedAt) }
            return false
        }

        let extracted = SearchRecord.make(
            item: item,
            library: library,
            revision: revision,
            source: loaded.source, discoveredPaths: [], truncated: loaded.isTruncatedExcerpt
        )
        let wasNewlyAdded = (existingRevision == nil)

        try commit {
            let obsolete = wasNewlyAdded ? try alternateSpellings(of: [canonicalPath], in: library.id) : []
            for spelling in obsolete {
                try eraseInTransaction(libraryID: library.id, relativePath: spelling)
            }
            try replaceInTransaction(extracted)
            if wasNewlyAdded || forceReindex {
                try refreshBacklinksInTransaction(
                    in: library,
                    changedTargetPaths: [canonicalPath],
                    obsoleteSpellings: obsolete,
                    excludingSourcePaths: [canonicalPath]
                )
            }
        }
        return true
    }

    /// A delayed snapshot can still verify a file against its open descriptor. Only
    /// a current, complete discovery can supply membership for a full library sync.
    internal func syncChanges(
        in library: LibraryRecord, delta: SearchIndexDelta?, snapshot: LibrarySnapshot?, verifyMembership: Bool,
        expectedRoot: FilesystemIdentity?, batchLimit: Int, onProgress: SearchIndexProgress.Handler?
    ) throws {
        if Task.isCancelled { throw LibraryScanError.cancelled }
        let previous = synchronizedLibraries[library.id]
        let priorRoot = library.rootIdentity == nil && previous?.rootPath == library.rootPath ? previous?.root : nil
        let root: FilesystemIdentity
        do {
            root = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: expectedRoot ?? priorRoot)
        } catch LibraryScanError.folderUnavailable where delta?.paths.isEmpty == true {
            // A stale folder notification has no document work to retry.
            return
        }
        var boundLibrary = library
        if boundLibrary.rootIdentity == nil { boundLibrary.rootIdentity = LibraryRootIdentity(filesystemIdentity: root) }
        let scoped = snapshot.flatMap { scan -> LibrarySnapshot? in
            guard scan.libraryID == library.id, LibraryFileSystem.sameExclusions(scan.scannedExclusions, library.exclusions),
                  scan.scannedRootIdentity == root,
                  scan.rootPath == LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).path else { return nil }
            return scan
        }
        let follows = delta?.follows(previous?.generation) ?? true
        guard let delta, let coverage = previous, follows, coverage.root == root,
              coverage.rootPath == library.rootPath, LibraryFileSystem.sameExclusions(coverage.exclusions, library.exclusions),
              library.pendingCollectionIndex == nil || coverage.collectionReplacementID == library.pendingCollectionIndex,
              snapshot == nil || scoped != nil,
              coverage.canApply(delta, snapshot: scoped, queued: verifyMembership, limit: batchLimit) else {
            if delta?.paths.isEmpty == true { return }
            let discover = verifyMembership || !follows || delta?.changesMembership == true
            _ = try synchronizeLibrary(boundLibrary, snapshot: scoped, verifyMembership: discover, onProgress: onProgress)
            return
        }

        // A folder-only publication advances the scanner token without writing
        // SQLite or establishing coverage for a new collection replacement.
        if delta.paths.isEmpty {
            synchronizedLibraries[library.id]?.generation = delta.generation
            return
        }

        do {
            try syncBatch(delta, library: boundLibrary, coverage: coverage, snapshot: scoped, onProgress: onProgress)
            synchronizedLibraries[library.id] = SearchLibraryCoverage(
                library: library, root: root, discoveredCount: coverage.discoveredCount + delta.countChange,
                indexedCount: coverage.indexedCount + delta.countChange, generation: delta.generation
            )
        } catch is SearchReplacementBatch.NeedsDiscovery {
            // Confirm names on disk, but reuse each revision that still matches the open file.
            _ = try synchronizeLibrary(boundLibrary, snapshot: scoped, verifyMembership: true, onProgress: onProgress)
        }
    }

    private func syncBatch(_ delta: SearchIndexDelta, library: LibraryRecord, coverage: SearchLibraryCoverage,
                           snapshot: LibrarySnapshot?, onProgress: SearchIndexProgress.Handler?) throws {
        guard let pinned = try? PinnedFileAccess.openPinnedRoot(for: library, expectedRootIdentity: library.rootIdentity) else {
            throw SearchReplacementBatch.NeedsDiscovery()
        }
        defer { pinned.close() }
        guard PinnedRootIdentityGuard.captureIdentity(ofDirectoryFD: pinned.fd)?.filesystemIdentity == coverage.root else {
            throw LibraryScanError.folderUnavailable(library.rootPath)
        }
        var progress = SearchIndexProgressReporter(onProgress)
        defer { progress.finish() }
        var firstAttempt: SearchReplacementBatch?
        while true {
            let batch = try SearchReplacementBatch(delta: delta, library: library, root: pinned, coverage: coverage, snapshot: snapshot)
            if let firstAttempt { try batch.verifyRetry(of: firstAttempt, snapshot: snapshot) }
            do {
                try performTransaction {
                    _ = try indexDocuments(
                        batch.items, in: library, inventory: snapshot?.documents,
                        maxFileBytes: DocumentLoader.defaultMaxRenderBytes, forceReindex: false,
                        progress: &progress, revisionProvider: nil, replacements: batch
                    )
                    try batch.verifyBeforeCommit()
                    _ = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: coverage.root)
                    if Task.isCancelled { throw LibraryScanError.cancelled }
                }
                return
            } catch is SearchReplacementBatch.FileChanged {
                // Roll back and re-open once. A second race, moved folder or uncertain
                // membership requires discovery, never a partial batch commit.
                guard firstAttempt == nil, !delta.changesMembership else { throw SearchReplacementBatch.NeedsDiscovery() }
                firstAttempt = batch
            }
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
        try synchronizeLibrary(library, snapshot: snapshot, verifyMembership: false, maxFileBytes: maxFileBytes,
                               forceReindex: forceReindex, onProgress: onProgress, revisionProvider: revisionProvider)
    }

    private func synchronizeLibrary(
        _ library: LibraryRecord, snapshot: LibrarySnapshot?, verifyMembership: Bool,
        maxFileBytes: Int = DocumentLoader.defaultMaxRenderBytes, forceReindex: Bool = false,
        onProgress: SearchIndexProgress.Handler?,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)? = nil
    ) throws -> SearchSyncSummary {
        try BoundedDocumentReader.validate(maxFileBytes)
        let rootIdentity = try SearchLibraryCoverage.verifiedRoot(of: library)
        var progress = SearchIndexProgressReporter(onProgress)
        defer { progress.finish() }
        let inventory: LibrarySnapshot?
        if let snapshot, !forceReindex, revisionProvider == nil,
           maxFileBytes == DocumentLoader.defaultMaxRenderBytes,
           snapshot.libraryID == library.id, LibraryFileSystem.sameExclusions(snapshot.scannedExclusions, library.exclusions),
           let root = snapshot.scannedRootIdentity {
            // The library can be disconnected or replaced while waiting for the index.
            guard snapshot.rootPath == LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL).path,
                  root == rootIdentity else {
                throw LibraryScanError.folderUnavailable(library.rootPath)
            }
            inventory = snapshot
        } else {
            inventory = nil
        }
        func commit(_ items: [DocumentItem], generation: LibrarySnapshot.Generation?, verifyOmissions: Bool = false) throws -> SearchSyncSummary {
            let committed = try performTransaction {
                let summary = try indexDocuments(
                    items, in: library, inventory: inventory?.documents,
                    maxFileBytes: maxFileBytes, forceReindex: forceReindex,
                    progress: &progress, revisionProvider: revisionProvider, verifyOmissions: verifyOmissions
                )
                // Roll back if the library was unmounted or replaced while preparing records.
                _ = try SearchLibraryCoverage.verifiedRoot(of: library, expecting: rootIdentity)
                if Task.isCancelled { throw LibraryScanError.cancelled }
                return summary
            }
            if revisionProvider == nil, maxFileBytes == DocumentLoader.defaultMaxRenderBytes {
                synchronizedLibraries[library.id] = SearchLibraryCoverage(
                    library: library, root: rootIdentity, discoveredCount: items.count,
                    indexedCount: committed.totalIndexedInLibrary, generation: generation
                )
            } else {
                synchronizedLibraries[library.id] = nil
            }
            return committed
        }

        let previous = synchronizedLibraries[library.id]
        if let inventory, !verifyMembership, inventory.canSupplySearchInventory(after: previous?.synchronizedAt) {
            do {
                return try commit(inventory.documents.values.map(\.item), generation: inventory.inventoryGeneration,
                                  verifyOmissions: previous == nil)
            } catch is SearchReplacementBatch.NeedsDiscovery {
                // A reopened database or direct write can be newer than the first
                // snapshot. Confirm any omitted keys on disk before deleting them.
            }
        }

        let items = try LibraryFileSystem.scanLibrary(library).get().filter {
            !$0.isCloudOnly && !SearchExclusions.isExcluded(relativePath: $0.relativePath, in: library)
        }
        // A missed generation can rejoin the stream after a complete, matching
        // disk inventory. Never claim a snapshot that omitted a newer file.
        let matches = inventory.map { scan in
            scan.inventoryGeneration != nil && items.count == scan.documents.count && items.allSatisfy { item in
                scan.documents[item.id]?.item.relativePath.utf8.elementsEqual(item.relativePath.utf8) == true
            }
        }
        return try commit(items, generation: matches == true ? inventory?.inventoryGeneration : nil)
    }

    private func indexDocuments(
        _ items: [DocumentItem], in library: LibraryRecord,
        inventory: [DocumentID: DocumentSnapshot]?,
        maxFileBytes: Int, forceReindex: Bool,
        progress: inout SearchIndexProgressReporter,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)?,
        replacements: SearchReplacementBatch? = nil, verifyOmissions: Bool = false
    ) throws -> SearchSyncSummary {
        progress.update(libraryID: library.id, completed: 0, total: items.count)
        let paths = Set(items.map(\.relativePath))
        var obsoleteSpellings: [String] = []
        let lookup = try replacements.map { batch in
            try Array(batch.delta.paths) + alternateSpellings(of: batch.delta.additions, in: library.id)
        }
        let existing = try indexedDocuments(for: library.id, paths: lookup) { stored in
            // Swift folds canonically equivalent Unicode names. SQLite keys are
            // byte-exact, so erase the old spelling before inserting the new one.
            if let position = paths.firstIndex(of: stored), !paths[position].utf8.elementsEqual(stored.utf8) {
                obsoleteSpellings.append(stored)
                return false
            }
            return true
        }
        onSyncMetadataRead?(existing.count + obsoleteSpellings.count)
        if let delta = replacements?.delta {
            guard obsoleteSpellings.isEmpty, Set(existing.keys) == delta.paths.subtracting(delta.additions) else {
                throw SearchReplacementBatch.NeedsDiscovery()
            }
        }
        let preparation = SearchDocumentPreparation(
            library: library, root: LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL),
            paths: paths, inventory: inventory, existing: existing,
            maxFileBytes: maxFileBytes, forceReindex: forceReindex,
            revisionProvider: revisionProvider, activity: onSyncActivity, replacements: replacements
        )
        var changedMembership = Set(existing.keys).subtracting(paths)
        if verifyOmissions, !changedMembership.isEmpty { throw SearchReplacementBatch.NeedsDiscovery() }
        var upserted = Set<String>()
        var unavailable = Set<String>()
        var deleted = changedMembership.count + obsoleteSpellings.count
        var unchanged = 0

        for path in changedMembership.sorted() + obsoleteSpellings {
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

        if unchanged > 0 || replacements != nil, !changedMembership.isEmpty || !obsoleteSpellings.isEmpty {
            try refreshBacklinksInTransaction(
                in: library, changedTargetPaths: changedMembership, obsoleteSpellings: obsoleteSpellings, excludingSourcePaths: upserted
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
        try BoundedDocumentReader.validate(maxFileBytes)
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
                        library: library, root: root, discoveredCount: allowedItems.count, indexedCount: summary.totalIndexedInLibrary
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
            .filter { !$0.isEmpty && $0 != "." }
        return components.joined(separator: "/")
    }
}
