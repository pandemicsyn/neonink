import Foundation

/// Search an immutable snapshot. All offsets are TextKit UTF-16 offsets.
struct ReaderFind: Sendable {
    let text: String
    let query: String
    let caseSensitive: Bool

    @concurrent
    func backgroundMatches() async -> [NSRange] {
        matches()
    }

    func matches() -> [NSRange] {
        guard !query.isEmpty else { return [] }
        // Keep UTF-16 offsets stable while matching a phrase across a visual break.
        let separator = query.contains("\n") ? "\n" : " "
        let haystack = (text.contains("\u{2028}") ? text.replacingOccurrences(of: "\u{2028}", with: separator) : text) as NSString
        let needle = query.replacingOccurrences(of: "\u{2028}", with: separator)
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive, .diacriticInsensitive]
        var results: [NSRange] = []
        var start = 0
        while start < haystack.length {
            if Task.isCancelled { return [] }
            let remaining = NSRange(location: start, length: haystack.length - start)
            let found = haystack.range(of: needle, options: options, range: remaining)
            guard found.location != NSNotFound, found.length > 0 else { break }
            results.append(found)
            start = NSMaxRange(found)
        }
        return results
    }
}
