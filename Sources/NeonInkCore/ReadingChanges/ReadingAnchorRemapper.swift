import Foundation

// MARK: - Context & Result Models

/// Rich pre-reload context captured around a `ReadingAnchor` while the prior document
/// is still available. Enables disambiguating repeated passages, repeated headings,
/// and locating surviving neighbors when a passage is removed.
public struct ReadingAnchorContext: Equatable, Hashable, Sendable {
    public let anchor: ReadingAnchor
    public let beforeContext: String
    public let afterContext: String
    public let paragraphText: String
    public let headingOccurrenceIndex: Int
    public let snippetOccurrenceInSection: Int?
    public let snippetOccurrenceInDocument: Int?
    public let sourceLineIndex: Int?
    public let inLineUTF16Offset: Int
    public let documentUTF16Length: Int

    public init(
        anchor: ReadingAnchor,
        beforeContext: String = "",
        afterContext: String = "",
        paragraphText: String = "",
        headingOccurrenceIndex: Int = 0,
        snippetOccurrenceInSection: Int? = nil,
        snippetOccurrenceInDocument: Int? = nil,
        sourceLineIndex: Int? = nil,
        inLineUTF16Offset: Int = 0,
        documentUTF16Length: Int = 0
    ) {
        self.anchor = anchor
        self.beforeContext = beforeContext
        self.afterContext = afterContext
        self.paragraphText = paragraphText
        self.headingOccurrenceIndex = max(0, headingOccurrenceIndex)
        self.snippetOccurrenceInSection = snippetOccurrenceInSection
        self.snippetOccurrenceInDocument = snippetOccurrenceInDocument
        self.sourceLineIndex = sourceLineIndex
        self.inLineUTF16Offset = max(0, inLineUTF16Offset)
        self.documentUTF16Length = max(0, documentUTF16Length)
    }
}

/// Strategy that resolved the relocated UTF-16 anchor offset.
public enum AnchorRemapStrategy: String, Codable, Equatable, Hashable, Sendable {
    case exactInSection
    case exactWithContext
    case exactInDocument
    case normalizedMatch
    case fuzzyParagraphMatch
    case removedPassageNeighbor
    case headingFallback
    case projectedOffsetFallback
    case scrollFractionFallback
    case emptyDocument
}

/// Output of relocating a `ReadingAnchor` onto a revised document snapshot.
public struct AnchorRemapResult: Equatable, Sendable {
    /// Updated `ReadingAnchor` ready to apply to the reader or persist.
    public let anchor: ReadingAnchor
    /// Relocated UTF-16 code-unit offset guaranteed to lie on a valid composed character boundary.
    public let utf16Offset: Int
    /// UTF-16 range of the matched snippet/block in the target snapshot, when located.
    public let matchedRange: NSRange?
    /// Strategy that produced the relocated offset.
    public let strategy: AnchorRemapStrategy
    /// Confidence score in `0.0 ... 1.0`.
    public let confidence: Double
    /// `true` when the original passage could no longer be found and a neighbor/fallback was used.
    public let wasPassageRemoved: Bool
    /// `true` when multiple candidates tied closely in score and tie-breaking was required.
    public let wasAmbiguous: Bool
    /// Top candidate UTF-16 offsets considered during scoring (useful for diagnostics or future reattachment UI).
    public let candidateOffsets: [Int]

    public init(
        anchor: ReadingAnchor,
        utf16Offset: Int,
        matchedRange: NSRange?,
        strategy: AnchorRemapStrategy,
        confidence: Double,
        wasPassageRemoved: Bool,
        wasAmbiguous: Bool,
        candidateOffsets: [Int]
    ) {
        self.anchor = anchor
        self.utf16Offset = max(0, utf16Offset)
        self.matchedRange = matchedRange
        self.strategy = strategy
        self.confidence = min(max(0, confidence), 1)
        self.wasPassageRemoved = wasPassageRemoved
        self.wasAmbiguous = wasAmbiguous
        self.candidateOffsets = candidateOffsets
    }
}

// MARK: - ReadingAnchorRemapper

/// Reusable reading-anchor remapper for Neon Ink.
/// Preserves reading position across external edits (insertions above, repeated headings/passages,
/// removed passages, Unicode/UTF-16 variations, and large documents) for both rendered Markdown
/// and Markdown/HTML source text.
public enum ReadingAnchorRemapper {
    private static let contextWindowUTF16: Int = 180
    private static let maxCandidateMatches: Int = 512
    private static let maxCorrespondenceBytes: Int = 2 * 1024 * 1024
    private static let maxCorrespondenceLines: Int = 50_000
    private static let maxFuzzyCandidateBlocks: Int = 2_000

    // MARK: - Context Capture

