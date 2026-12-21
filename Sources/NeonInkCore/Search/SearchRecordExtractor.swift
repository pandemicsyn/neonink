import CryptoKit
import Foundation
import MarkdownKit

public enum SearchExclusions {
    /// Checks whether a library-relative path should be excluded from indexing and backlinks.
    /// Delegates to shared `LibraryFileSystem.isPathExcluded` so UI, watcher, search, and review
    /// enforce identical exclusion rules.
    public static func isExcluded(relativePath: String, exclusions: [String]) -> Bool {
        LibraryFileSystem.isPathExcluded(relativePath: relativePath, exclusions: exclusions)
    }

    public static func isExcluded(relativePath: String, in library: LibraryRecord) -> Bool {
        LibraryFileSystem.isPathExcluded(relativePath: relativePath, exclusions: library.exclusions)
    }
}

public extension SearchRecord {
    /// Deterministic SHA-256 content revision digest for raw document bytes.
    static func contentRevision(for data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Deterministic SHA-256 content revision digest for a UTF-8 document source string.
    static func contentRevision(for source: String) -> String {
        contentRevision(for: Data(source.utf8))
    }

    /// Extracts a searchable `SearchRecord` from an already-loaded document source.
    /// - Markdown documents are parsed via `MarkdownParser` to extract headings, plain body text,
    ///   and local relative links resolved through `LibraryFileSystem`.
    /// - HTML documents are scanned script-free without WebKit or JavaScript execution, stripping
    ///   `<script>`, `<style>`, `<template>`, and comments while extracting `<title>`, `<h1>`–`<h6>`,
    ///   visible text, and local `<a href>` links resolved through `LibraryFileSystem`.
    static func make(
        item: DocumentItem,
        library: LibraryRecord,
        revision: String,
        source: String
    ) -> SearchRecord {
        let documentID = DocumentID(libraryID: library.id, relativePath: item.relativePath)
        let extracted: ExtractedDocumentContent

        switch item.format {
        case .markdown:
            extracted = MarkdownRecordExtractor.extract(
                source: source,
                fallbackTitle: item.title,
                documentID: documentID,
                library: library
            )
        case .html:
            extracted = HTMLRecordExtractor.extract(
                source: source,
                fallbackTitle: item.title,
                documentID: documentID,
                library: library
            )
        }

        var record = SearchRecord(
            libraryID: library.id,
            relativePath: item.relativePath,
            revision: revision,
            title: extracted.title,
            headings: extracted.headings,
            body: extracted.body,
            outboundLinks: extracted.outboundLinks
        )
        record.candidates = extracted.linkCandidates
        record.references = extracted.references
        record.resolvedHrefs = extracted.resolvedHrefs
        return record
    }
}

// MARK: - Shared Extraction Types & Helpers

struct SearchLinkCandidate: Hashable, Sendable {
    let candidateTarget: String
    let rawHref: String
}

/// A small sample of visible source prose. No live files need to be opened to display backlinks.
struct IndexedLinkReference: Codable, Hashable, Sendable {
    let order: Int
    let excerpt: String?
    let heading: String?
    let slug: String?

    init(order: Int, text: String, offset: Int, heading: String?, slug: String?) {
        self.order = order
        self.heading = heading.map { String($0.prefix(120)) }
        self.slug = slug.flatMap { $0.utf8.count <= 512 ? $0 : nil }
        // Offsets were recorded while appending to the same text. Bound work even for
        // a multi-megabyte paragraph with many links. Never split UTF-8 scalars.
        let anchor = text.utf8.index(text.startIndex, offsetBy: offset)
        let scalars = text.unicodeScalars
        let before = scalars[..<anchor].suffix(22).reversed().prefix { !CharacterSet.newlines.contains($0) }.reversed()
        let after = scalars[anchor...].prefix(64).prefix { !CharacterSet.newlines.contains($0) }
        let visible = WhitespaceNormalizer.inline(String(String.UnicodeScalarView(before)) + String(String.UnicodeScalarView(after)))
        self.excerpt = visible.isEmpty ? nil : visible
    }
}

private struct ExtractedDocumentContent {
    let title: String
    let headings: [String]
    let body: String
    let outboundLinks: [String]
    let linkCandidates: [SearchLinkCandidate]
    var references: [String: [IndexedLinkReference]] = [:]
    var resolvedHrefs: [String: String] = [:]
}

enum SearchLinkResolver {
    static func resolveLocalLink(
        href: String,
        from documentID: DocumentID,
        in library: LibraryRecord
    ) -> String? {
        let resolved = LibraryFileSystem.resolveLink(href: href, from: documentID, in: library)
        // Keep the existing .md-first convention for indexing an implicit link once.
        // The reader presents every possible destination before following the link.
        let target: DocumentID?
        switch resolved {
        case .libraryDocument(let id, _): target = id
        case .ambiguous(let ids, _): target = ids.first
        default: return nil
        }
        guard let targetID = target, targetID.libraryID == library.id,
              targetID.relativePath != documentID.relativePath,
              !SearchExclusions.isExcluded(relativePath: targetID.relativePath, in: library) else {
            return nil
        }
        return targetID.relativePath
    }

