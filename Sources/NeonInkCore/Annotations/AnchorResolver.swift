import Foundation

/// Bounded, deterministic capture and resolution engine for `TextQuoteAnchor`.
enum AnchorResolver {
    private static let maxRawMatchSteps = 16_384

    // MARK: - Capture

    static func capture(
        in text: String,
        range: NSRange,
        surface: AnchorSurfaceKind,
        revision: String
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

        let prefixStart = snapContextStart(
            max(0, start - TextQuoteAnchor.defaultContextUTF16Length),
            upperBound: start,
            in: nsString
        )
        let suffixEnd = snapContextEnd(
            min(totalLength, end + TextQuoteAnchor.defaultContextUTF16Length),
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
        revision: String
    ) -> AnchorResolution {
        var session = DocumentSession(text: text, revision: revision)
        return session.resolve(anchor)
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

        mutating func resolve(_ anchor: TextQuoteAnchor) -> AnchorResolution {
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
            if revision == anchor.anchoredRevision,
               AnchorResolver.matchesExactlyAtAnchoredRange(
                   anchor: anchor,
                   quoteLength: quoteUnits.count,
                   prefixLength: prefixUnits.count,
                   suffixLength: suffixUnits.count,
                   in: nsString
               ) {
                return .attached(anchor.utf16Range)
            }

            // If normalized text is already materialized for this batch, prove absence of the
            // normalized quote up front: any exact or normalized match of quote must contain its
            // collapsed-and-trimmed core in the normalized document.
            var precomputedSpec: NormalizedAnchorSpec?
            if let existingNormalized = cachedNormalizedDoc {
                let spec = NormalizedAnchorSpec(
                    prefix: prefixUnits,
                    quote: quoteUnits,
                    suffix: suffixUnits
                )
                guard !spec.quote.isEmpty,
                      AnchorResolver.containsPattern(spec.quote, in: existingNormalized.units)
                else {
                    return .missing
                }
                precomputedSpec = spec
            }

            let haystackUnits = ensureHaystackUnits()
            let hasPrefix = !prefixUnits.isEmpty
            let hasSuffix = !suffixUnits.isEmpty
            let hasVisiblePrefix = AnchorResolver.containsVisibleCharacter(anchor.prefix)
            let hasVisibleSuffix = AnchorResolver.containsVisibleCharacter(anchor.suffix)

            // Priority 1: Exact full context (prefix + quote + suffix).
            if let resolution = AnchorResolver.classify(
                AnchorResolver.findExactMatches(
                    prefix: prefixUnits,
                    quote: quoteUnits,
                    suffix: suffixUnits,
                    in: haystackUnits,
                    nsString: nsString
                )
            ) {
                return resolution
            }

            // Build normalized view lazily only when exact full context had no match.
            let normalizedDoc = ensureNormalizedDoc(from: haystackUnits)
            let normalizedSpec: NormalizedAnchorSpec
            if let precomputedSpec {
                normalizedSpec = precomputedSpec
            } else {
                let computed = NormalizedAnchorSpec(
                    prefix: prefixUnits,
                    quote: quoteUnits,
                    suffix: suffixUnits
                )
                guard !computed.quote.isEmpty,
                      AnchorResolver.containsPattern(computed.quote, in: normalizedDoc.units)
                else {
                    return .missing
                }
                normalizedSpec = computed
            }

            // Priority 2: Whitespace/newline-normalized full context.
            if let resolution = AnchorResolver.classify(
                AnchorResolver.findNormalizedMatches(
                    prefix: normalizedSpec.prefix,
                    quote: normalizedSpec.quote,
                    suffix: normalizedSpec.suffix,
                    in: normalizedDoc,
                    nsString: nsString
                )
            ) {
                return resolution
            }

            // Priority 3: Exact single-side visible context (prefix+quote union quote+suffix).
            var exactQuotePresent: Bool?
            if hasPrefix && hasSuffix && (hasVisiblePrefix || hasVisibleSuffix) {
                let hasExact = AnchorResolver.containsPattern(quoteUnits, in: haystackUnits)
                exactQuotePresent = hasExact
                if hasExact {
                    var oneSideExact: [NSRange] = []
                    if hasVisiblePrefix {
                        oneSideExact.append(
                            contentsOf: AnchorResolver.findExactMatches(
                                prefix: prefixUnits,
                                quote: quoteUnits,
                                suffix: [],
                                in: haystackUnits,
                                nsString: nsString
                            )
                        )
                    }
                    if hasVisibleSuffix {
                        oneSideExact.append(
                            contentsOf: AnchorResolver.findExactMatches(
                                prefix: [],
                                quote: quoteUnits,
                                suffix: suffixUnits,
                                in: haystackUnits,
                                nsString: nsString
                            )
                        )
                    }
                    if let resolution = AnchorResolver.classify(AnchorResolver.deduplicatedBounded(oneSideExact)) {
                        return resolution
                    }
                }
            }

            // Priority 4: Normalized single-side visible context.
            let hasNormPrefix = !normalizedSpec.prefix.isEmpty
            let hasNormSuffix = !normalizedSpec.suffix.isEmpty
            if hasNormPrefix && hasNormSuffix {
                var oneSideNormalized: [NSRange] = []
                oneSideNormalized.append(
                    contentsOf: AnchorResolver.findNormalizedMatches(
                        prefix: normalizedSpec.prefix,
                        quote: normalizedSpec.quote,
                        suffix: [],
                        in: normalizedDoc,
                        nsString: nsString
                    )
                )
                oneSideNormalized.append(
                    contentsOf: AnchorResolver.findNormalizedMatches(
                        prefix: [],
                        quote: normalizedSpec.quote,
                        suffix: normalizedSpec.suffix,
                        in: normalizedDoc,
                        nsString: nsString
                    )
                )
                if let resolution = AnchorResolver.classify(AnchorResolver.deduplicatedBounded(oneSideNormalized)) {
                    return resolution
                }
            }

            // Priority 5: Exact quote only (skip if Priority 1 already searched bare quote or quote is proven absent).
            if (hasPrefix || hasSuffix) && exactQuotePresent != false {
                if let resolution = AnchorResolver.classify(
                    AnchorResolver.findExactMatches(
                        prefix: [],
                        quote: quoteUnits,
                        suffix: [],
                        in: haystackUnits,
                        nsString: nsString
                    )
                ) {
                    return resolution
                }
            }

            // Priority 6: Normalized quote only (skip if Priority 2 already searched bare normalized quote).
            if hasNormPrefix || hasNormSuffix {
                if let resolution = AnchorResolver.classify(
                    AnchorResolver.findNormalizedMatches(
                        prefix: [],
                        quote: normalizedSpec.quote,
                        suffix: [],
                        in: normalizedDoc,
                        nsString: nsString
                    )
                ) {
                    return resolution
                }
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

    private static func findExactMatches(
        prefix: [UInt16],
        quote: [UInt16],
        suffix: [UInt16],
        in haystack: [UInt16],
        nsString: NSString
    ) -> [NSRange] {
        var pattern: [UInt16] = []
        pattern.reserveCapacity(prefix.count + quote.count + suffix.count)
        pattern.append(contentsOf: prefix)
        pattern.append(contentsOf: quote)
        pattern.append(contentsOf: suffix)

        guard !pattern.isEmpty, pattern.count <= haystack.count else {
            return []
        }

        let limit = TextQuoteAnchor.maxAmbiguousMatches
        var results: [NSRange] = []
        var rawHits = 0

        searchKMP(pattern: pattern, in: haystack) { matchStart in
            rawHits += 1
            if rawHits > maxRawMatchSteps {
                return false
            }

            let matchEnd = matchStart + pattern.count
            let quoteStart = matchStart + prefix.count
            let quoteEnd = quoteStart + quote.count

            guard isValidBoundary(matchStart, in: nsString),
                  isValidBoundary(quoteStart, in: nsString),
                  isValidBoundary(quoteEnd, in: nsString),
                  isValidBoundary(matchEnd, in: nsString)
            else {
                return true
            }

            results.append(NSRange(location: quoteStart, length: quote.count))
            return results.count < limit
        }

        return results
    }

    private static func findNormalizedMatches(
        prefix: [UInt16],
        quote: [UInt16],
        suffix: [UInt16],
        in document: NormalizedText,
        nsString: NSString
    ) -> [NSRange] {
        var pattern: [UInt16] = []
        pattern.reserveCapacity(prefix.count + quote.count + suffix.count)
        pattern.append(contentsOf: prefix)
        pattern.append(contentsOf: quote)
        pattern.append(contentsOf: suffix)

        guard !pattern.isEmpty, pattern.count <= document.units.count else {
            return []
        }

        let limit = TextQuoteAnchor.maxAmbiguousMatches
        var results: [NSRange] = []
        var rawHits = 0

        searchKMP(pattern: pattern, in: document.units) { matchStart in
            rawHits += 1
            if rawHits > maxRawMatchSteps {
                return false
            }

            let matchEndIndex = matchStart + pattern.count - 1
            let quoteStartIndex = matchStart + prefix.count
            let quoteEndIndex = quoteStartIndex + quote.count - 1

            let origMatchStart = Int(document.origStart[matchStart])
            let origMatchEnd = Int(document.origEnd[matchEndIndex])
            let origQuoteStart = Int(document.origStart[quoteStartIndex])
            let origQuoteEnd = Int(document.origEnd[quoteEndIndex])

            guard origQuoteEnd > origQuoteStart,
                  isValidBoundary(origMatchStart, in: nsString),
                  isValidBoundary(origQuoteStart, in: nsString),
                  isValidBoundary(origQuoteEnd, in: nsString),
                  isValidBoundary(origMatchEnd, in: nsString)
            else {
                return true
            }

            let candidate = NSRange(location: origQuoteStart, length: origQuoteEnd - origQuoteStart)
            if results.last != candidate {
                results.append(candidate)
            }
            return results.count < limit
        }

        return results
    }

    private static func containsPattern(
        _ pattern: [UInt16],
        in haystack: [UInt16]
    ) -> Bool {
        var found = false
        searchKMP(pattern: pattern, in: haystack) { _ in
            found = true
            return false
        }
        return found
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

    private static func classify(_ matches: [NSRange]) -> AnchorResolution? {
        switch matches.count {
        case 0:
            return nil
        case 1:
            return .attached(matches[0])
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
