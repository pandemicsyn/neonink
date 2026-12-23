import NeonInkCore
import SwiftUI

enum QuickOpenPath {
    static func evidence(for row: QuickOpenResult, query: String, library: String? = nil) -> AttributedString? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, !needle.contains(where: \.isWhitespace),
              !row.id.fileName.lowercased().contains(needle),
              !row.item.title.lowercased().hasPrefix(needle) else { return nil }
        let path = (library ?? row.libraryName) + "/" + row.id.relativePath
        var contiguous = AttributedString(path)
        if let range = contiguous.range(of: needle, options: .caseInsensitive) {
            contiguous[range].inlinePresentationIntent = .stronglyEmphasized
            contiguous[range].underlineStyle = .single
            return contiguous
        }
        var remaining = needle[...]
        var text = AttributedString()
        for character in path {
            var part = AttributedString(String(character))
            if let next = remaining.first, character.lowercased() == String(next) {
                part.inlinePresentationIntent = .stronglyEmphasized
                part.underlineStyle = .single
                remaining.removeFirst()
            }
            text.append(part)
        }
        return remaining.isEmpty ? text : nil
    }
}
