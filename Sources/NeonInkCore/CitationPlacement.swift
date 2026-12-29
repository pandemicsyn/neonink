import Foundation
import Markdown

/// Restrict edits to literal text directly inside a top-level paragraph or simple bullet.
/// Positions from cmark are one-based UTF-8 columns, unlike AppKit selections.
package enum CitationPlacement {
    /// Inserting a link replaces its label. Unlike an appended citation, it must
    /// never consume a bullet or turn an existing block marker into plain text.
    package static func allowsLink(_ selection: NSRange, in source: String) -> Bool {
        guard selection.length == 0 else { return allows(selection, in: source, replacing: true) }
        guard let caret = Range(selection, in: source)?.lowerBound,
              caret >= (MarkdownMetadata.frontmatterRange(in: source)?.upperBound ?? source.startIndex)
        else { return false }

        // A probe alone can hide a heading, list marker or fence. Check the
        // original line first, including a caret before the indentation.
        let line = source[source.lineRange(for: caret..<caret)].prefix { !$0.isNewline }
        if line.contains(where: { !$0.isWhitespace }), !allows(selection, in: source, replacing: true) {
            return false
        }
        var probe = source
        probe.insert("x", at: caret)
        return allows(NSRange(location: selection.location, length: 1), in: probe, replacing: true)
    }

    package static func allows(_ selection: NSRange, in source: String) -> Bool {
        allows(selection, in: source, replacing: false)
    }

    private static func allows(_ selection: NSRange, in source: String, replacing: Bool) -> Bool {
        guard source.utf8.count <= DocumentSource.defaultMaxRenderBytes,
              let bounds = Range(selection, in: source), replacing || !bounds.isEmpty,
              !source[bounds].contains(where: \.isNewline) else { return false }
        let start = MarkdownMetadata.frontmatterRange(in: source)?.upperBound ?? source.startIndex
        guard bounds.lowerBound >= start else { return false }
        let body = String(source[start...])
        let before = source[start..<bounds.lowerBound]
        let line = 1 + before.utf8.count(where: { $0 == 10 })
        let lineStart = before.lastIndex(of: "\n").map { source.index(after: $0) } ?? start
        let column = source[lineStart..<bounds.lowerBound].utf8.count + 1
        let end = column + source[bounds].utf8.count
        let raw = source[lineStart...].prefix { !$0.isNewline }
        guard !hasStructuralDelimiter(raw) else { return false }

        for block in Document(parsing: body, options: [.disableSmartOpts]).children {
            guard let range = block.range, range.lowerBound.line <= line, range.upperBound.line >= line else { continue }
            let paragraph: Paragraph
            let textColumn: Int
            if let prose = block as? Paragraph {
                paragraph = prose
                textColumn = column
            } else {
                // Live draws a bullet over the original marker. Skip only a complete
                // marker at the start of this selection, keeping its end unchanged.
                guard let list = block as? UnorderedList,
                      let item = list.listItems.first(where: { $0.range?.lowerBound.line == line }),
                      item.checkbox == nil,
                      let marker = raw.prefixMatch(of: #/^ {0,3}[-*+] +/#),
                      !raw[marker.range.upperBound...].hasPrefix("[") else { return false }
                let content = marker.output.utf8.count + 1
                // A fresh bullet followed by a space has no child paragraph yet.
                if bounds.isEmpty, item.childCount == 0 { return column == content && marker.range.upperBound == raw.endIndex }
                guard item.childCount == 1, let prose = item.child(at: 0) as? Paragraph,
                      prose.range?.lowerBound.line == line, prose.range?.upperBound.line == line else { return false }
                let markerColumn = raw.prefix(while: { $0 == " " }).count + 1
                textColumn = !replacing && column == markerColumn ? content : column
                guard textColumn >= content, bounds.isEmpty || end > textColumn else { return false }
                paragraph = prose
            }
            for child in paragraph.children {
                // A probe can obscure an entity or split a link into plain text.
                // Check the original inline whenever the caret falls inside it.
                // Inline boundaries and trailing spaces go to the probe instead.
                if bounds.isEmpty {
                    if child is SoftBreak || child is LineBreak { continue }
                    guard let span = child.range else { return false }
                    if span.lowerBound.line > line || span.upperBound.line < line ||
                        (span.lowerBound.line == line && span.lowerBound.column >= textColumn) ||
                        (span.upperBound.line == line && span.upperBound.column <= textColumn) { continue }
                    guard child is Markdown.Text, span.lowerBound.line == line, span.upperBound.line == line else { return false }
                }
                guard let text = child as? Markdown.Text, let span = child.range,
                      span.lowerBound.line == line, span.upperBound.line == line,
                      span.lowerBound.column <= textColumn, span.upperBound.column >= end else { continue }
                let literal = raw.utf8.dropFirst(span.lowerBound.column - 1)
                    .prefix(span.upperBound.column - span.lowerBound.column)
                return literal.elementsEqual(text.string.utf8)
            }
            return bounds.isEmpty
        }
        return false
    }

    /// Citation titles escape literal brackets, pipes and angle brackets. An even number
    /// of preceding backslashes still leaves an active Markdown delimiter.
    private static func hasStructuralDelimiter(_ line: Substring) -> Bool {
        var escaped = false
        var previous: UInt8?
        for byte in line.utf8 {
            if previous == byte, byte == UInt8(ascii: "[") || byte == UInt8(ascii: "]") { return true }
            previous = escaped ? nil : byte
            if !escaped, byte == UInt8(ascii: "<") || byte == UInt8(ascii: "|") { return true }
            escaped = !escaped && byte == UInt8(ascii: "\\")
        }
        return false
    }
}
