import Foundation
import Markdown
import MarkdownKit

enum MarkdownRecordExtractor {
    static func extract(
        source: String,
        fallbackTitle: String,
        includeImages: Bool = false,
        recordLink: (String) -> Void
    ) -> ExtractedDocumentContent {
        var parser = MarkdownSource.parser()
        if MarkdownPrefilter.hasWikiMarker(source) { parser.plugins.append(WikiPlugin(source)) }
        let outcome = parser.parseOutcome(source)
        switch outcome {
        case .parsed(let documentNode, _):
            return extractFromAST(
                documentNode, source: source,
                fallbackTitle: fallbackTitle,
                includeImages: includeImages,
                recordLink: recordLink
            )
        case .rejected:
            return extractFallback(
                source: source,
                fallbackTitle: fallbackTitle
            )
        }
    }

    /// Whether the note has a checked task, by the same rules the index uses
    /// for unfinished ones. Metadata and examples inside code don't count.
    static func hasCheckedTask(_ source: String) -> Bool {
        let body = MarkdownMetadata.parse(source).body
        guard case .parsed(let document, _) = MarkdownSource.parser().parseOutcome(body) else { return false }
        lazy var lines = sourceLines(body)
        func checked(_ node: MarkdownNode) -> Bool {
            if let item = node as? ListItemNode {
                if item.checkbox == .checked { return true }
                if item.checkbox == .none, opens(item, with: ["[x]", "[X]"]), ["x", "X"].contains(taskMark(item, in: lines)) { return true }
            }
            return node.children.contains(where: checked)
        }
        return checked(document)
    }

    private static func sourceLines(_ source: String) -> [Substring] {
        source.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" })
    }

    private static func opens(_ item: ListItemNode, with boxes: [String]) -> Bool {
        guard let paragraph = item.children.first as? ParagraphNode, let first = paragraph.children.first as? TextNode else { return false }
        return boxes.contains { first.text.hasPrefix($0) }
    }

    /// The character between the brackets right after a list marker.
    ///
    /// cmark checks the whole line, so a quote prefix can hide the marker
    /// and a later "[x]" can mark an unchecked item complete. Only inspect
    /// the source at a parser-confirmed list item, never arbitrary lines.
    private static func taskMark(_ item: ListItemNode, in lines: [Substring]) -> Unicode.Scalar? {
        guard let start = item.range?.lowerBound, lines.indices.contains(start.line - 1) else { return nil }
        let bytes = lines[start.line - 1].utf8.dropFirst(max(0, start.column - 1))
        let marker = bytes.prefix { $0 != 32 && $0 != 9 }
        let rest = Array(bytes.dropFirst(marker.count).drop { $0 == 32 || $0 == 9 }.prefix(4))
        guard rest.count >= 3, rest[0] == 91, rest[2] == 93, rest.count == 3 || rest[3] == 32 || rest[3] == 9 else { return nil }
        return Unicode.Scalar(rest[1])
    }

    private static func extractFromAST(
        _ documentNode: DocumentNode, source: String,
        fallbackTitle: String,
        includeImages: Bool = false,
        recordLink: (String) -> Void
    ) -> ExtractedDocumentContent {
        var firstH1: String?
        var headings: [String] = []
        var bodySegments: [String] = []
        var references: [String: [IndexedLinkReference]] = [:]
        var headingSlug: String?
        var slugs = MarkdownSource.HeadingSlugs()
        var order = 0
        var facts = SearchContentFacts()
        var missingDestination = false

        func collectInlineText(_ node: MarkdownNode) -> String {
            var text = ""
            var marks: [(href: String, offset: Int, length: Int)] = []
            func append(_ node: MarkdownNode) {
                if let value = node as? TextNode { text += value.text }
                else if let code = node as? InlineCodeNode { text += code.code }
                else if let math = node as? MathNode { text += math.equation }
                else if let image = node as? ImageNode {
                    if let source = image.source {
                        facts.inspect(source)
                        if includeImages { recordLink(source) }
                    } else { missingDestination = true }
                    text += image.altText ?? ""
                } else {
                    if let link = node as? LinkNode, link.destination == nil { missingDestination = true }
                    if let link = node as? LinkNode,
                       let href = link.destination?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty {
                        facts.inspect(href)
                        recordLink(href)
                        let start = text.utf8.count
                        let index = marks.count
                        marks.append((href, start, 0))
                        for child in node.children { append(child) }
                        marks[index].length = text.utf8.count - start
                        return
                    }
                    for child in node.children { append(child) }
                }
            }
            append(node)
            var heading = headings.last
            if node is HeaderNode {
                let title = WhitespaceNormalizer.inline(text)
                headingSlug = slugs.next(for: title)
                heading = title
            }
            for mark in marks {
                references[mark.href, default: []].append(IndexedLinkReference(
                    order: order, text: text, offset: mark.offset, heading: heading, slug: headingSlug, linkLength: mark.length
                ))
                order += 1
            }
            return text
        }

        lazy var lines = sourceLines(source)
        func unfinished(_ item: ListItemNode) -> Bool {
            if item.checkbox == .unchecked { return true }
            if item.checkbox == .none, !opens(item, with: ["[ ]"]) { return false }
            return taskMark(item, in: lines) == " "
        }

        func visitBlock(_ node: MarkdownNode) {
            if facts.task.isEmpty, let item = node as? ListItemNode, unfinished(item) {
                let start = bodySegments.count
                facts.task = "Unfinished task"
                for child in item.children { visitBlock(child) }
                if bodySegments.count > start {
                    let text = bodySegments[start]
                    facts.task = String((item.checkbox == .none ? text.dropFirst(3).drop(while: \.isWhitespace) : text[...]).prefix(160))
                    if facts.task.isEmpty { facts.task = "Unfinished task" }
                }
                return
            }
            if let header = node as? HeaderNode {
                let rawHeading = collectInlineText(header)
                let heading = WhitespaceNormalizer.inline(rawHeading)
                // Empty headings reserve a slug without adding synthetic words to full-text search.
                headings.append(heading)
                if !heading.isEmpty, header.level == 1, firstH1 == nil {
                    firstH1 = heading
                }
                return
            }

            if let paragraph = node as? ParagraphNode {
                let text = WhitespaceNormalizer.block(collectInlineText(paragraph))
                if !text.isEmpty {
                    bodySegments.append(text)
                }
                return
            }

            if let codeBlock = node as? CodeBlockNode {
                let text = codeBlock.code.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    bodySegments.append(text)
                }
                return
            }

            if let diagram = node as? DiagramNode {
                let text = diagram.source.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    bodySegments.append(text)
                }
                return
            }

