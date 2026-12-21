import Foundation

/// UTF-16 offset safety, line indexing, normalization, and heading extraction helpers
/// shared across anchor relocation and bounded source diffing.
public enum UTF16TextUtilities {
    /// Represents a single line indexed with exact UTF-16 code unit coordinates.
    public struct LineEntry: Equatable, Sendable {
        public let lineNumber: Int
        public let text: String
        public let lineEnding: String
        public let contentRange: NSRange
        public let fullRange: NSRange

        public init(
            lineNumber: Int,
            text: String,
            lineEnding: String,
            contentRange: NSRange,
            fullRange: NSRange
        ) {
            self.lineNumber = lineNumber
            self.text = text
            self.lineEnding = lineEnding
            self.contentRange = contentRange
            self.fullRange = fullRange
        }
    }

    /// Clamps a UTF-16 offset to a valid character index (`0 ..< utf16Length`, or `0` if empty).
    public static func clampCharacterOffset(_ offset: Int, utf16Length: Int) -> Int {
        guard utf16Length > 0 else { return 0 }
        return min(max(0, offset), utf16Length - 1)
    }

    /// Snaps a UTF-16 offset to the start of a valid composed character sequence in `nsString`
    /// so offsets never land inside a surrogate pair or combining mark sequence.
    public static func snapToCharacterBoundary(_ offset: Int, in nsString: NSString) -> Int {
        let length = nsString.length
        guard length > 0 else { return 0 }
        let clamped = min(max(0, offset), length - 1)
        let composedRange = nsString.rangeOfComposedCharacterSequence(at: clamped)
        guard composedRange.location != NSNotFound else {
            return clamped
        }
        return min(max(0, composedRange.location), length - 1)
    }

    /// Snaps a UTF-16 insertion offset (`0 ... nsString.length`) to a valid boundary.
    public static func snapToInsertionBoundary(_ offset: Int, in nsString: NSString) -> Int {
        let length = nsString.length
        guard length > 0 else { return 0 }
        if offset <= 0 { return 0 }
        if offset >= length { return length }
        let composedRange = nsString.rangeOfComposedCharacterSequence(at: offset)
        guard composedRange.location != NSNotFound else {
            return offset
        }
        return composedRange.location
    }

    /// Clamps and snaps an `NSRange` so it lies completely within `nsString` on valid character boundaries.
    public static func safeRange(_ range: NSRange, in nsString: NSString) -> NSRange {
        let length = nsString.length
        guard length > 0, range.location != NSNotFound else {
            return NSRange(location: 0, length: 0)
        }
        let rawStart = min(max(0, range.location), length)
        let rawEnd = min(max(rawStart, range.location + max(0, range.length)), length)
        let safeStart = snapToInsertionBoundary(rawStart, in: nsString)
        let safeEnd: Int
        if rawEnd >= length {
            safeEnd = length
        } else if rawEnd <= safeStart {
            safeEnd = safeStart
        } else {
            let endComposed = nsString.rangeOfComposedCharacterSequence(at: rawEnd)
            if endComposed.location < rawEnd {
                safeEnd = min(length, NSMaxRange(endComposed))
            } else {
                safeEnd = rawEnd
            }
        }
        return NSRange(location: safeStart, length: max(0, safeEnd - safeStart))
    }

    /// Safely extracts a substring for a UTF-16 range, snapping boundaries to prevent split surrogates.
    public static func safeSubstring(in nsString: NSString, range: NSRange) -> String {
        let bounded = safeRange(range, in: nsString)
        guard bounded.length > 0 else { return "" }
        return nsString.substring(with: bounded)
    }