    /// Captures rich context around an existing `ReadingAnchor` in `snapshot` prior to reload.
    public static func captureContext(
        for anchor: ReadingAnchor,
        in snapshot: AnchorDocumentSnapshot
    ) -> ReadingAnchorContext {
        guard snapshot.utf16Length > 0 else {
            return ReadingAnchorContext(anchor: anchor, documentUTF16Length: 0)
        }

        let nsString = snapshot.text as NSString
        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(anchor.characterOffset, in: nsString)
        let activeHeading = snapshot.activeHeading(atUTF16Offset: safeOffset)
        let effectiveSnippet = anchor.snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? snapshot.extractSnippet(atUTF16Offset: safeOffset, in: nsString)
            : anchor.snippet.trimmingCharacters(in: .whitespacesAndNewlines)

        // Refine exact snippet location closest to `safeOffset` (never jumping backward to an earlier repeat)
        let snippetRange: NSRange
        if !effectiveSnippet.isEmpty {
            let snippetLen = (effectiveSnippet as NSString).length
            let localStart = max(0, safeOffset - 160)
            let localEnd = min(snapshot.utf16Length, safeOffset + snippetLen + 160)
            let localRange = UTF16TextUtilities.safeRange(
                NSRange(location: localStart, length: localEnd - localStart),
                in: nsString
            )

            var bestMatch: NSRange?
            var bestDistance = Int.max
            var cursor = localRange.location
            let localMax = NSMaxRange(localRange)
            while cursor < localMax {
                let found = nsString.range(
                    of: effectiveSnippet,
                    options: [],
                    range: NSRange(location: cursor, length: localMax - cursor)
                )
                if found.location == NSNotFound || found.length == 0 {
                    break
                }
                let distance = abs(found.location - safeOffset)
                if distance < bestDistance {
                    bestDistance = distance
                    bestMatch = found
                }
                cursor = found.location + max(1, found.length)
            }
            snippetRange = bestMatch ?? NSRange(location: safeOffset, length: 0)
        } else {
            snippetRange = NSRange(location: safeOffset, length: 0)
        }

        let beforeStart = max(0, snippetRange.location - contextWindowUTF16)
        let beforeContext = UTF16TextUtilities.safeSubstring(
            in: nsString,
            range: NSRange(location: beforeStart, length: snippetRange.location - beforeStart)
        )

        let afterStart = min(snapshot.utf16Length, NSMaxRange(snippetRange))
        let afterLength = min(contextWindowUTF16, snapshot.utf16Length - afterStart)
        let afterContext = UTF16TextUtilities.safeSubstring(
            in: nsString,
            range: NSRange(location: afterStart, length: afterLength)
        )

        let paragraphText = extractParagraphText(at: snippetRange.location, in: snapshot, nsString: nsString)

        let headingOccurrenceIndex = activeHeading?.pathOccurrenceIndex ?? 0

        var snippetOccurrenceInSection: Int?
        var snippetOccurrenceInDocument: Int?
        if !effectiveSnippet.isEmpty {
            if let heading = activeHeading {
                let sectionRange = snapshot.immediateSectionRange(forHeadingAt: heading.index)
                snippetOccurrenceInSection = occurrenceOrdinal(
                    of: effectiveSnippet,
                    targetLocation: snippetRange.location,
                    in: nsString,
                    searchRange: sectionRange
                )
            }
            snippetOccurrenceInDocument = occurrenceOrdinal(
                of: effectiveSnippet,
                targetLocation: snippetRange.location,
                in: nsString,
                searchRange: NSRange(location: 0, length: snapshot.utf16Length)
            )
        }

        var sourceLineIndex: Int?
        var inLineOffset = 0
        if snapshot.text.utf8.count <= maxCorrespondenceBytes {
            let (lines, exceeded) = UTF16TextUtilities.splitLines(snapshot.text, maxLines: maxCorrespondenceLines)
            if !exceeded, let lineIdx = UTF16TextUtilities.lineIndex(forUTF16Offset: snippetRange.location, in: lines) {
                sourceLineIndex = lineIdx
                inLineOffset = max(0, snippetRange.location - lines[lineIdx].contentRange.location)
            }
        }

        let resolvedAnchor = ReadingAnchor(
            headingPath: anchor.headingPath.isEmpty ? (activeHeading?.headingPath ?? []) : anchor.headingPath,
            snippet: effectiveSnippet,
            characterOffset: snippetRange.location,
            scrollFraction: anchor.scrollFraction
        )

        return ReadingAnchorContext(
            anchor: resolvedAnchor,
            beforeContext: beforeContext,
            afterContext: afterContext,
            paragraphText: paragraphText,
            headingOccurrenceIndex: headingOccurrenceIndex,
            snippetOccurrenceInSection: snippetOccurrenceInSection,
            snippetOccurrenceInDocument: snippetOccurrenceInDocument,
            sourceLineIndex: sourceLineIndex,
            inLineUTF16Offset: inLineOffset,
            documentUTF16Length: snapshot.utf16Length
        )
    }

    /// Captures a `ReadingAnchorContext` directly from a UTF-16 offset and scroll fraction.
    public static func captureContext(
        atUTF16Offset offset: Int,
        scrollFraction: Double,
        in snapshot: AnchorDocumentSnapshot
    ) -> ReadingAnchorContext {
        let anchor = snapshot.makeReadingAnchor(atUTF16Offset: offset, scrollFraction: scrollFraction)
        return captureContext(for: anchor, in: snapshot)
    }

    // MARK: - Primary Remap Entry Points

    /// Remaps a persisted `ReadingAnchor` onto a target snapshot without access to the prior text.
    public static func remap(
        anchor: ReadingAnchor,
        to target: AnchorDocumentSnapshot
    ) -> AnchorRemapResult {
        let context = ReadingAnchorContext(anchor: anchor)
        return remap(context: context, from: nil, to: target)
    }

    /// Remaps a `ReadingAnchor` from a known prior snapshot onto a revised current snapshot.
    public static func remap(
        anchor: ReadingAnchor,
        from prior: AnchorDocumentSnapshot,
        to current: AnchorDocumentSnapshot
    ) -> AnchorRemapResult {
        let context = captureContext(for: anchor, in: prior)
        return remap(context: context, from: prior, to: current)
    }

