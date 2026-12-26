import Foundation
import NeonInkKit

extension ResearchSource {
    func displayMetadata(locale: Locale = .current) -> String {
        func nonblank(_ text: String?) -> String? {
            guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        let date = nonblank(publishedDate).map { value in
            // Keep the publisher's calendar day even across time zones.
            let day = String(value.prefix(10))
            let iso = Date.ISO8601FormatStyle().year().month().day()
            guard value.count == 10 || value.dropFirst(10).first == "T",
                  let parsed = try? iso.parse(day), iso.format(parsed) == day else { return value }
            return parsed.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: .gmt))
        }
        return [nonblank(publisher) ?? url.host(), nonblank(author), date].compactMap { $0 }.joined(separator: " · ")
    }
}
