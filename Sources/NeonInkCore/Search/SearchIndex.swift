import Foundation
import SQLite3

/// Paths are canonical library-relative paths supplied by the caller. Outbound links
/// are resolved within this library, without fragments or external URLs.
public struct SearchRecord: Sendable, Equatable {
    public let libraryID: UUID
    public let relativePath: String
    public let revision: String
    public let title: String
    public let headings: [String]
    public let body: String
    public let outboundLinks: [String]
    public internal(set) var metadata = MarkdownMetadata()
    var candidates: [SearchLinkCandidate] = []
    var references: [String: [IndexedLinkReference]] = [:]
    var resolvedHrefs: [String: String] = [:]

    public var documentID: DocumentID {
        DocumentID(libraryID: libraryID, relativePath: relativePath)
    }

    public init(
        libraryID: UUID,
        relativePath: String,
        revision: String,
        title: String,
        headings: [String],
        body: String,
        outboundLinks: [String]
    ) {
        self.libraryID = libraryID
        self.relativePath = relativePath
        self.revision = revision
        self.title = title
        self.headings = headings
        self.body = body
        self.outboundLinks = outboundLinks
    }
}

public struct SearchResult: Sendable, Equatable, Hashable {
    var references: [BacklinkOccurrence] = []

    mutating func appendReferences(_ entries: [IndexedLinkReference], href: String) {
        let labels = entries.map(\.label)
        for (index, entry) in entries.enumerated() {
            references.append(BacklinkOccurrence(reference: entry, revision: revision, href: href, index: index, labels: labels))
        }
    }

    public let libraryID: UUID
    public let relativePath: String
    public let revision: String
    public let title: String

    public var documentID: DocumentID {
        DocumentID(libraryID: libraryID, relativePath: relativePath)
    }

    public init(
        libraryID: UUID,
        relativePath: String,
        revision: String,
        title: String
    ) {
        self.libraryID = libraryID
        self.relativePath = relativePath
        self.revision = revision
        self.title = title
    }
}

public struct SearchSnippetResult: Sendable, Equatable, Hashable {
    public let result: SearchResult
    public let matchedHeading: String?
    public let matchedHeadingSlug: String?
    public let tagReason: String?
    public let snippet: String
    public let highlights: [SearchSnippetHighlight]

    public init(
        result: SearchResult,
        matchedHeading: String?,
        matchedHeadingSlug: String?,
        tagReason: String? = nil,
        snippet: String,
        highlights: [SearchSnippetHighlight]
    ) {
        self.result = result
        self.matchedHeading = matchedHeading
        self.matchedHeadingSlug = matchedHeadingSlug
        self.tagReason = tagReason
        self.snippet = snippet
        self.highlights = highlights
    }
}

