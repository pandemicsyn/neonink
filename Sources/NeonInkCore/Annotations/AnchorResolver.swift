import Foundation

/// Bounded, deterministic capture and resolution engine for `TextQuoteAnchor`.
enum AnchorResolver {
    private static let maxRawMatchSteps = 16_384

    // MARK: - Capture

    static func capture(
        in text: String,
        range: NSRange,
        surface: AnchorSurfaceKind,
        revision: String,
        contextLength: Int = TextQuoteAnchor.defaultContextUTF16Length
    ) -> TextQuoteAnchor? {
        guard isValidRevision(revision),
              isWithinUTF16Bound(text, limit: TextQuoteAnchor.maxDocumentUTF16Length)
        else {
            return nil
        }

        let nsString = text as NSString
        let totalLength = nsString.length
        guard totalLength > 0,
              totalLength <= TextQuoteAnchor.maxDocumentUTF16Length,
              isValidRange(range, in: nsString),
              range.length <= TextQuoteAnchor.maxQuoteUTF16Length
        else {
            return nil
        }

        let quote = nsString.substring(with: range)
        guard containsVisibleCharacter(quote) else {
            return nil
        }

        let start = range.location
        let end = start + range.length
        let clampedContext = min(max(0, contextLength), TextQuoteAnchor.maxContextUTF16Length)

        let prefixStart = snapContextStart(
            max(0, start - clampedContext),
            upperBound: start,
            in: nsString
        )
        let suffixEnd = snapContextEnd(
            min(totalLength, end + clampedContext),
            lowerBound: end,
            in: nsString
        )

        let prefix = prefixStart < start
            ? nsString.substring(with: NSRange(location: prefixStart, length: start - prefixStart))
            : ""
        let suffix = end < suffixEnd
            ? nsString.substring(with: NSRange(location: end, length: suffixEnd - end))
            : ""

        return TextQuoteAnchor(
            quote: quote,
            prefix: prefix,
            suffix: suffix,
            anchoredRevision: revision,
            surface: surface,
            utf16Range: range
        )
    }

    // MARK: - Resolution

    static func resolve(
        anchor: TextQuoteAnchor,
        in text: String,
        revision: String,
        ignoringRangeHint: Bool = false
    ) -> AnchorResolution {
        var session = DocumentSession(text: text, revision: revision)
        return session.resolve(anchor, ignoringRangeHint: ignoringRangeHint)
    }

    /// Per-document resolution state shared across a single batch with lazy UTF-16 and normalized buffers.
    struct DocumentSession {
        private let text: String
        private let revision: String
        private let nsString: NSString?
        private var cachedHaystackUnits: [UInt16]?
        private var cachedNormalizedDoc: NormalizedText?

        init(text: String, revision: String) {
            self.text = text
            self.revision = revision
            if AnchorResolver.isValidRevision(revision),
               AnchorResolver.isWithinUTF16Bound(text, limit: TextQuoteAnchor.maxDocumentUTF16Length) {
                let bridged = text as NSString
                let totalLength = bridged.length
                if totalLength > 0 && totalLength <= TextQuoteAnchor.maxDocumentUTF16Length {
                    self.nsString = bridged
                } else {
                    self.nsString = nil
                }
            } else {
                self.nsString = nil
            }
        }