    /// Remaps a pre-captured `ReadingAnchorContext` (optionally paired with `prior`) onto `current`.
    public static func remap(
        context: ReadingAnchorContext,
        from prior: AnchorDocumentSnapshot?,
        to current: AnchorDocumentSnapshot
    ) -> AnchorRemapResult {
        let anchor = context.anchor
        let trimmedSnippet = anchor.snippet.trimmingCharacters(in: .whitespacesAndNewlines)

        // 0. Empty target document
        guard current.utf16Length > 0 else {
            let emptyAnchor = ReadingAnchor(
                headingPath: [],
                snippet: "",
                characterOffset: 0,
                scrollFraction: 0
            )
            return AnchorRemapResult(
                anchor: emptyAnchor,
                utf16Offset: 0,
                matchedRange: nil,
                strategy: .emptyDocument,
                confidence: 0,
                wasPassageRemoved: !trimmedSnippet.isEmpty,
                wasAmbiguous: false,
                candidateOffsets: []
            )
        }

        let currentNS = current.text as NSString

        // 1. Optional line correspondence projection when prior snapshot is available
        let projection = computeProjection(context: context, prior: prior, current: current, currentNS: currentNS)

        // 2. Identify matching heading sections in `current`
        let headingMatch = matchHeadings(for: anchor.headingPath, in: current)

        // 3. Collect and score candidate matches for `trimmedSnippet`
        if !trimmedSnippet.isEmpty {
            let exactCandidates = collectExactCandidates(
                snippet: trimmedSnippet,
                in: currentNS,
                options: []
            )

            let candidates: [(range: NSRange, matchTier: MatchTier)]
            if !exactCandidates.isEmpty {
                candidates = exactCandidates.map { ($0, .exact) }
            } else {
                let ciCandidates = collectExactCandidates(
                    snippet: trimmedSnippet,
                    in: currentNS,
                    options: [.caseInsensitive, .diacriticInsensitive]
                )
                if !ciCandidates.isEmpty {
                    candidates = ciCandidates.map { ($0, .caseInsensitive) }
                } else {
                    let normalizedCandidates = collectNormalizedCandidates(
                        snippet: trimmedSnippet,
                        in: current,
                        currentNS: currentNS,
                        preferredHeadingIndices: headingMatch.indices,
                        projectedOffset: projection?.projectedUTF16Offset
                    )
                    candidates = normalizedCandidates.map { ($0, .normalized) }
                }
            }

            if !candidates.isEmpty {
                return selectBestCandidate(
                    candidates: candidates,
                    context: context,
                    current: current,
                    currentNS: currentNS,
                    headingMatch: headingMatch,
                    projection: projection
                )
            }

            // 4. Snippet not found verbatim/normalized — try partial snippet or fuzzy paragraph match
            if let fuzzyResult = attemptFuzzyRecovery(
                trimmedSnippet: trimmedSnippet,
                context: context,
                current: current,
                currentNS: currentNS,
                headingMatch: headingMatch,
                projection: projection
            ) {
                return fuzzyResult
            }
        }

        // 5. Passage was removed (or anchor had no snippet) — locate best surviving neighbor or fallback
        return resolveRemovedOrFallback(
            trimmedSnippet: trimmedSnippet,
            context: context,
            current: current,
            currentNS: currentNS,
            headingMatch: headingMatch,
            projection: projection
        )
    }

    // MARK: - Convenience Overloads

    /// Remaps an anchor between two rendered Markdown documents.
    public static func remap(
        anchor: ReadingAnchor,
        from prior: RenderedMarkdownDocument,
        to current: RenderedMarkdownDocument
    ) -> AnchorRemapResult {
        remap(
            anchor: anchor,
            from: .renderedMarkdown(prior),
            to: .renderedMarkdown(current)
        )
    }

    /// Remaps a persisted anchor directly onto a rendered Markdown document.
    public static func remap(
        anchor: ReadingAnchor,
        to current: RenderedMarkdownDocument
    ) -> AnchorRemapResult {
        remap(anchor: anchor, to: .renderedMarkdown(current))
    }

    /// Remaps an anchor between two raw source texts (`.markdown` or `.html`).
    public static func remap(
        anchor: ReadingAnchor,
        fromSource priorText: String,
        toSource currentText: String,
        format: DocumentFormat
    ) -> AnchorRemapResult {
        remap(
            anchor: anchor,
            from: .source(text: priorText, format: format),
            to: .source(text: currentText, format: format)
        )
    }

    // MARK: - Internal Pipeline Helpers

    private enum MatchTier {
        case exact
        case caseInsensitive
        case normalized

        var baseScore: Double {
            switch self {
            case .exact: return 1.00
            case .caseInsensitive: return 0.94
            case .normalized: return 0.88
            }
        }
    }

    private enum HeadingMatchKind {
        case exactPath
        case lastTitle
        case ancestorPath
        case none
    }

    private struct HeadingMatchSet {
        let kind: HeadingMatchKind
        let indices: [Int]
        let indexSet: Set<Int>
    }

    private struct LineProjection {
        let exactCurrentLine: Int?
        let projectedCurrentLine: Int
        let projectedUTF16Offset: Int
        let exactCurrentLineRange: NSRange?
        let currentLines: [UTF16TextUtilities.LineEntry]
    }

    private static func computeProjection(
        context: ReadingAnchorContext,
        prior: AnchorDocumentSnapshot?,
        current: AnchorDocumentSnapshot,
        currentNS: NSString
    ) -> LineProjection? {
        guard let prior,
              prior.utf16Length > 0,
              prior.text.utf8.count <= maxCorrespondenceBytes,
              current.text.utf8.count <= maxCorrespondenceBytes else {
            return nil
        }

        let (priorLines, priorExceeded) = UTF16TextUtilities.splitLines(prior.text, maxLines: maxCorrespondenceLines)
        let (currentLines, currentExceeded) = UTF16TextUtilities.splitLines(current.text, maxLines: maxCorrespondenceLines)
        guard !priorExceeded, !currentExceeded, !priorLines.isEmpty, !currentLines.isEmpty else {
            return nil
        }

        let priorLineIdx: Int
        let inLineOffset: Int
        if let known = context.sourceLineIndex, priorLines.indices.contains(known) {
            priorLineIdx = known
            inLineOffset = context.inLineUTF16Offset
        } else {
            let safePriorOffset = UTF16TextUtilities.clampCharacterOffset(
                context.anchor.characterOffset,
                utf16Length: prior.utf16Length
            )
            guard let found = UTF16TextUtilities.lineIndex(forUTF16Offset: safePriorOffset, in: priorLines) else {
                return nil
            }
            priorLineIdx = found
            inLineOffset = max(0, safePriorOffset - priorLines[found].contentRange.location)
        }

        let correspondence = DocumentDiffEngine.computeLineCorrespondence(
            priorLines: priorLines,
            currentLines: currentLines
        )

        let exactLine = correspondence.exactCurrentLine(forPriorLine: priorLineIdx)
        let projectedLine = correspondence.projectedCurrentLine(forPriorLine: priorLineIdx)
        let targetLineEntry = currentLines[exactLine ?? projectedLine]

        let rawProjectedOffset: Int
        if exactLine != nil {
            let clampedInLine = min(inLineOffset, targetLineEntry.contentRange.length)
            rawProjectedOffset = targetLineEntry.contentRange.location + clampedInLine
        } else {
            rawProjectedOffset = targetLineEntry.contentRange.location
        }

        let safeProjectedOffset = UTF16TextUtilities.snapToCharacterBoundary(rawProjectedOffset, in: currentNS)
        let exactRange = exactLine.map { currentLines[$0].fullRange }

        return LineProjection(
            exactCurrentLine: exactLine,
            projectedCurrentLine: projectedLine,
            projectedUTF16Offset: safeProjectedOffset,
            exactCurrentLineRange: exactRange,
            currentLines: currentLines
        )
    }

