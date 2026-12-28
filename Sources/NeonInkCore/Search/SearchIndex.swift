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
    var facts: SearchContentFacts?
    var modifiedAt: Date?
    var candidates: [SearchLinkCandidate] = []
    var references: [String: [IndexedLinkReference]] = [:]
    var resolvedHrefs: [String: String] = [:]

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
    public let evidence: [SearchEvidence]
    public let snippet: String
    public let highlights: [SearchSnippetHighlight]

    public init(
        result: SearchResult,
        matchedHeading: String?,
        matchedHeadingSlug: String?,
        evidence: [SearchEvidence] = [],
        snippet: String,
        highlights: [SearchSnippetHighlight]
    ) {
        self.result = result
        self.matchedHeading = matchedHeading
        self.matchedHeadingSlug = matchedHeadingSlug
        self.evidence = evidence
        self.snippet = snippet
        self.highlights = highlights
    }
}

/// A disposable, dedicated SQLite file. Callers own discovery, exclusions,
/// revision ordering and the set of libraries accessible for each request.
public actor SearchIndex {
    public nonisolated let databaseURL: URL
    public nonisolated let didRecoverFromCorruption: Bool

    nonisolated let databaseIdentity: FilesystemIdentity
    let database: SearchDatabase
    private var pendingRecoveryID: UUID?
    var lastMembership: Membership?
    /// Only a successful inventory sync establishes the scope and size for subsequent replacements.
    /// A newly opened connection always verifies the library before accepting patches.
    var synchronizedLibraries: [UUID: SearchLibraryCoverage] = [:]

    enum SyncActivity: Equatable, Sendable {
        case read(String)
        case hash(String)
    }

    private(set) var onSyncActivity: (@Sendable (SyncActivity) -> Void)?
    private(set) var onSyncMetadataRead: (@Sendable (Int) -> Void)?

    func observeSyncForTesting(_ observer: @escaping @Sendable (SyncActivity) -> Void) {
        onSyncActivity = observer
    }

    func observeStatementsForTesting(_ observer: (@Sendable (String) -> Void)?) {
        database.onStatementForTesting = observer
    }

    func observeSyncMetadataForTesting(_ observer: @escaping @Sendable (Int) -> Void) {
        onSyncMetadataRead = observer
    }

    public static func deleteDatabase(at databaseURL: URL) throws {
        try SearchDatabase.removeDatabaseFiles(at: databaseURL)
    }

    public static func recreate(databaseURL: URL) throws -> SearchIndex {
        try SearchDatabase.discardCorruptDatabase(at: databaseURL, expecting: LibraryFileSystem.fileIdentity(of: databaseURL))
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
            if SearchLibraryScope(library).isReachable {
                connected.insert(library.id)
            }
        }
        return connected
    }

    public init(databaseURL: URL) throws {
        try self.init(databaseURL: databaseURL, beforeVerification: {})
    }

    init(databaseURL: URL, beforeVerification: () throws -> Void) throws {
        self.databaseURL = databaseURL
        let opened = try Self.openAndInitializeDatabase(at: databaseURL, beforeVerification: beforeVerification)
        self.database = opened.database
        self.databaseIdentity = opened.identity
        self.pendingRecoveryID = opened.recoveryID
        self.didRecoverFromCorruption = opened.recoveryID != nil
    }

    public func upsert(_ record: SearchRecord) throws {
        try database.transaction {
            try replace(record)
        }
        synchronizedLibraries[record.libraryID] = nil
    }

    public func upsert(_ records: [SearchRecord]) throws {
        guard !records.isEmpty else { return }
        try database.transaction {
            for record in records {
                try replace(record)
            }
        }
        for record in records { synchronizedLibraries[record.libraryID] = nil }
    }

    public func delete(libraryID: UUID, relativePath: String) throws {
        try database.transaction {
            try erase(libraryID, relativePath)
        }
        synchronizedLibraries[libraryID] = nil
    }

    public func removeLibrary(_ libraryID: UUID) throws {
        try database.transaction {
            try database.run("DELETE FROM documents WHERE library = ?", [libraryID.uuidString])
        }
        synchronizedLibraries[libraryID] = nil
    }

    /// Atomically replaces all indexed documents for a single library without affecting other libraries.
    public func replaceLibrary(_ libraryID: UUID, records: [SearchRecord]) throws {
        try database.transaction {
            try database.run("DELETE FROM documents WHERE library = ?", [libraryID.uuidString])
            for record in records where record.libraryID == libraryID {
                try replace(record)
            }
        }
        synchronizedLibraries[libraryID] = nil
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
        synchronizedLibraries = synchronizedLibraries.filter { allowedLibraryIDs.contains($0.key) }
    }

    /// Clears all indexed documents, FTS entries, and backlinks.
    public func reset() throws {
        try database.transaction { try clearDocuments() }
        synchronizedLibraries.removeAll()
    }

    /// Replaces the entire index across all libraries. Last duplicate wins.
    public func rebuild(_ records: [SearchRecord]) throws {
        try performRebuild {
            for record in records {
                try replace(record)
            }
        }
    }

    /// unicode61 indexes private-use scalars as tokens. Reserve one position
    /// between headings so a phrase cannot span two unrelated sections.
    private static let headingBoundary = "\u{E000}"

    private static let headingSeparator = "\n" + headingBoundary + "\n"

    /// Double literal occurrences in both the index and the query. Even a
    /// prefix search for the scalar then needs two consecutive copies and cannot match the single boundary token.
    private static func indexedText(_ text: String) -> String {
        guard text.utf8.contains(0xEE) else { return text }
        return text.replacingOccurrences(of: headingBoundary, with: headingBoundary + headingBoundary, options: .literal)
    }

    /// A clipped snippet may start or end at a boundary. Keep pairs and
    /// discard singletons before measuring the highlight offsets.
    private static func sourceText(_ text: String) -> String {
        guard text.utf8.contains(0xEE) else { return text }
        var result = ""
        var pending = false
        for scalar in text.unicodeScalars {
            if scalar == "\u{E000}" {
                pending.toggle()
                if pending { continue }
            } else {
                pending = false
            }
            result.unicodeScalars.append(scalar)
        }
        return result
    }

    /// FTS5 treats only the last token as a prefix when the star follows the closing quote.
    /// Keep all user input inside the quotes so it cannot introduce search operators.
    static func prefixPhrase(for query: String) -> String? {
        let input = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !input.utf8.contains(0) else { return nil }
        return "\"" + indexedText(input).replacingOccurrences(of: "\"", with: "\"\"") + "\"*"
    }

    /// Matches consecutive words, allowing a prefix for the final word.
    public func search(
        _ query: String,
        allowedLibraryIDs: Set<UUID>,
        limit: Int = 100, time: SearchTime = .live
    ) throws -> [SearchResult] {
        try search(DocumentSearchQuery(parsing: query), allowedLibraryIDs: allowedLibraryIDs, limit: limit, time: time)
    }

    /// Searches only within currently connected libraries (optionally restricted to `allowedLibraryIDs`).
    public func search(
        _ query: String,
        in libraries: [LibraryRecord],
        allowedLibraryIDs: Set<UUID>? = nil,
        limit: Int = 100, time: SearchTime = .live
    ) throws -> [SearchResult] {
        let scoped = Self.connectedLibraryIDs(from: libraries, allowedLibraryIDs: allowedLibraryIDs)
        return try connectedResults(query, libraries: libraries, scope: scoped, limit: limit, time: time, result: { $0 }) { plan in
            try results("SELECT d.library, d.path, d.revision, d.title " + plan.sql, bindings: plan.bindings)
        }
    }

    /// Searches with FTS5 contextual snippets, UTF-16 match highlight ranges, and matched section headings.
    public func searchWithSnippets(
        _ query: String,
        allowedLibraryIDs: Set<UUID>,
        limit: Int = 100, time: SearchTime = .live
    ) throws -> [SearchSnippetResult] {
        let filters = DocumentSearchQuery(parsing: query)
        guard let plan = Self.selection(filters, scope: allowedLibraryIDs, limit: limit, time: time) else { return [] }
        return try snippets(plan)
    }

    private func snippets(_ plan: Selection) throws -> [SearchSnippetResult] {
        if !plan.hasText {
            return try filterResults(plan)
        }

        // Literal record separators can occur in indexed text. Give only this
        // query's FTS insertions a shared nonce, bounded by grapheme breaks.
        let nonce = UUID().uuidString
        let startMarker = "\u{1E}\(nonce)\u{1E}"
        let endMarker = "\u{1F}\(nonce)\u{1F}"
        let bindings: [SQLiteBinding] = [.text(startMarker), .text(endMarker)] + plan.bindings

        var matches: [SearchSnippetResult] = []
        try database.readCancellable(
            """
            SELECT d.library, d.path, d.revision, d.title,
                   snippet(content_fts, 1, ?1, ?2, '…', 12),
                   snippet(content_fts, 2, ?1, ?2, '…', 24), highlight(content_fts, 1, ?1, ?2)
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
            let rawHeadingSnippet = Self.sourceText(
                SearchDatabase.text(statement, 4).replacingOccurrences(of: Self.headingSeparator, with: "\n")
            )
            let rawBodySnippet = Self.sourceText(SearchDatabase.text(statement, 5))

            // A snippet can start halfway through a heading. Replay the reader's
            // slug allocation through the marked line in the full column.
            let heading = rawHeadingSnippet.contains(startMarker) ? Self.extractMatchedHeading(
                from: SearchDatabase.text(statement, 6), startMarker: startMarker, endMarker: endMarker
            ) : nil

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
            } else if heading == nil, !bodyParsed.text.isEmpty {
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
                    matchedHeading: heading?.title,
                    matchedHeadingSlug: heading?.slug,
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
        limit: Int = 100, time: SearchTime = .live
    ) throws -> [SearchSnippetResult] {
        let scoped = Self.connectedLibraryIDs(from: libraries, allowedLibraryIDs: allowedLibraryIDs)
        return try connectedResults(query, libraries: libraries, scope: scoped, limit: limit, time: time, result: { $0.result }, fetch: snippets)
    }

    private static func extractMatchedHeading(
        from raw: String,
        startMarker: String,
        endMarker: String
    ) -> (title: String, slug: String)? {
        var slugs = MarkdownSource.HeadingSlugs()
        for line in raw.split(separator: "\n", omittingEmptySubsequences: false) where line != headingBoundary {
            if line.contains(startMarker) {
                let title = sourceText(String(line)).replacingOccurrences(of: startMarker, with: "").replacingOccurrences(of: endMarker, with: "")
                return (title, slugs.next(for: title))
            }
            _ = slugs.next(for: sourceText(String(line)))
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
        var remaining = collapsed[...]
        while let start = remaining.range(of: startMarker, options: .literal),
              let end = remaining[start.upperBound...].range(of: endMarker, options: .literal) {
            let prefix = remaining[..<start.lowerBound]
            let match = remaining[start.upperBound..<end.lowerBound]
            output.append(contentsOf: prefix)
            currentUTF16Offset += prefix.utf16.count
            if !match.isEmpty {
                let length = match.utf16.count
                highlights.append(SearchSnippetHighlight(location: currentUTF16Offset, length: length))
                output.append(contentsOf: match)
                currentUTF16Offset += length
            }
            remaining = remaining[end.upperBound...]
        }
        output.append(contentsOf: remaining)

        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return ("", [])
        }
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
            [libraryID.uuidString, Self.linkKey(relativePath)]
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

    /// Whether any note in a connected library is still at one of the given revisions.
    /// One actor call. A large set reads each library's revisions once.
    func stillHolds(_ revisions: [DocumentID: Set<String>], in scope: MatchScope) throws -> Bool {
        try Task.checkCancellation()
        let current = try revisions.filter { id, _ in
            try Task.checkCancellation()
            return scope.document(library: id.libraryID.uuidString, path: id.relativePath) != nil
        }
        var scan = Set<UUID>()
        if current.count <= 32 {
            for (note, old) in current {
                try Task.checkCancellation()
                if let revision = try indexedRevision(libraryID: note.libraryID, relativePath: note.relativePath) {
                    if old.contains(revision) { return true }
                } else if !note.relativePath.utf8.allSatisfy({ $0 < 128 }) {
                    // SQLite compares path bytes. Fall back to DocumentID
                    // equality for different Unicode spellings of a path.
                    scan.insert(note.libraryID)
                }
            }
        } else {
            scan = Set(current.keys.map(\.libraryID))
        }
        // Stream just the two needed columns. A large rename shouldn't build
        // a second copy of the entire library's revision inventory.
        for library in scan {
            var waiting = false
            try database.readCancellable("SELECT path, revision FROM documents WHERE library = ?", bindings: [.text(library.uuidString)]) { row in
                guard !waiting else { return }
                let id = DocumentID(libraryID: library, relativePath: SearchDatabase.text(row, 0))
                waiting = current[id]?.contains(SearchDatabase.text(row, 1)) == true
            }
            if waiting { return true }
        }
        return false
    }

    public func indexedRevisions(for libraryID: UUID) throws -> [String: String] {
        try indexedDocuments(for: libraryID).mapValues(\.revision)
    }

    /// An oversized document's public search revision describes the indexed excerpt.
    /// Keep its verified whole-file revision separately for matching scanner snapshots.
    struct IndexedDocument: Sendable {
        let revision: String
        let excerptSourceRevision: String?
        let modified: Int64?

        func matches(_ scanned: DocumentSnapshot, maxFileBytes: Int) -> Bool {
            let expected = scanned.item.fileSize > maxFileBytes ? excerptSourceRevision : revision
            return expected == scanned.revision
        }
    }

    func indexedDocuments(for libraryID: UUID, paths: [String]? = nil,
                          including include: @escaping (String) -> Bool = { _ in true }) throws -> [String: IndexedDocument] {
        var revisions: [String: IndexedDocument] = [:]
        let sql = "SELECT path, revision, excerpt_source_revision, modified FROM documents WHERE library = ?"
        func collect(_ statement: OpaquePointer) {
            let path = SearchDatabase.text(statement, 0)
            guard include(path) else { return }
            let source = SearchDatabase.text(statement, 2)
            revisions[path] = IndexedDocument(
                revision: SearchDatabase.text(statement, 1),
                excerptSourceRevision: source.isEmpty ? nil : source,
                modified: sqlite3_column_type(statement, 3) == SQLITE_NULL ? nil : SearchDatabase.int64(statement, 3)
            )
        }
        if let paths {
            // Keep each lookup within SQLite's parameter limit, even for a large checkout.
            for start in stride(from: 0, to: paths.count, by: 500) {
                if Task.isCancelled { throw LibraryScanError.cancelled }
                let chunk = paths[start...].prefix(500)
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                try database.run(sql + " AND path IN (\(placeholders))", [libraryID.uuidString] + chunk, row: collect)
            }
        } else {
            try database.run(sql, [libraryID.uuidString], row: collect)
        }
        return revisions
    }

    func updateModification(_ document: DocumentID, to modified: Date?) throws {
        try database.run("UPDATE documents SET modified = ? WHERE library = ? AND path = ?",
                         bindings: [.timestamp(modified), .text(document.libraryID.uuidString), .text(document.relativePath)])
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

    /// Verifies SQLite, FTS5 and the correspondence between document and full-text IDs.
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
            return try Self.hasFullTextCoverage(database)
        } catch let error as SearchDatabaseError where error.isCorruption {
            return false
        }
    }

    // MARK: - Internal Helpers for Synchronizer

    func performTransaction<Result>(_ operation: () throws -> Result) throws -> Result {
        try database.transaction(operation)
    }

    private static func hasFullTextCoverage(_ db: SearchDatabase) throws -> Bool {
        try db.run("INSERT INTO content_fts(content_fts) VALUES('integrity-check')")
        // Equal counts plus containment prove equality. Probe the compact
        // docsize primary keys without sorting or loading full-text bodies.
        var covered = false
        try db.run("""
        SELECT (SELECT count(*) FROM documents) = (SELECT count(*) FROM content_fts_docsize)
           AND NOT EXISTS (
               SELECT 1 FROM documents d
               WHERE NOT EXISTS (SELECT 1 FROM content_fts_docsize f WHERE f.id = d.id)
           )
        """) { covered = SearchDatabase.int64($0, 0) == 1 }
        return covered
    }

    private func clearDocuments() throws {
        try database.run("DELETE FROM documents")
        // The delete trigger cannot reach orphaned full-text rows.
        try database.run("DELETE FROM content_fts")
    }

    func performRebuild(_ populate: () throws -> Void) throws {
        try database.transaction {
            try clearDocuments()
            try populate()
        }
        // A rollback leaves both the previous rows and their coverage valid.
        synchronizedLibraries.removeAll()
        // Only a committed, full rebuild makes the replacement safe to reuse on launch.
        if let pendingRecoveryID {
            try SearchDatabase.completeRecovery(at: databaseURL, expecting: databaseIdentity, id: pendingRecoveryID)
            self.pendingRecoveryID = nil
        }
    }

    func eraseInTransaction(libraryID: UUID, relativePath: String) throws {
        try erase(libraryID, relativePath)
    }

    func replaceInTransaction(_ record: SearchRecord) throws {
        try replace(record)
    }

    /// Re-evaluates stored outbound link candidates for unchanged referring documents in `library`
    /// whose candidate or resolved targets intersect `changedTargetPaths`, without reading or
    /// reparsing referring documents from disk.
    func refreshBacklinksInTransaction(
        in library: LibraryRecord,
        changedTargetPaths: Set<String>,
        obsoleteSpellings: [String] = [],
        excludingSourcePaths: Set<String>
    ) throws {
        // Keep the byte-exact former SQLite keys outside the Swift set, which
        // collapses canonically equivalent names. Repair candidate keys too so
        // excerpts and later re-additions still find unchanged referring notes.
        var sortedTargets = Array(changedTargetPaths) + obsoleteSpellings
        for old in sortedTargets {
            guard let key = Self.unicodePathKey(old), !key.utf8.elementsEqual(old.utf8) else { continue }
            if Task.isCancelled { throw LibraryScanError.cancelled }
            sortedTargets.append(key)
            try database.run("""
            UPDATE OR REPLACE link_candidates SET candidate_target = ?
            WHERE candidate_target = ? AND EXISTS (
                SELECT 1 FROM documents d WHERE d.id = link_candidates.source AND d.library = ?
            )
            """, [key, old, library.id.uuidString])
        }
        sortedTargets.sort()
        let chunkSize = 499
        var affectedSources: [Int64: String] = [:]

        var startIndex = 0
        while startIndex < sortedTargets.count {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            let endIndex = min(startIndex + chunkSize, sortedTargets.count)
            let chunk = Array(sortedTargets[startIndex..<endIndex])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            let bindings = chunk.map(SQLiteBinding.text) + chunk.map(SQLiteBinding.text) + [.text(library.id.uuidString)]

            try database.run(
                """
                SELECT d.id, d.path
                FROM (
                    SELECT source FROM link_candidates WHERE candidate_target IN (\(placeholders))
                    UNION
                    SELECT source FROM links WHERE target IN (\(placeholders))
                ) affected JOIN documents d ON d.id = affected.source
                WHERE d.library = ?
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
            if Task.isCancelled { throw LibraryScanError.cancelled }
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
                            bindings: [.int64(rowID), .text(Self.linkKey(target)), .text(rawHref)]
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
                    bindings: [.int64(rowID), .text(Self.linkKey(target))]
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

    /// Keep the original spelling for display and exact lookups. Only Unicode
    /// paths need a second key for normalization changes on disk.
    static func unicodePathKey(_ path: String) -> String? {
        path.utf8.allSatisfy { $0 < 128 } ? nil : path.precomposedStringWithCanonicalMapping
    }

    /// Links compare by Unicode equivalence, independently of the spelling
    /// supplied by the source href or returned by directory enumeration.
    private static func linkKey(_ path: String) -> String {
        unicodePathKey(path) ?? path
    }

    private func replace(_ record: SearchRecord) throws {
        try erase(record.libraryID, record.relativePath)
        try database.run(
            "INSERT INTO documents(library, path, revision, title, modified, task, attachment, unicode_path) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            bindings: [.text(record.libraryID.uuidString), .text(record.relativePath), .text(record.revision), .text(record.title),
                       .timestamp(record.modifiedAt), record.facts.map { .text($0.task) } ?? .null,
                       record.facts.map { .int64($0.attachment ? 1 : 0) } ?? .null,
                       Self.unicodePathKey(record.relativePath).map(SQLiteBinding.text) ?? .null]
        )
        let rowID = database.lastID
        try insertMetadata(record.metadata, source: rowID)
        try database.run(
            "INSERT INTO content_fts(rowid, title, headings, body) VALUES (?, ?, ?, ?)",
            bindings: [
                .int64(rowID),
                .text(Self.indexedText(record.title)),
                .text(record.headings.map(Self.indexedText).joined(separator: Self.headingSeparator)),
                .text(Self.indexedText(record.body))
            ]
        )
        for target in record.outboundLinks {
            try database.run(
                "INSERT INTO links(source, target) VALUES (?, ?) ON CONFLICT DO NOTHING",
                bindings: [.int64(rowID), .text(Self.linkKey(target))]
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
                bindings: [.int64(rowID), .text(Self.linkKey(candidate.candidateTarget)), .text(candidate.rawHref),
                           .text(String(decoding: excerpts, as: UTF8.self)),
                           .int64(record.resolvedHrefs[candidate.rawHref] == candidate.candidateTarget ? 1 : 0)]
            )
        }
    }

    func results(_ sql: String, bindings: [SQLiteBinding]) throws -> [SearchResult] {
        var matches: [SearchResult] = []
        try database.readCancellable(sql, bindings: bindings) { statement in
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

    private struct Opened {
        let database: SearchDatabase
        let identity: FilesystemIdentity
        let recoveryID: UUID?
    }

    private static func openAndInitializeDatabase(at url: URL, retry: Bool = true, beforeVerification: () throws -> Void) throws -> Opened {
        var original: FilesystemIdentity?
        do {
            let opened = try SearchDatabase.withRecoveryLock(at: url) { directory, marker in
                let recoveryID = try SearchDatabase.recoveryID(in: directory, marker: marker)
                original = LibraryFileSystem.fileIdentity(of: url)
                let db = try SearchDatabase(url: url)
                guard let identity = LibraryFileSystem.fileIdentity(of: url), original == nil || original == identity else {
                    throw POSIXError(.ESTALE)
                }
                // Do not expose a new, unversioned database to another opener.
                if original == nil { try prepareSchema(db, verifyExisting: false) }
                return Opened(database: db, identity: identity, recoveryID: recoveryID)
            }
            // Keep potentially long integrity checks outside the marker lock.
            if original != nil {
                try beforeVerification()
                try prepareSchema(opened.database, verifyExisting: true)
            }
            guard opened.identity == LibraryFileSystem.fileIdentity(of: url) else { throw POSIXError(.ESTALE) }
            return opened
        } catch let error as POSIXError where retry && error.code == .ESTALE {
            // Another opener replaced the file during verification.
        } catch let error as SearchDatabaseError {
            guard retry, let original else { throw error }
            if error.isCorruption {
                do {
                    try SearchDatabase.discardCorruptDatabase(at: url, expecting: original)
                } catch let stale as POSIXError where stale.code == .ESTALE {
                    // A competing recovery already published its own marker.
                }
            } else if LibraryFileSystem.fileIdentity(of: url) == original {
                // SQLite can also report a moved file during schema validation.
                throw error
            }
        }
        // Reopen once. A stale operation must never discard its replacement.
        try Task.checkCancellation()
        return try openAndInitializeDatabase(at: url, retry: false, beforeVerification: {})
    }

    private static func prepareSchema(_ db: SearchDatabase, verifyExisting: Bool) throws {
        try db.run("PRAGMA foreign_keys = ON")

        // Refresh Unicode path keys, heading boundaries and task and attachment facts together.
        let currentVersion: Int64 = 9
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
                var version: Int64 = 0
                try db.run("PRAGMA user_version") { version = SearchDatabase.int64($0, 0) }
                guard version == currentVersion else {
                    throw SearchDatabaseError(code: SQLITE_FORMAT, message: "Unsupported search index version.")
                }
                try db.run("SELECT id, library, path, revision, title, excerpt_source_revision, modified, task, attachment, unicode_path FROM documents LIMIT 0")
                try db.run("SELECT source, tag FROM document_tags LIMIT 0")
                try db.run("SELECT source, position, alias FROM document_aliases LIMIT 0")
                try db.run("SELECT title, headings, body FROM content_fts LIMIT 0")
                try db.run("SELECT source, target FROM links LIMIT 0")
                try db.run("SELECT source, candidate_target, raw_href, excerpts, resolved FROM link_candidates LIMIT 0")
                guard try hasFullTextCoverage(db) else {
                    throw SearchDatabaseError(code: SQLITE_CORRUPT, message: "Search document and full-text IDs differ.")
                }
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
                    modified INTEGER, task TEXT, attachment INTEGER, unicode_path TEXT,
                    UNIQUE(library, path)
                )
                """
            )
            try db.run("CREATE INDEX IF NOT EXISTS documents_by_unicode_path ON documents(library, unicode_path) WHERE unicode_path IS NOT NULL")
            try db.run("CREATE INDEX IF NOT EXISTS documents_by_date ON documents(library, modified)")
            try db.run("CREATE INDEX IF NOT EXISTS documents_with_tasks ON documents(library, path) WHERE task <> ''")
            try db.run("CREATE INDEX IF NOT EXISTS documents_with_attachments ON documents(library, path) WHERE attachment = 1")
            try prepareMetadata(db)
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
                    excerpts TEXT NOT NULL,
                    resolved INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(source, candidate_target, raw_href)
                ) WITHOUT ROWID
                """
            )
            if !verifyExisting {
                try db.run("PRAGMA user_version = \(currentVersion)")
            }
            try db.run("CREATE INDEX IF NOT EXISTS link_candidates_by_target ON link_candidates(candidate_target)")
        }
    }
}