    /// Splits a string into lines with exact 1-based line numbers and UTF-16 ranges.
    /// Supports `\r\n`, `\n`, and `\r`. Optionally stops early once `maxLines` is exceeded.
    public static func splitLines(
        _ text: String,
        maxLines: Int? = nil
    ) -> (lines: [LineEntry], exceededLimit: Bool) {
        let nsString = text as NSString
        let totalLength = nsString.length
        guard totalLength > 0 else {
            return ([], false)
        }

        let units = Array(text.utf16)
        var lines: [LineEntry] = []
        if let maxLines {
            lines.reserveCapacity(min(maxLines, max(16, totalLength / 40)))
        } else {
            lines.reserveCapacity(max(16, totalLength / 40))
        }

        var lineStart = 0
        var index = 0
        var lineNumber = 1

        while index < totalLength {
            let unit = units[index]
            if unit == 0x0A || unit == 0x0D { // \n or \r
                if let maxLines, lines.count >= maxLines {
                    return (lines, true)
                }

                let contentEnd = index
                let endingLength: Int
                let endingString: String
                if unit == 0x0D && index + 1 < totalLength && units[index + 1] == 0x0A {
                    endingLength = 2
                    endingString = "\r\n"
                } else if unit == 0x0D {
                    endingLength = 1
                    endingString = "\r"
                } else {
                    endingLength = 1
                    endingString = "\n"
                }

                let contentRange = NSRange(location: lineStart, length: contentEnd - lineStart)
                let fullRange = NSRange(location: lineStart, length: (contentEnd - lineStart) + endingLength)
                let contentText = contentRange.length > 0 ? nsString.substring(with: contentRange) : ""

                lines.append(
                    LineEntry(
                        lineNumber: lineNumber,
                        text: contentText,
                        lineEnding: endingString,
                        contentRange: contentRange,
                        fullRange: fullRange
                    )
                )
                lineNumber += 1
                index += endingLength
                lineStart = index
            } else {
                index += 1
            }
        }

        // Trailing line without a final newline
        if lineStart < totalLength {
            if let maxLines, lines.count >= maxLines {
                return (lines, true)
            }
            let contentRange = NSRange(location: lineStart, length: totalLength - lineStart)
            let contentText = nsString.substring(with: contentRange)
            lines.append(
                LineEntry(
                    lineNumber: lineNumber,
                    text: contentText,
                    lineEnding: "",
                    contentRange: contentRange,
                    fullRange: contentRange
                )
            )
        }

        return (lines, false)
    }

    /// Finds the 0-based line index containing `utf16Offset` using binary search.
    public static func lineIndex(forUTF16Offset offset: Int, in lines: [LineEntry]) -> Int? {
        guard !lines.isEmpty else { return nil }
        let clamped = max(0, offset)
        var low = 0
        var high = lines.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let range = lines[mid].fullRange
            if clamped < range.location {
                high = mid - 1
            } else if clamped >= NSMaxRange(range) {
                low = mid + 1
            } else {
                return mid
            }
        }
        return min(max(0, low), lines.count - 1)
    }

    /// Normalizes text for resilient anchor matching:
    /// NFC canonical composition, smart punctuation folding, lowercasing, and collapsed whitespace.
    public static func normalizeForMatching(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        let nfc = text.precomposedStringWithCanonicalMapping
        var result = String()
        result.reserveCapacity(nfc.count)
        var lastWasSpace = true

        for scalar in nfc.unicodeScalars {
            let mapped: String
            switch scalar.value {
            case 0x2018, 0x2019, 0x201A, 0x2032: // curly single quotes / prime
                mapped = "'"
            case 0x201C, 0x201D, 0x201E, 0x2033: // curly double quotes
                mapped = "\""
            case 0x2013, 0x2014, 0x2212: // en/em/minus dash
                mapped = "-"
            case 0x00A0, 0x2007, 0x202F: // non-breaking / narrow spaces
                mapped = " "
            default:
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    mapped = " "
                } else {
                    mapped = String(scalar).lowercased()
                }
            }

            if mapped == " " {
                if !lastWasSpace {
                    result.append(" ")
                    lastWasSpace = true
                }
            } else {
                result.append(mapped)
                lastWasSpace = false
            }
        }

        if result.hasSuffix(" ") {
            result.removeLast()
        }
        return result
    }

    /// Extracts lowercased alphanumeric/Unicode word tokens for fuzzy similarity comparisons.
    public static func normalizedTokens(_ text: String) -> [String] {
        let normalized = normalizeForMatching(text)
        guard !normalized.isEmpty else { return [] }
        var tokens: [String] = []
        var current = ""
        for scalar in normalized.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    /// Computes Jaccard + overlap similarity in `0...1` between two token multisets.
    public static func tokenSimilarity(_ lhs: [String], _ rhs: [String]) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        var leftCounts: [String: Int] = [:]
        leftCounts.reserveCapacity(lhs.count)
        for token in lhs {
            leftCounts[token, default: 0] += 1
        }
        var rightCounts: [String: Int] = [:]
        rightCounts.reserveCapacity(rhs.count)
        for token in rhs {
            rightCounts[token, default: 0] += 1
        }

        var intersection = 0
        for (token, leftCount) in leftCounts {
            if let rightCount = rightCounts[token] {
                intersection += min(leftCount, rightCount)
            }
        }
        guard intersection > 0 else { return 0 }
        let union = lhs.count + rhs.count - intersection
        let jaccard = Double(intersection) / Double(max(1, union))
        let containment = Double(intersection) / Double(min(lhs.count, rhs.count))
        return 0.65 * jaccard + 0.35 * containment
    }

    /// Extracts the first non-empty trimmed line (up to `maxLength` characters) from text.
    public static func firstMeaningfulLine(in text: String, maxLength: Int = 96) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return String(trimmed.prefix(maxLength))
            }
        }
        return nil
    }

    /// Extracts the last non-empty trimmed line (up to `maxLength` characters) from text.
    public static func lastMeaningfulLine(in text: String, maxLength: Int = 96) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return String(trimmed.prefix(maxLength))
            }
        }
        return nil
    }
}