    private static func matchHeadings(
        for headingPath: [String],
        in snapshot: AnchorDocumentSnapshot
    ) -> HeadingMatchSet {
        guard !headingPath.isEmpty, !snapshot.headings.isEmpty else {
            return HeadingMatchSet(kind: .none, indices: [], indexSet: [])
        }

        let normalizedTarget = headingPath.map { UTF16TextUtilities.normalizeForMatching($0) }

        // 1. Exact full heading path (normalized)
        let exactMatches = snapshot.headings.indices.filter { idx in
            snapshot.headings[idx].headingPath.map { UTF16TextUtilities.normalizeForMatching($0) } == normalizedTarget
        }
        if !exactMatches.isEmpty {
            return HeadingMatchSet(kind: .exactPath, indices: exactMatches, indexSet: Set(exactMatches))
        }

        // 2. Match by last heading title
        if let lastNormalized = normalizedTarget.last, !lastNormalized.isEmpty {
            let titleMatches = snapshot.headings.indices.filter { idx in
                UTF16TextUtilities.normalizeForMatching(snapshot.headings[idx].title) == lastNormalized
            }
            if !titleMatches.isEmpty {
                return HeadingMatchSet(kind: .lastTitle, indices: titleMatches, indexSet: Set(titleMatches))
            }
        }

        // 3. Walk up ancestor heading path for the nearest surviving parent section
        if normalizedTarget.count > 1 {
            for prefixLen in stride(from: normalizedTarget.count - 1, through: 1, by: -1) {
                let ancestorPrefix = Array(normalizedTarget.prefix(prefixLen))
                let ancestorMatches = snapshot.headings.indices.filter { idx in
                    snapshot.headings[idx].headingPath.map { UTF16TextUtilities.normalizeForMatching($0) } == ancestorPrefix
                }
                if !ancestorMatches.isEmpty {
                    return HeadingMatchSet(kind: .ancestorPath, indices: ancestorMatches, indexSet: Set(ancestorMatches))
                }
            }
        }

        return HeadingMatchSet(kind: .none, indices: [], indexSet: [])
    }

    private static func collectExactCandidates(
        snippet: String,
        in nsString: NSString,
        options: NSString.CompareOptions
    ) -> [NSRange] {
        guard !snippet.isEmpty, nsString.length > 0 else { return [] }
        var results: [NSRange] = []
        var cursor = 0
        while cursor < nsString.length && results.count < maxCandidateMatches {
            let searchRange = NSRange(location: cursor, length: nsString.length - cursor)
            let found = nsString.range(of: snippet, options: options, range: searchRange)
            if found.location == NSNotFound || found.length == 0 {
                break
            }
            results.append(found)
            cursor = found.location + max(1, found.length)
        }
        return results
    }

    /// Finds candidates that match after Unicode NFC, smart punctuation, and whitespace normalization,
    /// mapping each match back to an exact UTF-16 `NSRange` in `currentNS`.
    private static func collectNormalizedCandidates(
        snippet: String,
        in current: AnchorDocumentSnapshot,
        currentNS: NSString,
        preferredHeadingIndices: [Int],
        projectedOffset: Int?
    ) -> [NSRange] {
        let normalizedNeedle = UTF16TextUtilities.normalizeForMatching(snippet)
        guard !normalizedNeedle.isEmpty else { return [] }

        var searchWindows: [NSRange] = []
        for idx in preferredHeadingIndices {
            searchWindows.append(current.subtreeSectionRange(forHeadingAt: idx))
        }
        if let projectedOffset {
            let radius = 8_000
            let start = max(0, projectedOffset - radius)
            let end = min(current.utf16Length, projectedOffset + radius)
            searchWindows.append(NSRange(location: start, length: end - start))
        }
        // Only scan full document if small enough or if scoped windows found nothing
        var found: [NSRange] = []
        var seenLocations: Set<Int> = []

        for window in searchWindows {
            let matches = searchNormalized(needle: normalizedNeedle, in: currentNS, window: window)
            for m in matches where seenLocations.insert(m.location).inserted {
                found.append(m)
            }
        }

        if found.isEmpty && current.utf16Length <= 512 * 1024 {
            let fullMatches = searchNormalized(
                needle: normalizedNeedle,
                in: currentNS,
                window: NSRange(location: 0, length: current.utf16Length)
            )
            for m in fullMatches where seenLocations.insert(m.location).inserted {
                found.append(m)
            }
        }

        return found
    }

    private static func searchNormalized(
        needle: String,
        in nsString: NSString,
        window: NSRange
    ) -> [NSRange] {
        let safeWindow = UTF16TextUtilities.safeRange(window, in: nsString)
        guard safeWindow.length > 0 else { return [] }

        let windowText = nsString.substring(with: safeWindow)
        // Build normalized character buffer + UTF-16 start/end offset map per normalized character
        var normChars: [Character] = []
        var utf16Starts: [Int] = []
        var utf16Ends: [Int] = []
        normChars.reserveCapacity(windowText.count)
        utf16Starts.reserveCapacity(windowText.count)
        utf16Ends.reserveCapacity(windowText.count)

        var lastWasSpace = true
        var cursor = windowText.startIndex
        let utf16View = windowText.utf16

        while cursor < windowText.endIndex {
            let next = windowText.index(after: cursor)
            let charStr = String(windowText[cursor..<next])
            let charUTF16Start = safeWindow.location + utf16View.distance(from: utf16View.startIndex, to: cursor)
            let charUTF16End = safeWindow.location + utf16View.distance(from: utf16View.startIndex, to: next)

            let piece = UTF16TextUtilities.normalizeForMatching(charStr)
            if piece.isEmpty {
                // Whitespace/newline character
                if !lastWasSpace {
                    normChars.append(" ")
                    utf16Starts.append(charUTF16Start)
                    utf16Ends.append(charUTF16End)
                    lastWasSpace = true
                }
            } else {
                for ch in piece {
                    normChars.append(ch)
                    utf16Starts.append(charUTF16Start)
                    utf16Ends.append(charUTF16End)
                }
                lastWasSpace = false
            }

            cursor = next
        }

        while normChars.last == " " {
            normChars.removeLast()
            utf16Starts.removeLast()
            utf16Ends.removeLast()
        }

        let normString = String(normChars)
        guard !normString.isEmpty else { return [] }

        var results: [NSRange] = []
        var searchStart = normString.startIndex
        while searchStart < normString.endIndex && results.count < 64 {
            guard let range = normString.range(of: needle, range: searchStart..<normString.endIndex) else {
                break
            }
            let startIdx = normString.distance(from: normString.startIndex, to: range.lowerBound)
            let endIdx = normString.distance(from: normString.startIndex, to: range.upperBound) - 1
            if startIdx >= 0, endIdx >= startIdx, endIdx < utf16Ends.count {
                let uStart = utf16Starts[startIdx]
                let uEnd = utf16Ends[endIdx]
                results.append(NSRange(location: uStart, length: max(0, uEnd - uStart)))
            }
            searchStart = range.upperBound
        }
        return results
    }