        mutating func resolve(
            _ anchor: TextQuoteAnchor,
            ignoringRangeHint: Bool = false
        ) -> AnchorResolution {
            guard let nsString,
                  AnchorResolver.isValidRevision(anchor.anchoredRevision),
                  anchor.utf16Range.location != NSNotFound,
                  anchor.utf16Range.location >= 0,
                  anchor.utf16Range.length > 0,
                  AnchorResolver.isWithinUTF16Bound(anchor.quote, limit: TextQuoteAnchor.maxQuoteUTF16Length),
                  AnchorResolver.isWithinUTF16Bound(anchor.prefix, limit: TextQuoteAnchor.maxContextUTF16Length),
                  AnchorResolver.isWithinUTF16Bound(anchor.suffix, limit: TextQuoteAnchor.maxContextUTF16Length),
                  AnchorResolver.containsVisibleCharacter(anchor.quote)
            else {
                return .missing
            }

            let quoteUnits = Array(anchor.quote.utf16)
            let prefixUnits = Array(anchor.prefix.utf16)
            let suffixUnits = Array(anchor.suffix.utf16)

            guard !quoteUnits.isEmpty,
                  quoteUnits.count <= TextQuoteAnchor.maxQuoteUTF16Length,
                  prefixUnits.count <= TextQuoteAnchor.maxContextUTF16Length,
                  suffixUnits.count <= TextQuoteAnchor.maxContextUTF16Length
            else {
                return .missing
            }

            // Same-revision fast path: verify exact UTF-16 range, quote, and context in O(|prefix| + |quote| + |suffix|).
            if !ignoringRangeHint,
               revision == anchor.anchoredRevision,
               AnchorResolver.matchesExactlyAtAnchoredRange(
                   anchor: anchor,
                   quoteLength: quoteUnits.count,
                   prefixLength: prefixUnits.count,
                   suffixLength: suffixUnits.count,
                   in: nsString
               ) {
                return .attached(anchor.utf16Range)
            }

            // A missing normalized core rules out even exact matches. Reuse that search
            // when the batch already has a normalized document.
            let spec = NormalizedAnchorSpec(prefix: prefixUnits, quote: quoteUnits, suffix: suffixUnits)
            guard !spec.quote.isEmpty else { return .missing }
            let cachedSearch = cachedNormalizedDoc.map {
                QuoteSearch(quote: spec.quote, units: $0.units, normalized: $0, nsString: nsString)
            }
            if cachedSearch?.isAbsent == true { return .missing }

            let units = ensureHaystackUnits()
            let exact = QuoteSearch(quote: quoteUnits, units: units, nsString: nsString)
            if let resolution = AnchorResolver.classify(exact.matches(prefix: prefixUnits, suffix: suffixUnits)) {
                return resolution
            }

            // Only materialize the normalized view after full exact context fails.
            let normalized: QuoteSearch
            if let cachedSearch {
                normalized = cachedSearch
            } else {
                let doc = ensureNormalizedDoc(from: units)
                normalized = QuoteSearch(quote: spec.quote, units: doc.units, normalized: doc, nsString: nsString)
                if normalized.isAbsent { return .missing }
            }
            if let resolution = AnchorResolver.classify(normalized.matches(prefix: spec.prefix, suffix: spec.suffix)) {
                return resolution
            }

            // Single-side matches rank below both full-context tiers.
            if !prefixUnits.isEmpty, !suffixUnits.isEmpty {
                let left = AnchorResolver.containsVisibleCharacter(anchor.prefix) ? exact.matches(prefix: prefixUnits) : []
                let right = AnchorResolver.containsVisibleCharacter(anchor.suffix) ? exact.matches(suffix: suffixUnits) : []
                if let resolution = AnchorResolver.classify(AnchorResolver.deduplicatedBounded(left + right)) {
                    return resolution
                }
            }
            let hasNormPrefix = !spec.prefix.isEmpty
            let hasNormSuffix = !spec.suffix.isEmpty
            if hasNormPrefix && hasNormSuffix {
                let sides = normalized.matches(prefix: spec.prefix) + normalized.matches(suffix: spec.suffix)
                if let resolution = AnchorResolver.classify(AnchorResolver.deduplicatedBounded(sides)) {
                    return resolution
                }
            }

            // When original visible prefix/suffix context existed and every contextual pass failed,
            // do not silently attach a single short bare-quote hit (deleted passages should prompt
            // reattachment as `.missing`, while multiple hits still surface as `.ambiguous`).
            let hasOriginalVisibleContext = hasNormPrefix || hasNormSuffix
            let allowSingleContextlessMatch = !hasOriginalVisibleContext
                || spec.quote.count >= TextQuoteAnchor.minContextlessFallbackQuoteUTF16Length

            if !prefixUnits.isEmpty || !suffixUnits.isEmpty,
               let resolution = AnchorResolver.classify(exact.matches(), allowSingleMatch: allowSingleContextlessMatch) {
                return resolution
            }
            if hasOriginalVisibleContext,
               let resolution = AnchorResolver.classify(normalized.matches(), allowSingleMatch: allowSingleContextlessMatch) {
                return resolution
            }
            return .missing
        }

