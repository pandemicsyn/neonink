import Foundation
import MarkdownKit

/// Internal link targets keep visible Markdown intact. Only install these
/// on reader prose, never in the search or backlink extraction pipeline.
public struct TagLink: Sendable {
    public let range: NSRange
    public let tag: String
    private static let prefix = "?neonink-tag="
    public var href: String { Self.prefix + Data(tag.utf8).base64EncodedString() }

    public static func decode(_ href: String) -> String? {
        guard href.hasPrefix(prefix), let bytes = Data(base64Encoded: String(href.dropFirst(prefix.count))),
              let tag = String(data: bytes, encoding: .utf8), MarkdownMetadata.validTag(tag) == tag else { return nil }
        return tag
    }

    public static func matches(_ text: String) -> [Self] {
        guard text.utf8.contains(35) else { return [] }
        return MarkdownMetadata.candidate.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).compactMap {
            guard let span = Range($0.range(at: 1), in: text), let tag = MarkdownMetadata.validTag(String(text[span])) else { return nil }
            return Self(range: $0.range, tag: tag)
        }
    }

    private static let entity = try! NSRegularExpression(pattern: #"&(?:#[0-9]{1,7}|#[xX][0-9A-Fa-f]{1,6}|num);"#)

    private static func mapped(_ displayed: String, source: String) -> [(link: Self, start: Int)] {
        guard source.utf8.contains(35) else { return [] }
        let raw = source as NSString
        // Match by hash ordinal so escaped hashes stay plain even if
        // smart punctuation or escaped Markdown shifts character offsets.
        let hashes = displayed.utf16.enumerated().compactMap { $0.element == 35 ? $0.offset : nil }
        var originals = source.utf16.enumerated().compactMap { $0.element == 35 ? $0.offset : nil }
        if source.utf8.contains(38) {
            // Entity hashes are syntax. A decoded hash occupies a display
            // position but must never become a tag action.
            var positions = Set(originals)
            for match in entity.matches(in: source, range: NSRange(location: 0, length: source.utf16.count)) {
                // CommonMark consumes backslashes in pairs. An odd final
                // backslash makes the ampersand literal, so the source and
                // displayed hashes already correspond for this token.
                var start = match.range.location
                while start > 0, raw.character(at: start - 1) == 92 { start -= 1 }
                guard (match.range.location - start).isMultiple(of: 2) else { continue }
                let token = raw.substring(with: match.range).lowercased()
                positions.remove(match.range.location + 1)
                let hex = token.hasPrefix("&#x")
                if token == "&num;" || Int(token.dropFirst(hex ? 3 : 2).dropLast(), radix: hex ? 16 : 10) == 35 {
                    positions.insert(match.range.location)
                }
            }
            originals = positions.sorted()
        }
        guard hashes.count == originals.count else { return [] }
        let positions = Dictionary(uniqueKeysWithValues: zip(hashes, originals))
        return matches(displayed).compactMap { link in
            guard let start = positions[link.range.location], raw.character(at: start) == 35,
                  start == 0 || raw.character(at: start - 1) != 92 else { return nil }
            return (link, start)
        }
    }

    /// Live Preview keeps the source spelling. Count an escape or entity as one decoded
    /// scalar while extending the hit area across the entire original tag.
    package static func sourceMatches(_ source: String, displayed: String) -> [Self] {
        guard source != displayed else { return matches(source) }
        return mapped(displayed, source: source).compactMap { link, start in
            let index = String.Index(utf16Offset: start, in: source)
            let scalars = source.unicodeScalars
            var cursor = index
            for scalar in ("#" + link.tag).unicodeScalars {
                guard cursor < scalars.endIndex else { return nil }
                // Only consume escapes for punctuation allowed inside a tag.
                // mapped already excludes escaped and entity-encoded hashes.
                if scalars[cursor] == "\\", scalar == "_" || scalar == "-" || scalar == "/" {
                    scalars.formIndex(after: &cursor)
                    guard cursor < scalars.endIndex else { return nil }
                }
                if scalars[cursor] == scalar { scalars.formIndex(after: &cursor) }
                else if scalars[cursor] == "&", let end = scalars[cursor...].prefix(34).firstIndex(of: ";") {
                    cursor = scalars.index(after: end)
                } else { return nil }
            }
            let range = NSRange(index..<cursor, in: source)
            return Self(range: range, tag: link.tag)
        }
    }

    static func nodes(_ displayed: String, source: String, followsWiki: Bool) -> [MarkdownNode] {
        let value = displayed as NSString
        var nodes: [MarkdownNode] = []
        var cursor = 0
        for (link, start) in mapped(displayed, source: source) {
            if followsWiki && start == 0 { continue }
            let range = link.range
            let offset = range.location
            if offset > cursor { nodes.append(TextNode(range: nil, text: value.substring(with: NSRange(location: cursor, length: offset - cursor)))) }
            let label = TextNode(range: nil, text: value.substring(with: range))
            nodes.append(LinkNode(range: nil, destination: link.href, title: "Search tag " + link.tag, children: [label]))
            cursor = NSMaxRange(range)
        }
        if cursor < value.length { nodes.append(TextNode(range: nil, text: value.substring(from: cursor))) }
        return nodes
    }
}