// MARK: - Heading & Document Snapshot Models

/// A heading entry inside a rendered or source document with exact UTF-16 range and occurrence index.
public struct AnchorHeadingEntry: Equatable, Hashable, Sendable {
    public let index: Int
    public let level: Int
    public let title: String
    public let headingPath: [String]
    public let utf16Range: NSRange
    /// 0-based index among headings sharing the same normalized `headingPath`.
    public let pathOccurrenceIndex: Int

    public init(
        index: Int,
        level: Int,
        title: String,
        headingPath: [String],
        utf16Range: NSRange,
        pathOccurrenceIndex: Int = 0
    ) {
        self.index = index
        self.level = level
        self.title = title
        self.headingPath = headingPath
        self.utf16Range = utf16Range
        self.pathOccurrenceIndex = pathOccurrenceIndex
    }
}

/// A structural block (paragraph, heading, list, code block, HTML block, etc.) with UTF-16 bounds.
public struct AnchorBlockEntry: Equatable, Hashable, Sendable {
    public let index: Int
    public let utf16Range: NSRange
    public let plainTextSnippet: String

    public init(index: Int, utf16Range: NSRange, plainTextSnippet: String) {
        self.index = index
        self.utf16Range = utf16Range
        self.plainTextSnippet = plainTextSnippet
    }
}

/// Normalized snapshot of either a rendered Markdown document or raw Markdown/HTML/plain source text,
/// using the same UTF-16 coordinate space as `NSTextStorage` and `ReadingAnchor.characterOffset`.
public struct AnchorDocumentSnapshot: Sendable {
    public enum Representation: Equatable, Sendable {
        case renderedMarkdown
        case markdownSource
        case htmlSource
        case plainText
    }

    public let representation: Representation
    public let text: String
    public let utf16Length: Int
    public let headings: [AnchorHeadingEntry]
    public let blocks: [AnchorBlockEntry]

    public init(
        representation: Representation,
        text: String,
        headings: [AnchorHeadingEntry] = [],
        blocks: [AnchorBlockEntry] = []
    ) {
        self.representation = representation
        self.text = text
        self.utf16Length = (text as NSString).length
        self.headings = headings
        self.blocks = blocks
    }

