import Foundation
import Markdown

/// Restrict edits to literal text directly inside a top-level paragraph.
/// Positions from cmark are one-based UTF-8 columns, unlike AppKit selections.
package enum CitationPlacement {
    package static func allows(_ selection: NSRange, in source: String) -> Bool {
        guard source.utf8.count <= DocumentSource.defaultMaxRenderBytes,
              let bounds = Range(selection, in: source), !bounds.isEmpty,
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
        guard !raw.contains("[["), !raw.contains("]]"), !raw.contains("<"), !raw.contains("|") else { return false }

        for block in Document(parsing: body, options: [.disableSmartOpts]).children {
            guard let range = block.range, range.lowerBound.line <= line, range.upperBound.line >= line else { continue }
            guard let paragraph = block as? Paragraph else { return false }
            for child in paragraph.children {
                guard let text = child as? Markdown.Text, let span = child.range,
                      span.lowerBound.line == line, span.upperBound.line == line,
                      span.lowerBound.column <= column, span.upperBound.column >= end else { continue }
                let literal = raw.utf8.dropFirst(span.lowerBound.column - 1)
                    .prefix(span.upperBound.column - span.lowerBound.column)
                return literal.elementsEqual(text.string.utf8)
            }
        }
        return false
    }
}
