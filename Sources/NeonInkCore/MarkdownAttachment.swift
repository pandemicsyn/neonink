import Foundation

/// Resolve the spelling of a Markdown path without requiring a local file.
/// Filesystem authorization still happens at each metadata, read and download boundary.
package enum MarkdownAttachment {
    /// Explicit images can name extensionless files. Keep ordinary extensionless
    /// links on the note resolver, even if an image of the same name exists.
    private static let imagePrefix = "?neonink-asset="

    package static func decodedPath(_ href: String) -> String {
        let raw = href.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.prefix { $0 != "#" && $0 != "?" }
        return String(raw).removingPercentEncoding ?? String(raw)
    }

    package static func path(_ href: String, from source: String, image: Bool = false) -> String? {
        let marked = href.hasPrefix(imagePrefix)
        let href = marked ? String(href.dropFirst(imagePrefix.count)) : href
        let path = decodedPath(href)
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
        guard image || marked || !ext.isEmpty, DocumentFormat.from(fileExtension: ext) == nil else { return nil }
        return parts.joined(separator: "/")
    }

    package static func href(for path: String) -> String {
        let prefix = (path as NSString).pathExtension.isEmpty ? imagePrefix : ""
        return prefix + "/" + (path.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "/.-_"))) ?? "")
    }
}
