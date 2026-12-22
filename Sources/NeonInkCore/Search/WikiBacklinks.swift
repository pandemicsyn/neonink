import Foundation

extension WikiIndex {
    static func candidateKey(_ path: String) -> String {
        "//wiki/" + (path as NSString).lastPathComponent.lowercased()
    }
}

extension SearchIndex {
    /// Resolve against current membership. Adding or deleting a duplicate can
    /// change a short link without modifying any of its referring documents.
    func addingWikiBacklinks(to ordinary: [SearchResult], libraryID: UUID, target: String) throws -> [SearchResult] {
        var candidates: [(SearchResult, WikiLink)] = []
        try database.run("""
        SELECT d.path, d.revision, d.title, c.excerpts, c.raw_href
        FROM link_candidates c JOIN documents d ON d.id = c.source
        WHERE d.library = ? AND c.candidate_target IN (?, ?) AND d.path != ?
        ORDER BY d.path, c.raw_href
        """, [libraryID.uuidString, WikiIndex.candidateKey(target), WikiIndex.candidateKey((target as NSString).deletingPathExtension), target]) { row in
            guard let link = WikiLink.decode(SearchDatabase.text(row, 4)) else { return }
            var item = SearchResult(libraryID: libraryID, relativePath: SearchDatabase.text(row, 0), revision: SearchDatabase.text(row, 1), title: SearchDatabase.text(row, 2))
            item.references = (try? JSONDecoder().decode([IndexedLinkReference].self, from: Data(SearchDatabase.text(row, 3).utf8))) ?? []
            candidates.append((item, link))
        }
        guard !candidates.isEmpty else { return ordinary }
        var paths: [String] = []
        try database.run("SELECT path FROM documents WHERE library = ?", [libraryID.uuidString]) { paths.append(SearchDatabase.text($0, 0)) }
        let index = WikiIndex(paths: paths)
        var results = Dictionary(uniqueKeysWithValues: ordinary.map { ($0.relativePath, $0) })
        for (item, link) in candidates where index.targets(link, from: item.relativePath) == [target] {
            if results[item.relativePath] == nil { results[item.relativePath] = item }
            else { results[item.relativePath]?.references += item.references }
        }
        return results.values.sorted { $0.relativePath < $1.relativePath }
    }
}