    private struct ScoredCandidate {
        let range: NSRange
        let matchTier: MatchTier
        let score: Double
        let matchedSectionHeading: Bool
        let matchedContext: Bool
    }

    private static func selectBestCandidate(
        candidates: [(range: NSRange, matchTier: MatchTier)],
        context: ReadingAnchorContext,
        current: AnchorDocumentSnapshot,
        currentNS: NSString,
        headingMatch: HeadingMatchSet,
        projection: LineProjection?
    ) -> AnchorRemapResult {
        let normBefore = UTF16TextUtilities.normalizeForMatching(context.beforeContext)
        let normAfter = UTF16TextUtilities.normalizeForMatching(context.afterContext)
        let hasContext = !normBefore.isEmpty || !normAfter.isEmpty

        // Track 0-based ordinal of each candidate within its active heading section
        var sectionOrdinals: [Int: Int] = [:]
        var scored: [ScoredCandidate] = []
        scored.reserveCapacity(candidates.count)

        for (docOrdinal, entry) in candidates.enumerated() {
            let range = entry.range
            let tier = entry.matchTier
            let activeHeading = current.activeHeading(atUTF16Offset: range.location)
            let sectionKey = activeHeading?.index ?? -1
            let sectionOrdinal = sectionOrdinals[sectionKey, default: 0]
            sectionOrdinals[sectionKey] = sectionOrdinal + 1

            var score = tier.baseScore

            // Signal 1: Diff-projected coordinate alignment (authoritative across insertions above & repeats)
            if let projection {
                if let exactRange = projection.exactCurrentLineRange,
                   range.location >= exactRange.location && range.location < NSMaxRange(exactRange) {
                    score += 0.55
                } else {
                    let distance = abs(range.location - projection.projectedUTF16Offset)
                    score += 0.25 * exp(-Double(distance) / 600.0)
                }
            }

            // Signal 2: Heading path match
            var matchedSection = false
            if let activeHeading {
                if headingMatch.indexSet.contains(activeHeading.index) {
                    matchedSection = true
                    switch headingMatch.kind {
                    case .exactPath:
                        score += 0.32
                        if activeHeading.pathOccurrenceIndex == context.headingOccurrenceIndex {
                            score += 0.06
                        }
                    case .lastTitle:
                        score += 0.20
                    case .ancestorPath:
                        score += 0.10
                    case .none:
                        break
                    }
                } else if headingMatch.kind != .none {
                    // Check if candidate lies inside any matched heading's subtree
                    for hIdx in headingMatch.indices {
                        let subtree = current.subtreeSectionRange(forHeadingAt: hIdx)
                        if range.location >= subtree.location && range.location < NSMaxRange(subtree) {
                            matchedSection = true
                            score += 0.14
                            break
                        }
                    }
                }
            }

            // Signal 3: Surrounding before/after context similarity
            var contextScore = 0.0
            if hasContext {
                if !normBefore.isEmpty {
                    let bStart = max(0, range.location - contextWindowUTF16)
                    let candBefore = UTF16TextUtilities.normalizeForMatching(
                        UTF16TextUtilities.safeSubstring(
                            in: currentNS,
                            range: NSRange(location: bStart, length: range.location - bStart)
                        )
                    )
                    contextScore += 0.28 * suffixSimilarity(normBefore, candBefore)
                }
                if !normAfter.isEmpty {
                    let aStart = min(current.utf16Length, NSMaxRange(range))
                    let aLen = min(contextWindowUTF16, current.utf16Length - aStart)
                    let candAfter = UTF16TextUtilities.normalizeForMatching(
                        UTF16TextUtilities.safeSubstring(
                            in: currentNS,
                            range: NSRange(location: aStart, length: aLen)
                        )
                    )
                    contextScore += 0.28 * prefixSimilarity(normAfter, candAfter)
                }
                score += contextScore
            }

            // Signal 4: Occurrence ordinal tie-breakers
            if let expectedInSection = context.snippetOccurrenceInSection,
               matchedSection,
               sectionOrdinal == expectedInSection {
                score += 0.06
            }
            if let expectedInDoc = context.snippetOccurrenceInDocument,
               docOrdinal == expectedInDoc {
                score += 0.03
            }

            // Signal 5: Mild relative position tie-breaker when no prior projection is available
            if projection == nil {
                let candidateFraction = current.utf16Length > 1
                    ? Double(range.location) / Double(current.utf16Length - 1)
                    : 0.0
                let proximity = 1.0 - min(1.0, abs(candidateFraction - context.anchor.scrollFraction))
                score += 0.04 * proximity
            }

            scored.append(
                ScoredCandidate(
                    range: range,
                    matchTier: tier,
                    score: score,
                    matchedSectionHeading: matchedSection,
                    matchedContext: contextScore >= 0.18
                )
            )
        }

        // Deterministic sort: highest score first, then earliest UTF-16 location
        scored.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 1e-6 {
                return lhs.score > rhs.score
            }
            return lhs.range.location < rhs.range.location
        }

