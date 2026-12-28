import Foundation

public enum SearchExclusions {
    /// Checks whether a library-relative path should be excluded from indexing and backlinks.
    /// Delegates to shared `LibraryFileSystem.isPathExcluded` so UI, watcher, search, and review
    /// enforce identical exclusion rules.
    public static func isExcluded(relativePath: String, in library: LibraryRecord) -> Bool {
        LibraryFileSystem.isPathExcluded(relativePath: relativePath, exclusions: library.exclusions)
    }
}

public extension SearchRecord {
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
        make(item: item, library: library, revision: revision, source: source, discoveredPaths: [])
    }

    internal static func make(
        item: DocumentItem,
        library: LibraryRecord,
        revision: String,
        source: String,
        discoveredPaths: Set<String>, truncated: Bool = false
    ) -> SearchRecord {
        let documentID = DocumentID(libraryID: library.id, relativePath: item.relativePath)
        let extracted: ExtractedDocumentContent
        var metadata = MarkdownMetadata()

        var outboundLinks: [String] = []
        var seenLinks = Set<String>()
        var linkCandidates: [SearchLinkCandidate] = []
        var seenCandidates = Set<SearchLinkCandidate>()
        var resolvedHrefs: [String: String] = [:]

        func recordLink(_ trimmed: String) {
            if let wiki = WikiLink.decode(trimmed) {
                let key = WikiIndex.candidateKey(wiki.path)
                let candidate = SearchLinkCandidate(candidateTarget: key, rawHref: trimmed)
                if seenCandidates.insert(candidate).inserted { linkCandidates.append(candidate) }
                return
            }
            let known = SearchLinkResolver.scannedTarget(trimmed, from: documentID, in: discoveredPaths)
            if known == nil {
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
            }

            guard let targetPath = known ?? SearchLinkResolver.resolveLocalLink(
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

        switch item.format {
        case .markdown:
            let parsed = MarkdownMetadata.parse(source)
            metadata = parsed.metadata
            extracted = MarkdownRecordExtractor.extract(
                source: parsed.body,
                fallbackTitle: item.title,
                recordLink: recordLink
            )
        case .html:
            extracted = HTMLRecordExtractor.extract(
                source: source,
                fallbackTitle: item.title,
                recordLink: recordLink
            )
        }

        var record = SearchRecord(
            libraryID: library.id,
            relativePath: item.relativePath,
            revision: revision,
            title: extracted.title,
            headings: extracted.headings,
            body: extracted.body,
            outboundLinks: outboundLinks
        )
        record.modifiedAt = item.modifiedAt
        record.facts = truncated ? nil : extracted.facts
        record.metadata = metadata
        record.candidates = linkCandidates
        record.references = extracted.references
        record.resolvedHrefs = resolvedHrefs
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
    let label: String?
    let labelOffset: Int?
    let heading: String?
    let slug: String?

    init(order: Int, text: String, offset: Int, heading: String?, slug: String?, linkLength: Int = 0) {
        self.order = order
        self.heading = heading.map { String($0.prefix(120)) }
        self.slug = slug.flatMap { $0.utf8.count <= 512 ? $0 : nil }
        // Offsets were recorded while appending to the same text. Bound work even for
        // a multi-megabyte paragraph with many links. Never split UTF-8 scalars.
        let anchor = text.utf8.index(text.startIndex, offsetBy: offset)
        let scalars = text.unicodeScalars
        if linkLength > 0 {
            let end = text.utf8.index(anchor, offsetBy: linkLength)
            let words = WhitespaceNormalizer.inline(String(scalars[anchor..<end].prefix(64)))
            label = words.isEmpty ? nil : words
        } else { label = nil }
        let before = scalars[..<anchor].suffix(22).reversed().prefix { !CharacterSet.newlines.contains($0) }.reversed()
        let after = scalars[anchor...].prefix(64).prefix { !CharacterSet.newlines.contains($0) }
        let visible = WhitespaceNormalizer.inline(String(String.UnicodeScalarView(before)) + String(String.UnicodeScalarView(after)))
        self.excerpt = visible.isEmpty ? nil : visible
        let prefix = WhitespaceNormalizer.inline(String(String.UnicodeScalarView(before)))
        if let label, let range = visible.range(of: label, range: visible.index(visible.startIndex, offsetBy: prefix.count, limitedBy: visible.endIndex).map { $0..<visible.endIndex }) {
            labelOffset = NSRange(range, in: visible).location
        } else { labelOffset = nil }
    }
}

struct ExtractedDocumentContent {
    var incompleteMarkdown = false
    var facts: SearchContentFacts? = SearchContentFacts()
    let title: String
    let headings: [String]
    let body: String
    var references: [String: [IndexedLinkReference]] = [:]
}

enum SearchLinkResolver {
    /// A simple explicit link to a file in this library's filtered inventory has one
    /// candidate. Leave encoded paths, aliases, ambiguous and missing targets to the
    /// normal resolver. This shortcut is only for indexing, never for opening a file.
    static func scannedTarget(_ href: String, from source: DocumentID, in paths: Set<String>) -> String? {
        guard !paths.isEmpty, !href.hasPrefix("/"), href.utf8.allSatisfy({ byte in
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46, 47, 95: return true // ASCII letters, digits and -./_
            default: return false
            }
        }) else { return nil }

        var directory = source.relativePath.unicodeScalars.split(separator: "/").dropLast().map { String($0) }
        var remaining = href[...]
        while remaining.hasPrefix("../") {
            guard !directory.isEmpty else { return nil }
            directory.removeLast()
            remaining = remaining.dropFirst(3)
        }
        let components = remaining.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        let target = (directory + components.map(String.init)).joined(separator: "/")
        guard target != source.relativePath, paths.contains(target) else { return nil }
        return target
    }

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
    /// Rejects anchors, external/unsupported schemes, and paths escaping `library.rootURL`.
    /// Self-links are excluded unless `includeSelf` is true.
    static func candidateTargets(
        forHref href: String,
        from documentID: DocumentID,
        in library: LibraryRecord, includeSelf: Bool = false, includeAssets: Bool = false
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
        if decodedPath.unicodeScalars.first == "/" {
            candidate = canonicalRoot.appendingPathComponent(String(decodedPath.unicodeScalars.dropFirst())).standardizedFileURL
        } else {
            candidate = baseDir.appendingPathComponent(decodedPath).standardizedFileURL
        }

        guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: candidate) else {
            return []
        }

        let options: [URL]
        if candidate.pathExtension.isEmpty {
            options = LibraryFileSystem.markdownLinkCandidates(for: candidate)
        } else if includeAssets || DocumentFormat.from(fileExtension: candidate.pathExtension) != nil {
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
                  includeSelf || relPath != documentID.relativePath else {
                continue
            }
            if seen.insert(relPath).inserted {
                targets.append(relPath)
            }
        }
        return targets
    }
}

