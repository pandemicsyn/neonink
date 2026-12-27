import Foundation
import Markdown
import MarkdownKit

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
        let ranges = MarkdownReadingRanges(in: body).comments.map { ($0.lowerBound + prefix)..<($0.upperBound + prefix) }
        return MarkdownProjection(source, comments: ranges)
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
        return extractMarkdownHeadings(from: projection.text, title: spacedBreaks).map { entry in
            let start = (source as NSString).lineRange(
                for: NSRange(location: projection.originalUTF16Offset(forVisible: entry.utf16Range.location), length: 0)
            ).location
            let end = projection.originalUTF16Offset(forVisible: max(entry.utf16Range.location, NSMaxRange(entry.utf16Range) - 1)) + 1
            return AnchorHeadingEntry(index: entry.index, level: entry.level, title: entry.title, headingPath: entry.headingPath,
                                      utf16Range: NSRange(location: start, length: end - start), pathOccurrenceIndex: entry.pathOccurrenceIndex)
        }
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

    fileprivate init(_ source: String, comments: [Range<Int>] = []) {
        guard !comments.isEmpty else { text = source; return }
        let bytes = Array(source.utf8)
        var hidden = Array(repeating: false, count: bytes.count)
        for range in comments { for i in range { hidden[i] = true } }
        var line = 0
        var insideBlock = false
        while line < bytes.count {
            var end = line
            while end < bytes.count, !bytes[end].isEOL { end += 1 }
            var next = end
            if next < bytes.count, bytes[next] == 13 { next += 1 }
            if next < bytes.count, bytes[next] == 10 { next += 1 }
            let continues = end < bytes.count && hidden[end]
            defer {
                line = next
                insideBlock = continues
            }
            guard hidden[line..<end].contains(true) else { continue }
            var prefix = line
            while prefix < end, bytes[prefix].isIndent || bytes[prefix] == 62 { prefix += 1 }
            var first = prefix, last = end
            while first < end, hidden[first] || bytes[first].isIndent { first += 1 }
            while last > first, hidden[last - 1] || bytes[last - 1].isIndent { last -= 1 }
            if first == end {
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
                // Never join visible fragments from different source lines.
                if continues {
                    for i in end..<next { hidden[i] = false }
                }
                if insideBlock {
                    for i in line..<prefix { hidden[i] = false }
                }
                for i in prefix..<first { hidden[i] = true }
                if hidden[last..<end].contains(true) {
                    for i in last..<end { hidden[i] = true }
                }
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
    }
}

extension UInt8 {
    var isIndent: Bool { self == 32 || self == 9 }
    var isEOL: Bool { self == 10 || self == 13 }
}