        private mutating func ensureHaystackUnits() -> [UInt16] {
            if let cachedHaystackUnits {
                return cachedHaystackUnits
            }
            let units = Array(text.utf16)
            cachedHaystackUnits = units
            return units
        }

        private mutating func ensureNormalizedDoc(from haystackUnits: [UInt16]) -> NormalizedText {
            if let cachedNormalizedDoc {
                return cachedNormalizedDoc
            }
            let normalized = NormalizedText(units: haystackUnits)
            cachedNormalizedDoc = normalized
            return normalized
        }
    }

    // MARK: - Same-Revision Fast Path

    private static func matchesExactlyAtAnchoredRange(
        anchor: TextQuoteAnchor,
        quoteLength: Int,
        prefixLength: Int,
        suffixLength: Int,
        in nsString: NSString
    ) -> Bool {
        let range = anchor.utf16Range
        guard range.length == quoteLength,
              isValidRange(range, in: nsString),
              nsString.substring(with: range) == anchor.quote
        else {
            return false
        }

        if prefixLength > 0 {
            guard range.location >= prefixLength else {
                return false
            }
            let prefixStart = range.location - prefixLength
            guard isValidBoundary(prefixStart, in: nsString),
                  nsString.substring(with: NSRange(location: prefixStart, length: prefixLength)) == anchor.prefix
            else {
                return false
            }
        }

        if suffixLength > 0 {
            let rangeEnd = range.location + range.length
            guard suffixLength <= nsString.length - rangeEnd else {
                return false
            }
            let suffixEnd = rangeEnd + suffixLength
            guard isValidBoundary(suffixEnd, in: nsString),
                  nsString.substring(with: NSRange(location: rangeEnd, length: suffixLength)) == anchor.suffix
            else {
                return false
            }
        }

        return true
    }

    // MARK: - Exact & Normalized KMP Search

    /// Cache overlapping quote starts once per representation. For very common quotes,
    /// fall back to contextual KMP so a late unique context cannot be lost to truncation.
    private struct QuoteSearch {
        let quote: [UInt16]
        let units: [UInt16]
        let normalized: NormalizedText?
        let nsString: NSString
        private let starts: [Int]?

        var isAbsent: Bool { starts?.isEmpty == true }

        init(quote: [UInt16], units: [UInt16], normalized: NormalizedText? = nil, nsString: NSString) {
            self.quote = quote
            self.units = units
            self.normalized = normalized
            self.nsString = nsString
            var hits: [Int] = []
            searchKMP(pattern: quote, in: units) { start in
                hits.append(start)
                return hits.count <= TextQuoteAnchor.maxAmbiguousMatches
            }
            starts = hits.count <= TextQuoteAnchor.maxAmbiguousMatches ? hits : nil
        }

