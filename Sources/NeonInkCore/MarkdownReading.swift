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

    /// Only for finding the paragraph after leaving the editor. A caret inside
    /// a comment lands at the join between the surrounding visible passages.
    package func passage(in source: String, atUTF16Offset offset: Int) -> (text: String, offset: Int) {
        guard hidesComments, MarkdownPrefilter.hasComment(source) else { return (source, offset) }
        let body = MarkdownMetadata.body(from: source)
        let ranges = MarkdownReadingRanges(in: body).comments
        guard !ranges.isEmpty else { return (source, offset) }
        let bytes = Array(source.utf8)
        let prefix = bytes.count - body.utf8.count
        var visible = ""
        var start = 0, removed = 0, original = 0
        for range in ranges {
            let lower = prefix + range.lowerBound, upper = prefix + range.upperBound
            let part = String(decoding: bytes[start..<lower], as: UTF8.self)
            visible += part
            original += part.utf16.count
            let length = String(decoding: bytes[lower..<upper], as: UTF8.self).utf16.count
            removed += min(length, max(0, offset - original))
            original += length
            start = upper
        }
        visible += String(decoding: bytes[start...], as: UTF8.self)
        return (visible, offset - removed)
    }
}

/// Sorted, half-open UTF-8 offsets relative to the exact input (including CRLF).
/// Pass the Markdown body for parser offsets, or the full source for editor offsets.
package struct MarkdownReadingRanges: Sendable {
    package let code: [Range<Int>]
    package let math: [Range<Int>]
    package let comments: [Range<Int>]

    package init(in source: String) {
        let bytes = Array(source.utf8)
        var starts = [0]
        for i in bytes.indices where bytes[i] == 10 || (bytes[i] == 13 && (i + 1 == bytes.count || bytes[i + 1] != 10)) {
            starts.append(i + 1)
        }
        func offset(_ point: SourceLocation) -> Int {
            guard starts.indices.contains(point.line - 1) else { return bytes.count }
            return min(bytes.count, starts[point.line - 1] + max(0, point.column - 1))
        }
        var code: [Range<Int>] = []
        func visit(_ node: any Markup, depth: Int) {
            if node is InlineCode || node is CodeBlock {
                if let range = node.range {
                    let start = offset(range.lowerBound), end = offset(range.upperBound)
                    if start < end { code.append(start..<end) }
                }
            } else if depth < 128 {
                for child in node.children { visit(child, depth: depth + 1) }
            }
        }
        visit(Document(parsing: source, options: [.disableSmartOpts]), depth: 0)
        self.code = code

        // Delimiters are ASCII. Advance through code ranges and source together,
        // without searching the remaining suffix for each unmatched opener.
        var math: [Range<Int>] = []
        var comments: [Range<Int>] = []
        var openMath: (start: Int, width: Int)?
        var openComment: Int?
        var index = 0, nextCode = 0
        while index < bytes.count {
            while nextCode < code.count, code[nextCode].upperBound <= index { nextCode += 1 }
            if nextCode < code.count, code[nextCode].contains(index) {
                index = code[nextCode].upperBound
                continue
            }
            let byte = bytes[index]
            if byte == 92 { index += 2; continue }
            if byte == 10 || byte == 13, openMath?.width == 1 { openMath = nil }
            let doubled = index + 1 < bytes.count && bytes[index + 1] == byte
            if byte == 36 {
                let width = doubled ? 2 : 1
                if let opener = openMath, opener.width == width {
                    math.append(opener.start..<(index + width))
                    openMath = nil
                } else if openMath == nil || doubled {
                    openMath = (index, width)
                }
                index += width
            } else { index += 1 }
        }
        self.math = math
        index = 0
        nextCode = 0
        var nextMath = 0
        while index + 1 < bytes.count {
            while nextCode < code.count, code[nextCode].upperBound <= index { nextCode += 1 }
            while nextMath < math.count, math[nextMath].upperBound <= index { nextMath += 1 }
            if nextCode < code.count, code[nextCode].contains(index) { index = code[nextCode].upperBound; continue }
            if nextMath < math.count, math[nextMath].contains(index) { index = math[nextMath].upperBound; continue }
            if bytes[index] == 92 { index += 2; continue }
            guard bytes[index] == 37, bytes[index + 1] == 37 else { index += 1; continue }
            if let start = openComment {
                comments.append(start..<(index + 2))
                openComment = nil
            } else { openComment = index }
            index += 2
        }
        self.comments = comments
    }
}

