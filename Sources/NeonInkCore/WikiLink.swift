import Foundation
import Markdown
import MarkdownKit

public struct WikiLink: Sendable {
    public let raw: String
    public let path: String
    public let heading: String?
    public let label: String
    public let span: NSRange
    public let body: NSRange
    public let width: Int?
    public let height: Int?

    public let caption: String?

    public var imageDescription: String {
        caption ?? "\((path as NSString).lastPathComponent), image attachment"
    }

    package var isAttachmentEmbed: Bool {
        let ext = (path as NSString).pathExtension
        return raw.hasPrefix("!") && !ext.isEmpty && DocumentFormat.from(fileExtension: ext) == nil
    }

    public var isImage: Bool {
        raw.hasPrefix("!") && ["png", "jpg", "jpeg", "heic", "webp", "gif", "tiff", "bmp"].contains((path as NSString).pathExtension.lowercased())
    }

    private static let prefix = "?neonink-wiki="
    public var href: String { Self.prefix + Data(raw.utf8).base64EncodedString() }

    public static func decode(_ href: String) -> Self? {
        guard href.hasPrefix(prefix), let data = Data(base64Encoded: String(href.dropFirst(prefix.count))),
              let raw = String(data: data, encoding: .utf8), let link = matches(raw).first, link.raw == raw else { return nil }
        return link
    }

    fileprivate static let pattern = try! NSRegularExpression(pattern: #"!?\[\[([^\[\]|\r\n]+)(?:\|([^\[\]\r\n]+))?\]\]"#)

    /// Call only on plain text leaves. Offsets use TextKit's UTF-16 coordinates.
    public static func matches(_ text: String) -> [Self] {
        guard MarkdownPrefilter.hasWikiMarker(text) else { return [] }
        let source = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: source.length)).compactMap { match in
            var start = match.range.location
            while start > 0, source.character(at: start - 1) == 92 { start -= 1 }
            guard (match.range.location - start).isMultiple(of: 2) else { return nil }
            let raw = source.substring(with: match.range)
            var target = source.substring(with: match.range(at: 1))
            if match.range(at: 2).location != NSNotFound, target.hasSuffix("\\") { target.removeLast() }
            let parts = target.components(separatedBy: "#")
            let path = parts[0].trimmingCharacters(in: .whitespaces)
            let heading = parts.dropFirst().joined(separator: "#").trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty || !heading.isEmpty else { return nil }
            let alias = match.range(at: 2)
            let value = alias.location == NSNotFound ? "" : source.substring(with: alias)
            let dims = value.lowercased().components(separatedBy: "x")
            let sizes = dims.compactMap(Int.init).filter { (1...16384).contains($0) }
            let sized = raw.hasPrefix("!") && sizes.count == dims.count && (1...2).contains(sizes.count)
            let body = sized || value.isEmpty ? match.range(at: 1) : alias
            let caption = value.trimmingCharacters(in: .whitespaces)
            return Self(raw: raw, path: path, heading: heading.isEmpty ? nil : heading, label: source.substring(with: body), span: match.range, body: body, width: sized ? sizes.first : nil, height: sized && sizes.count == 2 ? sizes.last : nil, caption: sized || caption.isEmpty ? nil : caption)
        }
    }

    public func displaySize(_ natural: CGSize) -> CGSize {
        guard let width, natural.width > 0 else { return natural }
        return CGSize(width: CGFloat(width), height: height.map { CGFloat($0) } ?? natural.height * CGFloat(width) / natural.width)
    }
}

