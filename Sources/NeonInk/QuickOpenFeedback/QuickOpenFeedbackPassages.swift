import Foundation
import MarkdownKit
import NeonInkCore
import NeonInkRendering

/// Finds the paragraph holding a comment in one version of a note. Offsets
/// always belong to the surface the comment was made on. A Read selection is
/// never searched for in Markdown, where markers and line wraps interrupt it.
struct QuickOpenFeedbackPassages {
    struct Passage {
        /// The whole paragraph and the commented words, in surface offsets.
        let paragraph: NSRange
        let quote: NSRange
        let text: String
    }

    private let surface: NSString
    private let paragraphs: [(range: NSRange, text: String)]
    private var resolver: TextQuoteAnchorBatchResolver

    /// The note in Read. Match rendered blocks to the parsed note so the text
    /// comes from ordinary prose with nothing hidden in it.
    init?(reading loaded: LoadedDocument, revision: String, theme: ResolvedThemeSnapshot) async {
        guard loaded.canRenderRichMarkdown, let document = loaded.parsedDocument else { return nil }
        let rendered = await MarkdownDocumentRenderer.render(document: document, outline: loaded.outline, snapshot: theme, contentWidth: 640)
        guard !Task.isCancelled else { return nil }
        let string = rendered.attributedString.string
        surface = string as NSString
        resolver = TextQuoteAnchorBatchResolver(text: string, revision: revision)

        // This copy always drops comments, even when Read shows them. A
        // paragraph appearing less often here is inside a private comment.
        var visible: [String: Int] = [:]
        for node in Self.withoutComments(loaded.sourceText)?.nodes ?? [] {
            guard let text = Self.prose(node) else { continue }
            visible[text, default: 0] += 1
        }
        var shown: [String: Int] = [:]
        for node in document.children { shown[Self.collapsed(DocumentLoader.flattenPlainText(node)), default: 0] += 1 }
        paragraphs = rendered.blocks.compactMap { block in
            guard block.kind == .paragraph else { return nil }
            let text = Self.collapsed((string as NSString).substring(with: block.range))
            guard let count = visible[text], count == shown[text] else { return nil }
            return (block.range, text)
        }
    }

    /// The Markdown source. The parser's line numbers place each paragraph.
    init?(source loaded: LoadedDocument, revision: String) {
        surface = loaded.sourceText as NSString
        resolver = TextQuoteAnchorBatchResolver(text: loaded.sourceText, revision: revision)
        // The parser adds lines after standalone breaks, which shifts the rest.
        guard let copy = Self.withoutComments(loaded.sourceText),
              copy.projection.text.range(of: "<br", options: .caseInsensitive) == nil else { return nil }
        let text = copy.projection.text as NSString
        let lines = Self.lines(in: text)
        paragraphs = copy.nodes.compactMap { node in
            guard let prose = Self.prose(node), let range = node.range,
                  lines.indices.contains(range.lowerBound.line - 1), lines.indices.contains(range.upperBound.line - 1) else { return nil }
            let first = lines[range.lowerBound.line - 1], last = lines[range.upperBound.line - 1]
            guard last.length > 0 else { return nil }
            let start = copy.prefix + copy.projection.originalUTF16Offset(forVisible: first.location)
            let end = copy.prefix + copy.projection.originalUTF16Offset(forVisible: NSMaxRange(last) - 1) + 1
            // A comment removed from the middle would leave a gap here.
            guard end - start == NSMaxRange(last) - first.location else { return nil }
            return (NSRange(location: start, length: end - start), prose)
        }
    }

    /// The version the comment was made on must still match on both sides.
    mutating func original(_ anchor: TextQuoteAnchor) -> Passage? {
        guard case .attached(let range) = resolver.resolve(anchor),
              matches(anchor.prefix, before: range, toEdge: false),
              matches(anchor.suffix, after: range, toEdge: false) else { return nil }
        return passage(at: range)
    }

    /// Follow the comment into this version. If only one side still matches,
    /// the words must be unique and the paragraph must share enough of its text.
    mutating func following(_ anchor: TextQuoteAnchor, from earlier: Passage, in original: Self) -> Passage? {
        guard case .attached(let range) = resolver.resolve(anchor, ignoringRangeHint: true),
              let found = passage(at: range) else { return nil }
        let before = matches(anchor.prefix, before: range, toEdge: earlier.quote.location <= anchor.prefix.utf16.count)
        let after = matches(anchor.suffix, after: range,
                            toEdge: NSMaxRange(earlier.quote) + anchor.suffix.utf16.count >= original.surface.length)
        if before, after {
            // Two copies of a template may share even the full context.
            // A surviving copy must not inherit the other one's comment.
            let context = anchor.prefix + anchor.quote + anchor.suffix
            return original.occursOnce(context) && occursOnce(context) ? found : nil
        }
        // An edit can extend a sentence while preserving both sides of
        // the selection within its paragraph. Require that whole span to
        // identify just one passage in each version.
        if before, original.matchesExtendedParagraph(earlier, with: found, in: self) { return found }
        guard before || after, original.occursOnce(anchor.quote), occursOnce(anchor.quote) else { return nil }
        let shared = before
            ? min(anchor.prefix.utf16.count, range.location - found.paragraph.location)
            : min(anchor.suffix.utf16.count, NSMaxRange(found.paragraph) - NSMaxRange(range))
        return range.length + max(0, shared) >= TextQuoteAnchor.minContextlessFallbackQuoteUTF16Length ? found : nil
    }

