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
        let haystack = text as NSString
        let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive, .diacriticInsensitive]
        var results: [NSRange] = []
        var start = 0
        while start < haystack.length {
            if Task.isCancelled { return [] }
            let remaining = NSRange(location: start, length: haystack.length - start)
            let found = haystack.range(of: query, options: options, range: remaining)
            guard found.location != NSNotFound, found.length > 0 else { break }
            results.append(found)
            start = NSMaxRange(found)
        }
        return results
    }
}
