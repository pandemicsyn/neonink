import Foundation

package struct PlannedQueryChange: Sendable, Equatable {
    package let id: UUID
    package let expectedQuery: String
    package let newQuery: String

    package init(id: UUID, expectedQuery: String, newQuery: String) {
        self.id = id
        self.expectedQuery = expectedQuery
        self.newQuery = newQuery
    }
}

package extension TagRename {
    /// Keep the raw token boundaries, including whitespace on both sides of
    /// a removed filter. Reuse the search parser for individual filter tokens.
    func rewriteQuery(_ raw: String) throws -> (query: String, contradictions: Set<String>) {
        var quoted = false
        var result = ""
        var cursor = raw.startIndex
        var required = [String: String]()
        var excluded = [String: String]()
        for word in raw.split(whereSeparator: \.isWhitespace) {
            defer { for character in word where character == "\"" { quoted.toggle() } }
            guard !quoted else { continue }
            let filter = DocumentSearchQuery(parsing: String(word))
            let negative = !filter.excludedTags.isEmpty
            guard let tag = filter.requiredTags.first ?? filter.excludedTags.first else { continue }
            let next = replacement(tag) ?? tag
            guard MarkdownMetadata.validTag(next) != nil else { throw Unsafe.syntax }
            let original = MarkdownMetadata.key(tag)
            let key = MarkdownMetadata.key(next)
            let seen = negative ? excluded[key] : required[key]
            result += raw[cursor..<word.startIndex]
            cursor = word.endIndex
            if let seen, seen != original { continue }
            if negative { excluded[key] = original } else { required[key] = original }
            result += word.dropLast(tag.count) + next
        }
        result += raw[cursor...]
        return (result, Set(required.keys).intersection(excluded.keys))
    }
}
