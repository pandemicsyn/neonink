import Foundation

/// The library scope is always supplied separately by the caller. Filters intersect
/// with that scope and with one another, before ranking and limiting results.
public struct DocumentSearchQuery: Sendable, Equatable {
    public var text: String
    public var requiredTags: [String]
    public var excludedTags: [String]
    public var untagged: Bool
    public var predicates: [SearchPredicate] = []

    public init(text: String = "", requiredTags: [String] = [], excludedTags: [String] = [], untagged: Bool = false) {
        self.text = text
        self.requiredTags = requiredTags
        self.excludedTags = excludedTags
        self.untagged = untagged
    }

    public init(parsing input: String) {
        self.init()
        var quoted = false
        var words: [String] = []
        for word in input.split(whereSeparator: \.isWhitespace) {
            let lower = word.lowercased()
            if !quoted, lower == "is:untagged" {
                untagged = true
            } else if !quoted, lower.hasPrefix("tag:"), let tag = MarkdownMetadata.validTag(String(word.dropFirst(4))) {
                requiredTags.append(tag)
            } else if !quoted, lower.hasPrefix("-tag:"), let tag = MarkdownMetadata.validTag(String(word.dropFirst(5))) {
                excludedTags.append(tag)
            } else if !quoted, let predicate = SearchPredicate(lower) {
                predicates.append(predicate)
            } else {
                words.append(String(word))
                for character in word where character == "\"" { quoted.toggle() }
            }
        }
        text = words.joined(separator: " ")
    }
}

package extension MarkdownMetadata {
    /// Each document belongs to each branch at most once, including implicit ancestors.
    var tagPaths: Set<String> {
        var keys = Set<String>()
        for tag in tags {
            var path = ""
            for part in MarkdownMetadata.key(tag).split(separator: "/") {
                if !path.isEmpty { path += "/" }
                path += part
                keys.insert(path)
            }
        }
        return keys
    }
}

extension SearchIndex {
    static func prepareMetadata(_ db: SearchDatabase) throws {
        try db.run("""
        CREATE TABLE IF NOT EXISTS document_tags (
            source INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
            tag TEXT NOT NULL, PRIMARY KEY(source, tag)
        ) WITHOUT ROWID
        """)
        try db.run("CREATE INDEX IF NOT EXISTS tags_by_name ON document_tags(tag, source)")
        try db.run("""
        CREATE TABLE IF NOT EXISTS document_aliases (
            source INTEGER NOT NULL REFERENCES documents(id) ON DELETE CASCADE,
            position INTEGER NOT NULL, alias TEXT NOT NULL, PRIMARY KEY(source, position)
        ) WITHOUT ROWID
        """)
    }

    func insertMetadata(_ metadata: MarkdownMetadata, source: Int64) throws {
        for path in metadata.tagPaths {
            try database.run("INSERT INTO document_tags(source, tag) VALUES (?, ?)", bindings: [.int64(source), .text(path)])
        }
        for (position, alias) in metadata.aliases.enumerated() {
            try database.run("INSERT INTO document_aliases(source, position, alias) VALUES (?, ?, ?)",
                             bindings: [.int64(source), .int64(Int64(position)), .text(alias)])
        }
    }

    /// Like indexedRevisions, this is an inventory read for one caller-authorized library.
    public func aliases(in libraryID: UUID) throws -> [String: [String]] {
        var result: [String: [String]] = [:]
        try database.run("""
        SELECT d.path, a.alias FROM documents d JOIN document_aliases a ON a.source = d.id
        WHERE d.library = ? ORDER BY d.path, a.position
        """, [libraryID.uuidString]) { row in
            result[SearchDatabase.text(row, 0), default: []].append(SearchDatabase.text(row, 1))
        }
        return result
    }

    public func tagCounts(in libraries: [LibraryRecord], allowedLibraryIDs: Set<UUID>? = nil) throws -> [String: Int] {
        var counts: [String: Int] = [:]
        try forEachTag(in: libraries, allowedLibraryIDs: allowedLibraryIDs) { name, _ in
            counts[name, default: 0] += 1
        }
        return counts
    }

    /// The primary key covers synthetic ancestors too. Reading the memberships
    /// in one pass keeps counts and uncapped document lists in agreement.
    func tagDocuments(in libraries: [LibraryRecord]) throws -> [String: [DocumentID]] {
        var documents: [String: [DocumentID]] = [:]
        try forEachTag(in: libraries, allowedLibraryIDs: nil) { name, id in
            documents[name, default: []].append(id)
        }
        return documents
    }

