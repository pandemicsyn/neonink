import Foundation
import Markdown

/// The entire token is replaced atomically, including any existing alias and delimiters.
package struct MarkdownCompletion: Equatable, Sendable {
    package enum Kind: Equatable, Sendable {
        case note, tag, heading(String)
    }

    package let kind: Kind
    package let query: String
    package let range: NSRange
    private let suffix: String

    package func replacement(_ target: String) -> String {
        switch kind {
        case .tag: "#" + target
        case .note: "[[" + target + suffix + "]]"
        case .heading(let path): "[[" + path + "#" + target + suffix + "]]"
        }
    }

    private static let wiki = try! NSRegularExpression(pattern: #"\[\[([^\[\]|\r\n]*)\z"#)
    private static let tag = try! NSRegularExpression(pattern: #"(?<![^\s(\[{"'“‘*])#([\p{L}\p{M}\p{N}_/-]*)\z"#)
    private static let tail = try! NSRegularExpression(pattern: #"^[\p{L}\p{M}\p{N}_/-]+"#)
    private static let destination = try! NSRegularExpression(pattern: #"(?i)(?:\]\([^)]*|\]\s*:\s*\S*|(?:[a-z][a-z0-9+.-]*:/{0,2}|www\.)\S*)\z"#)

    /// Bounded preflight. Do not ask TextKit for the whole string on ordinary keystrokes.
    package static func token(in text: NSString, caret: Int) -> Self? {
        guard caret >= 1, caret <= text.length else { return nil }
        let start = max(0, caret - 1024)
        let before = text.substring(with: NSRange(location: start, length: caret - start))
        let bounds = NSRange(location: 0, length: caret - start)
        let link = wiki.firstMatch(in: before, range: bounds)
        guard let match = link ?? tag.firstMatch(in: before, range: bounds),
              start == 0 || match.range.location > 0 else { return nil }
        let prefix = (before as NSString).substring(to: match.range.location)
        let escapePrefix = prefix.hasSuffix("!") && link != nil ? prefix.dropLast() : prefix[...]
        guard escapePrefix.reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2),
              destination.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) == nil else { return nil }
        let input = (before as NSString).substring(with: match.range(at: 1))
        let after = text.substring(with: NSRange(location: caret, length: min(1024, text.length - caret)))
        let rest = String(after.prefix { !$0.isNewline && $0 != "[" })
        let offset = start + match.range.location
        func make(_ kind: Kind, _ query: String, _ consumed: Int, _ suffix: String = "") -> Self {
            Self(kind: kind, query: query, range: NSRange(location: offset, length: caret - offset + consumed), suffix: suffix)
        }
        if link == nil {
            guard prefix.split(separator: "]", omittingEmptySubsequences: false).last?.contains("[[") != true, !input.contains("//"), !input.hasPrefix("/") else { return nil }
            let length = tail.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest))?.range.length ?? 0
            return make(.tag, input, length)
        }
        let parts = input.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let heading = parts.count == 2
        let body = rest.prefix { $0 != "]" }
        let closing = rest.dropFirst(body.count).prefix(2).prefix { $0 == "]" }
        let marker = body.firstIndex { $0 == "|" || (!heading && $0 == "#") }
        let suffix = marker.map { String(body[$0...]) } ?? ""
        guard suffix != "|", body.utf16.count < 1024 else { return nil }
        let consumed = closing.isEmpty && suffix.isEmpty ? 0 : body.utf16.count + closing.count
        return make(heading ? .heading(String(parts[0])) : .note, String(parts.last ?? ""), consumed, suffix)
    }
}

/// Replacing the incomplete token with plain prose lets CommonMark decide whether
/// the caret is in text, even across block containers and multiline code spans.
/// Cache the surrounding bytes so refining a query doesn't reparse a long note.
package struct CompletionContext: Sendable {
    private var previous: String?
    private var allowed = false
    package init() {}

    package mutating func permits(_ token: MarkdownCompletion, in source: String) -> Bool {
        let marker = "NeonInkCaret\(token.range.location)Probe"
        guard let range = Range(token.range, in: source) else { return false }
        let probe = source.replacingCharacters(in: range, with: marker)
        if let previous, previous.utf8.elementsEqual(probe.utf8) { return allowed }
        previous = probe
        allowed = false
        guard !source.contains(marker) else { return false }
        let prefix = source[..<range.lowerBound]
        if prefix.hasPrefix("---\n") || prefix.hasPrefix("---\r") || prefix.hasPrefix("\u{FEFF}---\n") {
            guard prefix.dropFirst().range(of: #"(?m)^(---|\.\.\.)[ \t]*\r?$"#, options: .regularExpression) != nil else { return false }
        }
        if let header = MarkdownMetadata.frontmatterRange(in: source), range.lowerBound < header.upperBound { return false }
        let line = prefix.reversed().prefix { !$0.isNewline }
        // CommonMark treats unfinished backticks as literal text until the closer arrives.
        if line.split(separator: "`", omittingEmptySubsequences: false).count.isMultiple(of: 2) { return false }
        if let opener = prefix.range(of: "<!--", options: .backwards),
           !prefix[opener.upperBound...].contains("-->") { return false }
        func prose(_ node: any Markup, depth: Int) -> Bool {
            guard depth < 128, !(node is Link), !(node is Image) else { return false }
            if let text = node as? Markdown.Text { return text.string.contains(marker) }
            return node.children.contains { prose($0, depth: depth + 1) }
        }
        allowed = prose(Document(parsing: MarkdownMetadata.body(from: probe), options: [.disableSmartOpts]), depth: 0)
        return allowed
    }
}
