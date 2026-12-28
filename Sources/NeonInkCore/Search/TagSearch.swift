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
            let rules = LibraryFileSystem.ExclusionRules(library.exclusions)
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
                    current = rules.excludes(path)
                        ? nil : DocumentID(libraryID: library.id, relativePath: path)
                }
                if let current { visit(SearchDatabase.text(row, 2), current) }
            }
        }
    }

    /// Shared by ranked pages, counts, collection IDs and the last-task check.
    private struct Match {
        let source: String
        let bindings: [SQLiteBinding]
        let hasText: Bool
    }

    struct Selection {
        let sql: String
        let bindings: [SQLiteBinding]
        let query: DocumentSearchQuery
        let hasText: Bool
        let time: SearchTime
    }

    /// SQLite stores UUID strings. Resolve each library once, including its
    /// current exclusions, so a stale row can never authorize its own path.
    struct MatchScope {
        let ids: Set<UUID>
        let libraries: [SearchLibraryScope]
        private var rules: [String: (UUID, LibraryFileSystem.ExclusionRules)] = [:]

        init(_ libraries: [LibraryRecord], allowedLibraryIDs: Set<UUID>? = nil) {
            let connected = libraries.filter {
                (allowedLibraryIDs?.contains($0.id) ?? true) && SearchLibraryScope($0).isReachable
            }
            self.libraries = connected.map(SearchLibraryScope.init)
            ids = Set(connected.map(\.id))
            for library in connected {
                rules[library.id.uuidString] = (library.id, .init(library.exclusions))
            }
        }

        func document(library: String, path: String) -> DocumentID? {
            guard let (id, exclusions) = rules[library], !exclusions.excludes(path) else { return nil }
            return DocumentID(libraryID: id, relativePath: path)
        }
    }

    /// The documents table is unique by library and path. Neither the FTS
    /// rowid join nor the filter subqueries multiply rows.
    private func forEachMatch(_ query: DocumentSearchQuery, in scope: MatchScope, time: SearchTime,
                              visit: @escaping (DocumentID) -> Void) throws {
        try Task.checkCancellation()
        guard let plan = Self.match(query, scope: scope.ids, time: time) else { return }
        try database.readCancellable("SELECT d.library, d.path " + plan.source, bindings: plan.bindings) { row in
            if let id = scope.document(library: SearchDatabase.text(row, 0), path: SearchDatabase.text(row, 1)) {
                visit(id)
            }
        }
    }

    /// Share the latest raw index answer between the list and the collection
    /// editor. Neither reading history nor favorites are inputs to this query.
    struct Membership {
        struct Key: Equatable {
            let version: SearchDatabase.Version
            let libraries: [SearchLibraryScope]
            let query: [UInt8]
            let day: Date?
            let zone: TimeZone?
        }

        let key: Key
        let ids: Set<DocumentID>
    }

    func matchingIDs(_ input: String, in scope: MatchScope, time: SearchTime) throws -> Set<DocumentID> {
        try Task.checkCancellation()
        guard !scope.ids.isEmpty else { return [] }
        let query = DocumentSearchQuery(parsing: input)
        let key = try Membership.Key(version: database.version(), libraries: scope.libraries, query: Array(input.utf8),
                                     day: query.dependsOnCurrentDay ? time.calendar.startOfDay(for: time.now) : nil,
                                     zone: query.hasDateFilter ? time.calendar.timeZone : nil)
        if let lastMembership, lastMembership.key == key { return lastMembership.ids }
        var ids = Set<DocumentID>()
        try forEachMatch(query, in: scope, time: time) { ids.insert($0) }
        // The monitor may not have reported a disconnect during a long read.
        // Don't cache a partial answer under the original set of roots.
        let lost = Set(scope.libraries.lazy.filter { !$0.isReachable }.map(\.id))
        try Task.checkCancellation()
        if !lost.isEmpty { return ids.filter { !lost.contains($0.libraryID) } }
        lastMembership = Membership(key: key, ids: ids)
        return ids
    }

    /// Every match, for a list that only shows the first page.
    func matchCount(_ input: String, in libraries: [LibraryRecord], allowedLibraryIDs: Set<UUID>, time: SearchTime = .live) throws -> Int {
        let scope = MatchScope(libraries, allowedLibraryIDs: allowedLibraryIDs)
        var count = 0
        try forEachMatch(DocumentSearchQuery(parsing: input), in: scope, time: time) { _ in count += 1 }
        return count
    }

    /// Whether this note still passes every other filter now that it has no
    /// unfinished tasks. A changed tag or date is a different reason to leave.
    func revisionWithoutUnfinishedTasks(_ input: String, document: DocumentID, time: SearchTime) throws -> String? {
        var query = DocumentSearchQuery(parsing: input)
        guard query.predicates.contains(.task(true)) else { return nil }
        query.predicates = query.predicates.map { $0 == .task(true) ? .task(false) : $0 }
        guard let plan = Self.match(query, scope: [document.libraryID], time: time) else { return nil }
        var revision: String?
        try database.run("SELECT d.revision " + plan.source + " AND d.path = ?",
                         bindings: plan.bindings + [.text(document.relativePath)]) { revision = SearchDatabase.text($0, 0) }
        return revision
    }

    /// Exclusions can change before the inventory catches up. Keep the ordinary
    /// one-page query cheap, then grow subsequent pages to avoid repeated small
    /// reads when many higher-ranked paths are no longer eligible.
    func connectedResults<Row>(
        _ input: String, libraries: [LibraryRecord], scope: Set<UUID>, limit: Int, time: SearchTime,
        result: (Row) -> SearchResult, fetch: (Selection) throws -> [Row]
    ) throws -> [Row] {
        let query = DocumentSearchQuery(parsing: input)
        var rules: [UUID: LibraryFileSystem.ExclusionRules] = [:]
        for library in libraries where scope.contains(library.id) {
            rules[library.id] = .init(library.exclusions)
        }
        var matches: [Row] = []
        var offset = 0
        var size = min(limit, 1024)
        while let plan = Self.selection(query, scope: scope, limit: size, offset: offset, time: time) {
            let page = try fetch(plan)
            for row in page {
                let item = result(row)
                guard let exclusions = rules[item.libraryID],
                      !exclusions.excludes(item.relativePath) else { continue }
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
        guard limit > 0, let plan = match(query, scope: scope, time: time) else { return nil }
        let rank = plan.hasText ? "bm25(content_fts, 8, 4, 1), " : ""
        return Selection(sql: plan.source + " ORDER BY " + rank + "d.library, d.path LIMIT ? OFFSET ?",
                         bindings: plan.bindings + [.int64(Int64(limit)), .int64(Int64(offset))],
                         query: query, hasText: plan.hasText, time: time)
    }

    private static func match(_ query: DocumentSearchQuery, scope: Set<UUID>, time: SearchTime) -> Match? {
        let phrase = prefixPhrase(for: query.text)
        let count = query.requiredTags.count + query.excludedTags.count + query.predicates.count
        guard !scope.isEmpty, count <= 64, query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || phrase != nil,
              phrase != nil || count > 0 || query.untagged else { return nil }
        let placeholders = Array(repeating: "?", count: scope.count).joined(separator: ",")
        var clauses = ["d.library IN (\(placeholders))"]
        var bindings = scope.map { SQLiteBinding.text($0.uuidString) }
        var from = "documents d"
        if let phrase {
            from = "content_fts JOIN documents d ON d.id = content_fts.rowid"
            clauses.append("content_fts MATCH ?")
            bindings.append(.text(phrase))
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
        return Match(source: source, bindings: bindings, hasText: phrase != nil)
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