    /// Creates a snapshot directly from Neon Ink's `RenderedMarkdownDocument` attributed text and ranges.
    public static func renderedMarkdown(_ document: RenderedMarkdownDocument) -> AnchorDocumentSnapshot {
        let text = document.attributedString.string
        var pathCounts: [[String]: Int] = [:]
        let headings: [AnchorHeadingEntry] = document.headings.enumerated().map { idx, heading in
            let key = heading.outline.headingPath.map { UTF16TextUtilities.normalizeForMatching($0) }
            let occurrence = pathCounts[key, default: 0]
            pathCounts[key] = occurrence + 1
            return AnchorHeadingEntry(
                index: idx,
                level: heading.outline.level,
                title: heading.outline.title,
                headingPath: heading.outline.headingPath,
                utf16Range: heading.range,
                pathOccurrenceIndex: occurrence
            )
        }
        let blocks: [AnchorBlockEntry] = document.blocks.map { block in
            AnchorBlockEntry(
                index: block.index,
                utf16Range: block.range,
                plainTextSnippet: block.plainTextSnippet
            )
        }
        return AnchorDocumentSnapshot(
            representation: .renderedMarkdown,
            text: text,
            headings: headings,
            blocks: blocks
        )
    }

    /// Creates a snapshot from raw source text for either `.markdown` or `.html`.
    public static func source(text: String, format: DocumentFormat) -> AnchorDocumentSnapshot {
        switch format {
        case .markdown:
            return markdownSource(text)
        case .html:
            return htmlSource(text)
        }
    }

    /// Creates a snapshot from raw Markdown source, extracting ATX headings (skipping fenced code blocks)
    /// and paragraph blocks in UTF-16 coordinates.
    public static func markdownSource(_ text: String) -> AnchorDocumentSnapshot {
        let headings = SourceHeadingExtractor.extractMarkdownHeadings(from: text)
        let blocks = SourceHeadingExtractor.extractParagraphBlocks(from: text)
        return AnchorDocumentSnapshot(
            representation: .markdownSource,
            text: text,
            headings: headings,
            blocks: blocks
        )
    }

    /// Creates a snapshot from raw HTML source, extracting `<h1>`–`<h6>` headings (skipping comments,
    /// `<script>`, and `<style>` blocks) and text blocks in UTF-16 coordinates.
    public static func htmlSource(_ text: String) -> AnchorDocumentSnapshot {
        let headings = SourceHeadingExtractor.extractHTMLHeadings(from: text)
        let blocks = SourceHeadingExtractor.extractParagraphBlocks(from: text)
        return AnchorDocumentSnapshot(
            representation: .htmlSource,
            text: text,
            headings: headings,
            blocks: blocks
        )
    }

    /// Creates a plain text snapshot without heading extraction.
    public static func plainText(_ text: String) -> AnchorDocumentSnapshot {
        let blocks = SourceHeadingExtractor.extractParagraphBlocks(from: text)
        return AnchorDocumentSnapshot(
            representation: .plainText,
            text: text,
            headings: [],
            blocks: blocks
        )
    }