    /// Computes candidate canonical library-relative target paths that `href` could resolve to
    /// inside `library`, without requiring the target file to currently exist on disk.
    /// Rejects anchors, external/unsupported schemes, self-links, and paths escaping `library.rootURL`.
    static func candidateTargets(
        forHref href: String,
        from documentID: DocumentID,
        in library: LibraryRecord
    ) -> [String] {
        let trimmed = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else {
            return []
        }

        let strippedControl = String(trimmed.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        if let url = URL(string: strippedControl), let scheme = url.scheme?.lowercased(), !scheme.isEmpty {
            return []
        }

        let parts = trimmed.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let rawPath = String(parts[0].prefix { $0 != "?" })
        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        guard !decodedPath.isEmpty else {
            return []
        }

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: library.rootURL)
        let sourceURL = canonicalRoot.appendingPathComponent(documentID.relativePath).standardizedFileURL
        guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: sourceURL) else {
            return []
        }

        let baseDir = sourceURL.deletingLastPathComponent().standardizedFileURL
        let candidate: URL
        if decodedPath.hasPrefix("/") {
            candidate = canonicalRoot.appendingPathComponent(String(decodedPath.dropFirst())).standardizedFileURL
        } else {
            candidate = baseDir.appendingPathComponent(decodedPath).standardizedFileURL
        }

        guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: candidate) else {
            return []
        }

        let options: [URL]
        if candidate.pathExtension.isEmpty {
            options = [
                candidate,
                candidate.appendingPathExtension("md"),
                candidate.appendingPathExtension("markdown")
            ]
        } else if DocumentFormat.from(fileExtension: candidate.pathExtension) != nil {
            options = [candidate]
        } else {
            return []
        }

        var targets: [String] = []
        var seen = Set<String>()
        for option in options {
            guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: option),
                  let relPath = LibraryFileSystem.relativePath(from: canonicalRoot, to: option),
                  !relPath.isEmpty,
                  relPath != documentID.relativePath else {
                continue
            }
            if seen.insert(relPath).inserted {
                targets.append(relPath)
            }
        }
        return targets
    }
}

private enum WhitespaceNormalizer {
    static func inline(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        var pendingSpace = false

        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !result.isEmpty {
                    pendingSpace = true
                }
            } else {
                if pendingSpace {
                    result.append(" ")
                    pendingSpace = false
                }
                result.unicodeScalars.append(scalar)
            }
        }
        return result
    }

    static func block(_ text: String) -> String {
        let rawLines = text.components(separatedBy: .newlines)
        var normalizedLines: [String] = []
        normalizedLines.reserveCapacity(rawLines.count)

        for rawLine in rawLines {
            let cleaned = inline(rawLine)
            if !cleaned.isEmpty {
                normalizedLines.append(cleaned)
            }
        }
        return normalizedLines.joined(separator: "\n")
    }
}

// MARK: - Markdown Record Extractor

