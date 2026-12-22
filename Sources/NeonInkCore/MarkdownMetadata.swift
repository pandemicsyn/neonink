import Foundation
import Markdown
import Yams

/// Explicit values in source order. The index expands parent tags separately.
public struct MarkdownMetadata: Sendable, Equatable {
    public private(set) var tags: [String] = []
    public private(set) var aliases: [String] = []

    public static func frontmatterRange(in source: String) -> Range<String.Index>? {
        frontmatter(source)?.range
    }

    public static func body(from source: String) -> String {
        guard let range = frontmatterRange(in: source) else { return source }
        return String(source[range.upperBound...])
    }

    private static func frontmatter(_ source: String) -> (range: Range<String.Index>, mapping: Node.Mapping)? {
        let input = source.dropFirst(source.first == "\u{FEFF}" ? 1 : 0)
        guard input.hasPrefix("---"), let newline = input.firstIndex(where: \.isNewline),
              input[..<newline].trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        let start = input.index(after: newline)
        var cursor = start
        // Bound work on ordinary thematic breaks and malformed headers.
        while cursor < input.endIndex, input.utf8.distance(from: start, to: cursor) <= 65536 {
            let end = input[cursor...].firstIndex(where: \.isNewline) ?? input.endIndex
            let line = input[cursor..<end]
            let next = end == input.endIndex ? end : input.index(after: end)
            if line.hasPrefix("---") || line.hasPrefix("...") {
                let delimiter = line.trimmingCharacters(in: .whitespaces)
                if delimiter == "---" || delimiter == "..." {
                    let yaml = input[start..<cursor]
                    // Yams resolves anchors while composing. Alias graphs used as
                    // mapping keys can require exponential hashing even in tiny files.
                    guard isBoundedHeader(yaml),
                          let mapping = try? Yams.compose(yaml: String(yaml))?.mapping else { return nil }
                    return (source.startIndex..<next, mapping)
                }
            }
            cursor = next
        }
        return nil
    }

    /// Conservative preflight before composing an untrusted YAML tree. Bound
    /// both block indentation and flow collections, including complex keys.
    private static func isBoundedHeader(_ yaml: Substring) -> Bool {
        guard !(yaml.utf8.contains(38) && yaml.utf8.contains(42)) else { return false }
        var collections = 0
        for line in yaml.split(whereSeparator: \.isNewline) {
            if line.prefix(while: { $0.isWhitespace || $0 == "-" || $0 == "?" }).count > 64 { return false }
            for byte in line.utf8 where byte == 91 || byte == 123 {
                collections += 1
                if collections > 128 { return false }
            }
        }
        return true
    }

    public static func extract(from source: String) -> MarkdownMetadata {
        parse(source).metadata
    }

    static func parse(_ source: String) -> (metadata: MarkdownMetadata, body: String) {
        let header = frontmatter(source)
        let body = header.map { String(source[$0.range.upperBound...]) } ?? source
        var result = MarkdownMetadata()
        var seenTags = Set<String>()
        var seenAliases = Set<String>()
        func addTag(_ value: String) {
            guard let tag = validTag(value), seenTags.insert(key(tag)).inserted else { return }
            result.tags.append(tag)
        }
        if let header {
            for (property, value) in header.mapping {
                guard let name = property.scalar?.string.lowercased(), ["tags", "aliases"].contains(name) else { continue }
                for node in value.sequence.map(Array.init) ?? [value] {
                    guard let scalar = node.scalar, scalar.string.utf8.count <= 1024 else { continue }
                    let text = scalar.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, !text.utf8.contains(0) else { continue }
                    if scalar.style == .plain, text == "~" || text.lowercased() == "null" { continue }
                    if name == "tags" {
                        addTag(text)
                    } else if seenAliases.insert(key(text)).inserted {
                        result.aliases.append(text)
                    }
                }
            }
        }
        inlineTags(in: body, add: addTag)
        return (result, body)
    }

    static func key(_ value: String) -> String {
        value.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    static func validTag(_ value: String) -> String? {
        let tag = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard !tag.isEmpty, tag.utf8.count <= 256, tag.contains(where: { $0.isLetter || $0 == "_" || $0 == "-" }),
              tag.allSatisfy({ $0.isLetter || $0.isNumber || "_-/".contains($0) }),
              !tag.hasPrefix("/"), !tag.hasSuffix("/"), !tag.contains("//"),
              tag.split(separator: "/").count <= 16 else { return nil }
        return tag
    }

    // CommonMark decodes escapes and entities. Mask literal hashes before
    // parsing, then use prose nodes directly. Source columns can shift on
    // lazy blockquote/list continuations and escaped table separators.
    private static let literalHash = try! NSRegularExpression(pattern: ##"\\#|&(?:#0*35|#[xX]0*23|num);"##)
    private static let candidate = try! NSRegularExpression(
        pattern: #"\[\[[^\[\]\r\n]*\]\]|(?<![^\s(\[{"'“‘*])#([\p{L}\p{M}\p{N}_/-]+)"#
    )

    private static func inlineTags(in body: String, add: (String) -> Void) {
        guard body.utf8.contains(35),
              body.range(of: #"#([\p{L}\p{N}_-])"#, options: .regularExpression) != nil else { return }
        let protected = literalHash.stringByReplacingMatches(in: body, range: NSRange(body.startIndex..., in: body), withTemplate: "＃")
        func visit(_ node: any Markup, depth: Int) {
            guard depth < 128, !(node is Link), !(node is Image) else { return }
            if let text = node as? Markdown.Text {
                let span = text.string
                for match in candidate.matches(in: span, range: NSRange(span.startIndex..., in: span)) {
                    if let tag = Range(match.range(at: 1), in: span) { add(String(span[tag])) }
                }
                return
            }
            for child in node.children { visit(child, depth: depth + 1) }
        }
        visit(Document(parsing: protected, options: [.disableSmartOpts]), depth: 0)
    }
}