    /// Returns the active heading at or immediately preceding `utf16Offset`.
    public func activeHeading(atUTF16Offset offset: Int) -> AnchorHeadingEntry? {
        guard !headings.isEmpty else { return nil }
        let clamped = max(0, offset)
        var low = 0
        var high = headings.count - 1
        var best: Int?
        while low <= high {
            let mid = low + (high - low) / 2
            if headings[mid].utf16Range.location <= clamped {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return best.map { headings[$0] }
    }

    /// Computes the immediate section range (up to the next heading of any level) for heading at `index`.
    public func immediateSectionRange(forHeadingAt index: Int) -> NSRange {
        guard headings.indices.contains(index) else {
            return NSRange(location: 0, length: utf16Length)
        }
        let start = min(max(0, headings[index].utf16Range.location), utf16Length)
        let end = index + 1 < headings.count
            ? min(max(start, headings[index + 1].utf16Range.location), utf16Length)
            : utf16Length
        return NSRange(location: start, length: max(0, end - start))
    }

    /// Computes the full subtree section range (up to the next heading of same or higher level) for heading at `index`.
    public func subtreeSectionRange(forHeadingAt index: Int) -> NSRange {
        guard headings.indices.contains(index) else {
            return NSRange(location: 0, length: utf16Length)
        }
        let start = min(max(0, headings[index].utf16Range.location), utf16Length)
        let level = headings[index].level
        var end = utf16Length
        if index + 1 < headings.count {
            for candidate in headings[(index + 1)...] {
                if candidate.level <= level {
                    end = min(max(start, candidate.utf16Range.location), utf16Length)
                    break
                }
            }
        }
        return NSRange(location: start, length: max(0, end - start))
    }

    /// Builds a `ReadingAnchor` at a UTF-16 offset, snapping cleanly to a valid character boundary.
    public func makeReadingAnchor(atUTF16Offset offset: Int, scrollFraction: Double) -> ReadingAnchor {
        guard utf16Length > 0 else {
            return ReadingAnchor(
                headingPath: [],
                snippet: "",
                characterOffset: 0,
                scrollFraction: scrollFraction
            )
        }
        let nsString = text as NSString
        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(offset, in: nsString)
        let headingPath = activeHeading(atUTF16Offset: safeOffset)?.headingPath ?? []
        let snippet = extractSnippet(atUTF16Offset: safeOffset, in: nsString)
        return ReadingAnchor(
            headingPath: headingPath,
            snippet: snippet,
            characterOffset: safeOffset,
            scrollFraction: scrollFraction
        )
    }

    func extractSnippet(atUTF16Offset offset: Int, in nsString: NSString) -> String {
        let totalLength = nsString.length
        guard totalLength > 0 else { return "" }

        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(offset, in: nsString)
        let forwardLength = min(160, totalLength - safeOffset)
        if forwardLength > 0 {
            let raw = UTF16TextUtilities.safeSubstring(
                in: nsString,
                range: NSRange(location: safeOffset, length: forwardLength)
            )
            if let line = UTF16TextUtilities.firstMeaningfulLine(in: raw) {
                return line
            }
        }

        let backStart = max(0, safeOffset - 160)
        if safeOffset > backStart {
            let rawBack = UTF16TextUtilities.safeSubstring(
                in: nsString,
                range: NSRange(location: backStart, length: safeOffset - backStart)
            )
            if let line = UTF16TextUtilities.lastMeaningfulLine(in: rawBack) {
                return line
            }
        }

        if let block = blocks.first(where: { NSLocationInRange(safeOffset, $0.utf16Range) }),
           !block.plainTextSnippet.isEmpty {
            return String(block.plainTextSnippet.prefix(96))
        }
        return ""
    }
}

// MARK: - Source Heading & Block Extraction

/// Lightweight, regex/scanner-based heading extractor for raw Markdown and HTML source text.
public enum SourceHeadingExtractor {
    private static let htmlIgnoredBlockRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<!--[\s\S]*?-->|<script\b[^>]*>[\s\S]*?</script>|<style\b[^>]*>[\s\S]*?</style>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let htmlHeadingRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<h([1-6])(?:\s[^>]*)?>([\s\S]*?)</h\1>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let htmlTagStripRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"<[^>]+>"#, options: [])
    }()

    /// Extracts Markdown ATX headings (`#`–`######`) while ignoring fenced code blocks.
    public static func extractMarkdownHeadings(from text: String) -> [AnchorHeadingEntry] {
        let (lines, _) = UTF16TextUtilities.splitLines(text)
        guard !lines.isEmpty else { return [] }

        var results: [AnchorHeadingEntry] = []
        var stack: [(level: Int, title: String)] = []
        var pathCounts: [[String]: Int] = [:]

        var activeFenceChar: Character?
        var activeFenceLength: Int = 0
        var containerFence: MarkdownContainerFence?

        for line in lines {
            if let fence = containerFence {
                let state = fence.classify(line.text)
                if state != .body { containerFence = nil }
                if state != .outside { continue }
            }
            if activeFenceChar == nil, line.text.contains("```") || line.text.contains("~~~"),
               let fence = MarkdownContainerFence(line.text) {
                containerFence = fence
                continue
            }
            let trimmedLeading = line.text.drop(while: { $0 == " " || $0 == "\t" })

            // Track fenced code blocks (``` or ~~~)
            if let firstChar = trimmedLeading.first, firstChar == "`" || firstChar == "~" {
                let runLength = trimmedLeading.prefix(while: { $0 == firstChar }).count
                if runLength >= 3 {
                    if let currentFence = activeFenceChar {
                        let rest = trimmedLeading.dropFirst(runLength).trimmingCharacters(in: .whitespaces)
                        if currentFence == firstChar && runLength >= activeFenceLength && rest.isEmpty {
                            activeFenceChar = nil
                            activeFenceLength = 0
                        }
                        continue
                    } else {
                        activeFenceChar = firstChar
                        activeFenceLength = runLength
                        continue
                    }
                }
            }

            if activeFenceChar != nil {
                continue
            }

            // CommonMark ATX heading: up to 3 leading spaces, 1..6 '#', followed by space/tab/end
            let leadingSpaces = line.text.prefix(while: { $0 == " " }).count
            guard leadingSpaces <= 3 else { continue }
            let afterIndent = line.text.dropFirst(leadingSpaces)
            let hashCount = afterIndent.prefix(while: { $0 == "#" }).count
            guard (1...6).contains(hashCount) else { continue }

            let afterHashes = afterIndent.dropFirst(hashCount)
            guard afterHashes.isEmpty || afterHashes.first == " " || afterHashes.first == "\t" else {
                continue
            }

            var rawTitle = afterHashes.trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip optional closing ATX hashes preceded by whitespace
            if let stripped = stripClosingATXHashes(rawTitle) {
                rawTitle = stripped
            }
            let cleanedTitle = stripBasicMarkdownInlineSyntax(rawTitle)
            let displayTitle = cleanedTitle.isEmpty ? "Untitled Heading" : cleanedTitle

            while let last = stack.last, last.level >= hashCount {
                stack.removeLast()
            }
            stack.append((level: hashCount, title: displayTitle))
            let path = stack.map(\.title)
            let key = path.map { UTF16TextUtilities.normalizeForMatching($0) }
            let occurrence = pathCounts[key, default: 0]
            pathCounts[key] = occurrence + 1

            results.append(
                AnchorHeadingEntry(
                    index: results.count,
                    level: hashCount,
                    title: displayTitle,
                    headingPath: path,
                    utf16Range: line.contentRange,
                    pathOccurrenceIndex: occurrence
                )
            )
        }

        return results
    }

    /// Extracts HTML `<h1>`–`<h6>` headings while skipping comments, `<script>`, and `<style>` blocks.
    public static func extractHTMLHeadings(from text: String) -> [AnchorHeadingEntry] {
        let nsString = text as NSString
        let totalLength = nsString.length
        guard totalLength > 0 else { return [] }

        let fullRange = NSRange(location: 0, length: totalLength)
        let ignoredRanges = htmlIgnoredBlockRegex.matches(in: text, options: [], range: fullRange).map(\.range)
        let headingMatches = htmlHeadingRegex.matches(in: text, options: [], range: fullRange)
        guard !headingMatches.isEmpty else { return [] }

        var results: [AnchorHeadingEntry] = []
        var stack: [(level: Int, title: String)] = []
        var pathCounts: [[String]: Int] = [:]

        var ignoredCursor = 0
        for match in headingMatches {
            let matchRange = match.range
            while ignoredCursor < ignoredRanges.count && NSMaxRange(ignoredRanges[ignoredCursor]) <= matchRange.location {
                ignoredCursor += 1
            }
            if ignoredCursor < ignoredRanges.count {
                let ignored = ignoredRanges[ignoredCursor]
                if matchRange.location >= ignored.location && matchRange.location < NSMaxRange(ignored) {
                    continue
                }
            }

            guard match.numberOfRanges >= 3 else { continue }
            let levelStr = nsString.substring(with: match.range(at: 1))
            let level = Int(levelStr) ?? 1
            let innerHTML = nsString.substring(with: match.range(at: 2))
            let plain = decodeBasicHTMLEntities(stripHTMLTags(innerHTML))
                .split(whereSeparator: { $0.isWhitespace || $0.isNewline })
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayTitle = plain.isEmpty ? "Untitled Heading" : plain

            while let last = stack.last, last.level >= level {
                stack.removeLast()
            }
            stack.append((level: level, title: displayTitle))
            let path = stack.map(\.title)
            let key = path.map { UTF16TextUtilities.normalizeForMatching($0) }
            let occurrence = pathCounts[key, default: 0]
            pathCounts[key] = occurrence + 1

            results.append(
                AnchorHeadingEntry(
                    index: results.count,
                    level: level,
                    title: displayTitle,
                    headingPath: path,
                    utf16Range: matchRange,
                    pathOccurrenceIndex: occurrence
                )
            )
        }

        return results
    }

    /// Groups non-empty consecutive lines into paragraph/block entries with UTF-16 ranges.
    public static func extractParagraphBlocks(from text: String) -> [AnchorBlockEntry] {
        let (lines, _) = UTF16TextUtilities.splitLines(text)
        guard !lines.isEmpty else { return [] }

        var blocks: [AnchorBlockEntry] = []
        var currentStart: Int?
        var currentEnd: Int = 0
        var firstNonEmptyText: String = ""

        func flushBlock() {
            guard let start = currentStart else { return }
            let range = NSRange(location: start, length: max(0, currentEnd - start))
            blocks.append(
                AnchorBlockEntry(
                    index: blocks.count,
                    utf16Range: range,
                    plainTextSnippet: String(firstNonEmptyText.prefix(120))
                )
            )
            currentStart = nil
            firstNonEmptyText = ""
        }

        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                flushBlock()
            } else {
                if currentStart == nil {
                    currentStart = line.contentRange.location
                    firstNonEmptyText = trimmed
                }
                currentEnd = NSMaxRange(line.contentRange)
            }
        }
        flushBlock()
        return blocks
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