    private func forEachTag(in libraries: [LibraryRecord], allowedLibraryIDs: Set<UUID>?,
                            visit: @escaping (String, DocumentID) -> Void) throws {
        var scope = Self.connectedLibraryIDs(from: libraries, allowedLibraryIDs: allowedLibraryIDs)
        for library in libraries where scope.remove(library.id) != nil {
            let rules = LibraryFileSystem.normalizedExclusions(library.exclusions)
            // All memberships for a note are adjacent. Resolve its path once,
            // including when exclusions hide the entire group.
            var lastRow: Int64?
            var current: DocumentID?
            try database.run("""
            SELECT d.id, d.path, t.tag FROM documents d JOIN document_tags t ON t.source = d.id
            WHERE d.library = ? ORDER BY d.path
            """, [library.id.uuidString]) { row in
                let id = SearchDatabase.int64(row, 0)
                if id != lastRow {
                    lastRow = id
                    let path = SearchDatabase.text(row, 1)
                    current = LibraryFileSystem.isPathExcluded(relativePath: path, normalizedExclusions: rules)
                        ? nil : DocumentID(libraryID: library.id, relativePath: path)
                }
                if let current { visit(SearchDatabase.text(row, 2), current) }
            }
        }
    }

    struct Selection {
        /// Everything before the order and page, whose two bindings come last.
        let source: String
        let order: String
        let bindings: [SQLiteBinding]
        let query: DocumentSearchQuery
        let hasText: Bool
        let time: SearchTime

        var sql: String { source + " ORDER BY \(order) LIMIT ? OFFSET ?" }
    }

    /// Every match, for a list that only shows the first page. Skip the ranking
    /// and stream the paths because exclusions can be newer than the index.
    func matchCount(_ input: String, in libraries: [LibraryRecord], allowedLibraryIDs: Set<UUID>, time: SearchTime = .live) throws -> Int {
        let scope = Self.connectedLibraryIDs(from: libraries, allowedLibraryIDs: allowedLibraryIDs)
        guard let plan = Self.selection(DocumentSearchQuery(parsing: input), scope: scope, limit: 1, time: time) else { return 0 }
        var rules: [String: [String]] = [:]
        for library in libraries where scope.contains(library.id) {
            rules[library.id.uuidString] = LibraryFileSystem.normalizedExclusions(library.exclusions)
        }
        var count = 0
        try database.run("SELECT d.library, d.path " + plan.source, bindings: Array(plan.bindings.dropLast(2))) { row in
            guard let exclusions = rules[SearchDatabase.text(row, 0)],
                  !LibraryFileSystem.isPathExcluded(relativePath: SearchDatabase.text(row, 1), normalizedExclusions: exclusions) else { return }
            count += 1
        }
        return count
    }

    /// Whether this note still passes every other filter now that it has no
    /// unfinished tasks. A changed tag or date is a different reason to leave.
    func matchesWithoutTasks(_ input: String, document: DocumentID, time: SearchTime) throws -> Bool {
        var query = DocumentSearchQuery(parsing: input)
        guard query.predicates.contains(.task(true)) else { return false }
        query.predicates = query.predicates.map { $0 == .task(true) ? .task(false) : $0 }
        guard let plan = Self.selection(query, scope: [document.libraryID], limit: 1, time: time) else { return false }
        var found = false
        try database.run("SELECT 1 " + plan.source + " AND d.path = ?",
                         bindings: plan.bindings.dropLast(2) + [.text(document.relativePath)]) { _ in found = true }
        return found
    }

    /// Exclusions can change before the inventory catches up. Keep the ordinary
    /// one-page query cheap, then grow subsequent pages to avoid repeated small
    /// reads when many higher-ranked paths are no longer eligible.
    func connectedResults<Row>(
        _ input: String, libraries: [LibraryRecord], scope: Set<UUID>, limit: Int, time: SearchTime,
        result: (Row) -> SearchResult, fetch: (Selection) throws -> [Row]
    ) throws -> [Row] {
        let query = DocumentSearchQuery(parsing: input)
        var rules: [UUID: [String]] = [:]
        for library in libraries where scope.contains(library.id) {
            rules[library.id] = LibraryFileSystem.normalizedExclusions(library.exclusions)
        }
        var matches: [Row] = []
        var offset = 0
        var size = min(limit, 1024)
        while let plan = Self.selection(query, scope: scope, limit: size, offset: offset, time: time) {
            let page = try fetch(plan)
            for row in page {
                let item = result(row)
                guard let exclusions = rules[item.libraryID],
                      !LibraryFileSystem.isPathExcluded(relativePath: item.relativePath, normalizedExclusions: exclusions) else { continue }
                matches.append(row)
                if matches.count == limit { return matches }
            }
            if page.count < size { break }
            offset += page.count
            size = min(1024, max(64, size * 2))
        }
        return matches
    }

