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

    /// While typing, a leading rule followed by a blank line and prose
    /// should not disable completion for the rest of the note.
    static func hasUnfinishedHeader(_ prefix: Substring) -> Bool {
        guard let header = headerBounds(in: prefix, atEOF: false), header.end == nil else { return false }
        let first = header.yaml.prefix { $0 != "\r" && $0 != "\n" && $0 != "\r\n" }
        return first.endIndex == prefix.endIndex || !first.trimmingCharacters(in: .whitespaces).isEmpty
    }

    static func frontmatter(_ source: String) -> (range: Range<String.Index>, mapping: Node.Mapping)? {
        guard let (yaml, closing) = headerBounds(in: source[...], atEOF: true), let end = closing else { return nil }
        // Alias graphs used as mapping keys can require exponential hashing.
        guard isBoundedHeader(yaml), hasNoYAMLReferences(yaml),
              let mapping = try? Yams.compose(yaml: String(yaml))?.mapping else { return nil }
        return (source.startIndex..<end, mapping)
    }

    /// A missing end denotes an unfinished header still within the byte budget.
    private static func headerBounds(in source: Substring, atEOF: Bool) -> (yaml: Substring, end: String.Index?)? {
        let bytes = source.utf8
        var cursor = bytes.startIndex
        if bytes.starts(with: "\u{FEFF}".utf8) { bytes.formIndex(&cursor, offsetBy: 3) }
        guard bytes[cursor...].starts(with: "---".utf8) else { return nil }

        // Scan bytes so a missing newline (even on the closing delimiter) cannot
        // make us walk a multi-megabyte line. Only slice the source at line starts.
        func readLine(through bound: String.Index) -> Substring.UTF8View? {
            let start = cursor
            while cursor < bound, bytes[cursor] != 10, bytes[cursor] != 13 {
                bytes.formIndex(after: &cursor)
            }
            let end = cursor
            if cursor < bytes.endIndex {
                guard cursor < bound else { return nil }
                let cr = bytes[cursor] == 13
                bytes.formIndex(after: &cursor)
                if cr, cursor < bytes.endIndex, bytes[cursor] == 10 { bytes.formIndex(after: &cursor) }
            }
            return bytes[start..<end]
        }

        let maxBytes = 65536
        let openingBound = bytes.index(cursor, offsetBy: maxBytes, limitedBy: bytes.endIndex) ?? bytes.endIndex
        guard let opening = readLine(through: openingBound), opening.endIndex < cursor,
              String(decoding: opening, as: UTF8.self).trimmingCharacters(in: .whitespaces) == "---" else { return nil }
        let start = cursor
        let lastStart = bytes.index(start, offsetBy: maxBytes, limitedBy: bytes.endIndex) ?? bytes.endIndex
        // Allow a full payload plus one bounded closing line, including trailing spaces.
        let bound = bytes.index(lastStart, offsetBy: maxBytes, limitedBy: bytes.endIndex) ?? bytes.endIndex
        while cursor < bytes.endIndex, cursor <= lastStart {
            let lineStart = cursor
            guard let line = readLine(through: bound) else { return nil }
            // A completion token still follows the last line of a prefix.
            if !atEOF, line.endIndex == cursor { break }
            guard line.starts(with: "---".utf8) || line.starts(with: "...".utf8) else { continue }
            let delimiter = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            guard delimiter == "---" || delimiter == "..." else { continue }
            return (source[start..<lineStart], cursor)
        }
        guard cursor <= lastStart else { return nil }
        return (source[start...], nil)
    }

    /// Conservative preflight before composing an untrusted YAML tree. Bound
    /// both block indentation and flow collections, including complex keys.
    private static func isBoundedHeader(_ yaml: Substring) -> Bool {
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

    /// Yams resolves aliases during composition and exposes no public token stream.
    /// The reserved @ cannot start a YAML token, but is legal in scalar text,
    /// comments and tag URIs. The probe contains no anchors or aliases. Only
    /// read values and offsets from the original after this check succeeds.
    private static func hasNoYAMLReferences(_ yaml: Substring) -> Bool {
        let anchor = UInt8(ascii: "&")
        let alias = UInt8(ascii: "*")
        let reserved = UInt8(ascii: "@")
        guard yaml.utf8.contains(anchor) || yaml.utf8.contains(alias) else { return true }
        let probe = yaml.utf8.map { $0 == anchor || $0 == alias ? reserved : $0 }
        do {
            return try Yams.compose(yaml: String(decoding: probe, as: UTF8.self))?.mapping != nil
        } catch YamlError.duplicatedKeysInMapping {
            // Distinct keys such as 'A&B' and 'A@B' may now look identical.
            // Retry once with distinct escapes, all still forbidden at token start.
            var escaped: [UInt8] = []
            for byte in yaml.utf8 {
                switch byte {
                case anchor: escaped.append(contentsOf: "@a".utf8)
                case alias: escaped.append(contentsOf: "@b".utf8)
                case reserved: escaped.append(contentsOf: "@@".utf8)
                default: escaped.append(byte)
                }
            }
            return (try? Yams.compose(yaml: String(decoding: escaped, as: UTF8.self))?.mapping) != nil
        } catch {
            return false
        }
    }

    public static func extract(from source: String) -> MarkdownMetadata {
        parse(source).metadata
    }

    static func parse(_ source: String, includeInlineTags: Bool = true) -> (metadata: MarkdownMetadata, body: String) {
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
        if includeInlineTags { inlineTags(in: body, add: addTag) }
        return (result, body)
    }

    public static func key(_ value: String) -> String {
        value.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    public static func validTag(_ value: String) -> String? {
        try? validateTag(value).get()
    }

    package enum TagError: Error { case syntax, numeric, tooLong, tooDeep }

    package static func validateTag(_ value: String) -> Result<String, TagError> {
        let tag = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard tag.utf8.count <= 256 else { return .failure(.tooLong) }
        guard !tag.isEmpty, tag.allSatisfy({ $0.isLetter || $0.isNumber || "_-/".contains($0) }),
              !tag.hasPrefix("/"), !tag.hasSuffix("/"), !tag.contains("//") else { return .failure(.syntax) }
        guard tag.split(separator: "/").count <= 16 else { return .failure(.tooDeep) }
        guard tag.contains(where: { $0.isLetter || $0 == "_" || $0 == "-" }) else { return .failure(.numeric) }
        return .success(tag)
    }

    // CommonMark decodes escapes and entities. Mask literal hashes before
    // parsing, then use prose nodes directly. Source columns can shift on
    // lazy blockquote/list continuations and escaped table separators.
    private static let literalHash = try! NSRegularExpression(pattern: ##"\\#|&(?:#0*35|#[xX]0*23|num);"##)
    static let candidate = try! NSRegularExpression(
        pattern: #"\[\[[^\[\]\r\n]*\]\]|(?<![^\s(\[{"'“‘*])#([\p{L}\p{M}\p{N}_/-]+)"#
    )

    static func inlineTags(in body: String, add: (String) -> Void) {
        guard MarkdownPrefilter.hasTagCandidate(body) else { return }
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