enum WhitespaceNormalizer {
    /// Plain single-line text is common in prose. Preserve the Unicode normalization
    /// rules below whenever a byte could be whitespace other than a single space.
    private static func isNormalizedASCII(_ text: String) -> Bool {
        var afterSpace = true
        for byte in text.utf8 {
            if byte < 32 || byte > 126 || (byte == 32 && afterSpace) { return false }
            afterSpace = byte == 32
        }
        return !afterSpace
    }

    static func inline(_ text: String) -> String {
        if isNormalizedASCII(text) { return text }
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
        if isNormalizedASCII(text) { return text }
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

/// Both text extractors allow </head> and <body> to be omitted after metadata.
enum HTMLHeadContent {
    static let tags: Set<String> = [
        "html", "head", "base", "basefont", "bgsound", "link", "meta", "noframes",
        "noscript", "script", "style", "template", "title"
    ]

    static func startsBody(_ text: String.UnicodeScalarView.SubSequence) -> Bool {
        text.contains { $0 != " " && $0 != "\t" && $0 != "\r" && $0 != "\n" && $0 != "\u{0C}" }
    }
}

// MARK: - Script-Free HTML Record Extractor

enum HTMLRecordExtractor {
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
        includeImages: Bool = false,
        recordLink: (String) -> Void
    ) -> ExtractedDocumentContent {
        let scalars = source.unicodeScalars
        let end = scalars.endIndex
        var index = scalars.startIndex

        var facts = SearchContentFacts()
        var documentTitle: String?
        var firstH1: String?
        var headings: [String] = []
        var bodyBuffer = ""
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

        func recordHTMLLink(_ rawHref: String, image: Bool) {
            let decodedHref = HTMLEntityDecoder.decode(rawHref)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            facts.inspect(decodedHref)
            guard !decodedHref.isEmpty, !image || includeImages else { return }
            let offset = activeHeadingLevel == nil ? bodyBuffer.utf8.count : activeHeadingBuffer.utf8.count
            linkMarks.append((decodedHref, offset))
            recordLink(decodedHref)
        }

        while index < end {
            let scalar = scalars[index]
            if scalar != "<" {
                let textStart = index
                while index < end && scalars[index] != "<" {
                    index = scalars.index(after: index)
                }
                if headDepth > 0, templateDepth == 0, HTMLHeadContent.startsBody(scalars[textStart..<index]) {
                    headDepth = 0
                }
                if isVisible() {
                    let rawChunk = String(scalars[textStart..<index])
                    appendVisibleText(HTMLEntityDecoder.decode(rawChunk))
                }
                continue
            }

            let next = scalars.index(after: index)
            if next == end {
                if templateDepth == 0 { headDepth = 0 }
                appendVisibleText("<")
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
                index = parseTagAttributes(from: afterName, in: scalars).nextIndex

                switch tagName {
                case "head" where templateDepth == 0:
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
                let (hrefValue, isSelfClosing, afterTag) = parseTagAttributes(from: afterName, in: scalars, attribute: tagName == "img" ? "src" : "href")
                index = afterTag

                if headDepth > 0, templateDepth == 0, !HTMLHeadContent.tags.contains(tagName) {
                    headDepth = 0
                }

                if tagName == "textarea" {
                    let (content, afterClose) = scanRawTextUntilClosingTag(tagName, from: index, in: scalars)
                    if isVisible() { appendVisibleText(HTMLEntityDecoder.decode(content)) }
                    index = afterClose
                    continue
                }

                if tagName == "script" || tagName == "style" || (headDepth > 0 && (tagName == "noscript" || tagName == "noframes")) {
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
                case "head" where templateDepth == 0:
                    if !isSelfClosing {
                        headDepth += 1
                    }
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
                case "a", "area", "img":
                    if isVisible(), let hrefValue {
                        recordHTMLLink(hrefValue, image: tagName == "img")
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
            if templateDepth == 0 { headDepth = 0 }
            appendVisibleText("<")
            index = next
        }

        flushActiveHeading()
        flushLinks(in: bodyBuffer, heading: headings.last)
        let title = documentTitle ?? firstH1 ?? fallbackTitle
        let body = WhitespaceNormalizer.block(bodyBuffer)
        return ExtractedDocumentContent(
            facts: facts, title: title,
            headings: headings,
            body: body,
            references: references
        )
    }

    // MARK: - Linear Scanner Primitives

    private static func isASCIILetter(_ scalar: UnicodeScalar) -> Bool {
        (scalar.value >= 65 && scalar.value <= 90) || (scalar.value >= 97 && scalar.value <= 122)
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
        while cursor < scalars.endIndex && !isASCIIWhitespace(scalars[cursor]) && scalars[cursor] != "/" && scalars[cursor] != ">" {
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
        in scalars: String.UnicodeScalarView, attribute: String? = nil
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
                        // A trailing slash belongs to an unquoted value, even immediately before >.
                        attrValue = String(scalars[valStart..<cursor])
                    }
                }
            }

            if attrName == attribute, href == nil, let attrValue {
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
                    let nextIndex = parseTagAttributes(from: afterNeedle, in: scalars).nextIndex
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

/// Search and MCP decode numeric scalars and this bounded set of common names once.
/// Preserve unknown references literally. Accented letter names are case-sensitive.
enum HTMLEntityDecoder {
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

        switch token {
        case "eacute": return "é"
        case "Eacute": return "É"
        default: return namedEntities[token.lowercased()]
        }
    }
}
