import Foundation
import MarkdownKit
import NeonInkCore
import NeonInkRendering

/// Resolves an edited Markdown source position or paragraph snippet onto the corresponding
/// rendered paragraph/block in a `RenderedMarkdownDocument` (or plain source text).
public enum PassageParagraphResolver {
    private static let maxFuzzyBlocks = 4_000
    private static let maxParagraphExpansionLines = 64

    private struct SourceLineSlice {
        let text: String
        let contentRange: NSRange
        let fullRange: NSRange
    }

    private static let breakRegex = try! NSRegularExpression(pattern: #"(?i)(?<!\\)<br(?: ?/)?>"#)

    /// Match parentheses once, including nested destinations, without backtracking
    /// over the rest of the line for each malformed link.
    private static func stripLinkDestinations(_ line: String) -> String {
        guard line.contains("](") else { return line }
        var stack: [String.Index] = []
        var ends: [String.Index: String.Index] = [:]
        var escaped = false
        for i in line.indices {
            if escaped { escaped = false; continue }
            switch line[i] {
            case "\\": escaped = true
            case "(": stack.append(i)
            case ")":
                if let open = stack.popLast() { ends[open] = line.index(after: i) }
            default: break
            }
        }
        var result = ""
        var start = line.startIndex
        var label: String.Index?
        for i in line.indices where i >= start {
            if line[i] == "[" { label = i }
            if line[i] == "]", let open = label {
                label = nil
                guard let end = ends[line.index(after: i)] else { continue }
                let image = open > start && line[line.index(before: open)] == "!"
                result += line[start..<(image ? line.index(before: open) : open)]
                result += line[line.index(after: open)..<i]
                start = end
            }
        }
        result += line[start...]
        return result
    }

    private static let markdownInlineEmphasisRegexes: [NSRegularExpression] = {
        let patterns = [
            #"(?<!\w)___(?=\S)(.+?)(?<=\S)___(?!\w)"#,
            #"(?<!\w)\*\*\*(?=\S)(.+?)(?<=\S)\*\*\*(?!\w)"#,
            #"(?<!\w)__(?=\S)(.+?)(?<=\S)__(?!\w)"#,
            #"(?<!\w)\*\*(?=\S)(.+?)(?<=\S)\*\*(?!\w)"#,
            #"~~(?=\S)(.+?)(?<=\S)~~"#,
            #"(?<!\w)_(?=\S)(.+?)(?<=\S)_(?!\w)"#,
            #"(?<![\w*])\*(?!\*)(?=\S)(.+?)(?<=\S)(?<!\*)\*(?![\w*])"#
        ]
        return patterns.map { try! NSRegularExpression(pattern: $0, options: []) }
    }()

    private static let leadingBlockMarkerRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^\s*(?:>{1,6}\s*|#{1,6}\s+|[-*+]\s+\[[ xX]\]\s+|[-*+]\s+|\d+[.)]\s+)"#,
            options: []
        )
    }()

    private struct ExtractedSourceQuery {
        let primaryLineQuery: String
        let paragraphQuery: String
        let headingPath: [String]
        let headingOccurrenceIndex: Int?
        let isHeadingLine: Bool
        let scrollFraction: Double
    }

    private enum HeadingMatchKind {
        case exactPath
        case titleOnly
        case ancestorPrefix
    }

    private struct HeadingMatchResult {
        let indices: [Int]
        let kind: HeadingMatchKind
    }

    private final class PreparedBlockCache {
        let blocks: [AnchorBlockEntry]
        let limit: Int
        private let renderedNS: NSString
        private var safeRanges: [NSRange?]
        private var normalizedTexts: [String?]
        private var tokenLists: [[String]?]

        init(blocks: [AnchorBlockEntry], renderedNS: NSString, maxBlocks: Int) {
            self.blocks = blocks
            self.limit = min(blocks.count, maxBlocks)
            self.renderedNS = renderedNS
            self.safeRanges = Array(repeating: nil, count: self.limit)
            self.normalizedTexts = Array(repeating: nil, count: self.limit)
            self.tokenLists = Array(repeating: nil, count: self.limit)
        }

        func safeRange(at index: Int) -> NSRange {
            if let cached = safeRanges[index] {
                return cached
            }
            let computed = UTF16TextUtilities.safeRange(blocks[index].utf16Range, in: renderedNS)
            safeRanges[index] = computed
            return computed
        }

        func normalizedText(at index: Int) -> String {
            if let cached = normalizedTexts[index] {
                return cached
            }
            let range = safeRange(at: index)
            let computed = range.length > 0
                ? UTF16TextUtilities.normalizeForMatching(renderedNS.substring(with: range))
                : ""
            normalizedTexts[index] = computed
            return computed
        }

