import Foundation
import Markdown

package struct MarkdownDialect: Equatable, Sendable {
    package var hardLineBreaks: Bool
    package var hidesComments: Bool

    package init(hardLineBreaks: Bool = false, hidesComments: Bool = false) {
        self.hardLineBreaks = hardLineBreaks
        self.hidesComments = hidesComments
    }

    package func projection(of source: String) -> MarkdownProjection {
        guard hidesComments, MarkdownPrefilter.hasComment(source) else { return MarkdownProjection(source) }
        let body = MarkdownMetadata.body(from: source)
        let prefix = source.utf8.count - body.utf8.count
        let reading = MarkdownReadingRanges(in: body)
        let ranges = reading.comments.map { ($0.lowerBound + prefix)..<($0.upperBound + prefix) }
        return MarkdownProjection(source, comments: ranges, headings: reading.headings, prefixBytes: prefix)
    }

    package func passage(in source: String, atUTF16Offset offset: Int) -> (text: String, offset: Int) {
        let projected = projection(of: source)
        return (projected.text, projected.visibleUTF16Offset(forOriginal: offset))
    }
}

package extension SourceHeadingExtractor {
    /// Headings with the titles and numbering used in Read. Each range starts
    /// at the heading's line in `source`, including any comment before it.
    static func readerHeadings(in source: String, dialect: MarkdownDialect) -> [AnchorHeadingEntry] {
        let projection = dialect.projection(of: source)
        return markdownPrefixContext(
            projection.text, title: spacedBreaks, includeSetext: true, literalHashEnds: projection.literalHashEnds
        ).headings.map { entry in
            let start = (source as NSString).lineRange(
                for: NSRange(location: projection.originalUTF16Offset(forVisible: entry.utf16Range.location), length: 0)
            ).location
            let end = projection.originalUTF16Offset(forVisible: max(entry.utf16Range.location, NSMaxRange(entry.utf16Range) - 1)) + 1
            return AnchorHeadingEntry(index: entry.index, level: entry.level, title: entry.title, headingPath: entry.headingPath,
                                      utf16Range: NSRange(location: start, length: end - start), pathOccurrenceIndex: entry.pathOccurrenceIndex)
        }
    }

    static func setextUnderlineLevel(_ line: String) -> Int? {
        var marker = line[...]
        guard MarkdownContainerFence.skipIndent(&marker) <= 3,
              let first = marker.first, first == "=" || first == "-" else { return nil }
        guard marker.drop(while: { $0 == first }).allSatisfy({ $0 == " " || $0 == "\t" }) else { return nil }
        return first == "=" ? 1 : 2
    }

    /// Avoid a synchronous Markdown parse for standalone rules and examples in fences.
    static func hasSetextCandidate(_ lines: ArraySlice<UTF16TextUtilities.LineEntry>) -> Bool {
        var scanner = HeadingLineScanner()
        var precedingText = false
        for line in lines {
            guard scanner.scan(line.text) != nil else {
                precedingText = false
                continue
            }
            if precedingText, setextUnderlineLevel(line.text) != nil { return true }
            precedingText = true
        }
        return false
    }

    /// Let CommonMark distinguish Setext underlines from rules, lists and code.
    internal static func setextHeadings(in text: String, lines: [UTF16TextUtilities.LineEntry], bodyStart: Int) -> [Int: (level: Int, title: String, underlineStart: Int)] {
        guard let first = lines.firstIndex(where: { $0.contentRange.location >= bodyStart }),
              hasSetextCandidate(lines[first...]) else { return [:] }
        let document = Document(parsing: MarkdownMetadata.body(from: text), options: [.disableSmartOpts])
        var headings: [Int: (level: Int, title: String, underlineStart: Int)] = [:]
        for child in document.children {
            guard let heading = child as? Heading, let range = heading.range,
                  range.upperBound.line > range.lowerBound.line else { continue }
            // cmark can include the line after the underline in the heading range.
            let start = first + (heading.child(at: 0)?.range?.lowerBound.line ?? range.lowerBound.line) - 1
            let end = min(lines.count, first + range.upperBound.line)
            guard start >= first, start + 1 < end,
                  let underline = lines[(start + 1)..<end].firstIndex(where: { setextUnderlineLevel($0.text) == heading.level }) else { continue }
            let title = lines[start..<underline].map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
            headings[lines[start].contentRange.location] = (heading.level, title, lines[underline].contentRange.location)
        }
        return headings
    }

    /// Read shows a break as a space, except in code or after a backslash.
    private static func spacedBreaks(_ title: String) -> String {
        guard MarkdownPrefilter.hasBreak(title) else { return title }
        let result = NSMutableString(string: title)
        for match in breakOrLiteral.matches(in: title, range: NSRange(location: 0, length: result.length)).reversed()
            where match.range(at: 2).location != NSNotFound {
            result.replaceCharacters(in: match.range, with: " ")
        }
        return result as String
    }

    private static let breakOrLiteral = try! NSRegularExpression(
        pattern: #"(?i)\\.|(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)|(<br(?: ?/)?>)"#
    )
}