        func matches(prefix: [UInt16] = [], suffix: [UInt16] = []) -> [NSRange] {
            var results: [NSRange] = []
            var rawHits = 0
            func record(_ start: Int) -> Bool {
                rawHits += 1
                guard rawHits <= maxRawMatchSteps else { return false }
                let end = start + quote.count
                let lower = start - prefix.count
                let upper = end + suffix.count
                let quoteStart = normalized.map { Int($0.origStart[start]) } ?? start
                let quoteEnd = normalized.map { Int($0.origEnd[end - 1]) } ?? end
                let matchStart = normalized.map { Int($0.origStart[lower]) } ?? lower
                let matchEnd = normalized.map { Int($0.origEnd[upper - 1]) } ?? upper
                guard quoteEnd > quoteStart,
                      isValidBoundary(matchStart, in: nsString),
                      isValidBoundary(quoteStart, in: nsString),
                      isValidBoundary(quoteEnd, in: nsString),
                      isValidBoundary(matchEnd, in: nsString)
                else { return true }
                let range = NSRange(location: quoteStart, length: quoteEnd - quoteStart)
                if results.last != range { results.append(range) }
                return results.count < TextQuoteAnchor.maxAmbiguousMatches
            }

            if let starts {
                for start in starts {
                    let end = start + quote.count
                    guard start >= prefix.count, end + suffix.count <= units.count,
                          units[(start - prefix.count)..<start].elementsEqual(prefix),
                          units[end..<(end + suffix.count)].elementsEqual(suffix)
                    else { continue }
                    if !record(start) { break }
                }
            } else {
                searchKMP(pattern: prefix + quote + suffix, in: units) { record($0 + prefix.count) }
            }
            return results
        }
    }

    /// Strictly linear-time O(N + M) Knuth-Morris-Pratt search that reports overlapping matches.
    /// The handler returns `true` to keep searching or `false` to stop early.
    private static func searchKMP(
        pattern: [UInt16],
        in haystack: [UInt16],
        onMatch: (Int) -> Bool
    ) {
        let patternCount = pattern.count
        let haystackCount = haystack.count
        guard patternCount > 0, patternCount <= haystackCount else {
            return
        }

        var lps = Array(repeating: 0, count: patternCount)
        pattern.withUnsafeBufferPointer { patternBuf in
            guard let pPtr = patternBuf.baseAddress else { return }
            lps.withUnsafeMutableBufferPointer { lpsBuf in
                guard let lpsPtr = lpsBuf.baseAddress else { return }
                var length = 0
                var index = 1
                while index < patternCount {
                    if pPtr[index] == pPtr[length] {
                        length += 1
                        lpsPtr[index] = length
                        index += 1
                    } else if length > 0 {
                        length = lpsPtr[length - 1]
                    } else {
                        index += 1
                    }
                }

                haystack.withUnsafeBufferPointer { haystackBuf in
                    guard let hPtr = haystackBuf.baseAddress else { return }
                    let firstUnit = pPtr[0]
                    let firstVec = SIMD8<UInt16>(repeating: firstUnit)
                    var i = 0
                    var j = 0
                    while i < haystackCount {
                        if j == 0 {
                            while i + 8 <= haystackCount {
                                let chunk = SIMD8<UInt16>(
                                    hPtr[i], hPtr[i + 1], hPtr[i + 2], hPtr[i + 3],
                                    hPtr[i + 4], hPtr[i + 5], hPtr[i + 6], hPtr[i + 7]
                                )
                                if any(chunk .== firstVec) {
                                    break
                                }
                                i += 8
                            }
                            while i < haystackCount && hPtr[i] != firstUnit {
                                i += 1
                            }
                            if i == haystackCount {
                                return
                            }
                            i += 1
                            j = 1
                            if patternCount == 1 {
                                if !onMatch(i - 1) {
                                    return
                                }
                                j = 0
                            }
                            continue
                        }

                        if hPtr[i] == pPtr[j] {
                            i += 1
                            j += 1
                            if j == patternCount {
                                if !onMatch(i - j) {
                                    return
                                }
                                j = lpsPtr[j - 1]
                            }
                        } else {
                            j = lpsPtr[j - 1]
                        }
                    }
                }
            }
        }
    }

    // MARK: - Classification & Ordering

    private static func classify(
        _ matches: [NSRange],
        allowSingleMatch: Bool = true
    ) -> AnchorResolution? {
        switch matches.count {
        case 0:
            return nil
        case 1:
            return allowSingleMatch ? .attached(matches[0]) : nil
        default:
            return .ambiguous(matches)
        }
    }

