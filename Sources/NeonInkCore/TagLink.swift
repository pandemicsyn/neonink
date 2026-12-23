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

    static func nodes(_ displayed: String, source: String, followsWiki: Bool) -> [MarkdownNode] {
        let value = displayed as NSString
        // Match by hash ordinal so escaped hashes stay plain even if
        // smart punctuation or escaped Markdown shifts character offsets.
        let hashes = displayed.utf16.enumerated().compactMap { $0.element == 35 ? $0.offset : nil }
        var originals = source.utf16.enumerated().compactMap { $0.element == 35 ? $0.offset : nil }
        if source.utf8.contains(38) {
            // Entity hashes are syntax. A decoded hash occupies a display
            // position but must never become a tag action.
            var positions = Set(originals)
            for match in entity.matches(in: source, range: NSRange(location: 0, length: source.utf16.count)) {
                let token = (source as NSString).substring(with: match.range).lowercased()
                positions.remove(match.range.location + 1)
                let hex = token.hasPrefix("&#x")
                if token == "&num;" || Int(token.dropFirst(hex ? 3 : 2).dropLast(), radix: hex ? 16 : 10) == 35 {
                    positions.insert(match.range.location)
                }
            }
            originals = positions.sorted()
        }
        guard hashes.count == originals.count else { return [TextNode(range: nil, text: displayed)] }
        let positions = Dictionary(uniqueKeysWithValues: zip(originals, hashes))
        var nodes: [MarkdownNode] = []
        var cursor = 0
        for link in matches(source) {
            if followsWiki && link.range.location == 0 { continue }
            guard let offset = positions[link.range.location], offset >= cursor else { continue }
            let range = NSRange(location: offset, length: link.range.length)
            guard NSMaxRange(range) <= value.length, value.substring(with: range) == "#" + link.tag else { continue }
            if offset > cursor { nodes.append(TextNode(range: nil, text: value.substring(with: NSRange(location: cursor, length: offset - cursor)))) }
            let label = TextNode(range: nil, text: value.substring(with: range))
            nodes.append(LinkNode(range: nil, destination: link.href, title: "Search tag " + link.tag, children: [label]))
            cursor = NSMaxRange(range)
        }
        if cursor < value.length { nodes.append(TextNode(range: nil, text: value.substring(from: cursor))) }
        return nodes
    }
}
