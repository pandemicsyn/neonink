import Foundation
import NeonInkCore
import NeonInkKit

enum ResearchCitation {
    static func isWebSource(_ source: ResearchSource) -> Bool {
        let url = source.url
        return ["http", "https"].contains(url.scheme?.lowercased()) && url.host()?.isEmpty == false
            && url.user == nil && url.password == nil
    }

    /// Rendered ranges can include synthetic bullets, headings and attachments. Only
    /// use an offset directly when both strings agree, otherwise require a unique match.
    static func target(in markdown: String, visible: String, selection: NSRange) -> NSRange? {
        guard let bounds = Range(selection, in: visible) else { return nil }
        let quote = visible[bounds].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !quote.isEmpty else { return nil }
        if visible.utf8.elementsEqual(markdown.utf8) {
            return (markdown as NSString).range(of: quote, options: .literal, range: selection)
        }
        let rendered = visible as NSString
        guard rendered.range(of: quote, options: .literal) == rendered.range(of: quote, options: [.literal, .backwards]) else { return nil }
        let source = markdown as NSString
        let first = source.range(of: quote, options: .literal)
        guard first.location != NSNotFound,
              source.range(of: quote, options: [.literal, .backwards]) == first else { return nil }
        // Require the surrounding prose line to agree too. A single literal
        // occurrence elsewhere in the source is not a rendered range map.
        let line = source.substring(with: source.lineRange(for: first)).trimmingCharacters(in: .whitespacesAndNewlines)
        let visibleLine = rendered.substring(with: rendered.lineRange(for: selection)).trimmingCharacters(in: .whitespacesAndNewlines)
        return line.utf8.elementsEqual(visibleLine.utf8) ? first : nil
    }

    static func link(for source: ResearchSource) -> String? {
        guard isWebSource(source) else { return nil }
        let title = source.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let label = title.isEmpty ? source.url.host() ?? "Source" : title
        let escaped = label.prefix(160).map { character in
            "\\[]*_~`<>|&".contains(character) ? "\\\(character)" : String(character)
        }.joined()
        let url = source.url.absoluteString.replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29").replacingOccurrences(of: "&", with: "&amp;")
        return "[\(escaped)](\(url))"
    }

    static func edit(in text: String, range: NSRange, source: ResearchSource) -> EditorTextEdit? {
        guard let citation = link(for: source), let bounds = Range(range, in: text),
              CitationPlacement.allows(range, in: text) else { return nil }
        let destination = citation.suffix(from: citation.lastIndex(of: "(")!)
        var suffix = text[bounds.upperBound...]
        // Only contiguous inline citations belong to this passage.
        while let match = suffix.prefixMatch(of: #/^[ \t]+\[(?:\\.|[^\]\\\n])*\]\([^()\s]*\)/#) {
            if match.output.hasSuffix(destination) { return nil }
            suffix = suffix[match.range.upperBound...]
        }
        let link = " \(citation)"
        return EditorTextEdit(replacementRange: NSRange(location: NSMaxRange(range), length: 0),
                              replacementText: link,
                              resultingSelection: NSRange(location: NSMaxRange(range), length: link.utf16.count),
                              actionName: "Insert Citation")
    }
}
