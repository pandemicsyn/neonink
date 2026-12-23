import Foundation
import Markdown
import MarkdownKit

/// MarkdownKit drops custom schemes during mapping. Recover only actual links,
/// after its input limit has passed, keeping the original ranges and children.
/// This reader-only plugin never rewrites Markdown or participates in indexing.
struct ReaderNoteLinks: ASTPlugin {
    let source: String

    func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        // cmark can emit identical or missing ranges in prose interrupted by
        // a table. Pair rejected destinations in reading order and verify every
        // range and the total count before accepting any replacements.
        var rejected: [(range: SourceRange?, token: ReaderNoteToken?)] = []
        // Bound expansion from repeated references to a long definition.
        var remaining = DocumentSource.defaultMaxRenderBytes
        func collect(_ node: any Markup, depth: Int) {
            guard depth <= MarkdownParser.ResourceLimits.default.maximumNestingDepth else { return }
            if let link = node as? Markdown.Link {
                let destination = link.destination
                guard LinkNode(range: nil, destination: destination, title: nil, children: []).destination == nil else { return }
                var token: ReaderNoteToken?
                if let href = destination, href.utf8.count <= min(remaining, 16384),
                   href.lowercased().hasPrefix("neonink://open?") {
                    remaining -= href.utf8.count
                    token = ReaderNoteToken(href: href)
                }
                rejected.append((link.range, token))
            } else if !(node is Markdown.Image) {
                for child in node.children { collect(child, depth: depth + 1) }
            }
        }
        collect(Markdown.Document(parsing: source), depth: 0)
        guard rejected.contains(where: { $0.token != nil }) else { return nodes }
        var index = 0
        var aligned = true
        let rewritten = AST.transform(nodes) { node in
            if node is ImageNode { return .skipChildren(node) }
            guard let link = node as? LinkNode, link.destination == nil else { return .unchanged }
            guard rejected.indices.contains(index), rejected[index].range == link.range else {
                aligned = false
                return .skipChildren(link)
            }
            defer { index += 1 }
            guard let token = rejected[index].token else { return .skipChildren(link) }
            return .skipChildren(LinkNode(range: link.range, destination: token.encoded, title: link.title, children: link.children))
        }
        return aligned && index == rejected.count ? rewritten : nodes
    }
}

package struct ReaderNoteToken {
    package static let prefix = "?neonink-note="
    let href: String
    var encoded: String { Self.prefix + Data(href.utf8).base64EncodedString() }

    package static func candidate(from token: String) -> URL? {
        guard token.hasPrefix(prefix), token.utf8.count <= 22000,
              let data = Data(base64Encoded: String(token.dropFirst(prefix.count))),
              let href = String(data: data, encoding: .utf8) else { return nil }
        return URL(string: href, encodingInvalidCharacters: false)
    }
}