    private static func deduplicatedBounded(_ ranges: [NSRange]) -> [NSRange] {
        guard ranges.count > 1 else {
            return ranges
        }
        let sorted = ranges.sorted { lhs, rhs in
            if lhs.location != rhs.location {
                return lhs.location < rhs.location
            }
            return lhs.length < rhs.length
        }
        var unique: [NSRange] = []
        unique.reserveCapacity(min(sorted.count, TextQuoteAnchor.maxAmbiguousMatches))
        for range in sorted {
            if unique.last != range {
                unique.append(range)
                if unique.count >= TextQuoteAnchor.maxAmbiguousMatches {
                    break
                }
            }
        }
        return unique
    }

    // MARK: - Validation & UTF-16 Boundaries

    private static func isValidRevision(_ revision: String) -> Bool {
        guard isWithinUTF16Bound(revision, limit: TextQuoteAnchor.maxRevisionUTF16Length),
              revision.utf16.count <= TextQuoteAnchor.maxRevisionUTF16Length
        else {
            return false
        }
        return containsVisibleCharacter(revision)
    }

    /// Fast O(1) UTF-8 upper-bound precheck before bridging potentially huge strings to UTF-16.
    private static func isWithinUTF16Bound(_ string: String, limit: Int) -> Bool {
        string.utf8.count <= limit * 3
    }

    private static func containsVisibleCharacter(_ string: String) -> Bool {
        for unit in string.utf16 {
            if !isCollapsibleWhitespace(unit) {
                return true
            }
        }
        return false
    }

    private static func isValidRange(_ range: NSRange, in nsString: NSString) -> Bool {
        let totalLength = nsString.length
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length > 0,
              range.location <= totalLength,
              range.length <= totalLength - range.location
        else {
            return false
        }
        let end = range.location + range.length
        return isValidBoundary(range.location, in: nsString) && isValidBoundary(end, in: nsString)
    }

    private static func isSplittingCRLF(at offset: Int, in nsString: NSString) -> Bool {
        offset > 0 &&
            offset < nsString.length &&
            nsString.character(at: offset - 1) == 0x0D &&
            nsString.character(at: offset) == 0x0A
    }

    private static func isValidBoundary(_ offset: Int, in nsString: NSString) -> Bool {
        let totalLength = nsString.length
        guard offset >= 0 && offset <= totalLength else {
            return false
        }
        if offset == 0 || offset == totalLength {
            return true
        }
        if isSplittingCRLF(at: offset, in: nsString) {
            return false
        }
        let composed = nsString.rangeOfComposedCharacterSequence(at: offset)
        return composed.location == offset
    }

    private static func snapContextStart(_ rawStart: Int, upperBound: Int, in nsString: NSString) -> Int {
        var offset = min(max(0, rawStart), upperBound)
        if offset == 0 || offset == upperBound || isValidBoundary(offset, in: nsString) {
            return offset
        }
        if isSplittingCRLF(at: offset, in: nsString) {
            return min(upperBound, offset + 1)
        }
        let composed = nsString.rangeOfComposedCharacterSequence(at: offset)
        if composed.location != NSNotFound {
            offset = min(upperBound, composed.location + composed.length)
        }
        if offset < upperBound && isSplittingCRLF(at: offset, in: nsString) {
            offset = min(upperBound, offset + 1)
        }
        return offset
    }

    private static func snapContextEnd(_ rawEnd: Int, lowerBound: Int, in nsString: NSString) -> Int {
        let totalLength = nsString.length
        var offset = min(max(lowerBound, rawEnd), totalLength)
        if offset == totalLength || offset == lowerBound || isValidBoundary(offset, in: nsString) {
            return offset
        }
        if isSplittingCRLF(at: offset, in: nsString) {
            return max(lowerBound, offset - 1)
        }
        let composed = nsString.rangeOfComposedCharacterSequence(at: offset)
        if composed.location != NSNotFound {
            offset = max(lowerBound, composed.location)
        }
        if offset > lowerBound && isSplittingCRLF(at: offset, in: nsString) {
            offset = max(lowerBound, offset - 1)
        }
        return offset
    }

