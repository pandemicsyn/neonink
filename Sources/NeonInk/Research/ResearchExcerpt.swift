import Foundation

enum ResearchExcerpt {
    private static let entities = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "ndash": "–", "mdash": "—", "hellip": "…", "copy": "©", "reg": "®",
        "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bull": "•"
    ]

    static func visibleText(_ excerpts: [String]) -> [String] {
        excerpts.map(plainText).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    static func plainText(_ text: String) -> String {
        guard text.contains("<") || text.contains("&") else { return text }

        // Match familiar tags only. Quoted attributes may contain >, and decoded text stays literal.
        // Require name=value attributes so comparisons like a<b and c>d survive.
        // The last alternative handles an excerpt cut off inside an attribute.
        let tag = #/
        (?i)<(/?)
        (a|abbr|article|aside|b|blockquote|br|caption|cite|code|dd|del|div|dl|dt|em|figcaption|figure|
         footer|h[1-6]|header|hr|i|img|ins|li|main|mark|nav|ol|p|pre|s|section|small|span|strong|sub|
         sup|table|tbody|td|th|thead|tr|u|ul)
        ((?:\s+[\w:.-]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s"'<>]+))*)
        (?:\s*/?>|\s+[\w:.-]+\s*=\s*(?:"[^"]*|'[^']*|[^\s"'<>]*)\z)
        /#
        var stripped = ""
        var start = text.startIndex
        var separator = ""
        func append(_ piece: Substring) {
            guard !piece.isEmpty else { return }
            var piece = piece
            if separator == "\n", !stripped.isEmpty {
                piece = piece.drop { $0 == " " || $0 == "\t" }
                guard !piece.isEmpty else { return }
                while stripped.last == " " || stripped.last == "\t" { stripped.removeLast() }
                if !stripped.isEmpty, stripped.last?.isNewline == false, piece.first?.isNewline == false {
                    stripped += separator
                }
            } else if !stripped.isEmpty, stripped.last?.isWhitespace == false, piece.first?.isWhitespace == false {
                stripped += separator
            }
            stripped += piece
            separator = ""
        }
        for match in text.matches(of: tag) {
            guard match.1.isEmpty || match.3.isEmpty else { continue }
            append(text[start..<match.range.lowerBound])
            start = match.range.upperBound
            switch match.2.lowercased() {
            case "br", "hr": stripped += "\n"
            case "td", "th":
                if separator.isEmpty { separator = " " }
            case "article", "aside", "blockquote", "caption", "dd", "div", "dl", "dt", "figcaption", "figure", "footer", "header",
                 "h1", "h2", "h3", "h4", "h5", "h6", "li", "main", "nav", "ol", "p", "pre", "section", "table", "tr", "ul":
                separator = "\n"
            default: break
            }
        }
        append(text[start...])

        return stripped.replacing(#/&([a-zA-Z]+|#[0-9]+|#[xX][0-9a-fA-F]+);/#) { match in
            let token = match.1
            guard token.first == "#" else { return entities[String(token)] ?? String(match.0) }
            let hex = token.hasPrefix("#x") || token.hasPrefix("#X")
            guard let value = UInt32(token.dropFirst(hex ? 2 : 1), radix: hex ? 16 : 10),
                  value != 0, let scalar = Unicode.Scalar(value) else { return String(match.0) }
            return String(scalar)
        }
    }
}