/// MarkdownKit unescapes punctuation. Pair matches with the original source
/// before splitting a text leaf so escaped examples stay literal.
struct WikiPlugin: ASTPlugin {
    let lines: [Substring]
    let includeTags: Bool
    init(_ source: String, includeTags: Bool = false) { self.includeTags = includeTags; lines = source.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) }

    /// When a table interrupts a paragraph, cmark emits a range-less
    /// paragraph and counts its bytes as part of the header. Recover only
    /// matching subtrees' coordinates. Keep the original AST (including
    /// references resolved elsewhere in the document) authoritative.
    func interruptedRanges(_ nodes: [MarkdownNode], includeOrdinaryLinks: Bool = false) -> [UUID: SourceRange] {
        var ranges: [UUID: SourceRange] = [:]
        func copy(_ original: MarkdownNode, _ parsed: MarkdownNode, offset: Int) {
            guard original.contentFingerprint == parsed.contentFingerprint else { return }
            if let range = parsed.range {
                func shift(_ point: SourceLocation) -> SourceLocation {
                    SourceLocation(line: point.line + offset, column: point.column, source: nil)
                }
                ranges[original.id] = shift(range.lowerBound)..<shift(range.upperBound)
            }
            for (a, b) in zip(original.children, parsed.children) { copy(a, b, offset: offset) }
        }
        for (paragraph, table) in zip(nodes, nodes.dropFirst()) {
            guard paragraph is ParagraphNode, paragraph.range == nil, table is TableNode,
                  let head = table.children.first as? TableHeadNode, let range = head.range else { continue }
            let start = range.lowerBound.line - 1
            guard lines.indices.contains(start) else { continue }
            var header = start
            var remaining = range.upperBound.column - range.lowerBound.column
            while lines.indices.contains(header), remaining > lines[header].utf8.count {
                remaining -= lines[header].utf8.count + 1
                header += 1
            }
            guard header > start, lines.indices.contains(header + 1), remaining == lines[header].utf8.count else { continue }
            let parser = MarkdownSource.parser()
            let prose = lines[start..<header].joined(separator: "\n")
            if includeOrdinaryLinks || MarkdownPrefilter.hasWikiMarker(prose) || (includeTags && prose.utf8.contains(35)), case .parsed(let doc, _) = parser.parseOutcome(prose),
               doc.children.count == 1, let first = doc.children.first {
                copy(paragraph, first, offset: start)
            }
            if includeOrdinaryLinks || MarkdownPrefilter.hasWikiMarker(String(lines[header])) || (includeTags && lines[header].utf8.contains(35)), case .parsed(let doc, _) = parser.parseOutcome(lines[header...header + 1].joined(separator: "\n")),
               let first = doc.children.first as? TableNode, let parsed = first.children.first {
                copy(head, parsed, offset: header)
            }
        }
        return ranges
    }

    func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        visit(nodes, recovered: interruptedRanges(nodes), skipping: [])
    }

    func visit(_ nodes: [MarkdownNode], recovered: [UUID: SourceRange], skipping: Set<UUID>) -> [MarkdownNode] {
        // AST.transform visits each paragraph before its inline children.
        var paragraph: SourceRange?
        var cell: SourceRange?
        return AST.transform(nodes) { node in
            let sourceRange = recovered[node.id] ?? node.range
            if node is ParagraphNode { paragraph = sourceRange }
            if node is TableCellNode { cell = sourceRange }
            if node is LinkNode || node is ImageNode || skipping.contains(node.id) { return .skipChildren(node) }
            guard let text = node as? TextNode, MarkdownPrefilter.hasWikiMarker(text.text) || (includeTags && text.text.utf8.contains(35)), let range = sourceRange,
                  lines.indices.contains(range.lowerBound.line - 1), range.upperBound.line == range.lowerBound.line else { return .unchanged }
            let bytes = lines[range.lowerBound.line - 1].utf8
            let offset = max(0, range.lowerBound.column - 1)
            let length = max(0, range.upperBound.column - range.lowerBound.column)
            // cmark reuses the first line's content column for every leaf
            // in a paragraph. Replace that prefix with this line's actual
            // indentation and quote markers, keeping the inline byte offset.
            var startByte = offset
            var lengthInSource = length
            if let paragraph, range.lowerBound.line > paragraph.lowerBound.line,
               range.lowerBound.line <= paragraph.upperBound.line {
                // Only strip quote markers belonging to enclosing blocks.
                let first = lines[paragraph.lowerBound.line - 1].utf8
                var quotes = first.prefix(max(0, paragraph.lowerBound.column - 1)).count { $0 == 62 }
                let prefix = bytes.prefix { byte in
                    if byte == 62, quotes > 0 { quotes -= 1; return true }
                    return byte == 32 || byte == 9
                }
                startByte = prefix.count + max(0, offset - (paragraph.lowerBound.column - 1))
            } else if let cell, cell.lowerBound.line == range.lowerBound.line {
                // GFM removes the backslash from each escaped pipe before
                // parsing inlines. Map both endpoints within this cell only.
                let cellStart = max(0, cell.lowerBound.column - 1)
                var cursor = cellStart
                for byte in bytes.dropFirst(cellStart) {
                    if cursor >= startByte + lengthInSource { break }
                    if byte == 124, cursor > cellStart, bytes[bytes.index(bytes.startIndex, offsetBy: cursor - 1)] == 92 {
                        if cursor <= startByte { startByte += 1 }
                        else { lengthInSource += 1 }
                    }
                    cursor += 1
                }
            }
            let raw = String(decoding: bytes.dropFirst(startByte).prefix(lengthInSource), as: UTF8.self)
            // MarkdownKit maps raw HTML comments to text leaves too.
            if raw.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("<!--") { return .unchanged }
            let matches = WikiLink.matches(raw)
            func prose(_ displayed: String, source: String, followsWiki: Bool = false) -> [MarkdownNode] {
                guard includeTags else { return [TextNode(range: nil, text: displayed)] }
                return TagLink.nodes(displayed, source: source, followsWiki: followsWiki)
            }
            guard !matches.isEmpty else {
                guard includeTags, raw.utf8.contains(35) else { return .unchanged }
                return .replaceMany(prose(text.text, source: raw))
            }
            let value = text.text as NSString
            // Pair the bracket spans, including escaped pairs. Smart quotes,
            // entities and escaped pipes change the interior in MarkdownKit.
            let original = WikiLink.pattern.matches(in: raw, range: NSRange(location: 0, length: raw.utf16.count))
            let displayed = WikiLink.pattern.matches(in: text.text, range: NSRange(location: 0, length: value.length))
            guard displayed.count == original.count else { return .unchanged }
            var cursor = 0
            var result: [MarkdownNode] = []
            var rawCursor = 0
            var column = startByte + 1
            var ordinal = 0
            for link in matches {
                while ordinal < original.count, original[ordinal].range.location < link.span.location { ordinal += 1 }
                guard ordinal < displayed.count else { break }
                let found = displayed[ordinal].range
                let prefix = (raw as NSString).substring(with: NSRange(location: rawCursor, length: link.span.location - rawCursor))
                if found.location > cursor { result += prose(value.substring(with: NSRange(location: cursor, length: found.location - cursor)), source: prefix, followsWiki: rawCursor > 0) }
                column += prefix.utf8.count
                let start = SourceLocation(line: range.lowerBound.line, column: column, source: nil)
                let end = SourceLocation(line: start.line, column: column + link.raw.utf8.count, source: nil)
                result.append(LinkNode(range: start..<end, destination: link.href, title: link.raw, children: [TextNode(range: nil, text: link.label)]))
                cursor = NSMaxRange(found)
                column = end.column
                rawCursor = NSMaxRange(link.span)
            }
            if cursor < value.length { result += prose(value.substring(from: cursor), source: (raw as NSString).substring(from: rawCursor), followsWiki: true) }
            return .replaceMany(result)
        }
    }
}
