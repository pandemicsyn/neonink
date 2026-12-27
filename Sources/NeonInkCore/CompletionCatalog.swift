import Foundation

package struct CompletionRow: Equatable, Sendable {
    package let label: String
    package let target: String
    package var headingDocument: String?
}

/// Immutable posting lists narrow substring searches before scoring. Only resolve
/// paths for the few rows we can display, even for an empty query.
package struct CompletionCatalog: Sendable {
    private struct Entry: Sendable {
        let label: String
        let name: String
        let key: String
        let target: String
    }

    private let entries: [Entry]
    private var postings: [Character: [Int]] = [:]
    private let index: WikiIndex?
    private let source: String

    private init(_ entries: [Entry], index: WikiIndex? = nil, source: String = "") {
        self.entries = entries
        self.index = index
        self.source = source
        for (i, entry) in entries.enumerated() {
            for letter in Set(entry.key) { postings[letter, default: []].append(i) }
        }
    }

    package init(tags: [String]) {
        self.init(tags.sorted().compactMap { tag in
            guard MarkdownMetadata.validTag(tag) == tag else { return nil }
            return Entry(label: "#" + tag, name: tag.lowercased(), key: tag.lowercased(), target: tag)
        })
    }

    /// Use the reader's own outline. The search index keeps comments and break
    /// tags, so its titles and numbering can name a heading the reader doesn't have.
    /// Pass `source` for the note being edited. Its links move the caret, which
    /// finds headings line by line. Leave out any the two would number differently.
    package init(document: LoadedDocument, source: String? = nil) {
        var headings = document.outline
        if let source {
            func counts(_ titles: [String]) -> [String: Int] {
                Dictionary(titles.map { (OutlineHeading.makeSlug(from: $0), 1) }, uniquingKeysWith: +)
            }
            let entries = SourceHeadingExtractor.readerHeadings(in: source, dialect: document.dialect)
            let reader = counts(headings.map(\.title)), editor = counts(entries.map(\.title))
            var slugs = MarkdownSource.HeadingSlugs()
            let found = Dictionary(uniqueKeysWithValues: entries.map { (slugs.next(for: $0.title), OutlineHeading.makeSlug(from: $0.title)) })
            headings.removeAll {
                let base = OutlineHeading.makeSlug(from: $0.title)
                return reader[base] != editor[base] || found[$0.slug] != base
            }
        }
        self.init(headings.compactMap { heading in
            let slug = heading.slug
            let title = WhitespaceNormalizer.inline(heading.title)
            guard !title.isEmpty, OutlineHeading.makeSlug(from: slug) == slug else { return nil }
            // A vault would hide `%%` in the link itself.
            let plain = slug == OutlineHeading.makeSlug(from: title) && !(document.dialect.hidesComments && title.contains("%%")) &&
                title.rangeOfCharacter(from: CharacterSet(charactersIn: "#[]|*_~<>$\\\r\n`")) == nil
            let target = plain ? title : slug
            return Entry(label: plain ? title : "\(title) (\(slug))", name: title.lowercased(), key: title.lowercased() + " " + slug, target: target)
        })
    }

    package init(paths: [String], eligible: Set<String>, aliases: [String: [String]], source: String) {
        let index = WikiIndex(paths: paths, aliases: aliases)
        self.init(eligible.sorted().map { path in
            let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
            return Entry(label: path, name: name.lowercased(), key: path.lowercased(), target: path)
        }, index: index, source: source)
    }

    package func resolve(_ path: String) -> String? {
        guard let index, let link = WikiLink.matches("[[\(path)]]").first, link.heading == nil else { return nil }
        let paths = index.targets(link, from: source)
        return paths.count == 1 ? paths.first : nil
    }

    private func shortest(_ path: String) -> String? {
        let components = path.components(separatedBy: "/")
        var choices = ["/" + path, "/" + (path as NSString).deletingPathExtension]
        let folder = source.components(separatedBy: "/").dropLast()
        let shared = zip(folder, components.dropLast()).prefix { $0.0 == $0.1 }.count
        let relative = (shared == folder.count ? "./" : String(repeating: "../", count: folder.count - shared)) +
            components.dropFirst(shared).joined(separator: "/")
        choices += [relative, (relative as NSString).deletingPathExtension]
        for i in components.indices {
            let suffix = components[i...].joined(separator: "/")
            choices += [(suffix as NSString).deletingPathExtension, suffix]
        }
        return choices.sorted { $0.count < $1.count }.first { candidate in
            guard !candidate.isEmpty, !candidate.contains("#"), !candidate.contains("|"),
                  !candidate.contains("["), !candidate.contains("]"), !candidate.contains("`") else { return false }
            return resolve(candidate) == path
        }
    }

    /// Plain-text matching alone cannot detect emphasis or other Markdown that
    /// splits a wiki reference across several leaves. Verify the final spelling
    /// (including the existing alias) with the same plugin as navigation.
    package func suggestions(for token: MarkdownCompletion) -> [CompletionRow] {
        rows(for: token.query) { target in
            guard token.kind != .tag else { return true }
            let raw = token.replacement(target)
            var matches = false
            _ = MarkdownRecordExtractor.extract(source: raw, fallbackTitle: "") { href in
                if WikiLink.decode(href)?.raw == raw { matches = true }
            }
            return matches
        }
    }

    package func rows(for query: String, limit: Int = 6, accepts: (String) -> Bool = { _ in true }) -> [CompletionRow] {
        let q = query.lowercased()
        var buckets = [[Int]](repeating: [], count: 4)
        if !q.isEmpty {
            guard let candidates = Set(q).map({ postings[$0] ?? [] }).min(by: { $0.count < $1.count }) else { return [] }
            for i in candidates {
                let entry = entries[i]
                guard entry.key.contains(q) else { continue }
                let rank: Int
                if entry.name == q { rank = 0 }
                else if entry.name.hasPrefix(q) || entry.key.hasPrefix(q) { rank = 1 }
                else if entry.key.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(q) }) { rank = 2 }
                else { rank = 3 }
                buckets[rank].append(i)
            }
        }
        var results: [CompletionRow] = []
        func append(_ i: Int) {
            let entry = entries[i]
            guard let target = index == nil ? entry.target : shortest(entry.target), accepts(target) else { return }
            results.append(.init(label: entry.label, target: target))
        }
        if q.isEmpty {
            for i in entries.indices {
                if results.count >= limit { break }
                append(i)
            }
        } else {
            for i in buckets.joined() {
                if results.count >= limit { break }
                append(i)
            }
        }
        return results
    }
}

package extension SearchIndex {
    func completionTags(in library: LibraryRecord, eligible: Set<String>) throws -> [String] {
        try tagDocuments(in: [library]).compactMap { name, documents in
            documents.contains { eligible.contains($0.relativePath) } ? name : nil
        }
    }
}