    private static func stripBasicMarkdownInlineSyntax(_ text: String) -> String {
        var result = text
        // Convert inline links [label](url) -> label
        if let linkRegex = try? NSRegularExpression(pattern: #"!?\[([^\]]+)\]\([^)]*\)"#) {
            let range = NSRange(location: 0, length: (result as NSString).length)
            result = linkRegex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "$1")
        }
        // Strip backticks and emphasis markers lightly
        result = result.replacingOccurrences(of: "`", with: "")
        result = result.replacingOccurrences(of: "**", with: "")
        result = result.replacingOccurrences(of: "__", with: "")
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripHTMLTags(_ html: String) -> String {
        let range = NSRange(location: 0, length: (html as NSString).length)
        return htmlTagStripRegex.stringByReplacingMatches(in: html, options: [], range: range, withTemplate: " ")
    }

    private static func decodeBasicHTMLEntities(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&mdash;", with: "—")
            .replacingOccurrences(of: "&ndash;", with: "–")

        // Decode numeric decimal/hex character references (&#123; or &#x1F680;)
        if result.contains("&#"),
           let numRegex = try? NSRegularExpression(pattern: #"&#(?:x([0-9A-Fa-f]+)|([0-9]+));"#) {
            let ns = result as NSString
            let matches = numRegex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                let codePoint: UInt32?
                if match.range(at: 1).location != NSNotFound {
                    codePoint = UInt32(ns.substring(with: match.range(at: 1)), radix: 16)
                } else if match.range(at: 2).location != NSNotFound {
                    codePoint = UInt32(ns.substring(with: match.range(at: 2)), radix: 10)
                } else {
                    codePoint = nil
                }
                if let cp = codePoint, let scalar = UnicodeScalar(cp) {
                    result = (result as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        return result
    }
}
