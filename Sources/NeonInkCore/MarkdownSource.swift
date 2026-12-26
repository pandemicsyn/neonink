import MarkdownKit

/// Search consumes the original AST. Only the reader installs image rewriting.
enum MarkdownSource {
    static func parser(maxBytes: Int = DocumentSource.defaultMaxRenderBytes) -> MarkdownParser {
        MarkdownParser(plugins: [], limits: .init(maximumInputBytes: maxBytes))
    }

    struct HeadingSlugs {
        /// Each key is already in use, including generated suffixes.
        private var nextSuffix: [String: Int] = [:]

        mutating func next(for title: String) -> String {
            let base = OutlineHeading.makeSlug(from: title.isEmpty ? "Untitled Heading" : title)
            guard var suffix = nextSuffix[base] else {
                nextSuffix[base] = 1
                return base
            }
            while nextSuffix["\(base)-\(suffix)"] != nil { suffix += 1 }
            nextSuffix[base] = suffix + 1
            let slug = "\(base)-\(suffix)"
            nextSuffix[slug] = 1
            return slug
        }
    }
}
