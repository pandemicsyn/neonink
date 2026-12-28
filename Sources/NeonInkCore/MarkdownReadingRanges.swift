import Foundation
import Markdown

/// Sorted half-open UTF-8 ranges in the exact input, including CRLF.
package struct MarkdownReadingRanges: Sendable {
    package let code: [Range<Int>]
    package let math: [Range<Int>]
    package let comments: [Range<Int>]
    struct HeadingBlock {
        let start: Int
        let level: Int
        let isSetext: Bool
        let itemEnd: Int?
        let underlineStart: Int?
        let hasNestedContinuation: Bool
    }

    let headings: [Int: HeadingBlock]

    private enum Kind { case code, math, comment }
    private struct Span {
        let kind: Kind
        let end: Int
    }

    /// A link title is prose. Stop protecting the destination at whitespace.
    /// Never protect a backtick, which may close code around the address.
    private static let destinations = try! NSRegularExpression(pattern: #"(?i)(?:\b[a-z][a-z0-9+.\-]{0,31}://|\bwww\.)[^\s)>`]+"#)

    /// Reference definitions disappear from the parsed tree. Only a label
    /// at a block boundary can introduce a destination this way.
    private static let definition = try! NSRegularExpression(
        pattern: #"^[ ]{0,3}(?:>[ \t]{0,4}|(?:[-+*]|[0-9]{1,9}[.)])[ \t]{1,4})*"#
            + #"(\[(?:\\.|[^\[\]\\\r\n]){1,999}\]:[ \t]*(<(?:\\.|[^<>\\\r\n])*>|[^< \t\r\n][^ \t\r\n]*))"#
    )

    package init(in source: String, codeOnly: Bool = false) {
        let bytes = Array(source.utf8)
        var lines = [0]
        for i in bytes.indices where bytes[i] == 10 || (bytes[i] == 13 && (i + 1 == bytes.count || bytes[i + 1] != 10)) {
            lines.append(i + 1)
        }
        // Parse the same block boundaries as Read, mapping inserted blank
        // lines back to the original bytes for projection and tag edits.
        var inserted = IndexSet()
        let separated = ReadingBreaks.separateBlocks(source) { inserted.insert($0) }
        let originalLines = lines
        if !inserted.isEmpty {
            lines = []
            for (index, start) in originalLines.enumerated() {
                lines.append(start)
                if inserted.contains(index) { lines.append(index + 1 < originalLines.count ? originalLines[index + 1] : bytes.count) }
            }
        }
        func offset(_ point: SourceLocation) -> Int {
            guard lines.indices.contains(point.line - 1) else { return bytes.count }
            return min(bytes.count, lines[point.line - 1] + max(0, point.column - 1))
        }
        var spans: [Int: Span] = [:]
        var headings: [Int: HeadingBlock] = [:]
        var ignored = Array(repeating: false, count: bytes.count)
        var boundaries = Set<Int>()
        var continuations = IndexSet()
        var missingHTML = Set<String>()
        // MarkdownKit's MathExtractionPlugin can cross paragraphs only
        // between bare $$ siblings separated by plain text paragraphs.
        func displayPairs(_ parent: any Markup) {
            var opener: Int?
            for child in parent.children {
                guard let paragraph = child as? Paragraph, let range = paragraph.range,
                      paragraph.children.allSatisfy({ $0 is Markdown.Text || $0 is SoftBreak || $0 is LineBreak || $0 is InlineHTML }) else {
                    opener = nil
                    continue
                }
                let start = offset(range.lowerBound), end = offset(range.upperBound)
                guard start < end else { opener = nil; continue }
                let text = String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if text == "$$", bytes[start] == 36 {
                    // Link each marker to the next. Overlap resolution skips
                    // one inside a comment and pairs the visible markers.
                    if let prior = opener { spans[prior] = Span(kind: .math, end: start + 2) }
                    opener = start
                } else if text.hasPrefix("$$"), text.hasSuffix("$$") { opener = nil }
            }
        }
        func visit(_ node: any Markup, depth: Int) {
            if node is Document || node is BlockQuote || node is ListItem { displayPairs(node) }
            if let html = node as? InlineHTML, node.range == nil { missingHTML.insert(html.rawHTML) }
            if let range = node.range {
                let start = offset(range.lowerBound), end = offset(range.upperBound)
                if node is Paragraph || node is Heading, range.lowerBound.line < range.upperBound.line {
                    continuations.insert(integersIn: range.lowerBound.line..<range.upperBound.line)
                }
                if node is Paragraph || node is Heading || node is Markdown.Table.Cell { boundaries.insert(start) }
                if let heading = node as? Heading, start < end {
                    // Inline ranges can be absent (e.g. unmatched strikethrough).
                    let item = heading.parent as? ListItem
                    let setext = range.lowerBound.line != range.upperBound.line
                    var line = range.lowerBound.line - 1
                    // cmark includes leading reference definitions in a Setext
                    // block's range. Count the actual title lines from its underline.
                    var underlineStart: Int?
                    if setext {
                        let marker: UInt8 = heading.level == 1 ? 61 : 45
                        for candidate in range.lowerBound.line..<range.upperBound.line {
                            let row = bytes[lines[candidate]..<(candidate + 1 < lines.count ? lines[candidate + 1] : bytes.count)]
                            let content = row.drop(while: { $0.isIndent || $0 == 62 })
                            if content.first == marker, content.drop(while: { $0 == marker }).allSatisfy({ $0.isIndent || $0.isEOL }) {
                                underlineStart = lines[candidate]
                                if bytes[start] == 91 {
                                    let breaks = heading.children.filter { $0 is SoftBreak || $0 is LineBreak }.count
                                    line = max(line, candidate - 1 - breaks)
                                }
                                break
                            }
                        }
                    }
                    // A bare dash under a parent paragraph becomes a Setext
                    // underline. Attach it to the next nested block instead.
                    let parent = item?.parent?.parent as? ListItem
                    let nested = (parent?.range?.lowerBound.line ?? range.lowerBound.line) < range.lowerBound.line
                    headings[lines[line]] = HeadingBlock(
                        start: max(start, lines[line]), level: heading.level, isSetext: setext,
                        itemEnd: item?.range.map { offset($0.upperBound) }, underlineStart: underlineStart,
                        hasNestedContinuation: nested && heading.indexInParent == 0 && (item?.childCount ?? 0) > 1
                    )
                }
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
        visit(Document(parsing: separated, options: [.disableSmartOpts]), depth: 0)
        if source.contains("]:") {
            for (index, start) in lines.enumerated() where !continuations.contains(index) {
                let end = index + 1 < lines.count ? lines[index + 1] : bytes.count
                guard start < end, bytes[start..<end].contains(58) else { continue }
                let line = String(decoding: bytes[start..<end], as: UTF8.self)
                if let match = Self.definition.firstMatch(in: line, options: .anchored, range: NSRange(line.startIndex..., in: line)),
                   let label = Range(match.range(at: 1), in: line),
                   let range = Range(match.range(at: 2), in: line) {
                    // Only cmark can tell whether this whole line, including any
                    // title, disappears as a definition or remains visible prose.
                    guard Document(parsing: String(line[label.lowerBound...]), options: [.disableSmartOpts]).childCount == 0 else { continue }
                    let destination = start + line[..<range.lowerBound].utf8.count
                    for i in destination..<(destination + line[range].utf8.count) { ignored[i] = true }
                }
            }
        }
        // An interrupting table can leave preceding HTML leaves without
        // ranges. Only protect tags actually seen by the Markdown parser.
        var cursor = 0
        while cursor < bytes.count {
            let start = cursor
            cursor += 1
            if bytes[start] == 60, !missingHTML.isEmpty {
                var end = cursor
                while end < bytes.count, bytes[end] != 62, bytes[end] != 60, !bytes[end].isEOL { end += 1 }
                // Leave other text for the link scan, as in [a < b](path).
                if end < bytes.count, bytes[end] == 62,
                   missingHTML.contains(String(decoding: bytes[start...end], as: UTF8.self)) {
                    for j in start...end { ignored[j] = true }
                    cursor = end + 1
                }
            } else if bytes[start] == 93, cursor < bytes.count, bytes[cursor] == 40 {
                cursor += 1
                while cursor < bytes.count, bytes[cursor].isIndent { cursor += 1 }
                let destination = cursor
                let angle = cursor < bytes.count && bytes[cursor] == 60
                if angle { cursor += 1 }
                var depth = 0, closed = !angle
                while cursor < bytes.count, !bytes[cursor].isEOL {
                    let b = bytes[cursor]
                    if b == 96 || (b == 92 && cursor + 1 < bytes.count && bytes[cursor + 1] == 96) { break }
                    if b == 92, cursor + 1 < bytes.count, !bytes[cursor + 1].isEOL { cursor += 2; continue }
                    if angle {
                        if b == 60 { break }
                        if b == 62 { cursor += 1; closed = true; break }
                    } else {
                        if b.isIndent || (b == 41 && depth == 0) { break }
                        if b == 40 { depth += 1 }
                        if b == 41 { depth -= 1 }
                    }
                    cursor += 1
                }
                if closed {
                    for j in destination..<cursor { ignored[j] = true }
                } else { cursor = destination + 1 }
            }
        }
        if bytes.contains(47) || bytes.contains(46) {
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
        var inlineDollar: Int?
        var displayDollar: Int?
        var percent: (index: Int, standalone: Bool)?
        var block = 0, prefix = true, i = 0
        while i < bytes.count {
            if boundaries.contains(i) { block += 1; displayDollar = nil }
            let b = bytes[i]
            if b.isEOL {
                if prefix {
                    if percent?.standalone == false { percent = nil }
                    displayDollar = nil
                    block += 1
                }
                inlineDollar = nil
                prefix = true
                i += b == 13 && i + 1 < bytes.count && bytes[i + 1] == 10 ? 2 : 1
                continue
            }
            let atStart = prefix
            if !b.isIndent && b != 62 { prefix = false }
            if let span = spans[i], span.kind == .code {
                i = span.end
                block += 1
                inlineDollar = nil
                continue
            }
            if ignored[i] { i += 1; continue }
            // Escaping a backtick prevents it opening code in prose, but
            // the same run can close a span where backslashes are literal.
            let escapedTick = b == 92 && i + 1 < bytes.count && bytes[i + 1] == 96
            if b == 92, !escapedTick, i + 1 < bytes.count, !bytes[i + 1].isEOL { i += 2; continue }
            if escapedTick { i += 1 }
            if b == 96 || escapedTick {
                var end = i + 1
                while end < bytes.count, bytes[end] == 96 { end += 1 }
                let width = end - i
                if let prior = ticks[width], prior.block == block { spans[prior.index] = Span(kind: .code, end: end) }
                if escapedTick {
                    ticks[width] = nil
                    if width > 1 { ticks[width - 1] = (i + 1, block) }
                } else { ticks[width] = (i, block) }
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
                    if let start = inlineDollar { spans[start] = Span(kind: .math, end: i + 1) }
                    inlineDollar = nil
                }
                if i + 1 < bytes.count, bytes[i + 1] > 32 { inlineDollar = i }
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
            // Insert Link edits Markdown source. Reader-only math and vault
            // comments must not mask the code delimiters inside a label.
            if codeOnly, span.kind != .code { i += 1; continue }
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
        self.headings = headings
    }
}