    private func matchesExtendedParagraph(_ earlier: Passage, with found: Passage, in current: Self) -> Bool {
        let prior = Self.collapsed(surface.substring(with: earlier.paragraph))
        let stem = prior.trimmingCharacters(in: .punctuationCharacters)
        let now = Self.collapsed(current.surface.substring(with: found.paragraph))
        guard prior.hasPrefix(stem), now.hasPrefix(stem),
              stem.utf16.count >= TextQuoteAnchor.minContextlessFallbackQuoteUTF16Length,
              occursOnce(stem), current.occursOnce(stem) else { return false }
        let left = earlier.quote.location - earlier.paragraph.location
        let currentLeft = found.quote.location - found.paragraph.location
        let end = NSMaxRange(earlier.quote) - earlier.paragraph.location
        guard left > 0, currentLeft > 0, end < earlier.paragraph.length else { return false }
        let prefix = Self.collapsed(surface.substring(with: NSRange(location: earlier.paragraph.location, length: left)))
        guard prefix == Self.collapsed(current.surface.substring(with: NSRange(location: found.paragraph.location, length: currentLeft))) else { return false }
        let throughQuote = Self.collapsed(surface.substring(with: NSRange(location: earlier.paragraph.location, length: end)))
        return prefix.contains(where: \.isLetter) && stem.dropFirst(throughQuote.count).contains(where: \.isLetter)
    }

    private func passage(at range: NSRange) -> Passage? {
        var start = range.location, end = NSMaxRange(range)
        while start < end, Self.isSpace(surface.character(at: start)) { start += 1 }
        while end > start, Self.isSpace(surface.character(at: end - 1)) { end -= 1 }
        guard start < end, let paragraph = paragraphs.first(where: { $0.range.location <= start && NSMaxRange($0.range) >= end }) else { return nil }
        return Passage(paragraph: paragraph.range, quote: range, text: paragraph.text)
    }

    /// `toEdge` means the context once reached the start or end of the note,
    /// so it has to reach it here too. Short context proves little otherwise.
    private func matches(_ context: String, before range: NSRange, toEdge: Bool) -> Bool {
        let start = toEdge ? 0 : max(0, range.location - 4 * context.utf16.count)
        let text = Self.collapsed(surface.substring(with: NSRange(location: start, length: range.location - start)))
        let context = Self.collapsed(context)
        return toEdge ? text == context : text.hasSuffix(context)
    }

    private func matches(_ context: String, after range: NSRange, toEdge: Bool) -> Bool {
        let start = NSMaxRange(range)
        let end = toEdge ? surface.length : min(surface.length, start + 4 * context.utf16.count)
        let text = Self.collapsed(surface.substring(with: NSRange(location: start, length: end - start)))
        let context = Self.collapsed(context)
        return toEdge ? text == context : text.hasPrefix(context)
    }

    private func occursOnce(_ quote: String) -> Bool {
        let text = Self.collapsed(surface as String), quote = Self.collapsed(quote)
        guard let match = text.range(of: quote, options: .literal) else { return false }
        return text.range(of: quote, options: [.literal, .backwards]) == match
    }

    // MARK: - Parsing

    /// Only top-level prose. Links, images, tags, lists and quotes are left out.
    private static func prose(_ node: MarkdownNode) -> String? {
        func plain(_ node: MarkdownNode) -> Bool {
            switch node {
            case is TextNode, is InlineCodeNode: true
            case is StrongNode, is EmphasisNode, is StrikethroughNode: node.children.allSatisfy(plain)
            default: false
            }
        }
        guard node is ParagraphNode, node.children.allSatisfy(plain) else { return nil }
        let text = collapsed(DocumentLoader.flattenPlainText(node))
        return text.isEmpty ? nil : text
    }

    private static func withoutComments(_ source: String) -> (projection: MarkdownProjection, prefix: Int, nodes: [MarkdownNode])? {
        let body = MarkdownMetadata.body(from: source)
        let projection = MarkdownDialect(hidesComments: true).projection(of: body)
        // Text left at the top can look like another set of properties.
        guard MarkdownMetadata.body(from: projection.text).utf8.count == projection.text.utf8.count,
              let nodes = DocumentLoader.preview(projection.text, path: "Note.md", in: nil).parsedDocument?.children,
              // Never offer a note that is nothing but the passage.
              nodes.count > 1 || body.utf8.count < source.utf8.count else { return nil }
        return (projection, source.utf16.count - body.utf16.count, nodes)
    }

    private static func lines(in text: NSString) -> [NSRange] {
        var lines: [NSRange] = []
        var start = 0, index = 0
        while index < text.length {
            let unit = text.character(at: index)
            guard unit == 10 || unit == 13 else { index += 1; continue }
            lines.append(NSRange(location: start, length: index - start))
            index += unit == 13 && index + 1 < text.length && text.character(at: index + 1) == 10 ? 2 : 1
            start = index
        }
        lines.append(NSRange(location: start, length: text.length - start))
        return lines
    }

    private static func isSpace(_ unit: unichar) -> Bool {
        Unicode.Scalar(unit).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
    }

    private static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
