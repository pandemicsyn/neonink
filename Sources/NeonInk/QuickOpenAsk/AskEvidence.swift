import Foundation
import NeonInkCore
import NeonInkLinks

/// The index supplies candidates only. Every displayed passage comes from
/// a fresh read of the saved Markdown, never the editor or review stores.
struct AskExcerpt: Identifiable, Equatable, Sendable {
    let id: DocumentID
    let libraryName: String
    let revision: String
    let file: FilesystemIdentity
    let root: FilesystemIdentity
    let text: String
    let highlight: SearchSnippetHighlight

    var fullName: String { libraryName + " / " + id.relativePath }
    var title: String { (id.fileName as NSString).deletingPathExtension }
    var folder: String {
        ([libraryName] + id.relativePath.split(separator: "/").dropLast().map(String.init)).joined(separator: " › ")
    }

    /// A short, local reading aid. Only the original passage is sent.
    var summary: String {
        let match = Range(NSRange(location: highlight.location, length: highlight.length), in: text)
        let anchor = match?.lowerBound ?? text.startIndex
        let lead = text[..<anchor].suffix(28)
        var start = lead.startIndex
        if start > text.startIndex, let boundary = lead.firstIndex(where: \.isWhitespace) {
            start = text.index(after: boundary)
        }
        if let newline = text[start..<anchor].lastIndex(where: \.isNewline) { start = text.index(after: newline) }
        let context = text[start...].prefix(145)
        let lines = context.split(whereSeparator: \.isNewline)
        let heading = context.firstMatch(of: /^#{1,6}\s+/) != nil
        let snippet = lines.prefix(heading ? 2 : 1)
        let words = snippet.map { line in
            line.replacing(/^#{1,6}\s+/, with: "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.joined(separator: " · ")
        return words + (snippet.last?.endIndex == context.endIndex && context.endIndex < text.endIndex ? "…" : "")
    }

    var passage: SearchResultRowItem {
        .init(documentID: id, title: id.fileName, libraryName: libraryName,
              snippet: text, highlights: [highlight])
    }

    /// Never substitute the first occurrence of a common search word for a
    /// citation. Only reveal a line we can identify uniquely in the reader.
    func renderedRange(in rendered: NSString) -> NSRange? {
        let raw = text as NSString
        let line = raw.lineRange(for: NSRange(location: highlight.location, length: highlight.length))
        let content = raw.substring(with: line)
        var phrase = content.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacing(/^(?:>\s*)+/, with: "")
            .replacing(/^(?:[-+*]|[0-9]+[.)])\s+(?:\[[ xX]\]\s+)?/, with: "")
            .replacing(/^#{1,6}\s+/, with: "")
        // Tables render as cells. Use only the cell containing the hit.
        if content.contains("|"), let hit = Range(NSRange(location: highlight.location - line.location, length: highlight.length), in: content),
           let cell = content.split(separator: "|").first(where: { $0.startIndex <= hit.lowerBound && hit.upperBound <= $0.endIndex }) {
            phrase = cell.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !phrase.isEmpty else { return nil }
        let inline = try? AttributedString(markdown: phrase, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        let plain = inline.map { String($0.characters) } ?? phrase
        guard !plain.isEmpty else { return nil }
        let range = rendered.range(of: plain)
        guard range.location != NSNotFound, rendered.range(of: plain, options: .backwards) == range else { return nil }
        return range
    }

    init?(id: DocumentID, libraryName: String, read: HumanMarkdownReadResult, quote: String) {
        guard let file = read.filesystemIdentity, read.canonicalRelativePath.utf8.elementsEqual(id.relativePath.utf8),
              !quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, quote.utf8.count <= 8000,
              let source = String(data: read.data, encoding: .utf8), source.contains(quote) else { return nil }
        self.id = id
        self.libraryName = libraryName
        self.file = file
        root = read.rootIdentity
        revision = read.revision
        text = quote
        highlight = .init(location: 0, length: quote.utf16.count)
    }

    static func terms(_ query: String) -> [String] {
        let ignored: Set<String> = ["what", "which", "where", "when", "why", "who", "how", "can", "could", "would", "should", "have", "has", "did", "does", "do", "the", "was", "were", "and", "are", "is", "for", "this", "that", "our", "with", "about", "from", "you", "we", "my", "in", "of", "to", "it", "on", "a", "i"]
        var seen = Set<String>()
        // “What’s” should not turn into a prefix search for every word starting with S.
        let words = query.lowercased()
            .replacing(/\b\p{L}+n['’]t\b/, with: " ")
            .replacing(/([\p{L}\p{N}])['’](?:s|d|ll|m|re|ve)\b/) { String($0.1) }
        return words.split { !$0.isLetter && !$0.isNumber }
            .map(String.init).filter { !ignored.contains($0) && seen.insert($0).inserted }
            .prefix(6).map { $0 }
    }

    static func read(_ id: DocumentID, library: LibraryRecord, state: URL) throws -> HumanMarkdownReadResult {
        try HumanMarkdownReadService.read(library: library, path: id.relativePath, maxBytes: 1_048_576, stateURL: state)
    }

    func matches(_ read: HumanMarkdownReadResult) -> Bool {
        read.revision == revision && read.filesystemIdentity == file && read.rootIdentity == root &&
            read.canonicalRelativePath.utf8.elementsEqual(id.relativePath.utf8)
    }

    /// Track only the most recent occurrence of each term. When a window
    /// gains a distinct term, keep enough leading context to fit all hits.
    private static func bestWindow(in source: String, terms: [String]) -> (start: Int, token: Range<String.Index>)? {
        let terms = terms.filter { $0.count <= 520 }
        guard !terms.isEmpty else { return nil }
        var latest: [String: (offset: Int, end: Int, token: Range<String.Index>)] = [:]
        var best: (Int, Range<String.Index>)?
        var coverage = 0
        var inWord = false
        for (offset, position) in source.indices.enumerated() {
            let character = source[position]
            let word = character.isLetter || character.isNumber
            defer { inWord = word }
            guard word, !inWord else { continue }
            var matched = false
            for term in terms {
                guard let match = source.range(of: term, options: [.anchored, .caseInsensitive, .diacriticInsensitive],
                                               range: position..<source.endIndex) else { continue }
                let end = offset + source.distance(from: position, to: match.upperBound)
                latest[term] = (offset, end, match)
                matched = true
            }
            // A word can match more than one prefix. Include the longest
            // match before choosing which one to highlight.
            guard matched, let end = latest.values.map(\.end).max() else { continue }
            let hits = latest.filter { end - $0.value.offset <= 520 }
            guard hits.count > coverage, let first = hits.values.min(by: { $0.offset < $1.offset }) else { continue }
            coverage = hits.count
            let focus = terms.lazy.compactMap { hits[$0]?.token }.first ?? first.token
            best = (max(0, first.offset - 160, end - 520), focus)
            if coverage == terms.count { return best }
        }
        return best
    }

    init?(id: DocumentID, libraryName: String, read: HumanMarkdownReadResult, terms: [String], allowFallback: Bool) {
        guard let file = read.filesystemIdentity, read.canonicalRelativePath.utf8.elementsEqual(id.relativePath.utf8),
              let source = String(data: read.data, encoding: .utf8) else { return nil }
        let match = Self.bestWindow(in: source, terms: terms)
        guard allowFallback || match != nil else { return nil }
        let start = source.index(source.startIndex, offsetBy: match?.start ?? 0)
        let slice = source[start...].prefix(520)
        let excerpt = String(slice).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !excerpt.isEmpty, excerpt.utf8.count <= 8000 else { return nil }
        let range: NSRange
        if let match {
            let leading = slice.prefix(while: { $0.isWhitespace }).utf16.count
            let raw = NSRange(match.token, in: slice)
            range = NSRange(location: raw.location - leading, length: raw.length)
        } else {
            let token = excerpt.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).first
            range = (excerpt as NSString).range(of: String((token ?? excerpt.prefix(1)).prefix(40)))
        }
        self.id = id
        self.libraryName = libraryName
        self.file = file
        root = read.rootIdentity
        revision = read.revision
        text = excerpt
        highlight = .init(location: range.location, length: range.length)
    }
}

struct AskAnswer: Equatable {
    let text: String
    let sources: [AskExcerpt]

    /// Only standalone, one-based references in the submitted order have
    /// meaning. Render the model's words as plain text, even on export.
    var citations: [Int] {
        var seen = Set<Int>()
        var result: [Int] = []
        for match in text.matches(of: /\[([1-9][0-9]?(?:\s*,\s*[1-9][0-9]?)*)\](?!\()(?!\[(?![1-9][0-9]?(?:\s*,\s*[1-9][0-9]?)*\]))/) {
            let prefix = text[..<match.range.lowerBound]
            guard !prefix.hasSuffix("!"), !prefix.hasSuffix("\\"), !prefix.hasSuffix("[") else { continue }
            for label in match.1.split(separator: ",") {
                if let n = Int(label.trimmingCharacters(in: .whitespacesAndNewlines)), n <= sources.count, seen.insert(n).inserted {
                    result.append(n)
                }
            }
        }
        return result
    }

    var markdown: String {
        let escaped = text.unicodeScalars.map { scalar -> String in
            if scalar == ":" { return "&#58;" }
            if scalar == "<" { return "&lt;" }
            if scalar == ">" { return "&gt;" }
            if scalar.isASCII, "\\`*_{}[]()#+-!|~&$".unicodeScalars.contains(scalar) {
                return "\\" + String(scalar)
            }
            return String(scalar)
        }.joined()
        let links = citations.compactMap { number -> String? in
            let id = sources[number - 1].id
            guard let url = NoteLink(library: id.libraryID, path: id.relativePath, heading: nil).url else { return nil }
            return "[\(number)](\(url.absoluteString))"
        }
        return ([escaped] + links).joined(separator: "\n\n")
    }
}
