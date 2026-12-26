import Foundation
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
                documentNode,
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

    private static func extractFromAST(
        _ documentNode: DocumentNode,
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

        func collectInlineText(_ node: MarkdownNode) -> String {
            var text = ""
            var marks: [(href: String, offset: Int, length: Int)] = []
            func append(_ node: MarkdownNode) {
                if let value = node as? TextNode { text += value.text }
                else if let code = node as? InlineCodeNode { text += code.code }
                else if let math = node as? MathNode { text += math.equation }
                else if let image = node as? ImageNode {
                    if includeImages, let source = image.source { recordLink(source) }
                    text += image.altText ?? ""
                } else {
                    if let link = node as? LinkNode,
                       let href = link.destination?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty {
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

        func visitBlock(_ node: MarkdownNode) {
            if let header = node as? HeaderNode {
                let rawHeading = collectInlineText(header)
                let heading = WhitespaceNormalizer.inline(rawHeading)
                if !heading.isEmpty {
                    headings.append(heading)
                    if header.level == 1, firstH1 == nil {
                        firstH1 = heading
                    }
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

        let title = firstH1 ?? fallbackTitle
        let body = bodySegments.joined(separator: "\n")
        return ExtractedDocumentContent(
            title: title,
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
                        if !headingText.isEmpty {
                            headings.append(headingText)
                            if hashes.count == 1, firstH1 == nil {
                                firstH1 = headingText
                            }
                            continue
                        }
                    }
                }
            }
            if !trimmed.isEmpty {
                bodyLines.append(trimmed)
            }
        }

        return ExtractedDocumentContent(
            title: firstH1 ?? fallbackTitle,
            headings: headings,
            body: bodyLines.joined(separator: "\n")
        )
    }
}
