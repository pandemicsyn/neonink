import Foundation

/// Inputs of tag membership and wiki completion caches. Look up only the
/// verified paths, using the same normalized tag keys that search returns.
package struct IndexedNoteMetadata: Equatable, Sendable {
    package var revision: String?
    package var tags = Set<String>()
    package var aliases: [String] = []
    package var hasLinks = false
}

package extension SearchIndex {
    func metadata(for ids: Set<DocumentID>) throws -> [DocumentID: IndexedNoteMetadata] {
        var result: [DocumentID: IndexedNoteMetadata] = [:]
        for id in ids {
            var metadata = IndexedNoteMetadata()
            let bindings = [id.libraryID.uuidString, id.relativePath]
            try database.run("""
            SELECT tag FROM document_tags WHERE source = (SELECT id FROM documents WHERE library = ? AND path = ?)
            """, bindings) { row in
                metadata.tags.insert(SearchDatabase.text(row, 0))
            }
            try database.run("""
            SELECT alias FROM document_aliases WHERE source = (SELECT id FROM documents WHERE library = ? AND path = ?)
            ORDER BY position
            """, bindings) { row in
                metadata.aliases.append(SearchDatabase.text(row, 0))
            }
            try database.run("""
            SELECT COALESCE(NULLIF(d.excerpt_source_revision, ''), d.revision),
                EXISTS (SELECT 1 FROM links WHERE source = d.id) OR
                EXISTS (SELECT 1 FROM link_candidates WHERE source = d.id)
            FROM documents d WHERE d.library = ? AND d.path = ?
            """, bindings) { row in
                metadata.revision = SearchDatabase.text(row, 0)
                metadata.hasLinks = SearchDatabase.int64(row, 1) != 0
            }
            result[id] = metadata
        }
        return result
    }
}