/// Deletions only. Visible offsets at a join belong to the following visible
/// character. Original positions inside a deletion collapse to that join.
/// Map the exclusive end of a nonempty UTF-8 range as
/// `originalUTF8Offset(forVisible: end - 1) + 1` to leave out a deletion
/// that follows it.
/// For folding, parse `text` directly and map offsets from that parse.
/// LoadedDocument.parsedDocument uses a separate body-only copy which can
/// also contain extra lines after standalone HTML breaks.
package struct MarkdownProjection: Sendable {
    package let text: String
    // Escape literal title hashes only in the parser copy. Source coordinates
    // and fold ranges always refer to the deletion-only projection.
    fileprivate var literalHashEnds = Set<Int>()
    private var literalHashes: [Int] = []
    var readerMarkdown: String {
        guard !literalHashes.isEmpty else { return text }
        let bytes = Array(text.utf8)
        var output: [UInt8] = []
        var start = 0
        for hash in literalHashes {
            output += bytes[start..<hash]
            output.append(92)
            start = hash
        }
        output += bytes[start...]
        return String(decoding: output, as: UTF8.self)
    }

    private struct Gap: Sendable {
        let bytes: Range<Int>
        let units: Range<Int>
        let visibleByte: Int
        let visibleUnit: Int
    }

    private var gaps: [Gap] = []

    private func lastGap(where precedes: (Gap) -> Bool) -> Gap? {
        var low = 0, high = gaps.count
        while low < high {
            let mid = (low + high) / 2
            if precedes(gaps[mid]) { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : gaps[low - 1]
    }

    package func hides(utf8 range: Range<Int>) -> Bool {
        guard let gap = lastGap(where: { $0.bytes.lowerBound <= range.lowerBound }) else { return false }
        return range.upperBound <= gap.bytes.upperBound
    }

    package func originalUTF8Offset(forVisible offset: Int) -> Int {
        guard let gap = lastGap(where: { $0.visibleByte <= offset }) else { return offset }
        return gap.bytes.upperBound + (offset - gap.visibleByte)
    }

    package func originalUTF16Offset(forVisible offset: Int) -> Int {
        guard let gap = lastGap(where: { $0.visibleUnit <= offset }) else { return offset }
        return gap.units.upperBound + (offset - gap.visibleUnit)
    }

    package func visibleUTF16Offset(forOriginal offset: Int) -> Int {
        guard let gap = lastGap(where: { $0.units.lowerBound <= offset }) else { return offset }
        return gap.visibleUnit + max(0, offset - gap.units.upperBound)
    }

    /// Match closing hashes against the original line, before hiding comments
    /// can turn literal title text into a closing delimiter.
    private static func atxTitle(_ bytes: [UInt8], marker: Int, end: Int) -> Range<Int>? {
        var start = marker
        while start < end, bytes[start] == 35 { start += 1 }
        guard (1...6).contains(start - marker), start < end, bytes[start].isIndent else { return nil }
        var stop = end
        while stop > start, bytes[stop - 1].isIndent { stop -= 1 }
        var closing = stop
        while closing > start, bytes[closing - 1] == 35 { closing -= 1 }
        if closing > start, bytes[closing - 1].isIndent { stop = closing }
        return start..<stop
    }

    private static func columns(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { $1 == 9 ? $0 + 4 - $0 % 4 : $0 + 1 }
    }

    fileprivate init(_ source: String, comments: [Range<Int>] = [], headings: [Int: MarkdownReadingRanges.HeadingBlock] = [:], prefixBytes: Int = 0) {
        guard !comments.isEmpty else { text = source; return }
        let bytes = Array(source.utf8)
        var hidden = Array(repeating: false, count: bytes.count)
        for range in comments { for i in range { hidden[i] = true } }
        var hashes: [Int] = []
        var hiddenSetextMarker: UInt8?
        var continuations: [(quotes: Int, width: Int, end: Int)] = []
        var joins: [(line: Int, marker: Int, lineEnd: Int, quotes: Int, width: Int, end: Int, visibleTitle: Bool)] = []
        // Skip the enclosing quote markers afresh on each line. Indentation
        // beyond the list content column belongs to the child, including code.
        func nextContent(from start: Int, until limit: Int, quotes: Int, width: Int, preserveCode: Bool = false) -> Int {
            var remaining = quotes, column = 0, retained = start
            for i in start..<limit {
                let byte = bytes[i]
                if byte.isEOL {
                    remaining = quotes
                    column = 0
                    retained = i + 1
                } else if byte == 62, remaining > 0 {
                    remaining -= 1
                    column = -1 // optional space after the quote
                    retained = i + 1
                } else if byte.isIndent {
                    if column < 0 {
                        column = 0
                    } else {
                        column += byte == 9 ? 4 - column % 4 : 1
                    }
                    if column <= width { retained = i + 1 }
                } else if hidden[i] {
                    retained = i + 1
                } else {
                    // Indented code cannot interrupt a continuing Setext title.
                    return preserveCode && column >= width + 4 ? retained : i
                }
            }
            return limit
        }

        func afterLineBreak(at end: Int) -> Int {
            var next = end
            if next < bytes.count, bytes[next] == 13 { next += 1 }
            if next < bytes.count, bytes[next] == 10 { next += 1 }
            return next
        }

        var line = 0
        var insideBlock = false
        while line < bytes.count {
            var end = line
            while end < bytes.count, !bytes[end].isEOL { end += 1 }
            let next = afterLineBreak(at: end)
            let continues = end < bytes.count && hidden[end]
            defer {
                line = next
                insideBlock = continues
            }
            let hasComment = hidden[line..<end].contains(true)
            let underline = hiddenSetextMarker
            hiddenSetextMarker = nil
            while let item = continuations.last, line >= item.end { continuations.removeLast() }
            guard hasComment || underline != nil || !continuations.isEmpty else { continue }
            let heading = headings[line - prefixBytes]
            let continuation = continuations.last
            var prefix = line, content = line, quotes = 0, indentStart = line
            while prefix < end, bytes[prefix].isIndent || bytes[prefix] == 62 {
                if bytes[prefix] == 62 {
                    quotes += 1
                    content = prefix + 1
                    if content < end, bytes[content].isIndent { content += 1 }
                    if quotes == continuation?.quotes { indentStart = content }
                }
                prefix += 1
            }
            // Preserve the quote prefix and never remove part of a tab stop.
            var indent = indentStart
            if let item = continuation, quotes >= item.quotes {
                var column = 0
                while indent < prefix, bytes[indent].isIndent, column < item.width {
                    column += bytes[indent] == 9 ? 4 - column % 4 : 1
                    if column > item.width { break }
                    hidden[indent] = true
                    indent += 1
                }
            }
            guard hasComment || underline != nil else { continue }
            var first = prefix, last = end
            while first < end, hidden[first] || bytes[first].isIndent { first += 1 }
            while last > first, hidden[last - 1] || bytes[last - 1].isIndent { last -= 1 }
            // Only consume the underline of a parsed, entirely hidden title.
            // Retain its quote prefix and newline as a block boundary.
            if let underline, first < last, bytes[first..<last].allSatisfy({ $0 == underline }) {
                for i in first..<end { hidden[i] = true }
                continue
            }
            guard hasComment else { continue }
            // The marker and the following block may be separated by a
            // multiline comment or a Setext underline. Join after masking both.
            func joinsListTitle(_ heading: MarkdownReadingRanges.HeadingBlock, marker: Int) -> Bool {
                guard let itemEnd = heading.itemEnd else { return false }
                let width = Self.columns(bytes[content..<marker])
                let visibleTitle = heading.underlineStart.map { offset in
                    let limit = prefixBytes + offset
                    return end < limit && nextContent(from: end, until: limit, quotes: quotes, width: width) < limit
                } ?? false
                if heading.hasNestedContinuation || visibleTitle {
                    joins.append((line, marker, end, quotes, width, prefixBytes + itemEnd, visibleTitle))
                    return true
                }
                continuations.append((quotes, width, prefixBytes + itemEnd))
                return false
            }
            if let heading, heading.isSetext, heading.start + prefixBytes > first, heading.start + prefixBytes < end,
               (heading.start + prefixBytes..<end).allSatisfy({ hidden[$0] || bytes[$0].isIndent }) {
                if joinsListTitle(heading, marker: heading.start + prefixBytes) {
                    hiddenSetextMarker = heading.level == 1 ? 61 : 45
                    continue
                }
                first = end
            }
            if first == end {
                if let heading, heading.isSetext {
                    hiddenSetextMarker = heading.level == 1 ? 61 : 45
                } else {
                    hiddenSetextMarker = underline
                }
                // Keep the opening container and one newline as a paragraph
                // boundary for a block comment. Drop standalone inline rows.
                let opensBlock = continues && !insideBlock
                if opensBlock {
                    for i in end..<next { hidden[i] = false }
                    for i in prefix..<end { hidden[i] = true }
                } else {
                    for i in line..<next { hidden[i] = true }
                }
            } else {
                // A leading comment can expose an ATX marker in a paragraph.
                // Keep indented paragraph continuations literal.
                var marker = first
                if let heading, !heading.isSetext { marker = prefixBytes + heading.start }
                let exposed = first > prefix && Self.columns(bytes[max(content, indent)..<prefix]) <= 3 && hidden[prefix..<first].contains(true)
                if heading?.isSetext == false || exposed,
                   let title = Self.atxTitle(bytes, marker: marker, end: end), hidden[title].contains(true) {
                    if title.allSatisfy({ hidden[$0] || bytes[$0].isIndent }) {
                        if marker > first, let heading, joinsListTitle(heading, marker: marker) { continue }
                        for i in first..<end { hidden[i] = true }
                    } else if last <= title.upperBound, bytes[last - 1] == 35 {
                        // Escape the last hash only when the projected run would
                        // otherwise be read as an optional closing delimiter.
                        var hash = last - 1
                        while hash > title.lowerBound, hidden[hash - 1] || bytes[hash - 1] == 35 { hash -= 1 }
                        if hash > title.lowerBound, bytes[hash - 1].isIndent { hashes.append(last - 1) }
                    }
                }
                // Never join visible fragments from different source lines.
                if continues {
                    for i in end..<next { hidden[i] = false }
                }
                if insideBlock {
                    for i in line..<prefix where i < indentStart || i >= indent { hidden[i] = false }
                }
                for i in prefix..<first { hidden[i] = true }
                if hidden[last..<end].contains(true) {
                    for i in last..<end { hidden[i] = true }
                }
            }
        }

        // Work from children to parents so a removed child cannot leave an
        // orphan marker. Each search stops at the enclosing parsed item.
        for join in joins.reversed() {
            guard join.lineEnd <= join.end else { continue }
            let child = nextContent(from: join.lineEnd, until: join.end, quotes: join.quotes, width: join.width, preserveCode: !join.visibleTitle)
            if child < join.end {
                for i in join.marker..<child { hidden[i] = true }
            } else {
                // cmark includes trailing blank lines in the item. Keep those
                // separators and their quote prefixes after the last hidden row.
                var end = join.end
                while end > join.lineEnd, bytes[end - 1].isIndent || bytes[end - 1].isEOL || bytes[end - 1] == 62 {
                    end -= 1
                }
                while end < join.end, !bytes[end].isEOL { end += 1 }
                for i in join.line..<afterLineBreak(at: end) { hidden[i] = true }
            }
        }

        var output: [UInt8] = []
        var start = 0, originalUnits = 0, visibleUnits = 0
        while start < bytes.count {
            var end = start + 1
            while end < bytes.count, hidden[end] == hidden[start] { end += 1 }
            let length = String(decoding: bytes[start..<end], as: UTF8.self).utf16.count
            if hidden[start] {
                gaps.append(Gap(bytes: start..<end, units: originalUnits..<(originalUnits + length), visibleByte: output.count, visibleUnit: visibleUnits))
            } else {
                output.append(contentsOf: bytes[start..<end])
                visibleUnits += length
            }
            originalUnits += length
            start = end
        }
        text = String(decoding: output, as: UTF8.self)
        literalHashes = hashes.map { index in
            guard let gap = lastGap(where: { $0.bytes.lowerBound <= index }) else { return index }
            return gap.visibleByte + index - gap.bytes.upperBound
        }
        var cursor = 0, units = 0
        for hash in literalHashes {
            var end = hash + 1
            while end < output.count, output[end].isIndent { end += 1 }
            units += String(decoding: output[cursor..<end], as: UTF8.self).utf16.count
            literalHashEnds.insert(units)
            cursor = end
        }
    }
}

extension UInt8 {
    var isIndent: Bool { self == 32 || self == 9 }
    var isEOL: Bool { self == 10 || self == 13 }
}
