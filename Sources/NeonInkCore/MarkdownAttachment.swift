import Foundation

/// Resolve the spelling of a Markdown path without requiring a local file.
/// Filesystem authorization still happens at each metadata, read and download boundary.
package enum MarkdownAttachment {
    package static func path(_ href: String, from source: String) -> String? {
        let raw = href.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix { $0 != "#" && $0 != "?" }
        let path = String(raw).removingPercentEncoding ?? String(raw)
        guard !path.isEmpty, !path.utf8.starts(with: "//".utf8), !path.utf8.contains(0),
              !path.utf8.contains(58), !path.utf8.contains(92), path.utf8.last != 47 else { return nil }
        var parts = path.utf8.first == 47 ? [] : source.unicodeScalars.split(separator: "/").dropLast().map(String.init)
        for component in path.unicodeScalars.split(separator: "/") {
            let part = String(component)
            if part == "." { continue }
            if part == ".." {
                guard parts.popLast() != nil else { return nil }
            } else {
                guard part.utf8.first != 46 else { return nil }
                parts.append(part)
            }
        }
        guard let leaf = parts.last else { return nil }
        let ext = (leaf as NSString).pathExtension
        guard !ext.isEmpty, DocumentFormat.from(fileExtension: ext) == nil else { return nil }
        return parts.joined(separator: "/")
    }

    package static func href(for path: String) -> String {
        "/" + (path.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "/.-_"))) ?? "")
    }
}