private enum MarkdownRecordExtractor {
    static func extract(
        source: String,
        fallbackTitle: String,
        documentID: DocumentID,
        library: LibraryRecord
    ) -> ExtractedDocumentContent {
        let parser = MarkdownParser(
            plugins: [],
            limits: MarkdownParser.ResourceLimits(maximumInputBytes: DocumentLoader.defaultMaxRenderBytes)
        )
        let outcome = parser.parseOutcome(source)

        switch outcome {
        case .parsed(let documentNode, _):
            return extractFromAST(
                documentNode,
                fallbackTitle: fallbackTitle,
                documentID: documentID,
                library: library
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
        documentID: DocumentID,
        library: LibraryRecord
    ) -> ExtractedDocumentContent {
        var firstH1: String?
        var headings: [String] = []
        var bodySegments: [String] = []
        var outboundLinks: [String] = []
        var seenLinks = Set<String>()
        var linkCandidates: [SearchLinkCandidate] = []
        var seenCandidates = Set<SearchLinkCandidate>()
        var resolvedHrefs: [String: String] = [:]

        var references: [String: [IndexedLinkReference]] = [:]
        var headingSlug: String?
        var slugCounts: [String: Int] = [:]
        var order = 0

        func recordLink(_ destination: String?) {
            guard let destination, !destination.isEmpty else { return }
            let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }

            for candidateTarget in SearchLinkResolver.candidateTargets(
                forHref: trimmed,
                from: documentID,
                in: library
            ) {
                let candidate = SearchLinkCandidate(candidateTarget: candidateTarget, rawHref: trimmed)
                if seenCandidates.insert(candidate).inserted {
                    linkCandidates.append(candidate)
                }
            }

            guard let targetPath = SearchLinkResolver.resolveLocalLink(
                href: trimmed,
                from: documentID,
                in: library
            ) else {
                return
            }
            resolvedHrefs[trimmed] = targetPath
            let resolvedCandidate = SearchLinkCandidate(candidateTarget: targetPath, rawHref: trimmed)
            if seenCandidates.insert(resolvedCandidate).inserted {
                linkCandidates.append(resolvedCandidate)
            }
            if seenLinks.insert(targetPath).inserted {
                outboundLinks.append(targetPath)
            }
        }

        func collectInlineText(_ node: MarkdownNode) -> String {
            var text = ""
            var marks: [(href: String, offset: Int)] = []
            func append(_ node: MarkdownNode) {
                if let value = node as? TextNode { text += value.text }
                else if let code = node as? InlineCodeNode { text += code.code }
                else if let math = node as? MathNode { text += math.equation }
                else if let image = node as? ImageNode { text += image.altText ?? "" }
                else {
                    if let link = node as? LinkNode,
                       let href = link.destination?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty {
                        recordLink(href)
                        marks.append((href, text.utf8.count))
                    }
                    for child in node.children { append(child) }
                }
            }
            append(node)
            var heading = headings.last
            if node is HeaderNode {
                let title = WhitespaceNormalizer.inline(text)
                let base = OutlineHeading.makeSlug(from: title.isEmpty ? "Untitled Heading" : title)
                let count = slugCounts[base, default: 0]
                slugCounts[base] = count + 1
                headingSlug = count == 0 ? base : "\(base)-\(count)"
                heading = title
            }
            for mark in marks {
                references[mark.href, default: []].append(IndexedLinkReference(
                    order: order, text: text, offset: mark.offset, heading: heading, slug: headingSlug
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
            outboundLinks: outboundLinks,
            linkCandidates: linkCandidates,
            references: references,
            resolvedHrefs: resolvedHrefs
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
            body: bodyLines.joined(separator: "\n"),
            outboundLinks: [],
            linkCandidates: []
        )
    }
}

// MARK: - Script-Free HTML Record Extractor

private enum HTMLRecordExtractor {
    private static let blockBreakTags: Set<String> = [
        "address", "article", "aside", "blockquote", "caption", "dd", "details",
        "div", "dl", "dt", "fieldset", "figcaption", "figure", "footer", "form",
        "header", "hr", "li", "main", "nav", "ol", "p", "pre", "section",
        "summary", "table", "tbody", "tfoot", "thead", "tr", "ul"
    ]

    private static let cellSpaceTags: Set<String> = ["td", "th"]

    private static let headingLevels: [String: Int] = [
        "h1": 1, "h2": 2, "h3": 3, "h4": 4, "h5": 5, "h6": 6
    ]

    static func extract(
        source: String,
        fallbackTitle: String,
        documentID: DocumentID,
        library: LibraryRecord
    ) -> ExtractedDocumentContent {
        let scalars = source.unicodeScalars
        let end = scalars.endIndex
        var index = scalars.startIndex

        var documentTitle: String?
        var firstH1: String?
        var headings: [String] = []
        var bodyBuffer = ""
        var outboundLinks: [String] = []
        var seenLinks = Set<String>()
        var linkCandidates: [SearchLinkCandidate] = []
        var seenCandidates = Set<SearchLinkCandidate>()
        var resolvedHrefs: [String: String] = [:]

        var references: [String: [IndexedLinkReference]] = [:]
        var linkMarks: [(href: String, offset: Int)] = []
        var linkOrder = 0
        var headDepth = 0
        var templateDepth = 0
        var svgDepth = 0
        var activeHeadingLevel: Int?
        var activeHeadingBuffer = ""

        func isVisible() -> Bool {
            templateDepth == 0 && headDepth == 0
        }

        func appendVisibleText(_ text: String) {
            guard isVisible(), !text.isEmpty else { return }
            if activeHeadingLevel != nil {
                // A wrapped heading is one line of visible text. Record offsets
                // against this same buffer so excerpts can span source newlines.
                activeHeadingBuffer.append(text.components(separatedBy: .newlines).joined(separator: " "))
            } else {
                bodyBuffer.append(text)
            }
        }

        func appendSeparator(_ separator: String) {
            guard isVisible() else { return }
            if activeHeadingLevel != nil {
                activeHeadingBuffer.append(" ")
            } else {
                bodyBuffer.append(separator)
            }
        }

        // Heading text is indexed separately from body text. Finish the links
        // in each buffer before switching to the other, in document order.
        func flushLinks(in text: String, heading: String?) {
            for mark in linkMarks {
                references[mark.href, default: []].append(IndexedLinkReference(
                    order: linkOrder, text: text, offset: mark.offset, heading: heading, slug: nil
                ))
                linkOrder += 1
            }
            linkMarks.removeAll(keepingCapacity: true)
        }

        func flushActiveHeading() {
            guard let level = activeHeadingLevel else { return }
            let heading = WhitespaceNormalizer.inline(activeHeadingBuffer)
            flushLinks(in: activeHeadingBuffer, heading: heading.isEmpty ? nil : heading)
            if !heading.isEmpty {
                headings.append(heading)
                if level == 1, firstH1 == nil {
                    firstH1 = heading
                }
            }
            activeHeadingLevel = nil
            activeHeadingBuffer = ""
        }

        func recordLink(_ rawHref: String) {
            let decodedHref = HTMLEntityDecoder.decode(rawHref)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !decodedHref.isEmpty else { return }
            let offset = activeHeadingLevel == nil ? bodyBuffer.utf8.count : activeHeadingBuffer.utf8.count
            linkMarks.append((decodedHref, offset))

            for candidateTarget in SearchLinkResolver.candidateTargets(
                forHref: decodedHref,
                from: documentID,
                in: library
            ) {
                let candidate = SearchLinkCandidate(candidateTarget: candidateTarget, rawHref: decodedHref)
                if seenCandidates.insert(candidate).inserted {
                    linkCandidates.append(candidate)
                }
            }

            guard let targetPath = SearchLinkResolver.resolveLocalLink(
                href: decodedHref,
                from: documentID,
                in: library
            ) else {
                return
            }
            resolvedHrefs[decodedHref] = targetPath
            let resolvedCandidate = SearchLinkCandidate(candidateTarget: targetPath, rawHref: decodedHref)
            if seenCandidates.insert(resolvedCandidate).inserted {
                linkCandidates.append(resolvedCandidate)
            }
            if seenLinks.insert(targetPath).inserted {
                outboundLinks.append(targetPath)
            }
        }

        while index < end {
            let scalar = scalars[index]
            if scalar != "<" {
                let textStart = index
                while index < end && scalars[index] != "<" {
                    index = scalars.index(after: index)
                }
                if isVisible() {
                    let rawChunk = String(scalars[textStart..<index])
                    appendVisibleText(HTMLEntityDecoder.decode(rawChunk))
                }
                continue
            }

            let next = scalars.index(after: index)
            if next == end {
                appendVisibleText("<")
                index = end
                break
            }

            let nextScalar = scalars[next]

            // 1. Comments, CDATA, DOCTYPE (`<!...`)
            if nextScalar == "!" {
                if matchesLiteral("<!--", at: index, in: scalars) {
                    let afterOpen = scalars.index(index, offsetBy: 4)
                    if let closeStart = findLiteral("-->", from: afterOpen, in: scalars) {
                        index = scalars.index(closeStart, offsetBy: 3)
                    } else {
                        index = end
                    }
                    continue
                }
                if matchesCaseInsensitive("<![cdata[", at: index, in: scalars) {
                    let contentStart = scalars.index(index, offsetBy: 9)
                    if let closeStart = findLiteral("]]>", from: contentStart, in: scalars) {
                        if isVisible() {
                            appendVisibleText(String(scalars[contentStart..<closeStart]))
                        }
                        index = scalars.index(closeStart, offsetBy: 3)
                    } else {
                        if isVisible() {
                            appendVisibleText(String(scalars[contentStart..<end]))
                        }
                        index = end
                    }
                    continue
                }
                index = advancePastTagEnd(from: next, in: scalars)
                continue
            }

            // 2. Processing instruction (`<?...?>`)
            if nextScalar == "?" {
                index = advancePastTagEnd(from: next, in: scalars)
                continue
            }

            // 3. Closing tag (`</name ...>`)
            if nextScalar == "/" {
                let nameStart = scalars.index(after: next)
                let (tagName, afterName) = readTagName(from: nameStart, in: scalars)
                index = advancePastTagEnd(from: afterName, in: scalars)

                switch tagName {
                case "head":
                    headDepth = max(0, headDepth - 1)
                case "template":
                    templateDepth = max(0, templateDepth - 1)
                case "svg":
                    svgDepth = max(0, svgDepth - 1)
                default:
                    if isVisible(), headingLevels[tagName] != nil {
                        flushActiveHeading()
                    } else if blockBreakTags.contains(tagName) {
                        appendSeparator("\n")
                    } else if cellSpaceTags.contains(tagName) {
                        appendSeparator(" ")
                    }
                }
                continue
            }

            // 4. Opening tag (`<name ...>`)
            if isASCIILetter(nextScalar) {
                let (tagName, afterName) = readTagName(from: next, in: scalars)
                let (hrefValue, isSelfClosing, afterTag) = parseTagAttributes(from: afterName, in: scalars)
                index = afterTag

                // Raw-text non-indexed executable/style elements: never index text or links inside.
                if tagName == "script" || tagName == "style" {
                    if !isSelfClosing {
                        let (_, afterClose) = scanRawTextUntilClosingTag(tagName, from: index, in: scalars)
                        index = afterClose
                    }
                    continue
                }

                // Document `<title>` element (raw text; ignored inside `<template>` or `<svg>`).
                if tagName == "title" {
                    if !isSelfClosing {
                        let (rawTitle, afterClose) = scanRawTextUntilClosingTag("title", from: index, in: scalars)
                        index = afterClose
                        if templateDepth == 0 && svgDepth == 0 && documentTitle == nil {
                            let decodedTitle = WhitespaceNormalizer.inline(HTMLEntityDecoder.decode(rawTitle))
                            if !decodedTitle.isEmpty {
                                documentTitle = decodedTitle
                            }
                        }
                    }
                    continue
                }

                switch tagName {
                case "head":
                    if !isSelfClosing {
                        headDepth += 1
                    }
                case "body":
                    headDepth = 0
                case "template":
                    if !isSelfClosing {
                        templateDepth += 1
                    }
                case "svg":
                    if !isSelfClosing {
                        svgDepth += 1
                    }
                case "br":
                    appendSeparator("\n")
                case "a", "area":
                    if isVisible(), let hrefValue {
                        recordLink(hrefValue)
                    }
                default:
                    if let level = headingLevels[tagName] {
                        if isVisible() && !isSelfClosing {
                            flushActiveHeading()
                            flushLinks(in: bodyBuffer, heading: headings.last)
                            appendSeparator("\n")
                            activeHeadingLevel = level
                        }
                    } else if blockBreakTags.contains(tagName) {
                        appendSeparator("\n")
                    } else if cellSpaceTags.contains(tagName) {
                        appendSeparator(" ")
                    }
                }
                continue
            }

            // 5. Literal `<` (e.g. `1 < 2`)
            appendVisibleText("<")
            index = next
        }

        flushActiveHeading()
        flushLinks(in: bodyBuffer, heading: headings.last)
        let title = documentTitle ?? firstH1 ?? fallbackTitle
        let body = WhitespaceNormalizer.block(bodyBuffer)
        return ExtractedDocumentContent(
            title: title,
            headings: headings,
            body: body,
            outboundLinks: outboundLinks,
            linkCandidates: linkCandidates,
            references: references,
            resolvedHrefs: resolvedHrefs
        )
    }

    // MARK: - Linear Scanner Primitives

    private static func isASCIILetter(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
    }

    private static func isTagNameScalar(_ scalar: UnicodeScalar) -> Bool {
        isASCIILetter(scalar)
            || (scalar.value >= 48 && scalar.value <= 57)
            || scalar == "-"
            || scalar == ":"
    }

    private static func isASCIIWhitespace(_ scalar: UnicodeScalar) -> Bool {
        scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" || scalar == "\u{0C}"
    }

    private static func lowercaseASCII(_ scalar: UnicodeScalar) -> UInt32 {
        if scalar.value >= 65 && scalar.value <= 90 {
            return scalar.value + 32
        }
        return scalar.value
    }

    private static func readTagName(
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> (String, String.UnicodeScalarView.Index) {
        var cursor = start
        while cursor < scalars.endIndex && isTagNameScalar(scalars[cursor]) {
            cursor = scalars.index(after: cursor)
        }
        let name = String(scalars[start..<cursor]).lowercased()
        return (name, cursor)
    }

    private static func advancePastTagEnd(
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> String.UnicodeScalarView.Index {
        var cursor = start
        while cursor < scalars.endIndex {
            if scalars[cursor] == ">" {
                return scalars.index(after: cursor)
            }
            cursor = scalars.index(after: cursor)
        }
        return scalars.endIndex
    }

    private static func parseTagAttributes(
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> (href: String?, isSelfClosing: Bool, nextIndex: String.UnicodeScalarView.Index) {
        let end = scalars.endIndex
        var cursor = start
        var href: String?
        var isSelfClosing = false

        while cursor < end {
            while cursor < end && isASCIIWhitespace(scalars[cursor]) {
                cursor = scalars.index(after: cursor)
            }
            guard cursor < end else { break }

            let scalar = scalars[cursor]
            if scalar == ">" {
                return (href, isSelfClosing, scalars.index(after: cursor))
            }
            if scalar == "/" {
                let afterSlash = scalars.index(after: cursor)
                if afterSlash < end && scalars[afterSlash] == ">" {
                    isSelfClosing = true
                    return (href, isSelfClosing, scalars.index(after: afterSlash))
                }
                cursor = afterSlash
                continue
            }

            // Read attribute name
            let nameStart = cursor
            while cursor < end {
                let c = scalars[cursor]
                if isASCIIWhitespace(c) || c == "=" || c == ">" || c == "/" {
                    break
                }
                cursor = scalars.index(after: cursor)
            }
            let attrName = String(scalars[nameStart..<cursor]).lowercased()

            while cursor < end && isASCIIWhitespace(scalars[cursor]) {
                cursor = scalars.index(after: cursor)
            }

            var attrValue: String?
            if cursor < end && scalars[cursor] == "=" {
                cursor = scalars.index(after: cursor)
                while cursor < end && isASCIIWhitespace(scalars[cursor]) {
                    cursor = scalars.index(after: cursor)
                }
                if cursor < end {
                    let quote = scalars[cursor]
                    if quote == "\"" || quote == "'" {
                        cursor = scalars.index(after: cursor)
                        let valStart = cursor
                        while cursor < end && scalars[cursor] != quote {
                            cursor = scalars.index(after: cursor)
                        }
                        attrValue = String(scalars[valStart..<cursor])
                        if cursor < end {
                            cursor = scalars.index(after: cursor)
                        }
                    } else {
                        let valStart = cursor
                        while cursor < end {
                            let c = scalars[cursor]
                            if isASCIIWhitespace(c) || c == ">" {
                                break
                            }
                            cursor = scalars.index(after: cursor)
                        }
                        var valEnd = cursor
                        if valEnd > valStart {
                            let prev = scalars.index(before: valEnd)
                            if scalars[prev] == "/" && cursor < end && scalars[cursor] == ">" {
                                valEnd = prev
                                isSelfClosing = true
                            }
                        }
                        attrValue = String(scalars[valStart..<valEnd])
                    }
                }
            }

            if attrName == "href", href == nil, let attrValue {
                href = attrValue
            }
        }

        return (href, isSelfClosing, end)
    }

    private static func scanRawTextUntilClosingTag(
        _ tagName: String,
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> (content: String, nextIndex: String.UnicodeScalarView.Index) {
        let end = scalars.endIndex
        let needle = "</" + tagName
        var cursor = start

        while cursor < end {
            if scalars[cursor] == "<", matchesCaseInsensitive(needle, at: cursor, in: scalars) {
                let afterNeedle = scalars.index(cursor, offsetBy: needle.unicodeScalars.count)
                if afterNeedle == end
                    || isASCIIWhitespace(scalars[afterNeedle])
                    || scalars[afterNeedle] == ">"
                    || scalars[afterNeedle] == "/" {
                    let content = String(scalars[start..<cursor])
                    let nextIndex = advancePastTagEnd(from: afterNeedle, in: scalars)
                    return (content, nextIndex)
                }
            }
            cursor = scalars.index(after: cursor)
        }

        return (String(scalars[start..<end]), end)
    }

    private static func matchesLiteral(
        _ literal: String,
        at start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> Bool {
        var cursor = start
        for target in literal.unicodeScalars {
            guard cursor < scalars.endIndex, scalars[cursor] == target else {
                return false
            }
            cursor = scalars.index(after: cursor)
        }
        return true
    }

    private static func matchesCaseInsensitive(
        _ lowercaseLiteral: String,
        at start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> Bool {
        var cursor = start
        for target in lowercaseLiteral.unicodeScalars {
            guard cursor < scalars.endIndex, lowercaseASCII(scalars[cursor]) == target.value else {
                return false
            }
            cursor = scalars.index(after: cursor)
        }
        return true
    }

    private static func findLiteral(
        _ literal: String,
        from start: String.UnicodeScalarView.Index,
        in scalars: String.UnicodeScalarView
    ) -> String.UnicodeScalarView.Index? {
        guard let first = literal.unicodeScalars.first else { return start }
        var cursor = start
        while cursor < scalars.endIndex {
            if scalars[cursor] == first && matchesLiteral(literal, at: cursor, in: scalars) {
                return cursor
            }
            cursor = scalars.index(after: cursor)
        }
        return nil
    }
}

// MARK: - Single-Pass HTML Entity Decoder

private enum HTMLEntityDecoder {
    private static let namedEntities: [String: String] = [
        "amp": "&",
        "lt": "<",
        "gt": ">",
        "quot": "\"",
        "apos": "'",
        "nbsp": " ",
        "ndash": "–",
        "mdash": "—",
        "lsquo": "‘",
        "rsquo": "’",
        "ldquo": "“",
        "rdquo": "”",
        "hellip": "…",
        "copy": "©",
        "reg": "®",
        "trade": "™",
        "times": "×",
        "divide": "÷",
        "plusmn": "±",
        "middot": "·",
        "bull": "•"
    ]

    static func decode(_ input: String) -> String {
        guard input.contains("&") else { return input }

        let scalars = input.unicodeScalars
        let end = scalars.endIndex
        var index = scalars.startIndex
        var output = ""
        output.reserveCapacity(input.count)

        while index < end {
            let scalar = scalars[index]
            guard scalar == "&" else {
                output.unicodeScalars.append(scalar)
                index = scalars.index(after: index)
                continue
            }

            let entityStart = scalars.index(after: index)
            var semi = entityStart
            var scanned = 0
            var foundSemicolon = false

            while semi < end && scanned < 16 {
                let c = scalars[semi]
                if c == ";" {
                    foundSemicolon = true
                    break
                }
                if c == "&" || c == "<" || c == ">" || c == " " || c == "\n" || c == "\t" {
                    break
                }
                semi = scalars.index(after: semi)
                scanned += 1
            }

            if foundSemicolon && semi > entityStart {
                let token = String(scalars[entityStart..<semi])
                if let replacement = decodeEntityToken(token) {
                    output.append(replacement)
                    index = scalars.index(after: semi)
                    continue
                }
            }

            output.unicodeScalars.append(scalar)
            index = entityStart
        }

        return output
    }

    private static func decodeEntityToken(_ token: String) -> String? {
        if token.hasPrefix("#") {
            let body = token.dropFirst()
            let codePoint: UInt32?
            if body.hasPrefix("x") || body.hasPrefix("X") {
                codePoint = UInt32(body.dropFirst(), radix: 16)
            } else {
                codePoint = UInt32(body, radix: 10)
            }
            guard let codePoint, codePoint != 0, let scalar = UnicodeScalar(codePoint) else {
                return nil
            }
            return String(scalar)
        }

        return namedEntities[token.lowercased()]
    }
}
