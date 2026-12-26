import Foundation

public enum CollectedMarkdown {
    /// Pass already-safe Markdown for a selection or article. A bookmark omits the body.
    public static func render(source: ResearchSource, title: String, tags: [String], body: String?) -> String {
        var sections = [String]()
        let tags = tags.map { singleLine($0) }.filter { !$0.isEmpty }
        if !tags.isEmpty, let json = try? JSONSerialization.data(withJSONObject: tags, options: .withoutEscapingSlashes) {
            sections.append("---\ntags: \(String(decoding: json, as: UTF8.self))\n---")
        }
        let heading = [title, source.title, source.url.host, "Bookmark"].compactMap { $0.map(singleLine) }
            .first { !$0.isEmpty } ?? "Bookmark"
        let titleLine = "# " + escape(heading)
        sections.append(titleLine)
        var credit = [String]()
        if NativeArticleExtractor.isEligiblePublicURL(source.url) {
            credit.append("Source: <\(source.url.absoluteString)>")
        }
        for (label, value) in [("Author", source.author), ("Publisher", source.publisher), ("Published", source.publishedDate)] {
            if let value, !singleLine(value).isEmpty {
                credit.append(label + ": " + escape(singleLine(value)))
            }
        }
        if !credit.isEmpty { sections.append(credit.joined(separator: "  \n")) }
        if var body {
            if body == titleLine || body.hasPrefix(titleLine + "\n") {
                body = String(body.dropFirst(titleLine.count).drop(while: { $0.isNewline }))
            }
            if !body.isEmpty { sections.append(body) }
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    /// A selection can start inside a code fence and lose the surrounding Markdown protection.
    public static func quotedExcerpt(_ selection: String) -> String {
        selection.components(separatedBy: .newlines).map { "> " + escape($0) }.joined(separator: "\n")
    }

    static func singleLine(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    static func escape(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\\", "[", "]", "*", "_", "`", "~", "#", "|", "$": result += "\\" + String(scalar)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
