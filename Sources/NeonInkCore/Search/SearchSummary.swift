import Foundation

/// Plain-language names for filters. Suggestions, result evidence and collection
/// rules share these so a filter means the same thing in every place it appears.
package extension SearchPredicate {
    func summary(time: SearchTime = .live, locale: Locale = .current) -> String {
        switch self {
        case .task(let required): required ? "Unfinished tasks" : "No unfinished tasks"
        case .attachment(let required): required ? "Links to local files" : "No links to local files"
        case .modified(let date, let negated): date.summary(negated: negated, time: time, locale: locale)
        }
    }
}

package extension SearchModification {
    func summary(negated: Bool, time: SearchTime, locale: Locale) -> String {
        let calendar = time.calendar
        func label(_ day: SearchDay) -> String {
            guard let date = day.start(in: calendar) else { return "" }
            return date.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
        }
        switch self {
        case .today: return negated ? "Not today" : "Today"
        case .yesterday: return negated ? "Not yesterday" : "Yesterday"
        case .lastSevenDays: return negated ? "Not in the last 7 days" : "Last 7 days"
        case .range(let from?, let through?):
            let days: String = if from != through, let start = from.start(in: calendar), let end = through.start(in: calendar), start < end {
                (start..<end).formatted(Date.IntervalFormatStyle(date: .abbreviated, time: .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone))
            } else { label(from) }
            return negated ? "Not \(days)" : days
        case .range(let from?, nil): return (negated ? "Before " : "Since ") + label(from)
        case .range(nil, let through?): return (negated ? "After " : "Through ") + label(through)
        case .range(nil, nil): return ""
        }
    }

    /// The query text for days picked on a calendar. Either end can stay open.
    static func filterValue(from: Date?, through: Date?, calendar: Calendar) -> String? {
        func text(_ date: Date) -> String {
            let day = calendar.dateComponents([.year, .month, .day], from: date)
            return String(format: "%04d-%02d-%02d", day.year ?? 0, day.month ?? 0, day.day ?? 0)
        }
        let first = from.map(text) ?? ""
        let last = through.map(text) ?? ""
        let value = first == last ? first : first + ".." + last
        return Self(value) == nil ? nil : value
    }
}

package extension DocumentSearchQuery {
    /// Each rule in a stable order, ready to join in one line.
    func summary(time: SearchTime = .live, locale: Locale = .current) -> [String] {
        var parts: [String] = []
        let words = text.replacingOccurrences(of: "\"", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty { parts.append("“\(words)”") }
        parts += requiredTags.map { "#" + $0 }
        parts += excludedTags.map { "Without #" + $0 }
        if untagged { parts.append("Untagged") }
        parts += predicates.map { $0.summary(time: time, locale: locale) }
        return parts
    }

    /// The parser treats these tokens as text. They look like the start of a
    /// filter, so ask which one someone means before saving the search.
    static func isUnfinishedFilter(_ token: some StringProtocol) -> Bool {
        let lower = token.lowercased()
        let value = lower.dropFirst(lower.hasPrefix("-") ? 1 : 0)
        func completes(_ options: [String], _ typed: Substring) -> Bool {
            options.contains { $0.count > typed.count && $0.hasPrefix(typed) }
        }
        if value.hasPrefix("has:") { return completes(["task", "attachment"], value.dropFirst(4)) }
        if value.hasPrefix("modified:") {
            let date = value.dropFirst(9)
            return SearchModification(String(date)) == nil &&
                (completes(["today", "yesterday", "7d"], date) || date.allSatisfy { "0123456789-.".contains($0) })
        }
        guard value.hasPrefix("tag:") else { return false }
        let tag = value.dropFirst(4)
        return tag.isEmpty || tag == "#" || isTagBranch(tag)
    }

    /// `travel/` asks for a nested tag. `/` and `travel//` can't start one.
    static func isTagBranch(_ value: some StringProtocol) -> Bool {
        // A numeric parent becomes valid as soon as a child supplies a letter.
        value.hasSuffix("/") && MarkdownMetadata.validTag(String(value) + "a") != nil
    }

    static func unfinishedFilter(in query: String) -> String? {
        var quoted = false
        for word in query.split(whereSeparator: \.isWhitespace) {
            if !quoted, isUnfinishedFilter(word) { return String(word) }
            for character in word where character == "\"" { quoted.toggle() }
        }
        return nil
    }
}

/// Why a note matched a search without text terms. It repeats what the index
/// knows. A file link never promises that the file exists or is downloaded.
public enum SearchEvidence: Hashable, Sendable {
    case task(String)
    case fileLink
    case tags(String)
    case detail(String)

    public var text: String {
        switch self {
        case .task(let excerpt):
            excerpt.isEmpty || excerpt == "Unfinished task" ? "Unfinished task" : "Unfinished task: \(excerpt)"
        case .fileLink: "Links to a local file"
        case .tags(let value), .detail(let value): value
        }
    }
}
