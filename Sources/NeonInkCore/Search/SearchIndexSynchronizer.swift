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
    }

    static func read(
        fileURL: URL,
        maxFileBytes: Int,
        excerptBytes: Int = DocumentLoader.fallbackExcerptBytes
    ) -> LoadedSource? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }

        guard let rawSize = try? handle.seekToEnd() else {
            return nil
        }
        let fileSize = Int64(rawSize)
        do {
            try handle.seek(toOffset: 0)
        } catch {
            return nil
        }

        let effectiveExcerptBytes = max(0, min(maxFileBytes, excerptBytes))

        if rawSize > UInt64(maxFileBytes) {
            let excerpt: Data
            do {
                excerpt = try handle.read(upToCount: effectiveExcerptBytes) ?? Data()
            } catch {
                return nil
            }
            guard let decoded = decodeUTF8Prefix(excerpt) else {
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

        let data: Data
        do {
            data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        } catch {
            return nil
        }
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

extension SearchIndex {
    /// Incrementally updates or deletes a single document inside `library`.
    /// Returns `true` if the document was inserted/updated, or `false` if it was unchanged,
    /// skipped, excluded, or deleted.
    @discardableResult
    public func syncDocument(
        relativePath: String,
        in library: LibraryRecord,
        maxFileBytes: Int = DocumentLoader.defaultMaxRenderBytes,
        forceReindex: Bool = false,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)? = nil
    ) throws -> Bool {
        if SearchExclusions.isExcluded(relativePath: relativePath, in: library) {
            try delete(libraryID: library.id, relativePath: relativePath)
            return false
        }

        let ext = (relativePath as NSString).pathExtension
        guard let format = DocumentFormat.from(fileExtension: ext),
              let fileURL = LibraryFileSystem.resolveDocumentURL(
                  relativePath: relativePath,
                  in: library.rootURL
              ) else {
            try delete(libraryID: library.id, relativePath: relativePath)
            return false
        }

        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey])
        if values?.isSymbolicLink == true {
            try delete(libraryID: library.id, relativePath: relativePath)
            return false
        }

        guard let loaded = BoundedDocumentReader.read(fileURL: fileURL, maxFileBytes: maxFileBytes) else {
            try delete(libraryID: library.id, relativePath: relativePath)
            return false
        }

        let canonicalPath = LibraryFileSystem.relativePath(from: library.rootURL, to: fileURL) ?? relativePath
        if SearchExclusions.isExcluded(relativePath: canonicalPath, in: library) {
            try delete(libraryID: library.id, relativePath: canonicalPath)
            return false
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
            ?? SearchRecord.contentRevision(for: loaded.revisionData)

        if !forceReindex,
           let existingRevision = try indexedRevision(libraryID: library.id, relativePath: canonicalPath),
           existingRevision == revision {
            return false
        }

        let record = SearchRecord.make(
            item: item,
            library: library,
            revision: revision,
            source: loaded.source
        )
        try upsert(record)
        return true
    }

    /// Incrementally synchronizes one connected library against its current files and exclusions.
    /// - Skips unchanged documents whose revision matches the indexed revision (unless `forceReindex` is true).
    /// - Upserts newly added or changed documents.
    /// - Removes deleted or newly excluded documents in the same SQLite transaction.
    public func syncLibrary(
        _ library: LibraryRecord,
        maxFileBytes: Int = DocumentLoader.defaultMaxRenderBytes,
        forceReindex: Bool = false,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)? = nil
    ) throws -> SearchSyncSummary {
        let scannedItems = try LibraryFileSystem.scanLibrary(library).get()
        let allowedItems = scannedItems.filter {
            !SearchExclusions.isExcluded(relativePath: $0.relativePath, in: library)
        }

        let existingRevisions = try indexedRevisions(for: library.id)
        let discoveredPaths = Set(allowedItems.map(\.relativePath))

        var deletions = existingRevisions.keys
            .filter { !discoveredPaths.contains($0) }
            .sorted()
        var upserts: [SearchRecord] = []
        var unchangedCount = 0
        var skippedCount = 0

        for item in allowedItems {
            guard let fileURL = LibraryFileSystem.resolveDocumentURL(
                relativePath: item.relativePath,
                in: library.rootURL
            ) else {
                if existingRevisions[item.relativePath] != nil {
                    deletions.append(item.relativePath)
                }
                skippedCount += 1
                continue
            }

            guard let loaded = BoundedDocumentReader.read(fileURL: fileURL, maxFileBytes: maxFileBytes) else {
                if existingRevisions[item.relativePath] != nil {
                    deletions.append(item.relativePath)
                }
                skippedCount += 1
                continue
            }

            let revision = revisionProvider?(item, loaded.revisionData)
                ?? SearchRecord.contentRevision(for: loaded.revisionData)

            if !forceReindex, existingRevisions[item.relativePath] == revision {
                unchangedCount += 1
                continue
            }

            let record = SearchRecord.make(
                item: item,
                library: library,
                revision: revision,
                source: loaded.source
            )
            upserts.append(record)
        }

        try applyIncrementalBatch(
            libraryID: library.id,
            deletions: deletions,
            upserts: upserts
        )

        let totalIndexed = try documentCount(for: library.id)
        return SearchSyncSummary(
            libraryID: library.id,
            indexedCount: upserts.count,
            unchangedCount: unchangedCount,
            deletedCount: deletions.count,
            skippedCount: skippedCount,
            totalIndexedInLibrary: totalIndexed
        )
    }

    /// Rebuilds the entire search index from scratch across all currently available libraries.
    /// Unavailable (disconnected) libraries are reported in `unavailableLibraryIDs` rather than failing the rebuild.
    public func rebuild(
        libraries: [LibraryRecord],
        maxFileBytes: Int = DocumentLoader.defaultMaxRenderBytes,
        revisionProvider: (@Sendable (DocumentItem, Data) -> String)? = nil
    ) throws -> SearchRebuildSummary {
        var allRecords: [SearchRecord] = []
        var summaries: [SearchSyncSummary] = []
        var unavailable = Set<UUID>()

        for library in libraries {
            guard LibraryFileSystem.isDirectoryAvailable(library.rootURL) else {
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
                !SearchExclusions.isExcluded(relativePath: $0.relativePath, in: library)
            }

            var libraryIndexed = 0
            var librarySkipped = 0

            for item in allowedItems {
                guard let fileURL = LibraryFileSystem.resolveDocumentURL(
                    relativePath: item.relativePath,
                    in: library.rootURL
                ),
                let loaded = BoundedDocumentReader.read(fileURL: fileURL, maxFileBytes: maxFileBytes) else {
                    librarySkipped += 1
                    continue
                }

                let revision = revisionProvider?(item, loaded.revisionData)
                    ?? SearchRecord.contentRevision(for: loaded.revisionData)
                let record = SearchRecord.make(
                    item: item,
                    library: library,
                    revision: revision,
                    source: loaded.source
                )
                allRecords.append(record)
                libraryIndexed += 1
            }

            summaries.append(
                SearchSyncSummary(
                    libraryID: library.id,
                    indexedCount: libraryIndexed,
                    unchangedCount: 0,
                    deletedCount: 0,
                    skippedCount: librarySkipped,
                    totalIndexedInLibrary: libraryIndexed
                )
            )
        }

        try rebuild(allRecords)

        return SearchRebuildSummary(
            librarySummaries: summaries,
            unavailableLibraryIDs: unavailable,
            totalIndexedDocuments: allRecords.count
        )
    }
}