struct MarkdownReading {
    let body: String
    let plugin: ReadingBreaks?
    let marker: UInt8?

    init(_ source: String, dialect: MarkdownDialect) {
        let ranges = dialect.hidesComments && MarkdownPrefilter.hasComment(source) ? MarkdownReadingRanges(in: source).comments : []
        if !ranges.isEmpty {
            var bytes = Array(source.utf8)
            // Blank whole lines so hidden blocks never enter the AST. On a
            // partially visible line spaces could create indented code, hard
            // breaks or extra words. Use an unused byte until after wiki and
            // tag recovery, preserving cmark's byte columns throughout.
            let token = (UInt8(1)...31).reversed().first { !(9...13).contains($0) && !bytes.contains($0) }
            var line = 0, visible = false, firstRange = 0
            for i in 0...bytes.count {
                if i == bytes.count || bytes[i] == 10 || bytes[i] == 13 {
                    if !visible {
                        for j in line..<i { bytes[j] = 32 }
                    }
                    line = i + 1
                    visible = false
                } else {
                    while firstRange < ranges.count, ranges[firstRange].upperBound <= i { firstRange += 1 }
                    if firstRange < ranges.count, ranges[firstRange].contains(i) { bytes[i] = token ?? 32 }
                    else if bytes[i] != 32, bytes[i] != 9 { visible = true }
                }
            }
            body = String(decoding: bytes, as: UTF8.self)
            marker = token
        } else {
            body = source
            marker = nil
        }
        let html = MarkdownPrefilter.hasBreak(body)
        plugin = html || dialect.hardLineBreaks ? ReadingBreaks(body, html: html, hard: dialect.hardLineBreaks) : nil
    }
}

struct ReadingBreaks: ASTPlugin {
    let hard: Bool
    private var breaks: [SourceRange?: (raw: String, replacement: String)] = [:]

    init(_ source: String, html: Bool, hard: Bool) {
        self.hard = hard
        guard html else { return }
        // MarkdownKit maps HTML and escaped examples to the same TextNode.
        // Only accept actual HTML leaves in the original CommonMark tree.
        func collect(_ node: any Markup, depth: Int, table: Bool = false) {
            if let inline = node as? InlineHTML {
                // A Unicode line separator keeps an NSTextTable cell in
                // one paragraph. MarkdownKit folds LF to a space in tables.
                if Self.isBreak(inline.rawHTML) { breaks[node.range] = (inline.rawHTML, table ? "\u{2028}" : "\n") }
            } else if let block = node as? HTMLBlock {
                // A standalone tag starts a CommonMark HTML block that can
                // also contain subsequent lines up to the next blank line.
                let lines = block.rawHTML.components(separatedBy: "\n")
                if let first = lines.first, Self.isBreak(first.trimmingCharacters(in: .whitespaces)) {
                    let replacement = lines.map { Self.isBreak($0.trimmingCharacters(in: .whitespaces)) ? "" : $0 }.joined(separator: "\n")
                    breaks[node.range] = (block.rawHTML, replacement.isEmpty ? "\n" : replacement)
                }
            } else if depth < 128 {
                for child in node.children { collect(child, depth: depth + 1, table: table || node is Markdown.Table.Cell) }
            }
        }
        collect(Document(parsing: source), depth: 0)
    }

    private static func isBreak(_ value: String) -> Bool {
        ["<br>", "<br/>", "<br />"].contains(value.lowercased())
    }

    func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        AST.transform(nodes) { node in
            guard let text = node as? TextNode else { return .unchanged }
            // SoftBreakMapper emits a range-less space. Run before plugins
            // that synthesize range-less text for aliases and tags.
            if let match = breaks[text.range], match.raw == text.text {
                return .skipChildren(TextNode(range: text.range, text: match.replacement))
            }
            if hard && text.range == nil && text.text == " " {
                return .skipChildren(TextNode(range: text.range, text: "\n"))
            }
            return .unchanged
        }
    }
}

struct RemoveCommentMarkers: ASTPlugin {
    let marker: UInt8

    func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        AST.transform(nodes) { node in
            guard let text = node as? TextNode, text.text.utf8.contains(marker) else { return .unchanged }
            return .skipChildren(TextNode(range: text.range, text: String(decoding: text.text.utf8.filter { $0 != marker }, as: UTF8.self)))
        }
    }
}