        func tokens(at index: Int) -> [String] {
            if let cached = tokenLists[index] {
                return cached
            }
            let normalized = normalizedText(at: index)
            let computed = UTF16TextUtilities.tokens(fromNormalized: normalized)
            tokenLists[index] = computed
            return computed
        }

        func indicesIntersecting(_ searchRanges: [NSRange]) -> [Int] {
            guard limit > 0, !searchRanges.isEmpty else { return [] }
            var indices: [Int] = []
            for idx in 0..<limit {
                let blockRange = blocks[idx].utf16Range
                if searchRanges.contains(where: { NSIntersectionRange(blockRange, $0).length > 0 }) {
                    indices.append(idx)
                }
            }
            return indices
        }
    }

    /// Resolves `target` to a UTF-16 `NSRange` inside `renderedDocument`.
    public static func resolve(
        target: PassageParagraphJumpTarget,
        in renderedDocument: RenderedMarkdownDocument
    ) -> PassageParagraphResolution? {
        let renderedText = renderedDocument.attributedString.string
        let renderedNS = renderedText as NSString
        let totalLength = renderedNS.length
        guard totalLength > 0 else { return nil }

        let query = extractQuery(from: target)
        let renderedSnapshot = AnchorDocumentSnapshot.renderedMarkdown(renderedDocument)
        let blocks = effectiveBlocks(for: renderedDocument, snapshot: renderedSnapshot)

        // 1. Identify matching heading sections (preferring exact normalized heading path).
        let headingMatch = matchingHeadingIndices(
            for: query.headingPath,
            preferredOccurrence: query.headingOccurrenceIndex ?? 0,
            in: renderedSnapshot
        )
        let matchedHeadingIndices = headingMatch?.indices ?? []

        // 2. If the editor cursor was directly on a heading line and that heading matched
        //    on its full path or title (never an ancestor prefix fallback), land on it.
        if query.isHeadingLine,
           let headingMatch,
           headingMatch.kind != .ancestorPrefix,
           let headingIdx = headingMatch.indices.first {
            let headingRange = UTF16TextUtilities.safeRange(
                renderedSnapshot.headings[headingIdx].utf16Range,
                in: renderedNS
            )
            let enclosingBlock = blockIndex(containing: headingRange.location, in: blocks)
            return PassageParagraphResolution(
                utf16Range: headingRange,
                blockIndex: enclosingBlock,
                strategy: .exactInSection,
                confidence: headingMatch.kind == .exactPath ? 1.0 : 0.95
            )
        }

        let candidateQueries = deduplicatedNonEmptyQueries([query.paragraphQuery, query.primaryLineQuery])
        let preferredOffset = Int((Double(max(0, totalLength - 1)) * query.scrollFraction).rounded())
        let blockCache = PreparedBlockCache(
            blocks: blocks,
            renderedNS: renderedNS,
            maxBlocks: maxFuzzyBlocks
        )
        let normalizedQueries = candidateQueries
            .map { UTF16TextUtilities.normalizeForMatching($0) }
            .filter { !$0.isEmpty }
        let queryTokenLists = normalizedQueries
            .map { UTF16TextUtilities.tokens(fromNormalized: $0) }
            .filter { !$0.isEmpty }

        // 3. Search within matched heading section(s) first to disambiguate repeated paragraphs.
        if !matchedHeadingIndices.isEmpty && !candidateQueries.isEmpty {
            let sectionRanges = matchedHeadingIndices.map { renderedSnapshot.immediateSectionRange(forHeadingAt: $0) }
            let subtreeRanges = matchedHeadingIndices.map { renderedSnapshot.subtreeSectionRange(forHeadingAt: $0) }
            let rangePasses = (subtreeRanges == sectionRanges) ? [sectionRanges] : [sectionRanges, subtreeRanges]

            let preferOccurrence = matchedHeadingIndices.count > 1 && headingMatch?.kind == .exactPath
                && renderedSnapshot.headings[matchedHeadingIndices[0]].pathOccurrenceIndex == query.headingOccurrenceIndex
            for searchRanges in rangePasses {
                let preferredSection = preferOccurrence ? searchRanges.first : nil
                if let preferredSection, let exact = findExactMatch(
                    queries: candidateQueries, in: renderedNS, searchRanges: [preferredSection],
                    blocks: blocks, preferredOffset: preferredOffset, strategy: .exactInSection, confidence: 0.98
                ) {
                    return exact
                }
                if let exact = findExactMatch(
                    queries: candidateQueries,
                    in: renderedNS,
                    searchRanges: searchRanges,
                    blocks: blocks,
                    preferredOffset: preferredOffset,
                    strategy: .exactInSection,
                    confidence: 0.98
                ) {
                    return exact
                }

                let sectionBlockIndices = blockCache.indicesIntersecting(searchRanges)
                if let normalized = findNormalizedBlockMatch(
                    normalizedQueries: normalizedQueries,
                    blockIndices: sectionBlockIndices,
                    cache: blockCache,
                    preferredSection: preferredSection,
                    preferredOffset: preferredOffset,
                    strategy: .normalizedInSection,
                    confidence: 0.92
                ) {
                    return normalized
                }
                if let fuzzy = findFuzzyBlockMatch(
                    queryTokenLists: queryTokenLists,
                    blockIndices: sectionBlockIndices,
                    cache: blockCache,
                    preferredSection: preferredSection,
                    preferredOffset: preferredOffset,
                    strategy: .fuzzyBlockInSection
                ) {
                    return fuzzy
                }
            }
        }

        // 4. Search document-wide if section match didn't locate the paragraph (e.g. heading renamed).
        if !candidateQueries.isEmpty {
            let fullRange = [NSRange(location: 0, length: totalLength)]
            if let exact = findExactMatch(
                queries: candidateQueries,
                in: renderedNS,
                searchRanges: fullRange,
                blocks: blocks,
                preferredOffset: preferredOffset,
                strategy: .exactInDocument,
                confidence: 0.90
            ) {
                return exact
            }
            let allBlockIndices = 0..<blockCache.limit
            if let normalized = findNormalizedBlockMatch(
                normalizedQueries: normalizedQueries,
                blockIndices: allBlockIndices,
                cache: blockCache,
                preferredOffset: preferredOffset,
                strategy: .normalizedInDocument,
                confidence: 0.84
            ) {
                return normalized
            }
            if let fuzzy = findFuzzyBlockMatch(
                queryTokenLists: queryTokenLists,
                blockIndices: allBlockIndices,
                cache: blockCache,
                preferredOffset: preferredOffset,
                strategy: .fuzzyBlockInDocument
            ) {
                return fuzzy
            }
        }

        // 5. Fallback to matched heading if paragraph was deleted or completely rewritten.
        if let headingIdx = matchedHeadingIndices.first {
            let headingRange = UTF16TextUtilities.safeRange(
                renderedSnapshot.headings[headingIdx].utf16Range,
                in: renderedNS
            )
            return PassageParagraphResolution(
                utf16Range: headingRange,
                blockIndex: blockIndex(containing: headingRange.location, in: blocks),
                strategy: .headingFallback,
                confidence: 0.55
            )
        }

        // 6. Fallback via NeonInkCore ReadingAnchorRemapper.
        let anchorSnippet = candidateQueries.first ?? ""
        if !anchorSnippet.isEmpty || !query.headingPath.isEmpty {
            let anchor = ReadingAnchor(
                headingPath: query.headingPath,
                snippet: String(anchorSnippet.prefix(96)),
                characterOffset: preferredOffset,
                scrollFraction: query.scrollFraction
            )
            let remapped = ReadingAnchorRemapper.remap(anchor: anchor, to: renderedSnapshot)
            if let matchedRange = remapped.matchedRange, matchedRange.length > 0 {
                let safe = UTF16TextUtilities.safeRange(matchedRange, in: renderedNS)
                let bIdx = blockIndex(containing: safe.location, in: blocks)
                let finalRange = bIdx.map { UTF16TextUtilities.safeRange(blocks[$0].utf16Range, in: renderedNS) } ?? safe
                return PassageParagraphResolution(
                    utf16Range: finalRange,
                    blockIndex: bIdx,
                    strategy: .remapperFallback,
                    confidence: max(0.35, remapped.confidence)
                )
            }
        }

        // 7. Proportional fallback onto enclosing block or line.
        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(preferredOffset, in: renderedNS)
        if let bIdx = blockIndex(containing: safeOffset, in: blocks) {
            let blockRange = UTF16TextUtilities.safeRange(blocks[bIdx].utf16Range, in: renderedNS)
            return PassageParagraphResolution(
                utf16Range: blockRange,
                blockIndex: bIdx,
                strategy: .proportionalFallback,
                confidence: 0.20
            )
        }

        let fallbackRange = UTF16TextUtilities.safeRange(
            NSRange(location: safeOffset, length: 1),
            in: renderedNS
        )
        return PassageParagraphResolution(
            utf16Range: fallbackRange,
            blockIndex: nil,
            strategy: .proportionalFallback,
            confidence: 0.15
        )
    }

