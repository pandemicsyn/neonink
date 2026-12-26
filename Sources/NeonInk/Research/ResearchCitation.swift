import Foundation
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
        let source = markdown as NSString
        let first = source.range(of: quote, options: .literal)
        guard first.location != NSNotFound,
              source.range(of: quote, options: [.literal, .backwards]) == first else { return nil }
        return first
    }

    static func edit(in text: String, range: NSRange, source: ResearchSource) -> EditorTextEdit? {
        guard isWebSource(source), range.length > 0, let bounds = Range(range, in: text) else { return nil }
        let title = source.title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let label = title.isEmpty ? source.url.host() ?? "Source" : title
        let escaped = label.prefix(160).map { character in
            "\\[]*_~`<>|&".contains(character) ? "\\\(character)" : String(character)
        }.joined()
        let url = source.url.absoluteString.replacingOccurrences(of: "(", with: "%28")
            .replacingOccurrences(of: ")", with: "%29").replacingOccurrences(of: "&", with: "&amp;")
        let destination = "](\(url))"
        let suffix = text[bounds.upperBound...]
        guard !suffix.prefix(while: { !$0.isNewline }).contains(destination) else { return nil }
        let link = " [\(escaped)\(destination)"
        return EditorTextEdit(replacementRange: NSRange(location: NSMaxRange(range), length: 0),
                              replacementText: link,
                              resultingSelection: NSRange(location: NSMaxRange(range), length: link.utf16.count),
                              actionName: "Insert Citation")
    }
}
