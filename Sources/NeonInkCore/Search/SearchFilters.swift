import Foundation

/// Capture once per search, including all pages and libraries.
public struct SearchTime: Sendable {
    public let now: Date
    public let calendar: Calendar

    public init(now: Date, calendar: Calendar, timeZone: TimeZone) {
        self.now = now
        var local = calendar.identifier == .gregorian ? calendar : Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        self.calendar = local
    }

    public static var live: Self { Self(now: Date(), calendar: .current, timeZone: .current) }
}

public struct SearchDay: Equatable, Sendable {
    public let year: Int
    public let month: Int
    public let day: Int

    init?(_ value: String) {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map({ $0.utf8.count }) == [4, 2, 2],
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let y = Int(parts[0]), y > 0, let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        year = y
        month = m
        day = d
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard start(in: calendar) != nil else { return nil }
    }

    func start(in calendar: Calendar) -> Date? {
        guard let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
              calendar.component(.year, from: date) == year,
              calendar.component(.month, from: date) == month,
              calendar.component(.day, from: date) == day else { return nil }
        return calendar.startOfDay(for: date)
    }
}

public enum SearchModification: Equatable, Sendable {
    case today, yesterday, lastSevenDays
    case range(from: SearchDay?, through: SearchDay?)

    init?(_ value: String) {
        switch value {
        case "today": self = .today
        case "yesterday": self = .yesterday
        case "7d": self = .lastSevenDays
        default:
            let parts = value.components(separatedBy: "..")
            guard parts.count <= 2, let first = parts.first, let last = parts.last,
                  !first.isEmpty || !last.isEmpty, first.isEmpty || last.isEmpty || first <= last else { return nil }
            let lower = SearchDay(first)
            let upper = SearchDay(last)
            guard first.isEmpty || lower != nil, last.isEmpty || upper != nil else { return nil }
            self = .range(from: lower, through: upper)
        }
    }

    struct Bounds: Sendable, Equatable {
        let lowerBound: Date?
        let upperBound: Date?

        func contains(_ date: Date) -> Bool {
            if let lowerBound, date < lowerBound { return false }
            if let upperBound, date >= upperBound { return false }
            return true
        }
    }

    func bounds(_ time: SearchTime) -> Bounds? {
        let calendar = time.calendar
        switch self {
        case .today, .yesterday, .lastSevenDays:
            guard let today = calendar.dateInterval(of: .day, for: time.now),
                  let start = calendar.date(byAdding: .day, value: self == .lastSevenDays ? -6 : self == .yesterday ? -1 : 0,
                                            to: today.start) else { return nil }
            return Bounds(lowerBound: calendar.startOfDay(for: start), upperBound: self == .yesterday ? today.start : today.end)
        case .range(let from, let through):
            let lower = from?.start(in: calendar)
            let upper = through?.start(in: calendar).flatMap { calendar.dateInterval(of: .day, for: $0)?.end }
            guard from == nil || lower != nil, through == nil || upper != nil else { return nil }
            return Bounds(lowerBound: lower, upperBound: upper)
        }
    }
}

public enum SearchPredicate: Equatable, Sendable {
    case task(Bool)
    case attachment(Bool)
    case modified(SearchModification, negated: Bool)

    package init?(_ token: String) {
        let negative = token.hasPrefix("-")
        let value = token.dropFirst(negative ? 1 : 0)
        switch value {
        case "has:task": self = .task(!negative)
        case "has:attachment": self = .attachment(!negative)
        default:
            guard value.hasPrefix("modified:"), let date = SearchModification(String(value.dropFirst(9))) else { return nil }
            self = .modified(date, negated: negative)
        }
    }
}

public extension DocumentSearchQuery {
    var dependsOnCurrentDay: Bool {
        predicates.contains {
            guard case .modified(let date, _) = $0 else { return false }
            if case .range = date { return false }
            return true
        }
    }

    /// Also reevaluate all modification filters when the system time zone changes.
    func nextRefresh(at time: SearchTime = .live) -> Date? {
        dependsOnCurrentDay ? time.calendar.dateInterval(of: .day, for: time.now)?.end : nil
    }

    var hasDateFilter: Bool {
        predicates.contains {
            if case .modified = $0 { return true }
            return false
        }
    }
}

/// Pure reference classification. No target lookup, even for broken links or MCP reads.
struct SearchContentFacts: Equatable, Sendable {
    var task = ""
    var attachment = false

    /// Avoid Launch Services registrations that vary with installed apps.
    /// .com and .app are deliberately absent. A bare .zip is an archive.
    private static let attachmentExtensions: Set<String> = [
        "avif", "bmp", "gif", "heic", "heif", "ico", "jpeg", "jpg", "jxl", "png", "psd", "svg", "tif", "tiff", "webp",
        "3mf", "gltf", "glb", "obj", "ply", "step", "stl", "stp", "usdz",
        "csv", "doc", "docx", "epub", "key", "numbers", "odp", "ods", "odt", "pages", "pdf", "ppt", "pptx", "rtf", "rtfd", "tsv", "txt", "xls", "xlsx",
        "aac", "aiff", "flac", "m4a", "mp3", "ogg", "wav", "avi", "m4v", "mkv", "mov", "mp4", "webm",
        "7z", "bz2", "dmg", "gz", "rar", "tar", "tgz", "xz", "zip", "json", "xml", "yaml", "yml"
    ]

    mutating func inspect(_ href: String) {
        guard !attachment else { return }
        if let wiki = WikiLink.decode(href) {
            // Wiki paths name literal files, including question marks and percent escapes.
            guard !wiki.path.hasSuffix("/"), !wiki.path.hasPrefix("//"), !wiki.path.contains(":") else { return }
            attachment = Self.attachmentExtensions.contains((wiki.path as NSString).pathExtension.lowercased())
            return
        }
        let target = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = String(target.prefix { $0 != "#" && $0 != "?" })
        guard !raw.isEmpty, !raw.hasPrefix("//") else { return }
        // Reject schemes before URL parsing can fail or repair malformed escapes.
        if let colon = raw.firstIndex(of: ":"), raw[..<colon].wholeMatch(of: /[A-Za-z][A-Za-z0-9+.-]*/) != nil {
            guard raw[..<colon].lowercased() == "file",
                  let url = URL(string: target, encodingInvalidCharacters: false), url.isFileURL,
                  (url.host ?? "").isEmpty || url.host?.lowercased() == "localhost",
                  url.user == nil, url.password == nil, url.port == nil, url.path.hasPrefix("/") else { return }
        }
        let path = raw.removingPercentEncoding ?? raw
        guard !path.hasSuffix("/") else { return }
        let ext = (path as NSString).pathExtension
        attachment = Self.attachmentExtensions.contains(ext.lowercased())
    }
}