    static func selection(_ query: DocumentSearchQuery, scope: Set<UUID>, limit: Int, offset: Int = 0, time: SearchTime = .live) -> Selection? {
        let phrase = prefixPhrase(for: query.text)
        let count = query.requiredTags.count + query.excludedTags.count + query.predicates.count
        guard !scope.isEmpty, limit > 0, count <= 64, !query.text.utf8.contains(0),
              phrase != nil || count > 0 || query.untagged else { return nil }
        let placeholders = Array(repeating: "?", count: scope.count).joined(separator: ",")
        var clauses = ["d.library IN (\(placeholders))"]
        var bindings = scope.map { SQLiteBinding.text($0.uuidString) }
        var from = "documents d"
        var order = "d.library, d.path"
        if let phrase {
            from = "content_fts JOIN documents d ON d.id = content_fts.rowid"
            clauses.append("content_fts MATCH ?")
            bindings.append(.text(phrase))
            order = "bm25(content_fts, 8, 4, 1), " + order
        }
        if query.untagged {
            clauses.append("NOT EXISTS (SELECT 1 FROM document_tags t WHERE t.source = d.id)")
        }
        for (tags, op) in [(query.requiredTags, "IN"), (query.excludedTags, "NOT IN")] {
            for raw in tags {
                guard let tag = MarkdownMetadata.validTag(raw) else { return nil }
                clauses.append("d.id \(op) (SELECT source FROM document_tags WHERE tag = ?)")
                bindings.append(.text(MarkdownMetadata.key(tag)))
            }
        }
        for predicate in query.predicates {
            switch predicate {
            case .task(let required):
                clauses.append(required ? "d.task <> ''" : "d.task = ''")
            case .attachment(let required):
                clauses.append(required ? "d.attachment = 1" : "d.attachment = 0")
            case .modified(let date, let negated):
                guard let range = date.bounds(time) else { return nil }
                var conditions: [String] = []
                if let lower = range.lowerBound {
                    conditions.append("d.modified >= ?")
                    bindings.append(.timestamp(lower))
                }
                if let upper = range.upperBound {
                    conditions.append("d.modified < ?")
                    bindings.append(.timestamp(upper))
                }
                guard !conditions.isEmpty else { return nil }
                clauses.append((negated ? "NOT " : "") + "(" + conditions.joined(separator: " AND ") + ")")
            }
        }
        let source = "FROM \(from) WHERE \(clauses.joined(separator: " AND "))"
        return Selection(source: source, order: order, bindings: bindings + [.int64(Int64(limit)), .int64(Int64(offset))], query: query, hasText: phrase != nil, time: time)
    }

    public func search(_ query: DocumentSearchQuery, allowedLibraryIDs: Set<UUID>, limit: Int = 100, time: SearchTime = .live) throws -> [SearchResult] {
        guard let plan = Self.selection(query, scope: allowedLibraryIDs, limit: limit, time: time) else { return [] }
        return try results("SELECT d.library, d.path, d.revision, d.title " + plan.sql, bindings: plan.bindings)
    }
}

public struct TagSuggestion: Equatable, Sendable {
    public let name: String
    public let count: Int
}

extension SearchIndex {
    func tagSuggestions(in libraries: [LibraryRecord]) throws -> [TagSuggestion] {
        try tagCounts(in: libraries).compactMap { name, count in
            MarkdownMetadata.validTag(name) == nil ? nil : TagSuggestion(name: name, count: count)
        }.sorted { $0.name < $1.name }
    }

    /// Parent keys are synthetic. Show the deepest matching branches, without
    /// turning them into text snippets or accidental reader jump targets.
    func filterResults(_ plan: Selection) throws -> [SearchSnippetResult] {
        let required = Set(plan.query.requiredTags.map(MarkdownMetadata.key))
        let tagColumn = required.isEmpty ? "NULL" : "(SELECT group_concat(tag, ' ') FROM document_tags WHERE source = d.id)"
        var rows: [SearchSnippetResult] = []
        try database.run("SELECT d.library, d.path, d.revision, d.title, " + tagColumn + ", d.task, d.modified " + plan.sql, bindings: plan.bindings) { row in
            guard let library = UUID(uuidString: SearchDatabase.text(row, 0)) else { return }
            let result = SearchResult(libraryID: library, relativePath: SearchDatabase.text(row, 1),
                                      revision: SearchDatabase.text(row, 2), title: SearchDatabase.text(row, 3))
            let filters = plan.query
            var evidence: [SearchEvidence] = []
            if filters.predicates.contains(.task(true)) { evidence.append(.task(SearchDatabase.text(row, 5))) }
            if filters.predicates.contains(.attachment(true)) { evidence.append(.fileLink) }
            if !required.isEmpty {
                let tags = SearchDatabase.text(row, 4).split(separator: " ").map(String.init)
                let parents = Set(tags.compactMap { tag in tag.lastIndex(of: "/").map { String(tag[..<$0]) } })
                evidence.append(.tags(tags.filter { tag in
                    !parents.contains(tag) && required.contains { tag == $0 || tag.hasPrefix($0 + "/") }
                }.map { "#" + $0 }.joined(separator: "  ")))
            }
            if filters.untagged { evidence.append(.detail("Untagged")) }
            if filters.hasDateFilter {
                let date = Date(timeIntervalSince1970: Double(SearchDatabase.int64(row, 6)))
                evidence.append(.detail("Modified " + date.formatted(Date.FormatStyle(
                    date: .abbreviated, time: .omitted, calendar: plan.time.calendar, timeZone: plan.time.calendar.timeZone
                ))))
            }
            // A note can only match an exclusion by what it lacks.
            if evidence.isEmpty { evidence = filters.summary(time: plan.time).map(SearchEvidence.detail) }
            rows.append(SearchSnippetResult(result: result, matchedHeading: nil, matchedHeadingSlug: nil,
                                            evidence: evidence, snippet: "", highlights: []))
        }
        return rows
    }
}