    private static func isCollapsibleWhitespace(_ unit: UInt16) -> Bool {
        switch unit {
        case 0x09...0x0D, // \t, \n, \v, \f, \r
             0x20,        // space
             0x0085,      // NEL
             0x00A0,      // NBSP
             0x1680,      // Ogham space mark
             0x2000...0x200A, // Unicode typographic spaces
             0x2028,      // Line separator
             0x2029,      // Paragraph separator
             0x202F,      // Narrow NBSP
             0x205F,      // Medium mathematical space
             0x3000:      // Ideographic space
            return true
        default:
            return false
        }
    }

    // MARK: - Whitespace/Newline Normalization

    private struct NormalizedText {
        let units: [UInt16]
        let origStart: [Int32]
        let origEnd: [Int32]

        init(units source: [UInt16]) {
            let count = source.count
            var outUnits: [UInt16] = []
            var outStart: [Int32] = []
            var outEnd: [Int32] = []
            outUnits.reserveCapacity(count)
            outStart.reserveCapacity(count)
            outEnd.reserveCapacity(count)

            var i = 0
            while i < count {
                if AnchorResolver.isCollapsibleWhitespace(source[i]) {
                    let runStart = i
                    i += 1
                    while i < count && AnchorResolver.isCollapsibleWhitespace(source[i]) {
                        i += 1
                    }
                    outUnits.append(0x20)
                    outStart.append(Int32(runStart))
                    outEnd.append(Int32(i))
                } else {
                    outUnits.append(source[i])
                    outStart.append(Int32(i))
                    outEnd.append(Int32(i + 1))
                    i += 1
                }
            }

            self.units = outUnits
            self.origStart = outStart
            self.origEnd = outEnd
        }
    }

    private struct NormalizedAnchorSpec {
        let prefix: [UInt16]
        let quote: [UInt16]
        let suffix: [UInt16]

        init(prefix: [UInt16], quote: [UInt16], suffix: [UInt16]) {
            let normalizedQuote = Self.collapseAndTrim(quote)
            let normalizedPrefixCore = Self.collapseAndTrim(prefix)
            let normalizedSuffixCore = Self.collapseAndTrim(suffix)

            let spaceBeforeQuote = (prefix.last.map(AnchorResolver.isCollapsibleWhitespace) ?? false) ||
                (quote.first.map(AnchorResolver.isCollapsibleWhitespace) ?? false)
            let spaceAfterQuote = (quote.last.map(AnchorResolver.isCollapsibleWhitespace) ?? false) ||
                (suffix.first.map(AnchorResolver.isCollapsibleWhitespace) ?? false)

            if normalizedPrefixCore.isEmpty {
                self.prefix = []
            } else if spaceBeforeQuote {
                self.prefix = normalizedPrefixCore + [0x20]
            } else {
                self.prefix = normalizedPrefixCore
            }

            self.quote = normalizedQuote

            if normalizedSuffixCore.isEmpty {
                self.suffix = []
            } else if spaceAfterQuote {
                self.suffix = [0x20] + normalizedSuffixCore
            } else {
                self.suffix = normalizedSuffixCore
            }
        }

        private static func collapseAndTrim(_ source: [UInt16]) -> [UInt16] {
            var result: [UInt16] = []
            result.reserveCapacity(source.count)

            var i = 0
            let count = source.count
            while i < count && AnchorResolver.isCollapsibleWhitespace(source[i]) {
                i += 1
            }

            var pendingSpace = false
            while i < count {
                if AnchorResolver.isCollapsibleWhitespace(source[i]) {
                    pendingSpace = true
                    i += 1
                    while i < count && AnchorResolver.isCollapsibleWhitespace(source[i]) {
                        i += 1
                    }
                } else {
                    if pendingSpace {
                        result.append(0x20)
                        pendingSpace = false
                    }
                    result.append(source[i])
                    i += 1
                }
            }

            return result
        }
    }
}
