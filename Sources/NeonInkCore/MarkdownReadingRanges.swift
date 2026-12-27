import Foundation
import Markdown

/// Sorted half-open UTF-8 ranges in the exact input, including CRLF.
package struct MarkdownReadingRanges: Sendable {
    package let code: [Range<Int>]
    package let math: [Range<Int>]
    package let comments: [Range<Int>]

    private enum Kind { case code, math, comment }
    private struct Span {
        let kind: Kind
        let end: Int
    }

    /// A link title is prose. Stop protecting the destination at whitespace.
    private static let destinations = try! NSRegularExpression(pattern: #"(?i)(?:\]\([ \t]*|\b[a-z][a-z0-9+.\-]{0,31}://|\bwww\.)[^\s)>]+"#)

    package init(in source: String) {
        let bytes = Array(source.utf8)
        var lines = [0]
        for i in bytes.indices where bytes[i] == 10 || (bytes[i] == 13 && (i + 1 == bytes.count || bytes[i + 1] != 10)) {
            lines.append(i + 1)
        }
        func offset(_ point: SourceLocation) -> Int {
            guard lines.indices.contains(point.line - 1) else { return bytes.count }
            return min(bytes.count, lines[point.line - 1] + max(0, point.column - 1))
        }
        var spans: [Int: Span] = [:]
        var ignored = Array(repeating: false, count: bytes.count)
        var boundaries = Set<Int>()
        func visit(_ node: any Markup, depth: Int) {
            if let range = node.range {
                let start = offset(range.lowerBound), end = offset(range.upperBound)
                if node is Paragraph || node is Heading || node is Markdown.Table.Cell { boundaries.insert(start) }
                if start < end, node is CodeBlock {
                    spans[start] = Span(kind: .code, end: end)
                    boundaries.insert(start)
                    boundaries.insert(end)
                    return
                }
                if start < end, node is InlineHTML || node is HTMLBlock {
                    for i in start..<end { ignored[i] = true }
                    return
                }
            }
            if depth < 128 { for child in node.children { visit(child, depth: depth + 1) } }
        }
        visit(Document(parsing: source, options: [.disableSmartOpts]), depth: 0)
        if bytes.contains(47) || bytes.contains(93) || bytes.contains(46) {
            var priorUnit = 0, priorByte = 0
            let text = source as NSString
            for match in Self.destinations.matches(in: source, range: NSRange(location: 0, length: text.length)) {
                let start = priorByte + text.substring(with: NSRange(location: priorUnit, length: match.range.location - priorUnit)).utf8.count
                priorByte = start + text.substring(with: match.range).utf8.count
                priorUnit = NSMaxRange(match.range)
                for i in start..<priorByte { ignored[i] = true }
            }
        }

        // Index the next compatible closer for each opener as we encounter
        // it. An unmatched opener must never consume the rest of the block.
        var ticks: [Int: (index: Int, block: Int)] = [:]
        var inlineDollars: [Int] = []
        var displayDollar: Int?
        var percent: (index: Int, standalone: Bool)?
        var block = 0, prefix = true, i = 0
        while i < bytes.count {
            if boundaries.contains(i) { block += 1 }
            let b = bytes[i]
            if b.isEOL {
                if prefix {
                    if percent?.standalone == false { percent = nil }
                    block += 1
                }
                inlineDollars.removeAll(keepingCapacity: true)
                prefix = true
                i += b == 13 && i + 1 < bytes.count && bytes[i + 1] == 10 ? 2 : 1
                continue
            }
            let atStart = prefix
            if !b.isIndent && b != 62 { prefix = false }
            if let span = spans[i], span.kind == .code {
                i = span.end
                block += 1
                inlineDollars.removeAll(keepingCapacity: true)
                continue
            }
            if ignored[i] { i += 1; continue }
            if b == 92, i + 1 < bytes.count, !bytes[i + 1].isEOL { i += 2; continue }
            if b == 96 {
                var end = i + 1
                while end < bytes.count, bytes[end] == b { end += 1 }
                let width = end - i
                if let prior = ticks[width], prior.block == block { spans[prior.index] = Span(kind: .code, end: end) }
                ticks[width] = (i, block)
                i = end
                continue
            }
            let doubled = i + 1 < bytes.count && bytes[i + 1] == b
            if b == 36, doubled {
                if let prior = displayDollar { spans[prior] = Span(kind: .math, end: i + 2) }
                displayDollar = i
                i += 2
            } else if b == 36 {
                if i > 0, bytes[i - 1] > 32, i + 1 == bytes.count || !(48...57).contains(bytes[i + 1]) {
                    for start in inlineDollars { spans[start] = Span(kind: .math, end: i + 1) }
                    inlineDollars.removeAll(keepingCapacity: true)
                }
                if i + 1 < bytes.count, bytes[i + 1] > 32 { inlineDollars.append(i) }
                i += 1
            } else if b == 37, doubled {
                if let prior = percent { spans[prior.index] = Span(kind: .comment, end: i + 2) }
                percent = (i, atStart)
                i += 2
            } else { i += 1 }
        }

        // Resolve overlaps once, in source order. A delimiter inside an
        // earlier closed span can never open a second span.
        var code: [Range<Int>] = [], math: [Range<Int>] = [], comments: [Range<Int>] = []
        i = 0
        while i < bytes.count {
            guard let span = spans[i] else { i += 1; continue }
            switch span.kind {
            case .code: code.append(i..<span.end)
            case .math: math.append(i..<span.end)
            case .comment: comments.append(i..<span.end)
            }
            i = span.end
        }
        self.code = code
        self.math = math
        self.comments = comments
    }
}
