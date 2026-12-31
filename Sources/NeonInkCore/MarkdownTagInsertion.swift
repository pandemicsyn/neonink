import Foundation

/// A single insertion into the editor's LF text. Never rewrite a note's
/// front matter or reformat the body to add a tag.
package struct MarkdownTagInsertion: Sendable {
    package enum Failure: LocalizedError {
        case invalid, duplicate, placement

        package var errorDescription: String? {
            switch self {
            case .invalid: "Try a name like travel or travel/iceland."
            case .duplicate: "This note already has that tag."
            case .placement: "A tag won’t work at the end of this note. Type it in a paragraph instead."
            }
        }
    }

    package let offset: Int
    package let text: String

    @concurrent package static func make(tag: String, in source: String) async throws -> Self {
        try Task.checkCancellation()
        guard let name = MarkdownMetadata.validTag(tag) else { throw Failure.invalid }
        let key = MarkdownMetadata.key(name)
        let existing = MarkdownMetadata.extract(from: source).tags.map(MarkdownMetadata.key)
        guard !existing.contains(key) else { throw Failure.duplicate }

        let end = source.lastIndex(where: { !$0.isWhitespace }).map { source.index(after: $0) } ?? source.startIndex
        let start = source[..<end].lastIndex(of: "\n").map { source.index(after: $0) } ?? source.startIndex
        let lastLine = source[start..<end]
        let tagLine = lastLine.hasPrefix("#") && lastLine.split(whereSeparator: \.isWhitespace).allSatisfy {
            $0.hasPrefix("#") && MarkdownMetadata.validTag(String($0)) != nil
        }
        let index = tagLine ? end : source.endIndex
        let insertion: String
        if tagLine {
            insertion = " #\(name)"
        } else {
            let gap = source.isEmpty || source.hasSuffix("\n\n") ? "" : source.hasSuffix("\n") ? "\n" : "\n\n"
            insertion = gap + "#" + name + (source.hasSuffix("\n") ? "\n" : "")
        }

        // A code fence, comment or other open block may swallow the new tag.
        // Confirm the same parser that feeds Browse Tags can see it.
        try Task.checkCancellation()
        var updated = source
        updated.insert(contentsOf: insertion, at: index)
        guard !MarkdownMetadata.hasUnfinishedHeader(updated[...]) else { throw Failure.placement }
        let result = MarkdownMetadata.extract(from: updated).tags.map(MarkdownMetadata.key)
        guard result == existing + [key] else { throw Failure.placement }
        return Self(offset: index.utf16Offset(in: source), text: insertion)
    }
}