        let best = scored[0]
        let isAmbiguous = scored.count > 1 && (best.score - scored[1].score) <= 0.025
        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(best.range.location, in: currentNS)
        let safeRange = UTF16TextUtilities.safeRange(best.range, in: currentNS)

        let strategy: AnchorRemapStrategy
        if best.matchTier == .normalized {
            strategy = .normalizedMatch
        } else if best.matchedContext && projection != nil {
            strategy = .exactWithContext
        } else if best.matchedSectionHeading {
            strategy = .exactInSection
        } else if best.matchedContext {
            strategy = .exactWithContext
        } else {
            strategy = .exactInDocument
        }

        let confidence: Double
        switch strategy {
        case .exactWithContext, .exactInSection:
            confidence = isAmbiguous ? 0.78 : 0.98
        case .exactInDocument:
            confidence = isAmbiguous ? 0.72 : 0.92
        case .normalizedMatch:
            confidence = isAmbiguous ? 0.70 : 0.88
        default:
            confidence = 0.85
        }

        let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
        return AnchorRemapResult(
            anchor: updatedAnchor,
            utf16Offset: safeOffset,
            matchedRange: safeRange,
            strategy: strategy,
            confidence: confidence,
            wasPassageRemoved: false,
            wasAmbiguous: isAmbiguous,
            candidateOffsets: scored.prefix(5).map {
                UTF16TextUtilities.snapToCharacterBoundary($0.range.location, in: currentNS)
            }
        )
    }

    // MARK: - Fuzzy Paragraph Recovery

    private static func attemptFuzzyRecovery(
        trimmedSnippet: String,
        context: ReadingAnchorContext,
        current: AnchorDocumentSnapshot,
        currentNS: NSString,
        headingMatch: HeadingMatchSet,
        projection: LineProjection?
    ) -> AnchorRemapResult? {
        // 4a. Try prefix/suffix partial snippet match inside matched sections (handles tail/head edits)
        if trimmedSnippet.count >= 24 {
            let halfLen = max(16, min(40, trimmedSnippet.count / 2))
            let prefixProbe = String(trimmedSnippet.prefix(halfLen)).trimmingCharacters(in: .whitespacesAndNewlines)
            let suffixProbe = String(trimmedSnippet.suffix(halfLen)).trimmingCharacters(in: .whitespacesAndNewlines)

            let searchRanges: [NSRange]
            if !headingMatch.indices.isEmpty {
                searchRanges = headingMatch.indices.map { current.subtreeSectionRange(forHeadingAt: $0) }
            } else if let projection {
                let start = max(0, projection.projectedUTF16Offset - 4_000)
                let end = min(current.utf16Length, projection.projectedUTF16Offset + 4_000)
                searchRanges = [NSRange(location: start, length: end - start)]
            } else {
                searchRanges = []
            }

            for probe in [prefixProbe, suffixProbe] where probe.count >= 16 {
                for window in searchRanges {
                    let found = currentNS.range(of: probe, options: [.caseInsensitive, .diacriticInsensitive], range: window)
                    if found.location != NSNotFound {
                        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(found.location, in: currentNS)
                        let safeRange = UTF16TextUtilities.safeRange(found, in: currentNS)
                        let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
                        return AnchorRemapResult(
                            anchor: updatedAnchor,
                            utf16Offset: safeOffset,
                            matchedRange: safeRange,
                            strategy: .fuzzyParagraphMatch,
                            confidence: 0.78,
                            wasPassageRemoved: false,
                            wasAmbiguous: false,
                            candidateOffsets: [safeOffset]
                        )
                    }
                }
            }
        }

        // 4b. Token similarity over candidate blocks in matched sections or near projected offset
        let queryText = context.paragraphText.isEmpty ? trimmedSnippet : context.paragraphText
        let queryTokens = UTF16TextUtilities.normalizedTokens(queryText)
        guard queryTokens.count >= 3 else { return nil }

        let candidateBlocks = collectFuzzyCandidateBlocks(
            in: current,
            headingMatch: headingMatch,
            projection: projection
        )
        guard !candidateBlocks.isEmpty else { return nil }

        var scoredBlocks: [(range: NSRange, score: Double)] = []
        for block in candidateBlocks {
            let blockText = UTF16TextUtilities.safeSubstring(in: currentNS, range: block.utf16Range)
            let blockTokens = UTF16TextUtilities.normalizedTokens(blockText)
            guard !blockTokens.isEmpty else { continue }
            var sim = UTF16TextUtilities.tokenSimilarity(queryTokens, blockTokens)
            guard sim >= 0.45 else { continue }

            if let projection {
                let dist = abs(block.utf16Range.location - projection.projectedUTF16Offset)
                sim += 0.08 * exp(-Double(dist) / 1_000.0)
            }
            scoredBlocks.append((block.utf16Range, sim))
        }

        guard !scoredBlocks.isEmpty else { return nil }
        scoredBlocks.sort { lhs, rhs in
            if abs(lhs.score - rhs.score) > 1e-6 {
                return lhs.score > rhs.score
            }
            return lhs.range.location < rhs.range.location
        }

        let best = scoredBlocks[0]
        let isAmbiguous = scoredBlocks.count > 1 && (best.score - scoredBlocks[1].score) <= 0.03
        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(best.range.location, in: currentNS)
        let safeRange = UTF16TextUtilities.safeRange(best.range, in: currentNS)
        let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)

        return AnchorRemapResult(
            anchor: updatedAnchor,
            utf16Offset: safeOffset,
            matchedRange: safeRange,
            strategy: .fuzzyParagraphMatch,
            confidence: min(0.84, best.score),
            wasPassageRemoved: false,
            wasAmbiguous: isAmbiguous,
            candidateOffsets: scoredBlocks.prefix(5).map {
                UTF16TextUtilities.snapToCharacterBoundary($0.range.location, in: currentNS)
            }
        )
    }

    private static func collectFuzzyCandidateBlocks(
        in current: AnchorDocumentSnapshot,
        headingMatch: HeadingMatchSet,
        projection: LineProjection?
    ) -> [AnchorBlockEntry] {
        guard !current.blocks.isEmpty else { return [] }

        if !headingMatch.indices.isEmpty {
            var scoped: [AnchorBlockEntry] = []
            for hIdx in headingMatch.indices {
                let range = current.subtreeSectionRange(forHeadingAt: hIdx)
                for block in current.blocks {
                    if block.utf16Range.location >= range.location && block.utf16Range.location < NSMaxRange(range) {
                        scoped.append(block)
                        if scoped.count >= maxFuzzyCandidateBlocks {
                            return scoped
                        }
                    }
                }
            }
            if !scoped.isEmpty {
                return scoped
            }
        }

        if let projection {
            let center = projection.projectedUTF16Offset
            let radius = 12_000
            let nearby = current.blocks.filter { abs($0.utf16Range.location - center) <= radius }
            if !nearby.isEmpty {
                return Array(nearby.prefix(maxFuzzyCandidateBlocks))
            }
        }

        return Array(current.blocks.prefix(maxFuzzyCandidateBlocks))
    }

    // MARK: - Removed Passage & Fallback Resolution

    private static func resolveRemovedOrFallback(
        trimmedSnippet: String,
        context: ReadingAnchorContext,
        current: AnchorDocumentSnapshot,
        currentNS: NSString,
        headingMatch: HeadingMatchSet,
        projection: LineProjection?
    ) -> AnchorRemapResult {
        let passageRemoved = !trimmedSnippet.isEmpty

        // 5a. Surviving neighbor context (afterContext first, then beforeContext)
        let scopedRanges: [NSRange] = {
            if !headingMatch.indices.isEmpty {
                return headingMatch.indices.map { current.subtreeSectionRange(forHeadingAt: $0) }
            }
            if let projection {
                let start = max(0, projection.projectedUTF16Offset - 6_000)
                let end = min(current.utf16Length, projection.projectedUTF16Offset + 6_000)
                return [NSRange(location: start, length: end - start)]
            }
            return [NSRange(location: 0, length: current.utf16Length)]
        }()

        if let afterProbe = UTF16TextUtilities.firstMeaningfulLine(in: context.afterContext, maxLength: 80),
           afterProbe.count >= 8 {
            if let found = findNeighborProbe(afterProbe, in: currentNS, scopes: scopedRanges, projectedOffset: projection?.projectedUTF16Offset) {
                let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(found.location, in: currentNS)
                let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
                return AnchorRemapResult(
                    anchor: updatedAnchor,
                    utf16Offset: safeOffset,
                    matchedRange: UTF16TextUtilities.safeRange(found, in: currentNS),
                    strategy: .removedPassageNeighbor,
                    confidence: 0.68,
                    wasPassageRemoved: passageRemoved,
                    wasAmbiguous: false,
                    candidateOffsets: [safeOffset]
                )
            }
        }

        if let beforeProbe = UTF16TextUtilities.lastMeaningfulLine(in: context.beforeContext, maxLength: 80),
           beforeProbe.count >= 8 {
            if let found = findNeighborProbe(beforeProbe, in: currentNS, scopes: scopedRanges, projectedOffset: projection?.projectedUTF16Offset) {
                // Land cleanly at the start of the next meaningful text after `beforeProbe`, or at `found.location`
                let afterBefore = advancePastWhitespace(from: NSMaxRange(found), in: currentNS)
                let landingOffset = afterBefore < current.utf16Length ? afterBefore : found.location
                let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(landingOffset, in: currentNS)
                let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
                return AnchorRemapResult(
                    anchor: updatedAnchor,
                    utf16Offset: safeOffset,
                    matchedRange: nil,
                    strategy: .removedPassageNeighbor,
                    confidence: 0.62,
                    wasPassageRemoved: passageRemoved,
                    wasAmbiguous: false,
                    candidateOffsets: [safeOffset]
                )
            }
        }

        // 5b. Diff-projected coordinate when prior snapshot was provided
        if let projection {
            let landed = advancePastWhitespace(from: projection.projectedUTF16Offset, in: currentNS)
            let rawOffset = landed < current.utf16Length ? landed : projection.projectedUTF16Offset
            let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(rawOffset, in: currentNS)
            let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
            return AnchorRemapResult(
                anchor: updatedAnchor,
                utf16Offset: safeOffset,
                matchedRange: nil,
                strategy: .projectedOffsetFallback,
                confidence: 0.56,
                wasPassageRemoved: passageRemoved,
                wasAmbiguous: false,
                candidateOffsets: [safeOffset]
            )
        }

        // 5c. Matched heading (or surviving ancestor heading) fallback
        if !headingMatch.indices.isEmpty {
            let chosenHeadingIndex: Int
            if let matchingOccurrence = headingMatch.indices.first(where: {
                current.headings[$0].pathOccurrenceIndex == context.headingOccurrenceIndex
            }) {
                chosenHeadingIndex = matchingOccurrence
            } else {
                chosenHeadingIndex = headingMatch.indices[0]
            }
            let heading = current.headings[chosenHeadingIndex]
            let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(heading.utf16Range.location, in: currentNS)
            let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
            return AnchorRemapResult(
                anchor: updatedAnchor,
                utf16Offset: safeOffset,
                matchedRange: UTF16TextUtilities.safeRange(heading.utf16Range, in: currentNS),
                strategy: .headingFallback,
                confidence: headingMatch.kind == .exactPath ? 0.50 : 0.40,
                wasPassageRemoved: passageRemoved,
                wasAmbiguous: headingMatch.indices.count > 1,
                candidateOffsets: headingMatch.indices.prefix(5).map {
                    UTF16TextUtilities.snapToCharacterBoundary(current.headings[$0].utf16Range.location, in: currentNS)
                }
            )
        }

        // 5d. Proportional scrollFraction or clamped characterOffset fallback
        if context.anchor.scrollFraction > 0 && current.utf16Length > 1 {
            let estimated = Int((Double(current.utf16Length - 1) * context.anchor.scrollFraction).rounded())
            let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(estimated, in: currentNS)
            let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
            return AnchorRemapResult(
                anchor: updatedAnchor,
                utf16Offset: safeOffset,
                matchedRange: nil,
                strategy: .scrollFractionFallback,
                confidence: 0.25,
                wasPassageRemoved: passageRemoved,
                wasAmbiguous: false,
                candidateOffsets: [safeOffset]
            )
        }

        let safeOffset = UTF16TextUtilities.snapToCharacterBoundary(context.anchor.characterOffset, in: currentNS)
        let updatedAnchor = makeUpdatedAnchor(at: safeOffset, in: current)
        return AnchorRemapResult(
            anchor: updatedAnchor,
            utf16Offset: safeOffset,
            matchedRange: nil,
            strategy: .projectedOffsetFallback,
            confidence: 0.20,
            wasPassageRemoved: passageRemoved,
            wasAmbiguous: false,
            candidateOffsets: [safeOffset]
        )
    }

    // MARK: - Small Utilities

    private static func makeUpdatedAnchor(at safeOffset: Int, in current: AnchorDocumentSnapshot) -> ReadingAnchor {
        let fraction = current.utf16Length > 1
            ? Double(safeOffset) / Double(current.utf16Length - 1)
            : 0.0
        return current.makeReadingAnchor(atUTF16Offset: safeOffset, scrollFraction: fraction)
    }

    private static func findNeighborProbe(
        _ probe: String,
        in nsString: NSString,
        scopes: [NSRange],
        projectedOffset: Int?
    ) -> NSRange? {
        var matches: [NSRange] = []
        for scope in scopes {
            let safeScope = UTF16TextUtilities.safeRange(scope, in: nsString)
            guard safeScope.length > 0 else { continue }
            let exact = nsString.range(of: probe, options: [], range: safeScope)
            if exact.location != NSNotFound {
                matches.append(exact)
                continue
            }
            let ci = nsString.range(of: probe, options: [.caseInsensitive, .diacriticInsensitive], range: safeScope)
            if ci.location != NSNotFound {
                matches.append(ci)
            }
        }
        if matches.isEmpty {
            let full = NSRange(location: 0, length: nsString.length)
            let fallback = nsString.range(of: probe, options: [.caseInsensitive, .diacriticInsensitive], range: full)
            if fallback.location != NSNotFound {
                matches.append(fallback)
            }
        }
        guard !matches.isEmpty else { return nil }
        if let projectedOffset {
            return matches.min(by: { abs($0.location - projectedOffset) < abs($1.location - projectedOffset) })
        }
        return matches[0]
    }

    private static func advancePastWhitespace(from offset: Int, in nsString: NSString) -> Int {
        var cursor = min(max(0, offset), nsString.length)
        while cursor < nsString.length {
            let unit = nsString.character(at: cursor)
            if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D || unit == 0x00A0 {
                cursor += 1
            } else {
                break
            }
        }
        return cursor
    }

    private static func extractParagraphText(
        at offset: Int,
        in snapshot: AnchorDocumentSnapshot,
        nsString: NSString
    ) -> String {
        if let block = snapshot.blocks.first(where: { NSLocationInRange(offset, $0.utf16Range) }) {
            let cappedLength = min(block.utf16Range.length, 480)
            return UTF16TextUtilities.safeSubstring(
                in: nsString,
                range: NSRange(location: block.utf16Range.location, length: cappedLength)
            )
        }
        let lineRange = nsString.lineRange(for: NSRange(location: offset, length: 0))
        let cappedLength = min(lineRange.length, 480)
        return UTF16TextUtilities.safeSubstring(
            in: nsString,
            range: NSRange(location: lineRange.location, length: cappedLength)
        )
    }

    private static func occurrenceOrdinal(
        of snippet: String,
        targetLocation: Int,
        in nsString: NSString,
        searchRange: NSRange
    ) -> Int? {
        let safeRange = UTF16TextUtilities.safeRange(searchRange, in: nsString)
        guard safeRange.length > 0, !snippet.isEmpty else { return nil }
        var cursor = safeRange.location
        let rangeEnd = NSMaxRange(safeRange)
        var ordinal = 0

        while cursor < rangeEnd && ordinal < maxCandidateMatches {
            let found = nsString.range(of: snippet, options: [], range: NSRange(location: cursor, length: rangeEnd - cursor))
            if found.location == NSNotFound || found.length == 0 {
                break
            }
            if found.location == targetLocation || abs(found.location - targetLocation) <= 2 {
                return ordinal
            }
            ordinal += 1
            cursor = found.location + max(1, found.length)
        }
        return nil
    }

    /// Compares the trailing context right before two candidate anchors.
    private static func suffixSimilarity(_ lhs: String, _ rhs: String) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let lhsChars = Array(lhs)
        let rhsChars = Array(rhs)
        var matchedSuffix = 0
        var i = lhsChars.count - 1
        var j = rhsChars.count - 1
        while i >= 0 && j >= 0 && lhsChars[i] == rhsChars[j] {
            matchedSuffix += 1
            i -= 1
            j -= 1
        }
        let suffixRatio = Double(matchedSuffix) / Double(min(lhsChars.count, rhsChars.count))
        if suffixRatio >= 0.6 {
            return suffixRatio
        }
        let tokenScore = UTF16TextUtilities.tokenSimilarity(
            UTF16TextUtilities.normalizedTokens(lhs),
            UTF16TextUtilities.normalizedTokens(rhs)
        )
        return max(suffixRatio, tokenScore * 0.85)
    }

    /// Compares the leading context right after two candidate anchors.
    private static func prefixSimilarity(_ lhs: String, _ rhs: String) -> Double {
        guard !lhs.isEmpty, !rhs.isEmpty else { return 0 }
        let lhsChars = Array(lhs)
        let rhsChars = Array(rhs)
        var matchedPrefix = 0
        let limit = min(lhsChars.count, rhsChars.count)
        while matchedPrefix < limit && lhsChars[matchedPrefix] == rhsChars[matchedPrefix] {
            matchedPrefix += 1
        }
        let prefixRatio = Double(matchedPrefix) / Double(limit)
        if prefixRatio >= 0.6 {
            return prefixRatio
        }
        let tokenScore = UTF16TextUtilities.tokenSimilarity(
            UTF16TextUtilities.normalizedTokens(lhs),
            UTF16TextUtilities.normalizedTokens(rhs)
        )
        return max(prefixRatio, tokenScore * 0.85)
    }
}
