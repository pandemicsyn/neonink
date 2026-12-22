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
        guard text.contains("[[") else { return [] }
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
            return Self(raw: raw, path: path, heading: heading.isEmpty ? nil : heading, label: source.substring(with: body), span: match.range, body: body, width: sized ? sizes.first : nil, height: sized && sizes.count == 2 ? sizes.last : nil)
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
    init(_ source: String) { lines = source.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) }

    func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        // AST.transform visits each paragraph before its inline children.
        var paragraph: SourceRange?
        var cell: SourceRange?
        return AST.transform(nodes) { node in
            if node is ParagraphNode { paragraph = node.range }
            if node is TableCellNode { cell = node.range }
            if node is LinkNode || node is ImageNode { return .skipChildren(node) }
            guard let text = node as? TextNode, text.text.contains("[["), let range = text.range,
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
                let prefix = bytes.prefix { $0 == 32 || $0 == 9 || $0 == 62 }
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
            let matches = WikiLink.matches(raw)
            guard !matches.isEmpty else { return .unchanged }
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
                if found.location > cursor { result.append(TextNode(range: nil, text: value.substring(with: NSRange(location: cursor, length: found.location - cursor)))) }
                column += prefix.utf8.count
                let start = SourceLocation(line: range.lowerBound.line, column: column, source: nil)
                let end = SourceLocation(line: start.line, column: column + link.raw.utf8.count, source: nil)
                result.append(LinkNode(range: start..<end, destination: link.href, title: link.raw, children: [TextNode(range: nil, text: link.label)]))
                cursor = NSMaxRange(found)
                column = end.column
                rawCursor = NSMaxRange(link.span)
            }
            if cursor < value.length { result.append(TextNode(range: nil, text: value.substring(from: cursor))) }
            return .replaceMany(result)
        }
    }
}