/// A disposable, dedicated SQLite file. Callers own discovery, exclusions,
/// revision ordering and the set of libraries accessible for each request.
public actor SearchIndex {
    public nonisolated let databaseURL: URL
    public nonisolated let didRecoverFromCorruption: Bool

    let database: SearchDatabase
    private var pendingRecoveryID: UUID?

    enum SyncActivity: Equatable, Sendable {
        case read(String)
        case hash(String)
    }

    private(set) var onSyncActivity: (@Sendable (SyncActivity) -> Void)?

    func observeSyncForTesting(_ observer: @escaping @Sendable (SyncActivity) -> Void) {
        onSyncActivity = observer
    }

    public static func defaultDatabaseURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return appSupport
            .appendingPathComponent("NeonInk", isDirectory: true)
            .appendingPathComponent("search.sqlite", isDirectory: false)
    }

    public static func deleteDatabase(at databaseURL: URL) throws {
        try SearchDatabase.removeDatabaseFiles(at: databaseURL)
    }

    public static func recreate(databaseURL: URL) throws -> SearchIndex {
        try SearchDatabase.discardCorruptDatabase(at: databaseURL)
        return try SearchIndex(databaseURL: databaseURL)
    }

    /// Computes the set of currently connected library IDs, optionally intersected with an allowed set.
    public static func connectedLibraryIDs(
        from libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil
    ) -> Set<UUID> {
        var connected = Set<UUID>()
        for library in libraries {
            if let allowedLibraryIDs, !allowedLibraryIDs.contains(library.id) {
                continue
            }
            if LibraryFileSystem.isDirectoryAvailable(library.rootURL) {
                connected.insert(library.id)
            }
        }
        return connected
    }

    public init(databaseURL: URL) throws {
        self.databaseURL = databaseURL
        self.database = try Self.openAndInitializeDatabase(at: databaseURL)
        let recoveryID = try SearchDatabase.pendingRecovery(at: databaseURL)
        self.pendingRecoveryID = recoveryID
        self.didRecoverFromCorruption = recoveryID != nil
    }

    public func upsert(_ record: SearchRecord) throws {
        try database.transaction {
            try replace(record)
        }
    }

    public func upsert(_ records: [SearchRecord]) throws {
        guard !records.isEmpty else { return }
        try database.transaction {
            for record in records {
                try replace(record)
            }
        }
    }

    public func delete(libraryID: UUID, relativePath: String) throws {
        try database.transaction {
            try erase(libraryID, relativePath)
        }
    }

    public func delete(libraryID: UUID, relativePaths: [String]) throws {
        guard !relativePaths.isEmpty else { return }
        try database.transaction {
            for relativePath in relativePaths {
                try erase(libraryID, relativePath)
            }
        }
    }

    public func removeLibrary(_ libraryID: UUID) throws {
        try database.transaction {
            try database.run("DELETE FROM documents WHERE library = ?", [libraryID.uuidString])
        }
    }

    /// Atomically replaces all indexed documents for a single library without affecting other libraries.
    public func replaceLibrary(_ libraryID: UUID, records: [SearchRecord]) throws {
        try database.transaction {
            try database.run("DELETE FROM documents WHERE library = ?", [libraryID.uuidString])
            for record in records where record.libraryID == libraryID {
                try replace(record)
            }
        }
    }

    /// Removes indexed documents belonging to libraries outside `allowedLibraryIDs`.
    public func pruneLibraries(keeping allowedLibraryIDs: Set<UUID>) throws {
        try database.transaction {
            if allowedLibraryIDs.isEmpty {
                try database.run("DELETE FROM documents")
                return
            }
            let sortedIDs = allowedLibraryIDs.map(\.uuidString).sorted()
            let placeholders = Array(repeating: "?", count: sortedIDs.count).joined(separator: ",")
            try database.run(
                "DELETE FROM documents WHERE library NOT IN (\(placeholders))",
                sortedIDs
            )
        }
    }

    /// Clears all indexed documents, FTS entries, and backlinks.
    public func reset() throws {
        try database.transaction {
            try database.run("DELETE FROM documents")
        }
    }

    /// Replaces the entire index across all libraries. Last duplicate wins.
    public func rebuild(_ records: [SearchRecord]) throws {
        try performRebuild {
            for record in records {
                try replace(record)
            }
        }
    }

    /// FTS5 treats only the last token as a prefix when the star follows the closing quote.
    /// Keep all user input inside the quotes so it cannot introduce search operators.
    static func prefixPhrase(for query: String) -> String? {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.utf8.contains(0) else { return nil }
        return "\"" + input.replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
    }

    /// Matches consecutive words, allowing a prefix for the final word.
    public func search(
        _ query: String,
        allowedLibraryIDs: Set<UUID>,
        limit: Int = 100
    ) throws -> [SearchResult] {
        try search(DocumentSearchQuery(parsing: query), allowedLibraryIDs: allowedLibraryIDs, limit: limit)
    }

    /// Searches only within currently connected libraries (optionally restricted to `allowedLibraryIDs`).
    public func search(
        _ query: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil,
        limit: Int = 100
    ) throws -> [SearchResult] {
        let scoped = Self.connectedLibraryIDs(from: libraries, allowedLibraryIDs: allowedLibraryIDs)
        return try connectedResults(query, libraries: libraries, scope: scoped, limit: limit, result: { $0 }) { plan in
            try results("SELECT d.library, d.path, d.revision, d.title " + plan.sql, bindings: plan.bindings)
        }
    }

    /// Searches with FTS5 contextual snippets, UTF-16 match highlight ranges, and matched section headings.
    public func searchWithSnippets(
        _ query: String,
        allowedLibraryIDs: Set<UUID>,
        limit: Int = 100
    ) throws -> [SearchSnippetResult] {
        let filters = DocumentSearchQuery(parsing: query)
        guard let plan = Self.selection(filters, scope: allowedLibraryIDs, limit: limit) else { return [] }
        return try snippets(plan)
    }

    private func snippets(_ plan: Selection) throws -> [SearchSnippetResult] {
        if !plan.hasText {
            return try tagResults(plan)
        }

        let startMarker = "\u{1E}"
        let endMarker = "\u{1F}"
        let bindings: [SQLiteBinding] = [.text(startMarker), .text(endMarker), .text(startMarker), .text(endMarker)] + plan.bindings

        var matches: [SearchSnippetResult] = []
        try database.run(
            """
            SELECT d.library, d.path, d.revision, d.title,
                   snippet(content_fts, 1, ?, ?, '…', 12),
                   snippet(content_fts, 2, ?, ?, '…', 24)
            \(plan.sql)
            """,
            bindings: bindings
        ) { statement in
            guard let library = UUID(uuidString: SearchDatabase.text(statement, 0)) else { return }
            let searchResult = SearchResult(
                libraryID: library,
                relativePath: SearchDatabase.text(statement, 1),
                revision: SearchDatabase.text(statement, 2),
                title: SearchDatabase.text(statement, 3)
            )
            let rawHeadingSnippet = SearchDatabase.text(statement, 4)
            let rawBodySnippet = SearchDatabase.text(statement, 5)

            let matchedHeading: String? = Self.extractMatchedHeading(
                from: rawHeadingSnippet,
                startMarker: startMarker,
                endMarker: endMarker
            )
            let matchedHeadingSlug = matchedHeading.map(OutlineHeading.makeSlug(from:))

            let bodyParsed = Self.parseMarkedSnippet(
                rawBodySnippet,
                startMarker: startMarker,
                endMarker: endMarker
            )
            let finalSnippet: String
            let finalHighlights: [SearchSnippetHighlight]
            if !bodyParsed.highlights.isEmpty {
                finalSnippet = bodyParsed.text
                finalHighlights = bodyParsed.highlights
            } else if !bodyParsed.text.isEmpty {
                finalSnippet = bodyParsed.text
                finalHighlights = []
            } else {
                let headingParsed = Self.parseMarkedSnippet(
                    rawHeadingSnippet,
                    startMarker: startMarker,
                    endMarker: endMarker
                )
                finalSnippet = headingParsed.text
                finalHighlights = headingParsed.highlights
            }

            matches.append(
                SearchSnippetResult(
                    result: searchResult,
                    matchedHeading: matchedHeading,
                    matchedHeadingSlug: matchedHeadingSlug,
                    snippet: finalSnippet,
                    highlights: finalHighlights
                )
            )
        }
        return matches
    }

    /// Searches with snippets only within currently connected libraries (optionally restricted to `allowedLibraryIDs`).
    public func searchWithSnippets(
        _ query: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil,
        limit: Int = 100
    ) throws -> [SearchSnippetResult] {
        let scoped = Self.connectedLibraryIDs(from: libraries, allowedLibraryIDs: allowedLibraryIDs)
        return try connectedResults(query, libraries: libraries, scope: scoped, limit: limit, result: { $0.result }, fetch: snippets)
    }

    private static func extractMatchedHeading(
        from raw: String,
        startMarker: String,
        endMarker: String
    ) -> String? {
        guard raw.contains(startMarker) else { return nil }
        for line in raw.components(separatedBy: .newlines) where line.contains(startMarker) {
            let cleaned = line
                .replacingOccurrences(of: startMarker, with: "")
                .replacingOccurrences(of: endMarker, with: "")
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "…")))
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        return nil
    }

    private static func parseMarkedSnippet(
        _ raw: String,
        startMarker: String,
        endMarker: String
    ) -> (text: String, highlights: [SearchSnippetHighlight]) {
        guard !raw.isEmpty else { return ("", []) }
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")

        var output = ""
        var highlights: [SearchSnippetHighlight] = []
        var currentUTF16Offset = 0
        var highlightStartUTF16: Int?

        let startChar = startMarker.first
        let endChar = endMarker.first

        for ch in collapsed {
            if ch == startChar {
                highlightStartUTF16 = currentUTF16Offset
            } else if ch == endChar {
                if let start = highlightStartUTF16, currentUTF16Offset > start {
                    highlights.append(
                        SearchSnippetHighlight(location: start, length: currentUTF16Offset - start)
                    )
                }
                highlightStartUTF16 = nil
            } else {
                output.append(ch)
                currentUTF16Offset += ch.utf16.count
            }
        }

        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ("", [])
        }
        // Adjust highlight offsets if leading whitespace was trimmed
        let leadingTrimmedUTF16: Int = {
            var count = 0
            for ch in output {
                if ch.isWhitespace || ch.isNewline {
                    count += ch.utf16.count
                } else {
                    break
                }
            }
            return count
        }()
        let trimmedUTF16Count = trimmed.utf16.count
        let adjustedHighlights = highlights.compactMap { span -> SearchSnippetHighlight? in
            let loc = max(0, span.location - leadingTrimmedUTF16)
            let end = min(trimmedUTF16Count, (span.location + span.length) - leadingTrimmedUTF16)
            guard end > loc else { return nil }
            return SearchSnippetHighlight(location: loc, length: end - loc)
        }
        return (trimmed, adjustedHighlights)
    }

    /// Returns distinct source documents even if the target itself is missing.
    public func backlinks(
        libraryID: UUID,
        relativePath: String,
        allowedLibraryIDs: Set<UUID>
    ) throws -> [SearchResult] {
        guard allowedLibraryIDs.contains(libraryID) else { return [] }
        var matches: [SearchResult] = []
        let decoder = JSONDecoder()
        try database.run(
            """
            SELECT d.path, d.revision, d.title, c.excerpts, c.raw_href
            FROM documents d JOIN links l ON l.source = d.id
            LEFT JOIN link_candidates c ON c.source = l.source AND c.candidate_target = l.target AND c.resolved = 1
            WHERE d.library = ? AND l.target = ? ORDER BY d.path, c.raw_href
            """,
            [libraryID.uuidString, relativePath]
        ) { statement in
            let path = SearchDatabase.text(statement, 0)
            if matches.last?.relativePath != path {
                matches.append(SearchResult(libraryID: libraryID, relativePath: path,
                                            revision: SearchDatabase.text(statement, 1), title: SearchDatabase.text(statement, 2)))
            }
            if let references = try? decoder.decode([IndexedLinkReference].self, from: Data(SearchDatabase.text(statement, 3).utf8)) {
                matches[matches.count - 1].appendReferences(references, href: SearchDatabase.text(statement, 4))
            }
        }
        return try addingWikiBacklinks(to: matches, libraryID: libraryID, target: relativePath)
    }

    /// Returns backlinks only when `libraryID` is both connected and allowed.
    public func backlinks(
        libraryID: UUID,
        relativePath: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil
    ) throws -> [SearchResult] {
        let scoped = Self.connectedLibraryIDs(from: libraries, allowedLibraryIDs: allowedLibraryIDs)
        return try backlinks(libraryID: libraryID, relativePath: relativePath, allowedLibraryIDs: scoped)
    }

    public func indexedRevision(libraryID: UUID, relativePath: String) throws -> String? {
        var found: String?
        try database.run(
            "SELECT revision FROM documents WHERE library = ? AND path = ? LIMIT 1",
            [libraryID.uuidString, relativePath]
        ) { statement in
            found = SearchDatabase.text(statement, 0)
        }
        return found
    }

    public func indexedRevisions(for libraryID: UUID) throws -> [String: String] {
        try indexedDocuments(for: libraryID).mapValues(\.revision)
    }

    /// An oversized document's public search revision describes the indexed excerpt.
    /// Keep its verified whole-file revision separately for matching scanner snapshots.
    struct IndexedDocument: Sendable {
        let revision: String
        let excerptSourceRevision: String?

        func matches(_ scanned: DocumentSnapshot, maxFileBytes: Int) -> Bool {
            guard scanned.fileVersion != nil else { return false }
            let expected = scanned.item.fileSize > maxFileBytes ? excerptSourceRevision : revision
            return expected == scanned.revision
        }
    }

    func indexedDocuments(for libraryID: UUID) throws -> [String: IndexedDocument] {
        var revisions: [String: IndexedDocument] = [:]
        try database.run(
            "SELECT path, revision, excerpt_source_revision FROM documents WHERE library = ?",
            [libraryID.uuidString]
        ) { statement in
            let path = SearchDatabase.text(statement, 0)
            let source = SearchDatabase.text(statement, 2)
            revisions[path] = IndexedDocument(
                revision: SearchDatabase.text(statement, 1),
                excerptSourceRevision: source.isEmpty ? nil : source
            )
        }
        return revisions
    }

    func setExcerptSourceRevision(_ revision: String, for id: DocumentID) throws {
        try database.run(
            "UPDATE documents SET excerpt_source_revision = ? WHERE library = ? AND path = ?",
            [revision, id.libraryID.uuidString, id.relativePath]
        )
    }

    public func indexedLibraryIDs() throws -> Set<UUID> {
        var ids = Set<UUID>()
        try database.run("SELECT DISTINCT library FROM documents") { statement in
            if let uuid = UUID(uuidString: SearchDatabase.text(statement, 0)) {
                ids.insert(uuid)
            }
        }
        return ids
    }

    public func documentCount(for libraryID: UUID? = nil) throws -> Int {
        var count: Int64 = 0
        if let libraryID {
            try database.run(
                "SELECT COUNT(*) FROM documents WHERE library = ?",
                [libraryID.uuidString]
            ) { statement in
                count = SearchDatabase.int64(statement, 0)
            }
        } else {
            try database.run("SELECT COUNT(*) FROM documents") { statement in
                count = SearchDatabase.int64(statement, 0)
            }
        }
        return Int(count)
    }

    /// Verifies both SQLite B-tree integrity and FTS5 index consistency.
    public func integrityCheck() throws -> Bool {
        var quickCheckOK = true
        var rowCount = 0
        try database.run("PRAGMA quick_check") { statement in
            rowCount += 1
            if SearchDatabase.text(statement, 0).lowercased() != "ok" {
                quickCheckOK = false
            }
        }
        guard quickCheckOK, rowCount > 0 else { return false }

        do {
            try database.run("INSERT INTO content_fts(content_fts) VALUES('integrity-check')")
            return true
        } catch let error as SearchDatabaseError where error.isCorruption {
            return false
        }
    }

    // MARK: - Internal Helpers for Synchronizer

    func performTransaction<Result>(_ operation: () throws -> Result) throws -> Result {
        try database.transaction(operation)
    }

    func performRebuild(_ populate: () throws -> Void) throws {
        try database.transaction {
            try database.run("DELETE FROM documents")
            try populate()
        }
        // Only a committed, full rebuild makes the replacement safe to reuse on launch.
        if let pendingRecoveryID {
            self.pendingRecoveryID = try SearchDatabase.pendingRecovery(at: databaseURL, completing: pendingRecoveryID)
        }
    }

    func eraseInTransaction(libraryID: UUID, relativePath: String) throws {
        try erase(libraryID, relativePath)
    }

    func replaceInTransaction(_ record: SearchRecord) throws {
        try replace(record)
    }

    /// Refresh older cache rows once, even when scanner revisions match.
    func needsExtraction(in library: UUID, path: String? = nil) throws -> Set<String> {
        var sources = Set<String>()
        try database.run(
            """
            SELECT d.path FROM documents d WHERE d.library = ? AND
            (d.metadata_ready = 0 OR EXISTS (SELECT 1 FROM link_candidates c WHERE c.source = d.id AND c.excerpts IS NULL))
            """ + (path == nil ? "" : " AND d.path = ?"),
            [library.uuidString] + (path.map { [$0] } ?? [])
        ) { sources.insert(SearchDatabase.text($0, 0)) }
        return sources
    }

    /// Re-evaluates stored outbound link candidates for unchanged referring documents in `library`
    /// whose candidate or resolved targets intersect `changedTargetPaths`, without reading or
    /// reparsing referring documents from disk.
    func refreshBacklinksInTransaction(
        in library: LibraryRecord,
        changedTargetPaths: Set<String>,
        excludingSourcePaths: Set<String>
    ) throws {
        guard !changedTargetPaths.isEmpty else { return }

        let sortedTargets = changedTargetPaths.sorted()
        let chunkSize = 500
        var affectedSources: [Int64: String] = [:]

        var startIndex = 0
        while startIndex < sortedTargets.count {
            let endIndex = min(startIndex + chunkSize, sortedTargets.count)
            let chunk = Array(sortedTargets[startIndex..<endIndex])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let bindings: [SQLiteBinding] = [.text(library.id.uuidString)]
                + chunk.map(SQLiteBinding.text)
                + chunk.map(SQLiteBinding.text)

            try database.run(
                """
                SELECT DISTINCT d.id, d.path
                FROM documents d
                WHERE d.library = ?
                  AND (
                      d.id IN (SELECT source FROM link_candidates WHERE candidate_target IN (\(placeholders)))
                      OR d.id IN (SELECT source FROM links WHERE target IN (\(placeholders)))
                  )
                """,
                bindings: bindings
            ) { statement in
                let rowID = SearchDatabase.int64(statement, 0)
                let path = SearchDatabase.text(statement, 1)
                if !excludingSourcePaths.contains(path) {
                    affectedSources[rowID] = path
                }
            }

            startIndex = endIndex
        }

        for rowID in affectedSources.keys.sorted() {
            guard let sourcePath = affectedSources[rowID] else { continue }
            var rawHrefs: [String] = []
            try database.run(
                "SELECT DISTINCT raw_href FROM link_candidates WHERE source = ? ORDER BY raw_href",
                bindings: [.int64(rowID)]
            ) { statement in
                rawHrefs.append(SearchDatabase.text(statement, 0))
            }

            let sourceDocID = DocumentID(libraryID: library.id, relativePath: sourcePath)
            var resolvedTargets: [String] = []
            var seenTargets = Set<String>()

            if !rawHrefs.isEmpty {
                try database.run("UPDATE link_candidates SET resolved = 0 WHERE source = ?", bindings: [.int64(rowID)])
                for rawHref in rawHrefs where WikiLink.decode(rawHref) == nil {
                    if let target = SearchLinkResolver.resolveLocalLink(
                        href: rawHref,
                        from: sourceDocID,
                        in: library
                    ) {
                        try database.run(
                            "UPDATE link_candidates SET resolved = 1 WHERE source = ? AND candidate_target = ? AND raw_href = ?",
                            bindings: [.int64(rowID), .text(target), .text(rawHref)]
                        )
                        if seenTargets.insert(target).inserted { resolvedTargets.append(target) }
                    }
                }
            } else {
                // Fallback for documents inserted via direct record-level `upsert(record)`
                // that have no stored `link_candidates`.
                var existingTargets: [String] = []
                try database.run(
                    "SELECT target FROM links WHERE source = ?",
                    bindings: [.int64(rowID)]
                ) { statement in
                    existingTargets.append(SearchDatabase.text(statement, 0))
                }
                for target in existingTargets {
                    if !SearchExclusions.isExcluded(relativePath: target, in: library),
                       LibraryFileSystem.resolveDocumentURL(relativePath: target, in: library.rootURL) != nil,
                       target != sourcePath,
                       seenTargets.insert(target).inserted {
                        resolvedTargets.append(target)
                    }
                }
            }

            try database.run("DELETE FROM links WHERE source = ?", bindings: [.int64(rowID)])
            for target in resolvedTargets {
                try database.run(
                    "INSERT INTO links(source, target) VALUES (?, ?) ON CONFLICT DO NOTHING",
                    bindings: [.int64(rowID), .text(target)]
                )
            }
        }
    }

    // MARK: - Private SQL Operations

    private func erase(_ libraryID: UUID, _ path: String) throws {
        try database.run(
            "DELETE FROM documents WHERE library = ? AND path = ?",
            [libraryID.uuidString, path]
        )
    }

    private func replace(_ record: SearchRecord) throws {
        try erase(record.libraryID, record.relativePath)
        try database.run(
            "INSERT INTO documents(library, path, revision, title, metadata_ready) VALUES (?, ?, ?, ?, 1)",
            [record.libraryID.uuidString, record.relativePath, record.revision, record.title]
        )
        let rowID = database.lastID
        try insertMetadata(record.metadata, source: rowID)
        try database.run(
            "INSERT INTO content_fts(rowid, title, headings, body) VALUES (?, ?, ?, ?)",
            bindings: [
                .int64(rowID),
                .text(record.title),
                .text(record.headings.joined(separator: "\n")),
                .text(record.body)
            ]
        )
        for target in record.outboundLinks {
            try database.run(
                "INSERT INTO links(source, target) VALUES (?, ?) ON CONFLICT DO NOTHING",
                bindings: [.int64(rowID), .text(target)]
            )
        }
        let encoder = JSONEncoder()
        for candidate in record.candidates {
            let excerpts = try encoder.encode(record.references[candidate.rawHref] ?? [])
            try database.run(
                """
                INSERT INTO link_candidates(source, candidate_target, raw_href, excerpts, resolved)
                VALUES (?, ?, ?, ?, ?) ON CONFLICT DO NOTHING
                """,
                bindings: [.int64(rowID), .text(candidate.candidateTarget), .text(candidate.rawHref),
                           .text(String(decoding: excerpts, as: UTF8.self)),
                           .int64(record.resolvedHrefs[candidate.rawHref] == candidate.candidateTarget ? 1 : 0)]
            )
        }
    }

    func results(_ sql: String, bindings: [SQLiteBinding]) throws -> [SearchResult] {
        var matches: [SearchResult] = []
        try database.run(sql, bindings: bindings) { statement in
            guard let library = UUID(uuidString: SearchDatabase.text(statement, 0)) else { return }
            matches.append(
                SearchResult(
                    libraryID: library,
                    relativePath: SearchDatabase.text(statement, 1),
                    revision: SearchDatabase.text(statement, 2),
                    title: SearchDatabase.text(statement, 3)
                )
            )
        }
        return matches
    }

    // MARK: - Open & Recovery

    private static func openAndInitializeDatabase(at databaseURL: URL) throws -> SearchDatabase {
        let original = LibraryFileSystem.fileIdentity(of: databaseURL)
        do {
            return try openAndPrepareSchema(at: databaseURL, verifyExisting: original != nil)
        } catch let error as SearchDatabaseError where error.isCorruption {
            // Only discard the corrupt cache we tried to open. A concurrently replaced file
            // or a non-regular entry is never a safe recovery target.
            guard let original, original == LibraryFileSystem.fileIdentity(of: databaseURL) else { throw error }
            try SearchDatabase.discardCorruptDatabase(at: databaseURL)
            return try openAndPrepareSchema(at: databaseURL, verifyExisting: false)
        }
    }

    private static func openAndPrepareSchema(at databaseURL: URL, verifyExisting: Bool) throws -> SearchDatabase {
        let db = try SearchDatabase(url: databaseURL)
        try db.run("PRAGMA foreign_keys = ON")

        if verifyExisting {
            var checkResult: String?
            try db.run("PRAGMA quick_check(1)") { statement in
                if checkResult == nil {
                    checkResult = SearchDatabase.text(statement, 0)
                }
            }
            if let checkResult, checkResult.lowercased() != "ok" {
                throw SearchDatabaseError(
                    code: SQLITE_CORRUPT,
                    message: "SQLite quick_check failed: \(checkResult)"
                )
            }

            // Validate before CREATE IF NOT EXISTS can silently replace a missing table
            // with an empty one and leave searches or backlinks incomplete.
            do {
                try db.run("SELECT id, library, path, revision, title FROM documents LIMIT 0")
                try db.run("SELECT title, headings, body FROM content_fts LIMIT 0")
                try db.run("SELECT source, target FROM links LIMIT 0")
                try db.run("SELECT source, candidate_target, raw_href FROM link_candidates LIMIT 0")
                try db.run("INSERT INTO content_fts(content_fts) VALUES('integrity-check')")
            } catch let error as SearchDatabaseError where (error.code & 0xFF) == SQLITE_ERROR {
                throw SearchDatabaseError(code: SQLITE_CORRUPT, message: "Incompatible search index schema: \(error.message)")
            }
        }

        try db.transaction {
            try db.run(
                """
                CREATE TABLE IF NOT EXISTS documents (
                    id INTEGER PRIMARY KEY, library TEXT NOT NULL, path TEXT NOT NULL,
                    revision TEXT NOT NULL, title TEXT NOT NULL, excerpt_source_revision TEXT,
                    UNIQUE(library, path)
                )
                """
            )
            try prepareMetadata(db)
            var hasExcerptSourceRevision = false
            try db.run("PRAGMA table_info(documents)") { row in
                if SearchDatabase.text(row, 1) == "excerpt_source_revision" { hasExcerptSourceRevision = true }
            }
            if !hasExcerptSourceRevision {
                try db.run("ALTER TABLE documents ADD COLUMN excerpt_source_revision TEXT")
            }
            try db.run("CREATE VIRTUAL TABLE IF NOT EXISTS content_fts USING fts5(title, headings, body)")
            try db.run(
                """
                CREATE TRIGGER IF NOT EXISTS remove_content AFTER DELETE ON documents BEGIN
                    DELETE FROM content_fts WHERE rowid = old.id;
                END
                """
            )
            try db.run(
                """
                CREATE TABLE IF NOT EXISTS links (
                    source INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    target TEXT NOT NULL, PRIMARY KEY(source, target)
                ) WITHOUT ROWID
                """
            )
            try db.run("CREATE INDEX IF NOT EXISTS links_by_target ON links(target)")
            try db.run(
                """
                CREATE TABLE IF NOT EXISTS link_candidates (
                    source INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
                    candidate_target TEXT NOT NULL,
                    raw_href TEXT NOT NULL,
                    excerpts TEXT,
                    resolved INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(source, candidate_target, raw_href)
                ) WITHOUT ROWID
                """
            )
            var hasExcerpts = false
            try db.run("PRAGMA table_info(link_candidates)") { row in
                if SearchDatabase.text(row, 1) == "excerpts" { hasExcerpts = true }
            }
            if !hasExcerpts {
                try db.run("ALTER TABLE link_candidates ADD COLUMN excerpts TEXT")
                try db.run("ALTER TABLE link_candidates ADD COLUMN resolved INTEGER NOT NULL DEFAULT 0")
            }
            // Earlier builds associated links inside HTML headings with the previous
            // section. A NULL excerpt schedules just those reports for their next sync.
            var version: Int64 = 0
            try db.run("PRAGMA user_version") { version = SearchDatabase.int64($0, 0) }
            if version == 0 {
                if hasExcerpts {
                    try db.run(
                        """
                        UPDATE link_candidates SET excerpts = NULL
                        WHERE source IN (SELECT id FROM documents WHERE path LIKE '%.html' OR path LIKE '%.htm')
                        """
                    )
                }
                try db.run("PRAGMA user_version = 1")
            }
            if version < 2 {
                // A tags-only build may already have indexed unchanged notes.
                // Refresh wiki syntax and likely rejected properties. The old
                // YAML guard rejected headers containing both & and *. Markdown
                // may consume one marker and parse the header as Setext text,
                // so inspect both indexed fields for surviving punctuation.
                try db.run("""
                UPDATE documents SET metadata_ready = 0 WHERE id IN (
                    SELECT rowid FROM content_fts
                    WHERE instr(body, '[[') OR instr(headings, '[[') OR instr(title, '[[')
                )
                """)
                try db.run("""
                UPDATE documents SET metadata_ready = 0
                WHERE metadata_ready = 1 AND path NOT LIKE '%.html' AND path NOT LIKE '%.htm'
                AND id IN (
                    SELECT rowid FROM content_fts
                    WHERE content_fts MATCH '{headings body} : (aliases OR tags)'
                      AND (instr(headings, ':') OR instr(body, ':'))
                      AND (instr(headings, '&') OR instr(body, '&') OR instr(headings, '*') OR instr(body, '*'))
                )
                """)
                try db.run("PRAGMA user_version = 2")
            }
            if version < 3 {
                // Older Markdown excerpts lack the visible link label.
                try db.run("""
                UPDATE documents SET metadata_ready = 0
                WHERE path NOT LIKE '%.html' AND path NOT LIKE '%.htm'
                AND id IN (SELECT source FROM link_candidates WHERE excerpts IS NOT NULL AND excerpts != '[]' AND instr(excerpts, '"labelOffset"') = 0)
                """)
                try db.run("PRAGMA user_version = 3")
            }
            try db.run("CREATE INDEX IF NOT EXISTS link_candidates_by_target ON link_candidates(candidate_target)")
        }

        return db
    }
}
