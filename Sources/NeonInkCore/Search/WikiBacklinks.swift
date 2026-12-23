import Foundation

extension WikiIndex {
    static func candidateKey(_ path: String) -> String {
        "//wiki/" + (path as NSString).lastPathComponent.lowercased().precomposedStringWithCanonicalMapping
    }
}

extension SearchIndex {
    /// Resolve against current membership. Adding or deleting a duplicate can
    /// change a short link without modifying any of its referring documents.
    func addingWikiBacklinks(to ordinary: [SearchResult], libraryID: UUID, target: String) throws -> [SearchResult] {
        var candidates: [(SearchResult, WikiLink)] = []
        let aliases = try aliases(in: libraryID)
        let keys = Set(([target, (target as NSString).deletingPathExtension] + (aliases[target] ?? [])).map(WikiIndex.candidateKey))
        let placeholders = Array(repeating: "?", count: keys.count).joined(separator: ",")
        try database.run("""
        SELECT d.path, d.revision, d.title, c.excerpts, c.raw_href
        FROM link_candidates c JOIN documents d ON d.id = c.source
        WHERE d.library = ? AND c.candidate_target IN (\(placeholders)) AND d.path != ?
        ORDER BY d.path, c.raw_href
        """, [libraryID.uuidString] + keys.sorted() + [target]) { row in
            guard let link = WikiLink.decode(SearchDatabase.text(row, 4)) else { return }
            var item = SearchResult(libraryID: libraryID, relativePath: SearchDatabase.text(row, 0), revision: SearchDatabase.text(row, 1), title: SearchDatabase.text(row, 2))
            if let references = try? JSONDecoder().decode([IndexedLinkReference].self, from: Data(SearchDatabase.text(row, 3).utf8)) {
                item.appendReferences(references, href: SearchDatabase.text(row, 4))
            }
            candidates.append((item, link))
        }
        guard !candidates.isEmpty else { return ordinary }
        var paths: [String] = []
        try database.run("SELECT path FROM documents WHERE library = ?", [libraryID.uuidString]) { paths.append(SearchDatabase.text($0, 0)) }
        let index = WikiIndex(paths: paths, aliases: aliases)
        var results = Dictionary(uniqueKeysWithValues: ordinary.map { ($0.relativePath, $0) })
        for (item, link) in candidates where index.targets(link, from: item.relativePath) == [target] {
            if results[item.relativePath] == nil { results[item.relativePath] = item }
            else { results[item.relativePath]?.references += item.references }
        }
        return results.values.sorted { $0.relativePath < $1.relativePath }
    }
}