    /// Resolves `target` onto a source-mode text buffer (when the reader is currently displaying source).
    public static func resolve(
        target: PassageParagraphJumpTarget,
        inSourceText sourceText: String,
        format: DocumentFormat
    ) -> PassageParagraphResolution? {
        let nsText = sourceText as NSString
        let totalLength = nsText.length
        guard totalLength > 0 else { return nil }

        if let providedRange = target.sourceUTF16Range,
           let providedSource = target.sourceText,
           providedSource == sourceText {
            let clamped = UTF16TextUtilities.safeRange(providedRange, in: nsText)
            if clamped.length > 0 {
                return PassageParagraphResolution(
                    utf16Range: clamped,
                    blockIndex: nil,
                    strategy: .exactInDocument,
                    confidence: 1.0
                )
            }
            if let slice = lineSlice(atUTF16Offset: clamped.location, in: nsText) {
                let lineRange = UTF16TextUtilities.safeRange(slice.contentRange, in: nsText)
                return PassageParagraphResolution(
                    utf16Range: lineRange.length > 0 ? lineRange : clamped,
                    blockIndex: nil,
                    strategy: .exactInDocument,
                    confidence: 1.0
                )
            }
        }

        let snapshot = AnchorDocumentSnapshot.source(text: sourceText, format: format)
        let query = extractQuery(from: target)
        let preferredOffset = Int((Double(max(0, totalLength - 1)) * query.scrollFraction).rounded())
        let anchor = ReadingAnchor(
            headingPath: query.headingPath,
            snippet: String((query.primaryLineQuery.isEmpty ? query.paragraphQuery : query.primaryLineQuery).prefix(96)),
            characterOffset: preferredOffset,
            scrollFraction: query.scrollFraction
        )
        let remapped = ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot)
        let range: NSRange
        if let matched = remapped.matchedRange, matched.length > 0 {
            range = UTF16TextUtilities.safeRange(matched, in: nsText)
        } else {
            let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(remapped.utf16Offset, in: nsText)
            range = UTF16TextUtilities.safeRange(
                NSRange(location: safeOffset, length: min(1, max(0, totalLength - safeOffset))),
                in: nsText
            )
        }
        return PassageParagraphResolution(
            utf16Range: range,
            blockIndex: nil,
            strategy: .remapperFallback,
            confidence: max(0.25, remapped.confidence)
        )
    }

    // MARK: - Markdown Source Stripping & Query Extraction

    /// Strips common Markdown block and inline syntax markers so edited Markdown source text
    /// matches the visible plain text produced by `MarkdownDocumentRenderer`.
    public static func stripMarkdownSyntax(_ raw: String) -> String {
        stripMarkdownSyntax(raw, tableLines: tableLineIndices(in: raw))
    }

    /// Use the same GFM block parser as the reader. A bare pipe in prose is literal.
    private static func tableLineIndices(in source: String) -> IndexSet {
        guard source.contains("|"), source.contains("-"), source.contains(where: \.isNewline),
              case .parsed(let document, _) = MarkdownParser().parseOutcome(source) else { return [] }
        var result = IndexSet()
        func visit(_ node: MarkdownNode) {
            if node is TableNode, let range = node.range {
                result.insert(integersIn: (range.lowerBound.line - 1)..<range.upperBound.line)
            } else {
                for child in node.children { visit(child) }
            }
        }
        visit(document)
        return result
    }

    private static func stripMarkdownSyntax(_ raw: String, tableLines: IndexSet) -> String {
        guard !raw.isEmpty else { return "" }
        let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)

        for (lineIndex, rawLine) in lines.enumerated() {
            var line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                continue
            }
            // Strip repeated leading blockquote / list / heading prefixes.
            for _ in 0..<4 {
                let ns = line as NSString
                let range = NSRange(location: 0, length: ns.length)
                let replaced = leadingBlockMarkerRegex.stringByReplacingMatches(
                    in: line,
                    options: [],
                    range: range,
                    withTemplate: ""
                )
                if replaced == line {
                    break
                }
                line = replaced
            }

            // Convert Markdown table pipes into spaces, skipping separator rows (| --- | --- |).
            let tableRow = tableLines.contains(lineIndex)
            if tableRow, trimmed.contains("|") {
                let withoutPipesAndDashes = trimmed
                    .replacingOccurrences(of: "|", with: "")
                    .replacingOccurrences(of: "-", with: "")
                    .replacingOccurrences(of: ":", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if withoutPipesAndDashes.isEmpty {
                    continue
                }
            }

            // Protect inline code spans before stripping links and emphasis so identifiers/operators survive intact.
            let (maskedLine, codeSpans, openSentinel, closeSentinel) = maskInlineCodeSpans(in: line)
            // GFM tables unescape pipes before parsing inline code. Prose code spans
            // preserve their literal backslashes.
            if tableRow {
                line = maskedLine.components(separatedBy: "\\|")
                    .map { $0.replacingOccurrences(of: "|", with: " ") }
                    .joined(separator: "|")
            } else {
                line = maskedLine.replacingOccurrences(of: "\\|", with: "|")
            }
            line = replaceRegex(breakRegex, in: line, template: " ")
            // A linked image has two destinations. Strip the inner one first.
            if line.contains("![") { line = stripLinkDestinations(line) }
            line = stripLinkDestinations(line)
            for regex in markdownInlineEmphasisRegexes {
                line = replaceRegex(regex, in: line, template: "$1")
            }
            if !codeSpans.isEmpty {
                for (index, span) in codeSpans.enumerated() {
                    line = line.replacingOccurrences(
                        of: "\(openSentinel)\(index)\(closeSentinel)",
                        with: tableRow ? span.replacingOccurrences(of: "\\|", with: "|") : span
                    )
                }
            }

            let collapsed = line
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            if !collapsed.isEmpty {
                cleanedLines.append(collapsed)
            }
        }

        return cleanedLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func maskInlineCodeSpans(
        in line: String
    ) -> (masked: String, spans: [String], openSentinel: String, closeSentinel: String) {
        guard line.contains("`") else {
            return (line, [], "", "")
        }

        var openSentinel = "\u{E000}"
        var closeSentinel = "\u{E001}"
        if line.contains(openSentinel) || line.contains(closeSentinel) {
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            openSentinel = "\u{E000}\(nonce)O"
            closeSentinel = "C\(nonce)\u{E001}"
        }

        var masked = ""
        masked.reserveCapacity(line.count)
        var spans: [String] = []

        var segmentStart = line.startIndex
        var cursor = line.startIndex
        while cursor < line.endIndex {
            guard line[cursor] == "`" else {
                cursor = line.index(after: cursor)
                continue
            }

            let openStart = cursor
            var openEnd = cursor
            var tickCount = 0
            while openEnd < line.endIndex && line[openEnd] == "`" {
                tickCount += 1
                openEnd = line.index(after: openEnd)
            }

            var search = openEnd
            var closeStart: String.Index?
            var closeEnd: String.Index?
            while search < line.endIndex {
                if line[search] == "`" {
                    let runStart = search
                    var runEnd = search
                    var runCount = 0
                    while runEnd < line.endIndex && line[runEnd] == "`" {
                        runCount += 1
                        runEnd = line.index(after: runEnd)
                    }
                    if runCount == tickCount {
                        closeStart = runStart
                        closeEnd = runEnd
                        break
                    }
                    search = runEnd
                } else {
                    search = line.index(after: search)
                }
            }

            if let closeStart, let closeEnd {
                masked.append(contentsOf: line[segmentStart..<openStart])
                var content = String(line[openEnd..<closeStart])
                if content.count >= 2,
                   content.first == " ",
                   content.last == " ",
                   content.contains(where: { $0 != " " }) {
                    content.removeFirst()
                    content.removeLast()
                }
                masked.append("\(openSentinel)\(spans.count)\(closeSentinel)")
                spans.append(content)
                segmentStart = closeEnd
                cursor = closeEnd
            } else {
                cursor = openEnd
            }
        }

        if segmentStart < line.endIndex {
            masked.append(contentsOf: line[segmentStart..<line.endIndex])
        }
        return (masked, spans, openSentinel, closeSentinel)
    }

    private static func replaceRegex(
        _ regex: NSRegularExpression,
        in input: String,
        template: String
    ) -> String {
        let ns = input as NSString
        return regex.stringByReplacingMatches(
            in: input,
            options: [],
            range: NSRange(location: 0, length: ns.length),
            withTemplate: template
        )
    }

    private static func extractQuery(from target: PassageParagraphJumpTarget) -> ExtractedSourceQuery {
        if let sourceText = target.sourceText, !sourceText.isEmpty {
            let nsSource = sourceText as NSString
            let totalLength = nsSource.length
            let rawRange = target.sourceUTF16Range ?? NSRange(location: 0, length: 0)
            let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(rawRange.location, in: nsSource)

            var isHeadingLine = false
            var lineText = ""
            var paragraphText = ""
            var anchorLineIndex = 0
            var anchorLine: SourceLineSlice?
            var prefixEnd = safeOffset

            if let initialLine = lineSlice(atUTF16Offset: safeOffset, in: nsSource) {
                // If cursor landed on a blank line, nudge toward the nearest non-blank neighboring line.
                var resolvedLine = initialLine
                if resolvedLine.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if let next = nextLineSlice(after: resolvedLine, in: nsSource),
                       !next.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        resolvedLine = next
                    } else if let prev = previousLineSlice(before: resolvedLine, in: nsSource),
                              !prev.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        resolvedLine = prev
                    }
                }
                anchorLine = resolvedLine
                prefixEnd = NSMaxRange(resolvedLine.contentRange)
                lineText = resolvedLine.text

                // Expand upward and downward locally around the cursor without splitting the entire document.
                var precedingLines: [String] = []
                var cursorLine = resolvedLine
                for _ in 0..<maxParagraphExpansionLines {
                    guard let prev = previousLineSlice(before: cursorLine, in: nsSource) else { break }
                    let prevTrimmed = prev.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if prevTrimmed.isEmpty || prevTrimmed.hasPrefix("```") || prevTrimmed.hasPrefix("~~~") {
                        break
                    }
                    precedingLines.append(prev.text)
                    cursorLine = prev
                }

                var followingLines: [String] = []
                var foundUnderline = SourceHeadingExtractor.setextUnderlineLevel(lineText) != nil
                cursorLine = resolvedLine
                for _ in 0..<maxParagraphExpansionLines {
                    guard let next = nextLineSlice(after: cursorLine, in: nsSource) else { break }
                    let nextTrimmed = next.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if nextTrimmed.isEmpty || nextTrimmed.hasPrefix("```") || nextTrimmed.hasPrefix("~~~") {
                        break
                    }
                    if !foundUnderline, SourceHeadingExtractor.setextUnderlineLevel(next.text) != nil {
                        prefixEnd = NSMaxRange(next.contentRange)
                        foundUnderline = true
                    }
                    followingLines.append(next.text)
                    cursorLine = next
                }

                var paragraphLines: [String] = []
                paragraphLines.reserveCapacity(precedingLines.count + 1 + followingLines.count)
                paragraphLines.append(contentsOf: precedingLines.reversed())
                anchorLineIndex = precedingLines.count
                paragraphLines.append(resolvedLine.text)
                paragraphLines.append(contentsOf: followingLines)
                paragraphText = paragraphLines.joined(separator: "\n")
            }

            let activeHeading: AnchorHeadingEntry?
            let fence: MarkdownContainerFence?
            if prefixEnd > 0 {
                let sourcePrefix = prefixEnd < totalLength
                    ? nsSource.substring(with: NSRange(location: 0, length: prefixEnd))
                    : sourceText
                let context = SourceHeadingExtractor.markdownPrefixContext(
                    sourcePrefix, includeSetext: true, throughLineAt: anchorLine?.contentRange.location ?? safeOffset
                )
                activeHeading = context.headings.last
                fence = context.fence
                isHeadingLine = context.isHeadingLine
            } else {
                activeHeading = nil
                fence = nil
            }
            let headingPath = target.headingPath.isEmpty
                ? (activeHeading?.headingPath ?? [])
                : target.headingPath
            let headingOccurrenceIndex = headingPath == activeHeading?.headingPath ? activeHeading?.pathOccurrenceIndex : nil

            // If caller passed a non-empty selection range inside sourceText, prefer that exact text as primary query.
            let selected = rawRange.length > 0 ? UTF16TextUtilities.safeSubstring(in: nsSource, range: rawRange) : ""
            let cleanedLine: String
            let cleanedParagraph: String
            if let fence {
                let literal = fence.contentAfterQuotes(lineText).map(String.init) ?? lineText
                cleanedLine = selected.isEmpty ? literal : selected
                cleanedParagraph = paragraphText
            } else {
                let tableLines = tableLineIndices(in: paragraphText)
                let anchorTableLines: IndexSet = tableLines.contains(anchorLineIndex) ? [0] : []
                let snippet = selected.contains(where: \.isNewline)
                    ? stripMarkdownSyntax(selected)
                    : stripMarkdownSyntax(selected, tableLines: anchorTableLines)
                cleanedLine = snippet.isEmpty ? stripMarkdownSyntax(lineText, tableLines: anchorTableLines) : snippet
                cleanedParagraph = stripMarkdownSyntax(paragraphText, tableLines: tableLines)
            }
            let fallbackFraction = target.fallbackScrollFraction ?? (
                totalLength > 0 ? min(max(0, Double(safeOffset) / Double(totalLength)), 1) : 0
            )

            return ExtractedSourceQuery(
                primaryLineQuery: cleanedLine,
                paragraphQuery: cleanedParagraph.isEmpty ? cleanedLine : cleanedParagraph,
                headingPath: headingPath,
                headingOccurrenceIndex: headingOccurrenceIndex,
                isHeadingLine: isHeadingLine,
                scrollFraction: fallbackFraction
            )
        }

        let cleanedExplicit = stripMarkdownSyntax(target.paragraphText ?? "")
        return ExtractedSourceQuery(
            primaryLineQuery: cleanedExplicit,
            paragraphQuery: cleanedExplicit,
            headingPath: target.headingPath,
            headingOccurrenceIndex: nil,
            isHeadingLine: false,
            scrollFraction: min(max(0, target.fallbackScrollFraction ?? 0), 1)
        )
    }

    private static func lineSlice(atUTF16Offset offset: Int, in nsText: NSString) -> SourceLineSlice? {
        let totalLength = nsText.length
        guard totalLength > 0 else { return nil }
        let probe = min(max(0, offset), totalLength - 1)
        var lineStart = 0
        var lineEnd = 0
        var contentsEnd = 0
        nsText.getLineStart(
            &lineStart,
            end: &lineEnd,
            contentsEnd: &contentsEnd,
            for: NSRange(location: probe, length: 0)
        )
        let contentRange = NSRange(location: lineStart, length: max(0, contentsEnd - lineStart))
        let fullRange = NSRange(location: lineStart, length: max(0, lineEnd - lineStart))
        let text = contentRange.length > 0 ? nsText.substring(with: contentRange) : ""
        return SourceLineSlice(text: text, contentRange: contentRange, fullRange: fullRange)
    }

    private static func previousLineSlice(before slice: SourceLineSlice, in nsText: NSString) -> SourceLineSlice? {
        guard slice.fullRange.location > 0 else { return nil }
        return lineSlice(atUTF16Offset: slice.fullRange.location - 1, in: nsText)
    }

    private static func nextLineSlice(after slice: SourceLineSlice, in nsText: NSString) -> SourceLineSlice? {
        let nextOffset = NSMaxRange(slice.fullRange)
        guard nextOffset < nsText.length else { return nil }
        return lineSlice(atUTF16Offset: nextOffset, in: nsText)
    }

    // MARK: - Block & Section Matching Helpers

    private static func effectiveBlocks(
        for document: RenderedMarkdownDocument,
        snapshot: AnchorDocumentSnapshot
    ) -> [AnchorBlockEntry] {
        if !snapshot.blocks.isEmpty {
            return snapshot.blocks
        }
        return SourceHeadingExtractor.extractParagraphBlocks(from: document.attributedString.string)
    }

    private static func matchingHeadingIndices(
        for headingPath: [String],
        preferredOccurrence: Int,
        in snapshot: AnchorDocumentSnapshot
    ) -> HeadingMatchResult? {
        guard !headingPath.isEmpty, !snapshot.headings.isEmpty else { return nil }
        let normalizedTarget = headingPath.map { UTF16TextUtilities.normalizeForMatching($0) }

        let exact = snapshot.headings.indices.filter { idx in
            snapshot.headings[idx].headingPath.map { UTF16TextUtilities.normalizeForMatching($0) } == normalizedTarget
        }
        if !exact.isEmpty {
            let sorted = exact.sorted { lhs, rhs in
                let dl = abs(snapshot.headings[lhs].pathOccurrenceIndex - preferredOccurrence)
                let dr = abs(snapshot.headings[rhs].pathOccurrenceIndex - preferredOccurrence)
                return dl != dr ? dl < dr : lhs < rhs
            }
            return HeadingMatchResult(indices: sorted, kind: .exactPath)
        }

        if let lastTitle = normalizedTarget.last, !lastTitle.isEmpty {
            let titleMatches = snapshot.headings.indices.filter { idx in
                UTF16TextUtilities.normalizeForMatching(snapshot.headings[idx].title) == lastTitle
            }
            if !titleMatches.isEmpty {
                return HeadingMatchResult(indices: titleMatches, kind: .titleOnly)
            }
        }

        if normalizedTarget.count > 1 {
            for prefixLen in stride(from: normalizedTarget.count - 1, through: 1, by: -1) {
                let prefix = Array(normalizedTarget.prefix(prefixLen))
                let matches = snapshot.headings.indices.filter { idx in
                    snapshot.headings[idx].headingPath.map { UTF16TextUtilities.normalizeForMatching($0) } == prefix
                }
                if !matches.isEmpty {
                    return HeadingMatchResult(indices: matches, kind: .ancestorPrefix)
                }
            }
        }

        return nil
    }

    private static func deduplicatedNonEmptyQueries(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for item in raw {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    private static func blockIndex(containing utf16Offset: Int, in blocks: [AnchorBlockEntry]) -> Int? {
        for (idx, block) in blocks.enumerated() {
            if NSLocationInRange(utf16Offset, block.utf16Range) {
                return idx
            }
        }
        return nil
    }

    private static func findExactMatch(
        queries: [String],
        in renderedNS: NSString,
        searchRanges: [NSRange],
        blocks: [AnchorBlockEntry],
        preferredOffset: Int,
        strategy: PassageParagraphResolution.Strategy,
        confidence: Double
    ) -> PassageParagraphResolution? {
        for query in queries {
            var best: NSRange?
            let preferredBoundary = UTF16TextUtilities.snapToInsertionBoundary(preferredOffset, in: renderedNS)
            for rawSearchRange in searchRanges {
                let bounded = UTF16TextUtilities.safeRange(rawSearchRange, in: renderedNS)
                guard bounded.length > 0 else { continue }
                let end = NSMaxRange(bounded)
                let pivot = min(end, max(bounded.location, preferredBoundary))
                // Exclude only the final character of the forward hit. A closer
                // hit can start before the caret and overlap the forward hit.
                let forward = renderedNS.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                               range: NSRange(location: pivot, length: end - pivot))
                let limit = forward.location == NSNotFound || forward.length == 0 ? end
                    : max(bounded.location, UTF16TextUtilities.snapToInsertionBoundary(NSMaxRange(forward) - 1, in: renderedNS))
                let backward = renderedNS.range(of: query, options: [.backwards, .caseInsensitive, .diacriticInsensitive],
                                                range: NSRange(location: bounded.location, length: limit - bounded.location))
                for hit in [backward, forward] where hit.location != NSNotFound && hit.length > 0 {
                    if let best, abs(best.location - preferredOffset) <= abs(hit.location - preferredOffset) { continue }
                    best = hit
                }
            }
            if let best {
                let bIdx = blockIndex(containing: best.location, in: blocks)
                let resolvedRange = bIdx.map {
                    UTF16TextUtilities.safeRange(blocks[$0].utf16Range, in: renderedNS)
                } ?? UTF16TextUtilities.safeRange(best, in: renderedNS)
                return PassageParagraphResolution(
                    utf16Range: resolvedRange.length > 0 ? resolvedRange : best,
                    blockIndex: bIdx,
                    strategy: strategy,
                    confidence: confidence
                )
            }
        }
        return nil
    }

    /// Prefer the matching occurrence only among equally good candidates.
    /// A weak fuzzy match must never preempt an exact match in another section.
    private static func blockDistance(_ range: NSRange, from offset: Int, in section: NSRange?) -> (Int, Int) {
        let outside = section.map { NSIntersectionRange(range, $0).length == 0 } ?? false
        return (outside ? 1 : 0, abs(range.location - offset))
    }

    private static func findNormalizedBlockMatch(
        normalizedQueries: [String],
        blockIndices: some Collection<Int>,
        cache: PreparedBlockCache,
        preferredSection: NSRange? = nil,
        preferredOffset: Int,
        strategy: PassageParagraphResolution.Strategy,
        confidence: Double
    ) -> PassageParagraphResolution? {
        guard !normalizedQueries.isEmpty, !blockIndices.isEmpty else { return nil }

        var bestMatch: (index: Int, range: NSRange, exactness: Int, distance: (Int, Int))?

        for idx in blockIndices {
            let safeRange = cache.safeRange(at: idx)
            guard safeRange.length > 0 else { continue }
            let blockText = cache.normalizedText(at: idx)
            guard !blockText.isEmpty else { continue }

            for query in normalizedQueries {
                let exactness: Int
                if blockText == query {
                    exactness = 3
                } else if blockText.contains(query) {
                    exactness = 2
                } else if query.count >= 24 && query.contains(blockText) && blockText.count >= 12 {
                    exactness = 1
                } else {
                    continue
                }
                let distance = blockDistance(safeRange, from: preferredOffset, in: preferredSection)
                if let current = bestMatch {
                    if exactness > current.exactness || (exactness == current.exactness && distance < current.distance) {
                        bestMatch = (idx, safeRange, exactness, distance)
                    }
                } else {
                    bestMatch = (idx, safeRange, exactness, distance)
                }
            }
        }

        guard let bestMatch else { return nil }
        return PassageParagraphResolution(
            utf16Range: bestMatch.range,
            blockIndex: bestMatch.index,
            strategy: strategy,
            confidence: confidence
        )
    }

    private static func findFuzzyBlockMatch(
        queryTokenLists: [[String]],
        blockIndices: some Collection<Int>,
        cache: PreparedBlockCache,
        preferredSection: NSRange? = nil,
        preferredOffset: Int,
        strategy: PassageParagraphResolution.Strategy
    ) -> PassageParagraphResolution? {
        guard !queryTokenLists.isEmpty, !blockIndices.isEmpty else { return nil }

        var best: (index: Int, range: NSRange, score: Double, distance: (Int, Int))?

        for idx in blockIndices {
            let safeRange = cache.safeRange(at: idx)
            guard safeRange.length > 0 else { continue }
            let blockTokens = cache.tokens(at: idx)
            guard !blockTokens.isEmpty else { continue }

            var topSimilarity = 0.0
            for qTokens in queryTokenLists {
                topSimilarity = max(topSimilarity, UTF16TextUtilities.tokenSimilarity(qTokens, blockTokens))
            }
            guard topSimilarity >= 0.30 else { continue }

            let distance = blockDistance(safeRange, from: preferredOffset, in: preferredSection)
            if let current = best {
                if topSimilarity > current.score + 0.04 ||
                    (abs(topSimilarity - current.score) <= 0.04 && distance < current.distance) {
                    best = (idx, safeRange, topSimilarity, distance)
                }
            } else {
                best = (idx, safeRange, topSimilarity, distance)
            }
        }

        guard let best else { return nil }
        return PassageParagraphResolution(
            utf16Range: best.range,
            blockIndex: best.index,
            strategy: strategy,
            confidence: min(0.85, max(0.30, best.score))
        )
    }
}
