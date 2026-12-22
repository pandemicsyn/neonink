import MarkdownKit

/// Search consumes the original AST. Only the reader installs image rewriting.
enum MarkdownSource {
    static func parser(maxBytes: Int = DocumentSource.defaultMaxRenderBytes) -> MarkdownParser {
        MarkdownParser(plugins: [], limits: .init(maximumInputBytes: maxBytes))
    }

    struct HeadingSlugs {
        private var counts: [String: Int] = [:]

        mutating func next(for title: String) -> String {
            let base = OutlineHeading.makeSlug(from: title.isEmpty ? "Untitled Heading" : title)
            let count = counts[base, default: 0]
            counts[base] = count + 1
            return count == 0 ? base : "\(base)-\(count)"
        }
    }
}
