import Foundation
import NeonInkCore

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

    private static let markdownImageRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"!\[([^\]]*)\]\([^)]*\)"#, options: [])
    }()

    private static let markdownLinkRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"\[([^\]]+)\]\([^)]*\)"#, options: [])
    }()

    private static let markdownInlineCodeRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"`+([^`]+)`+"#, options: [])
    }()

    private static let markdownEmphasisRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"(\*\*|__|~~|\*|_)"#, options: [])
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
        let headingOccurrenceIndex: Int
        let isHeadingLine: Bool
        let scrollFraction: Double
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
        let matchedHeadingIndices = matchingHeadingIndices(
            for: query.headingPath,
            preferredOccurrence: query.headingOccurrenceIndex,
            in: renderedSnapshot
        )

        // 2. If the editor cursor was directly on a heading line and that heading matched, land on it.
        if query.isHeadingLine, let headingIdx = matchedHeadingIndices.first {
            let headingRange = UTF16TextUtilities.safeRange(
                renderedSnapshot.headings[headingIdx].utf16Range,
                in: renderedNS
            )
            let enclosingBlock = blockIndex(containing: headingRange.location, in: blocks)
            return PassageParagraphResolution(
                utf16Range: headingRange,
                blockIndex: enclosingBlock,
                strategy: .exactInSection,
                confidence: 1.0
            )
        }

        let candidateQueries = deduplicatedNonEmptyQueries([query.paragraphQuery, query.primaryLineQuery])
        let preferredOffset = Int((Double(max(0, totalLength - 1)) * query.scrollFraction).rounded())

        // 3. Search within matched heading section(s) first to disambiguate repeated paragraphs.
        if !matchedHeadingIndices.isEmpty && !candidateQueries.isEmpty {
            let sectionRanges = matchedHeadingIndices.map { renderedSnapshot.immediateSectionRange(forHeadingAt: $0) }
            let subtreeRanges = matchedHeadingIndices.map { renderedSnapshot.subtreeSectionRange(forHeadingAt: $0) }

            for searchRanges in [sectionRanges, subtreeRanges] {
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

                let sectionBlocks = blocks.filter { block in
                    searchRanges.contains { range in
                        NSIntersectionRange(block.utf16Range, range).length > 0
                    }
                }
                if let normalized = findNormalizedBlockMatch(
                    queries: candidateQueries,
                    in: renderedNS,
                    blocks: sectionBlocks,
                    preferredOffset: preferredOffset,
                    strategy: .normalizedInSection,
                    confidence: 0.92
                ) {
                    return normalized
                }
                if let fuzzy = findFuzzyBlockMatch(
                    queries: candidateQueries,
                    in: renderedNS,
                    blocks: sectionBlocks,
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
            if let normalized = findNormalizedBlockMatch(
                queries: candidateQueries,
                in: renderedNS,
                blocks: blocks,
                preferredOffset: preferredOffset,
                strategy: .normalizedInDocument,
                confidence: 0.84
            ) {
                return normalized
            }
            if let fuzzy = findFuzzyBlockMatch(
                queries: candidateQueries,
                in: renderedNS,
                blocks: blocks,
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

        let fallbackLen = min(max(1, totalLength - safeOffset), 1)
        let fallbackRange = UTF16TextUtilities.safeRange(
            NSRange(location: safeOffset, length: fallbackLen),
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
        guard !raw.isEmpty else { return "" }
        let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var cleanedLines: [String] = []
        cleanedLines.reserveCapacity(lines.count)

        for rawLine in lines {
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
            if trimmed.contains("|") {
                let withoutPipesAndDashes = trimmed
                    .replacingOccurrences(of: "|", with: "")
                    .replacingOccurrences(of: "-", with: "")
                    .replacingOccurrences(of: ":", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if withoutPipesAndDashes.isEmpty {
                    continue
                }
                line = line.replacingOccurrences(of: "|", with: " ")
            }

            // Unwrap images, links, inline code, and emphasis markers.
            line = replaceRegex(markdownImageRegex, in: line, template: "$1")
            line = replaceRegex(markdownLinkRegex, in: line, template: "$1")
            line = replaceRegex(markdownInlineCodeRegex, in: line, template: "$1")
            line = replaceRegex(markdownEmphasisRegex, in: line, template: "")

            let collapsed = line
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
            if !collapsed.isEmpty {
                cleanedLines.append(collapsed)
            }
        }

        return cleanedLines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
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
            var anchorLine: SourceLineSlice?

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
                cursorLine = resolvedLine
                for _ in 0..<maxParagraphExpansionLines {
                    guard let next = nextLineSlice(after: cursorLine, in: nsSource) else { break }
                    let nextTrimmed = next.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if nextTrimmed.isEmpty || nextTrimmed.hasPrefix("```") || nextTrimmed.hasPrefix("~~~") {
                        break
                    }
                    followingLines.append(next.text)
                    cursorLine = next
                }

                var paragraphLines: [String] = []
                paragraphLines.reserveCapacity(precedingLines.count + 1 + followingLines.count)
                paragraphLines.append(contentsOf: precedingLines.reversed())
                paragraphLines.append(resolvedLine.text)
                paragraphLines.append(contentsOf: followingLines)
                paragraphText = paragraphLines.joined(separator: "\n")
            }

            let headingProbeOffset = anchorLine?.contentRange.location ?? safeOffset
            let activeHeading = extractActiveMarkdownHeading(
                upToUTF16Offset: headingProbeOffset,
                in: nsSource
            )
            let headingPath = target.headingPath.isEmpty
                ? (activeHeading?.headingPath ?? [])
                : target.headingPath
            let headingOccurrenceIndex = activeHeading?.pathOccurrenceIndex ?? 0

            if let anchorLine,
               let activeHeading,
               activeHeading.utf16Range.location == anchorLine.contentRange.location {
                isHeadingLine = true
            }

            // If caller passed a non-empty selection range inside sourceText, prefer that exact text as primary query.
            let selectedSnippet: String
            if rawRange.length > 0 {
                let rawSelected = UTF16TextUtilities.safeSubstring(in: nsSource, range: rawRange)
                selectedSnippet = stripMarkdownSyntax(rawSelected)
            } else {
                selectedSnippet = ""
            }

            let cleanedLine = selectedSnippet.isEmpty ? stripMarkdownSyntax(lineText) : selectedSnippet
            let cleanedParagraph = stripMarkdownSyntax(paragraphText)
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
            headingOccurrenceIndex: 0,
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

    /// Scans only lines up to `limitOffset`, peeking at leading UTF-16 code units so ordinary prose
    /// lines are skipped without allocating substrings or splitting the entire document.
    private static func extractActiveMarkdownHeading(
        upToUTF16Offset limitOffset: Int,
        in nsSource: NSString
    ) -> AnchorHeadingEntry? {
        let totalLength = nsSource.length
        guard totalLength > 0 else { return nil }
        let clampedLimit = min(max(0, limitOffset), totalLength - 1)

        var stack: [(level: Int, title: String)] = []
        var pathCounts: [[String]: Int] = [:]
        var activeFenceChar: unichar = 0
        var activeFenceLength = 0
        var headingCount = 0
        var lastHeading: AnchorHeadingEntry?

        var cursor = 0
        while cursor <= clampedLimit && cursor < totalLength {
            var lineStart = 0
            var lineEnd = 0
            var contentsEnd = 0
            nsSource.getLineStart(
                &lineStart,
                end: &lineEnd,
                contentsEnd: &contentsEnd,
                for: NSRange(location: cursor, length: 0)
            )
            let nextCursor = max(lineEnd, cursor + 1)
            defer { cursor = nextCursor }

            guard contentsEnd > lineStart else { continue }

            var probe = lineStart
            var leadingSpaces = 0
            var hasLeadingTab = false
            while probe < contentsEnd {
                let ch = nsSource.character(at: probe)
                if ch == 0x20 { // ' '
                    leadingSpaces += 1
                    probe += 1
                } else if ch == 0x09 { // '\t'
                    hasLeadingTab = true
                    probe += 1
                } else {
                    break
                }
            }
            guard probe < contentsEnd else { continue }

            let firstUnit = nsSource.character(at: probe)
            if firstUnit == 0x60 || firstUnit == 0x7E { // '`' or '~'
                var runEnd = probe
                while runEnd < contentsEnd && nsSource.character(at: runEnd) == firstUnit {
                    runEnd += 1
                }
                let runLength = runEnd - probe
                if runLength >= 3 {
                    if activeFenceChar != 0 {
                        if activeFenceChar == firstUnit && runLength >= activeFenceLength {
                            var trailing = runEnd
                            var onlyWhitespace = true
                            while trailing < contentsEnd {
                                let ch = nsSource.character(at: trailing)
                                if ch != 0x20 && ch != 0x09 {
                                    onlyWhitespace = false
                                    break
                                }
                                trailing += 1
                            }
                            if onlyWhitespace {
                                activeFenceChar = 0
                                activeFenceLength = 0
                            }
                        }
                    } else {
                        activeFenceChar = firstUnit
                        activeFenceLength = runLength
                    }
                    continue
                }
            }

            guard activeFenceChar == 0 else { continue }

            // CommonMark ATX heading: up to 3 leading spaces, 1..6 '#', followed by space/tab/end.
            guard !hasLeadingTab, leadingSpaces <= 3, firstUnit == 0x23 else { continue } // '#'

            var hashEnd = probe
            while hashEnd < contentsEnd && nsSource.character(at: hashEnd) == 0x23 {
                hashEnd += 1
            }
            let hashCount = hashEnd - probe
            guard (1...6).contains(hashCount) else { continue }

            if hashEnd < contentsEnd {
                let afterHash = nsSource.character(at: hashEnd)
                guard afterHash == 0x20 || afterHash == 0x09 else { continue }
            }

            let titleRange = NSRange(location: hashEnd, length: contentsEnd - hashEnd)
            var rawTitle = titleRange.length > 0
                ? nsSource.substring(with: titleRange).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            if let stripped = stripClosingATXHashes(rawTitle) {
                rawTitle = stripped
            }
            let cleanedTitle = stripMarkdownSyntax(rawTitle)
            let displayTitle = cleanedTitle.isEmpty ? "Untitled Heading" : cleanedTitle

            while let last = stack.last, last.level >= hashCount {
                stack.removeLast()
            }
            stack.append((level: hashCount, title: displayTitle))
            let path = stack.map(\.title)
            let key = path.map { UTF16TextUtilities.normalizeForMatching($0) }
            let occurrence = pathCounts[key, default: 0]
            pathCounts[key] = occurrence + 1

            lastHeading = AnchorHeadingEntry(
                index: headingCount,
                level: hashCount,
                title: displayTitle,
                headingPath: path,
                utf16Range: NSRange(location: lineStart, length: contentsEnd - lineStart),
                pathOccurrenceIndex: occurrence
            )
            headingCount += 1
        }

        return lastHeading
    }

    private static func stripClosingATXHashes(_ text: String) -> String? {
        guard text.hasSuffix("#") else { return nil }
        var end = text.endIndex
        while end > text.startIndex {
            let prev = text.index(before: end)
            if text[prev] == "#" {
                end = prev
            } else {
                break
            }
        }
        if end == text.startIndex {
            return ""
        }
        let beforeHashes = text[text.index(before: end)]
        if beforeHashes == " " || beforeHashes == "\t" {
            return String(text[..<end]).trimmingCharacters(in: .whitespaces)
        }
        return nil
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
    ) -> [Int] {
        guard !headingPath.isEmpty, !snapshot.headings.isEmpty else { return [] }
        let normalizedTarget = headingPath.map { UTF16TextUtilities.normalizeForMatching($0) }

        let exact = snapshot.headings.indices.filter { idx in
            snapshot.headings[idx].headingPath.map { UTF16TextUtilities.normalizeForMatching($0) } == normalizedTarget
        }
        if !exact.isEmpty {
            return exact.sorted { lhs, rhs in
                let dl = abs(snapshot.headings[lhs].pathOccurrenceIndex - preferredOccurrence)
                let dr = abs(snapshot.headings[rhs].pathOccurrenceIndex - preferredOccurrence)
                return dl != dr ? dl < dr : lhs < rhs
            }
        }

        if let lastTitle = normalizedTarget.last, !lastTitle.isEmpty {
            let titleMatches = snapshot.headings.indices.filter { idx in
                UTF16TextUtilities.normalizeForMatching(snapshot.headings[idx].title) == lastTitle
            }
            if !titleMatches.isEmpty {
                return titleMatches
            }
        }

        if normalizedTarget.count > 1 {
            for prefixLen in stride(from: normalizedTarget.count - 1, through: 1, by: -1) {
                let prefix = Array(normalizedTarget.prefix(prefixLen))
                let matches = snapshot.headings.indices.filter { idx in
                    snapshot.headings[idx].headingPath.map { UTF16TextUtilities.normalizeForMatching($0) } == prefix
                }
                if !matches.isEmpty {
                    return matches
                }
            }
        }

        return []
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
            var matches: [NSRange] = []
            for rawSearchRange in searchRanges {
                let bounded = UTF16TextUtilities.safeRange(rawSearchRange, in: renderedNS)
                guard bounded.length > 0 else { continue }
                var cursor = bounded.location
                let maxPos = NSMaxRange(bounded)
                while cursor < maxPos && matches.count < 64 {
                    let found = renderedNS.range(
                        of: query,
                        options: [.caseInsensitive, .diacriticInsensitive],
                        range: NSRange(location: cursor, length: maxPos - cursor)
                    )
                    if found.location == NSNotFound || found.length == 0 {
                        break
                    }
                    matches.append(found)
                    cursor = found.location + max(1, found.length)
                }
            }
            if let best = matches.min(by: { abs($0.location - preferredOffset) < abs($1.location - preferredOffset) }) {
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

    private static func findNormalizedBlockMatch(
        queries: [String],
        in renderedNS: NSString,
        blocks: [AnchorBlockEntry],
        preferredOffset: Int,
        strategy: PassageParagraphResolution.Strategy,
        confidence: Double
    ) -> PassageParagraphResolution? {
        let normalizedQueries = queries
            .map { UTF16TextUtilities.normalizeForMatching($0) }
            .filter { !$0.isEmpty }
        guard !normalizedQueries.isEmpty, !blocks.isEmpty else { return nil }

        let limit = min(blocks.count, maxFuzzyBlocks)
        var bestMatch: (index: Int, range: NSRange, exactness: Int, distance: Int)?

        for idx in 0..<limit {
            let block = blocks[idx]
            let safeRange = UTF16TextUtilities.safeRange(block.utf16Range, in: renderedNS)
            guard safeRange.length > 0 else { continue }
            let blockText = UTF16TextUtilities.normalizeForMatching(renderedNS.substring(with: safeRange))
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
                let distance = abs(safeRange.location - preferredOffset)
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
        queries: [String],
        in renderedNS: NSString,
        blocks: [AnchorBlockEntry],
        preferredOffset: Int,
        strategy: PassageParagraphResolution.Strategy
    ) -> PassageParagraphResolution? {
        let queryTokenLists = queries
            .map { UTF16TextUtilities.normalizedTokens($0) }
            .filter { !$0.isEmpty }
        guard !queryTokenLists.isEmpty, !blocks.isEmpty else { return nil }

        let limit = min(blocks.count, maxFuzzyBlocks)
        var best: (index: Int, range: NSRange, score: Double, distance: Int)?

        for idx in 0..<limit {
            let block = blocks[idx]
            let safeRange = UTF16TextUtilities.safeRange(block.utf16Range, in: renderedNS)
            guard safeRange.length > 0 else { continue }
            let blockTokens = UTF16TextUtilities.normalizedTokens(renderedNS.substring(with: safeRange))
            guard !blockTokens.isEmpty else { continue }

            var topSimilarity = 0.0
            for qTokens in queryTokenLists {
                topSimilarity = max(topSimilarity, UTF16TextUtilities.tokenSimilarity(qTokens, blockTokens))
            }
            guard topSimilarity >= 0.30 else { continue }

            let distance = abs(safeRange.location - preferredOffset)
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
