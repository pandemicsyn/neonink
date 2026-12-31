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

    // Consume each run of spaces once. Sharing it between adjacent list
    // markers makes a failed match backtrack exponentially on the typing path.
    private static let headingStart = try! NSRegularExpression(pattern: #"^[ \t]*+(?:(?:>|(?:[-+*]|[0-9]{1,9}[.)])[ \t])[ \t]*+)*+#{1,6}\z"#)
    private static let wiki = try! NSRegularExpression(pattern: #"\[\[([^\[\]\r\n]*\]?)\z"#)
    private static let tag = try! NSRegularExpression(pattern: #"(?<![^\s(\[{"'“‘*])#([\p{L}\p{M}\p{N}_/-]*)\z"#)
    private static let tail = try! NSRegularExpression(pattern: #"^[\p{L}\p{M}\p{N}_/-]+"#)
    private static let destination = try! NSRegularExpression(pattern: #"(?i)(?:\]\([^)]*|\]\s*:\s*\S*|(?:[a-z][a-z0-9+.-]*:/{0,2}|www\.)\S*)\z"#)

    package static func token(in text: NSString, caret: Int) -> Self? {
        guard case .candidate(let token) = input(in: text, caret: caret) else { return nil }
        return token
    }

    /// A tag or link still owns the next keystroke when the library has no matches.
    package enum Input {
        case prose, reserved, candidate(MarkdownCompletion)
    }

    /// Bounded preflight. Do not ask TextKit for the whole string on ordinary keystrokes.
    package static func input(in text: NSString, caret: Int) -> Input {
        guard caret >= 1, caret <= text.length else { return .prose }
        let start = max(0, caret - 1024)
        let before = text.substring(with: NSRange(location: start, length: caret - start))
        let bounds = NSRange(location: 0, length: caret - start)
        let link = wiki.firstMatch(in: before, range: bounds)
        if link == nil, before.hasSuffix("#") {
            let line = (before as NSString).lineRange(for: NSRange(location: bounds.length, length: 0))
            if headingStart.firstMatch(in: before, range: line) != nil { return .reserved }
        }
        guard let match = link ?? tag.firstMatch(in: before, range: bounds),
              start == 0 || match.range.location > 0 else { return .prose }
        let prefix = (before as NSString).substring(to: match.range.location)
        let escapePrefix = prefix.hasSuffix("!") && link != nil ? prefix.dropLast() : prefix[...]
        guard escapePrefix.reversed().prefix(while: { $0 == "\\" }).count.isMultiple(of: 2),
              destination.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)) == nil else { return .prose }
        let input = (before as NSString).substring(with: match.range(at: 1))
        // Let the writer finish an alias or the second closing bracket themselves.
        if link != nil, input.contains("|") || input.hasSuffix("]") { return .reserved }
        let after = text.substring(with: NSRange(location: caret, length: min(1024, text.length - caret)))
        let rest = String(after.prefix { !$0.isNewline && $0 != "[" })
        let offset = start + match.range.location
        func make(_ kind: Kind, _ query: String, _ consumed: Int, _ suffix: String = "") -> Input {
            .candidate(Self(kind: kind, query: query, range: NSRange(location: offset, length: caret - offset + consumed), suffix: suffix))
        }
        if link == nil {
            let line = String(prefix.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? "")
            guard line.split(separator: "]", omittingEmptySubsequences: false).last?.contains("[[") != true,
                  !input.contains("//"), !input.hasPrefix("/") else { return .prose }
            let length = tail.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest))?.range.length ?? 0
            return make(.tag, input, length)
        }
        let parts = input.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let heading = parts.count == 2
        let body = rest.prefix { $0 != "]" }
        let closing = rest.dropFirst(body.count).prefix(2).prefix { $0 == "]" }
        // Only replace a contiguous word before a real closing pair. An
        // unfinished reference in a table must never absorb the next cell.
        var marker = body.firstIndex { $0 == "|" || (!heading && $0 == "#") } ?? body.endIndex
        if body[marker...].first == "|", body[..<marker].last == "\\" {
            marker = body.index(before: marker)
        }
        let closed = closing.count == 2 && body[..<marker].allSatisfy { $0.isLetter || $0.isNumber || "_-./".contains($0) }
        let suffix = closed ? String(body[marker...]) : ""
        guard suffix != "|", suffix != "\\|", body.utf16.count < 1024 else { return .reserved }
        // Leave outer Markdown links intact so the parser can reject their labels.
        let loneBracket = after.hasPrefix("]") && !after.hasPrefix("](") && !after.hasPrefix("][")
        let consumed = closed ? body.utf16.count + 2 : (loneBracket ? 1 : 0)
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
        if let header = MarkdownMetadata.frontmatterRange(in: source) {
            guard range.lowerBound >= header.upperBound else { return false }
        } else if MarkdownMetadata.hasUnfinishedHeader(prefix) {
            return false
        }
        let body = MarkdownMetadata.body(from: probe)
        func prose(_ node: any Markup, depth: Int, paragraph: Int?) -> Bool {
            guard depth < 128, !(node is Link), !(node is Image) else { return false }
            if let text = node as? Markdown.Text {
                guard text.string.contains(marker) else { return false }
                let first = paragraph ?? text.range?.lowerBound.line ?? 1
                let last = text.range?.lowerBound.line ?? first
                var start = prefix.endIndex
                for _ in 0...max(0, last - first) {
                    guard let newline = prefix[..<start].lastIndex(where: \.isNewline) else {
                        return !Self.unfinishedSpan(in: prefix)
                    }
                    start = newline
                }
                return !Self.unfinishedSpan(in: prefix[start...])
            }
            let start = node is Paragraph || node is Heading ? node.range?.lowerBound.line : paragraph
            return node.children.contains { prose($0, depth: depth + 1, paragraph: start) }
        }
        allowed = prose(Document(parsing: body, options: [.disableSmartOpts]), depth: 0, paragraph: nil)
        return allowed
    }

    /// CommonMark leaves unfinished spans as text. Only equal-length runs
    /// close code, and a backslash escapes punctuation only outside code.
    private static func unfinishedSpan(in paragraph: Substring) -> Bool {
        var rest = paragraph[...]
        var ticks = 0
        while !rest.isEmpty {
            if ticks == 0, rest.hasPrefix("\\") {
                rest = rest.dropFirst(2)
            } else if ticks == 0, rest.hasPrefix("<!--") {
                guard let end = rest.range(of: "-->") else { return true }
                rest = rest[end.upperBound...]
            } else if rest.first == "`" {
                let length = rest.prefix { $0 == "`" }.count
                if ticks == 0 { ticks = length }
                else if ticks == length { ticks = 0 }
                rest = rest.dropFirst(length)
            } else { rest = rest.dropFirst() }
        }
        return ticks != 0
    }
}