            if let math = node as? MathNode {
                let text = math.equation.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    bodySegments.append(text)
                }
                return
            }

            if let row = node as? TableRowNode {
                var cells: [String] = []
                for child in row.children {
                    let cellText = WhitespaceNormalizer.inline(collectInlineText(child))
                    if !cellText.isEmpty {
                        cells.append(cellText)
                    }
                }
                if !cells.isEmpty {
                    bodySegments.append(cells.joined(separator: " "))
                }
                return
            }

            if let details = node as? DetailsNode {
                if let summary = details.summary {
                    let summaryText = WhitespaceNormalizer.inline(collectInlineText(summary))
                    if !summaryText.isEmpty {
                        bodySegments.append(summaryText)
                    }
                }
                for child in details.children {
                    visitBlock(child)
                }
                return
            }

            if let summary = node as? SummaryNode {
                let summaryText = WhitespaceNormalizer.inline(collectInlineText(summary))
                if !summaryText.isEmpty {
                    bodySegments.append(summaryText)
                }
                return
            }

            if node is ThematicBreakNode {
                return
            }

            if node is DocumentNode
                || node is BlockQuoteNode
                || node is ListNode
                || node is ListItemNode
                || node is TableNode
                || node is TableHeadNode
                || node is TableBodyNode {
                for child in node.children {
                    visitBlock(child)
                }
                return
            }

            // Fallback for any other inline/leaf node appearing at block level (e.g., raw HTML blocks).
            let fallbackText = WhitespaceNormalizer.block(collectInlineText(node))
            if !fallbackText.isEmpty {
                bodySegments.append(fallbackText)
            }
        }

        visitBlock(documentNode)

        // MarkdownKit can strip relative paths containing a colon, even in
        // a fragment. Only revisit a parser-accepted (at most 2 MiB) source
        // once, when an unresolved destination could have an extension.
        // A dot can also appear as a percent escape or an HTML entity.
        if missingDestination, !facts.attachment, source.utf8.contains(58),
           source.utf8.contains(46) || source.utf8.contains(37) || source.utf8.contains(38) {
            func inspectPaths(_ node: any Markup, depth: Int) {
                guard depth < 128, !facts.attachment else { return }
                if let href = (node as? Markdown.Link)?.destination ?? (node as? Markdown.Image)?.source,
                   href.utf8.contains(58) {
                    // Presence only. Never open or record unsanitized destinations.
                    facts.inspect(href)
                }
                for child in node.children { inspectPaths(child, depth: depth + 1) }
            }
            inspectPaths(Markdown.Document(parsing: source, options: [.disableSmartOpts]), depth: 0)
        }

        let title = firstH1 ?? fallbackTitle
        let body = bodySegments.joined(separator: "\n")
        return ExtractedDocumentContent(
            facts: facts, title: title,
            headings: headings,
            body: body,
            references: references
        )
    }

    /// Lightweight fallback for oversized Markdown sources that exceed `MarkdownParser`'s byte cap.
    private static func extractFallback(
        source: String,
        fallbackTitle: String
    ) -> ExtractedDocumentContent {
        var firstH1: String?
        var headings: [String] = []
        var bodyLines: [String] = []
        var inFence = false

        for rawLine in source.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            if !inFence, trimmed.hasPrefix("#") {
                let hashes = trimmed.prefix(while: { $0 == "#" })
                if hashes.count >= 1, hashes.count <= 6 {
                    let afterHashes = trimmed.dropFirst(hashes.count)
                    if afterHashes.isEmpty || afterHashes.first == " " || afterHashes.first == "\t" {
                        let headingText = WhitespaceNormalizer.inline(
                            String(afterHashes).trimmingCharacters(in: CharacterSet(charactersIn: " \t#"))
                        )
                        headings.append(headingText)
                        if !headingText.isEmpty, hashes.count == 1, firstH1 == nil {
                            firstH1 = headingText
                        }
                        continue
                    }
                }
            }
            if !trimmed.isEmpty {
                bodyLines.append(trimmed)
            }
        }

        return ExtractedDocumentContent(
            facts: nil, title: firstH1 ?? fallbackTitle,
            headings: headings,
            body: bodyLines.joined(separator: "\n")
        )
    }
}
