import Foundation

/// Source comparisons must preserve canonically equivalent spellings, including HTML identifiers.
package struct DiffSourceText: Hashable, Sendable {
    private let text: String

    package init(_ text: String) { self.text = text }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        SourceTextCodec.utf8BytesEqual(lhs.text, rhs.text)
    }

    package func hash(into hasher: inout Hasher) {
        var value = text
        value.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

// MARK: - Limits & Diagnostics

/// Safety and display bounds for `DocumentDiffEngine` to guarantee responsive diffing
/// even on large or adversarial Markdown and HTML documents.
public struct DocumentDiffLimits: Equatable, Hashable, Sendable {
    /// Maximum UTF-8 byte size per side before falling back to a bounded summary.
    public var maxInputBytes: Int
    /// Maximum number of lines per side before falling back to a bounded summary.
    public var maxLinesPerSide: Int
    /// Maximum Myers edit-distance budget across diff sub-windows.
    public var maxEditDistance: Int
    /// Maximum number of hunks returned in `DocumentDiffResult.hunks`.
    public var maxHunks: Int
    /// Maximum total displayed lines across all returned hunks.
    public var maxDisplayedLines: Int
    /// Number of unchanged context lines surrounding each hunk.
    public var contextLines: Int
    /// Maximum UTF-16 display length per line before clipping `DiffLine.displayText`.
    public var maxLineDisplayLength: Int
    /// Maximum UTF-16 line length eligible for intraline word/token highlighting.
    public var maxInlineDiffLineLength: Int
    /// Maximum byte excerpt inspected when generating a bounded large-file fallback preview.
    public var fallbackPreviewBytes: Int

    public init(
        maxInputBytes: Int = 2 * 1024 * 1024,
        maxLinesPerSide: Int = 50_000,
        maxEditDistance: Int = 2_000,
        maxHunks: Int = 300,
        maxDisplayedLines: Int = 6_000,
        contextLines: Int = 3,
        maxLineDisplayLength: Int = 4_000,
        maxInlineDiffLineLength: Int = 512,
        fallbackPreviewBytes: Int = 64 * 1024
    ) {
        self.maxInputBytes = max(1_024, maxInputBytes)
        self.maxLinesPerSide = max(100, maxLinesPerSide)
        self.maxEditDistance = max(64, maxEditDistance)
        self.maxHunks = max(1, maxHunks)
        self.maxDisplayedLines = max(20, maxDisplayedLines)
        self.contextLines = max(0, contextLines)
        self.maxLineDisplayLength = max(80, maxLineDisplayLength)
        self.maxInlineDiffLineLength = max(32, maxInlineDiffLineLength)
        self.fallbackPreviewBytes = max(1_024, fallbackPreviewBytes)
    }

    public static let `default` = DocumentDiffLimits()
}

/// Explains why a diff result was bounded or truncated.
public enum DiffTruncationReason: Equatable, Hashable, Sendable {
    case inputExceedsByteLimit(priorBytes: Int, currentBytes: Int, limitBytes: Int)
    case lineCountExceeded(priorLines: Int, currentLines: Int, limitLines: Int)
    case editComplexityLimitReached(budget: Int)
    case displayHunkLimitReached(totalHunks: Int, shownHunks: Int)
    case displayLineLimitReached(shownLines: Int, limitLines: Int)

    public var message: String {
        switch self {
        case .inputExceedsByteLimit(let priorBytes, let currentBytes, let limitBytes):
            let largestMB = String(format: "%.2f MiB", Double(max(priorBytes, currentBytes)) / (1024 * 1024))
            let limitMB = String(format: "%.2f MiB", Double(limitBytes) / (1024 * 1024))
            return "Document exceeds the \(limitMB) inline diff limit (\(largestMB)). Showing a bounded summary instead."
        case .lineCountExceeded(let priorLines, let currentLines, let limitLines):
            let largest = max(priorLines, currentLines)
            return "Document exceeds the \(limitLines)-line diff limit (\(largest)+ lines). Showing a bounded summary instead."
        case .editComplexityLimitReached:
            return "Changes between revisions are extensive; showing a bounded comparison to keep reading responsive."
        case .displayHunkLimitReached(let totalHunks, let shownHunks):
            return "Showing the first \(shownHunks) of \(totalHunks) changed sections to keep scrolling responsive."
        case .displayLineLimitReached(let shownLines, _):
            return "Showing the first \(shownLines) lines of the comparison to keep scrolling responsive."
        }
    }
}

// MARK: - Diff Data Models

public enum DiffLineKind: String, Codable, Equatable, Hashable, Sendable {
    case context
    case added
    case removed
}

/// A UTF-16 range inside `DiffLine.displayText` highlighting a changed token/word.
public struct DiffInlineSpan: Equatable, Hashable, Sendable {
    public let location: Int
    public let length: Int

    public var nsRange: NSRange {
        NSRange(location: location, length: length)
    }

    public init(location: Int, length: Int) {
        self.location = max(0, location)
        self.length = max(0, length)
    }
}

public struct DiffLine: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let kind: DiffLineKind
    public let priorLineNumber: Int?
    public let currentLineNumber: Int?
    public let text: String
    public let displayText: String
    public let isClipped: Bool
    public let priorUTF16Offset: Int?
    public let currentUTF16Offset: Int?
    public let inlineHighlights: [DiffInlineSpan]

    public init(
        id: String,
        kind: DiffLineKind,
        priorLineNumber: Int?,
        currentLineNumber: Int?,
        text: String,
        displayText: String,
        isClipped: Bool = false,
        priorUTF16Offset: Int? = nil,
        currentUTF16Offset: Int? = nil,
        inlineHighlights: [DiffInlineSpan] = []
    ) {
        self.id = id
        self.kind = kind
        self.priorLineNumber = priorLineNumber
        self.currentLineNumber = currentLineNumber
        self.text = text
        self.displayText = displayText
        self.isClipped = isClipped
        self.priorUTF16Offset = priorUTF16Offset
        self.currentUTF16Offset = currentUTF16Offset
        self.inlineHighlights = inlineHighlights
    }
}

public struct DiffHunk: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let index: Int
    public let priorStartLine: Int
    public let priorLineCount: Int
    public let currentStartLine: Int
    public let currentLineCount: Int
    public let sectionHeading: String?
    public let lines: [DiffLine]
    public let addedCount: Int
    public let removedCount: Int

    public var headerRangeLabel: String {
        "@@ -\(priorStartLine),\(priorLineCount) +\(currentStartLine),\(currentLineCount) @@"
    }

    /// Best current-document UTF-16 offset for jumping to this hunk in the reader.
    public var jumpTargetCurrentUTF16Offset: Int? {
        if let firstChanged = lines.first(where: { $0.kind == .added && $0.currentUTF16Offset != nil }) {
            return firstChanged.currentUTF16Offset
        }
        return lines.first(where: { $0.currentUTF16Offset != nil })?.currentUTF16Offset
    }

    /// Best current-document 1-based line number for jumping to this hunk.
    public var jumpTargetCurrentLineNumber: Int {
        if let firstChanged = lines.first(where: { $0.kind == .added && $0.currentLineNumber != nil }),
           let lineNum = firstChanged.currentLineNumber {
            return lineNum
        }
        return lines.first(where: { $0.currentLineNumber != nil })?.currentLineNumber ?? max(1, currentStartLine)
    }

    public init(
        id: String,
        index: Int,
        priorStartLine: Int,
        priorLineCount: Int,
        currentStartLine: Int,
        currentLineCount: Int,
        sectionHeading: String?,
        lines: [DiffLine],
        addedCount: Int,
        removedCount: Int
    ) {
        self.id = id
        self.index = index
        self.priorStartLine = priorStartLine
        self.priorLineCount = priorLineCount
        self.currentStartLine = currentStartLine
        self.currentLineCount = currentLineCount
        self.sectionHeading = sectionHeading
        self.lines = lines
        self.addedCount = addedCount
        self.removedCount = removedCount
    }
}

public struct DocumentChangeSummary: Equatable, Hashable, Sendable {
    public let priorBytes: Int
    public let currentBytes: Int
    public let priorLineCount: Int
    public let currentLineCount: Int
    public let addedLines: Int
    public let removedLines: Int
    public let totalHunks: Int
    public let displayedHunks: Int
    public let omittedHunks: Int
    public let changedSections: [String]
    public let hasChanges: Bool
    public let hasLineEndingOnlyChanges: Bool

    public var byteDelta: Int {
        currentBytes - priorBytes
    }

    public init(
        priorBytes: Int,
        currentBytes: Int,
        priorLineCount: Int,
        currentLineCount: Int,
        addedLines: Int,
        removedLines: Int,
        totalHunks: Int,
        displayedHunks: Int,
        omittedHunks: Int,
        changedSections: [String],
        hasChanges: Bool,
        hasLineEndingOnlyChanges: Bool
    ) {
        self.priorBytes = priorBytes
        self.currentBytes = currentBytes
        self.priorLineCount = priorLineCount
        self.currentLineCount = currentLineCount
        self.addedLines = addedLines
        self.removedLines = removedLines
        self.totalHunks = totalHunks
        self.displayedHunks = displayedHunks
        self.omittedHunks = omittedHunks
        self.changedSections = changedSections
        self.hasChanges = hasChanges
        self.hasLineEndingOnlyChanges = hasLineEndingOnlyChanges
    }
}

public struct DocumentDiffResult: Equatable, Sendable {
    public let format: DocumentFormat
    public let hunks: [DiffHunk]
    public let summary: DocumentChangeSummary
    public let isTruncated: Bool
    public let truncationReason: DiffTruncationReason?
    public let isBoundedFallback: Bool
    public let fallbackMessage: String?

    public init(
        format: DocumentFormat,
        hunks: [DiffHunk],
        summary: DocumentChangeSummary,
        isTruncated: Bool,
        truncationReason: DiffTruncationReason?,
        isBoundedFallback: Bool,
        fallbackMessage: String?
    ) {
        self.format = format
        self.hunks = hunks
        self.summary = summary
        self.isTruncated = isTruncated
        self.truncationReason = truncationReason
        self.isBoundedFallback = isBoundedFallback
        self.fallbackMessage = fallbackMessage
    }
}

/// Line-level correspondence between prior and current text, used for coordinate projection
/// during reading anchor relocation.
public struct LineCorrespondence: Equatable, Sendable {
    /// For each 0-based prior line index, its exact matching 0-based current line index if unchanged.
    public let priorToCurrentExact: [Int?]
    /// For each 0-based prior line index, its projected 0-based current line index (even if deleted).
    public let priorToCurrentProjected: [Int]
    public let priorLineCount: Int
    public let currentLineCount: Int
    public let wasBounded: Bool

    public init(
        priorToCurrentExact: [Int?],
        priorToCurrentProjected: [Int],
        priorLineCount: Int,
        currentLineCount: Int,
        wasBounded: Bool
    ) {
        self.priorToCurrentExact = priorToCurrentExact
        self.priorToCurrentProjected = priorToCurrentProjected
        self.priorLineCount = priorLineCount
        self.currentLineCount = currentLineCount
        self.wasBounded = wasBounded
    }

    /// Returns the exact matching current line index if unchanged.
    public func exactCurrentLine(forPriorLine priorLine: Int) -> Int? {
        guard priorToCurrentExact.indices.contains(priorLine) else { return nil }
        return priorToCurrentExact[priorLine]
    }

    /// Returns the projected current line index (clamped to valid range when `currentLineCount > 0`).
    public func projectedCurrentLine(forPriorLine priorLine: Int) -> Int {
        guard currentLineCount > 0 else { return 0 }
        guard !priorToCurrentProjected.isEmpty else {
            return min(max(0, priorLine), currentLineCount - 1)
        }
        let clampedPrior = min(max(0, priorLine), priorToCurrentProjected.count - 1)
        return min(max(0, priorToCurrentProjected[clampedPrior]), currentLineCount - 1)
    }
}

// MARK: - DocumentDiffEngine

/// Bounded, performant diff engine for comparing Markdown and HTML source revisions.
/// Combines prefix/suffix trimming, Patience unique-line anchoring, and bounded Myers shortest edit scripts
/// so normal edits produce clean human-readable hunks while huge or adversarial inputs never stall.
public enum DocumentDiffEngine {
    enum EditOp: Equatable {
        case equal(prior: Int, current: Int)
        case delete(prior: Int)
        case insert(current: Int)
    }

    /// Computes a bounded changes-since-last-read diff between `prior` and `current` source text.
    public static func diff(
        prior: String,
        current: String,
        format: DocumentFormat = .markdown,
        limits: DocumentDiffLimits = .default
    ) -> DocumentDiffResult {
        diff(prior: prior, current: current, format: format, limits: limits, checkCancellation: {})
    }

    /// Cancellation throws through all stages so partial edits never become a result.
    public static func diff(
        prior: String,
        current: String,
        format: DocumentFormat = .markdown,
        limits: DocumentDiffLimits = .default,
        checkCancellation: () throws -> Void
    ) rethrows -> DocumentDiffResult {
        try compare(prior: prior, current: current, format: format, limits: limits,
                    priorCut: false, currentCut: false, checkCancellation: checkCancellation)
    }

    private static func compare(
        prior: String, current: String, format: DocumentFormat, limits: DocumentDiffLimits,
        priorCut: Bool, currentCut: Bool, checkCancellation: () throws -> Void
    ) rethrows -> DocumentDiffResult {
        try checkCancellation()
        let priorBytes = prior.utf8.count
        let currentBytes = current.utf8.count

        // Fast path: byte-for-byte identical
        if SourceTextCodec.utf8BytesEqual(prior, current) {
            let lineCount = quickLineCount(prior, maxCount: limits.maxLinesPerSide)
            let summary = DocumentChangeSummary(
                priorBytes: priorBytes,
                currentBytes: currentBytes,
                priorLineCount: lineCount,
                currentLineCount: lineCount,
                addedLines: 0,
                removedLines: 0,
                totalHunks: 0,
                displayedHunks: 0,
                omittedHunks: 0,
                changedSections: [],
                hasChanges: false,
                hasLineEndingOnlyChanges: false
            )
            return DocumentDiffResult(
                format: format,
                hunks: [],
                summary: summary,
                isTruncated: false,
                truncationReason: nil,
                isBoundedFallback: false,
                fallbackMessage: nil
            )
        }

        // 1. Byte size guard BEFORE splitting or allocating line arrays
        if priorBytes > limits.maxInputBytes || currentBytes > limits.maxInputBytes {
            let reason = DiffTruncationReason.inputExceedsByteLimit(
                priorBytes: priorBytes,
                currentBytes: currentBytes,
                limitBytes: limits.maxInputBytes
            )
            return try makeBoundedFallbackResult(
                prior: prior,
                current: current,
                priorBytes: priorBytes,
                currentBytes: currentBytes,
                format: format,
                limits: limits,
                reason: reason,
                checkCancellation: checkCancellation
            )
        }

        // 2. Bounded line splitting
        let (priorLines, priorExceeded) = UTF16TextUtilities.splitLines(prior, maxLines: limits.maxLinesPerSide)
        try checkCancellation()
        let (currentLines, currentExceeded) = UTF16TextUtilities.splitLines(current, maxLines: limits.maxLinesPerSide)

        try checkCancellation()
        if priorExceeded || currentExceeded {
            let reason = DiffTruncationReason.lineCountExceeded(
                priorLines: priorLines.count,
                currentLines: currentLines.count,
                limitLines: limits.maxLinesPerSide
            )
            return try makeBoundedFallbackResult(
                prior: prior,
                current: current,
                priorBytes: priorBytes,
                currentBytes: currentBytes,
                format: format,
                limits: limits,
                reason: reason,
                knownPriorLines: priorLines.count,
                knownCurrentLines: currentLines.count,
                checkCancellation: checkCancellation
            )
        }

        // 3. Intern lines to Int IDs and compute bounded edit script
        // Matching backward from an artificial cutoff can shift an unmatched
        // repeated row from the omitted tail into the middle of a real edit.
        let allowSuffix = !priorCut && !currentCut
        let (priorIDs, currentIDs) = internLineIDs(
            priorLines: priorLines, currentLines: currentLines, allowSuffix: allowSuffix, key: DiffSourceText.init
        )
        try checkCancellation()
        let (script, hitEditBudget) = try computeEditOperations(
            priorIDs: priorIDs,
            currentIDs: currentIDs,
            maxEditBudget: limits.maxEditDistance,
            allowSuffix: allowSuffix,
            checkCancellation: checkCancellation
        )

        // A preview boundary is not EOF. After the last shared line, only pair
        // replacements when the other side might still contain the trailing rows.
        let ops: [EditOp]
        if priorCut || currentCut {
            var priorStart = 0
            var currentStart = 0
            for op in script.reversed() {
                if case .equal(let p, let c) = op {
                    priorStart = p + 1
                    currentStart = c + 1
                    break
                }
            }
            let pairs = min(priorLines.count - priorStart, currentLines.count - currentStart)
            ops = script.filter { op in
                switch op {
                case .equal: true
                case .delete(let p): !currentCut || p < priorStart + pairs
                case .insert(let c): !priorCut || c < currentStart + pairs
                }
            }
        } else {
            ops = script
        }

        var totalAdded = 0
        var totalRemoved = 0
        for op in ops {
            switch op {
            case .equal: break
            case .delete: totalRemoved += 1
            case .insert: totalAdded += 1
            }
        }

        // Handle line-ending-only changes (CRLF <-> LF) cleanly without noisy diffs
        if totalAdded == 0 && totalRemoved == 0 {
            let summary = DocumentChangeSummary(
                priorBytes: priorBytes,
                currentBytes: currentBytes,
                priorLineCount: priorLines.count,
                currentLineCount: currentLines.count,
                addedLines: 0,
                removedLines: 0,
                totalHunks: 0,
                displayedHunks: 0,
                omittedHunks: 0,
                changedSections: [],
                hasChanges: true,
                hasLineEndingOnlyChanges: true
            )
            return DocumentDiffResult(
                format: format,
                hunks: [],
                summary: summary,
                isTruncated: false,
                truncationReason: nil,
                isBoundedFallback: false,
                fallbackMessage: "Only line breaks changed. The text on each line is the same."
            )
        }

        try checkCancellation()
        // 4. Extract headings for section context headers on each hunk
        let currentHeadings: [AnchorHeadingEntry]
        switch format {
        case .markdown:
            currentHeadings = SourceHeadingExtractor.extractMarkdownHeadings(from: current)
        case .html:
            currentHeadings = SourceHeadingExtractor.extractHTMLHeadings(from: current)
        }

        try checkCancellation()
        // 5. Group edit operations into context-bounded hunks with display caps
        let grouping = try buildHunks(
            ops: ops,
            priorLines: priorLines,
            currentLines: currentLines,
            currentHeadings: currentHeadings,
            limits: limits,
            checkCancellation: checkCancellation
        )

        try checkCancellation()
        let truncationReason: DiffTruncationReason?
        if hitEditBudget {
            truncationReason = .editComplexityLimitReached(budget: limits.maxEditDistance)
        } else {
            truncationReason = grouping.truncationReason
        }
        let isTruncated = truncationReason != nil

        let summary = DocumentChangeSummary(
            priorBytes: priorBytes,
            currentBytes: currentBytes,
            priorLineCount: priorLines.count,
            currentLineCount: currentLines.count,
            addedLines: totalAdded,
            removedLines: totalRemoved,
            totalHunks: grouping.totalHunks,
            displayedHunks: grouping.hunks.count,
            omittedHunks: max(0, grouping.totalHunks - grouping.hunks.count),
            changedSections: grouping.changedSections,
            hasChanges: true,
            hasLineEndingOnlyChanges: false
        )

        return DocumentDiffResult(
            format: format,
            hunks: grouping.hunks,
            summary: summary,
            isTruncated: isTruncated,
            truncationReason: truncationReason,
            isBoundedFallback: false,
            fallbackMessage: truncationReason?.message
        )
    }

    /// Computes a fast, bounded line correspondence map between `priorLines` and `currentLines`
    /// for projecting reading anchors across external edits.
    public static func computeLineCorrespondence(
        priorLines: [UTF16TextUtilities.LineEntry],
        currentLines: [UTF16TextUtilities.LineEntry],
        maxEditBudget: Int = 2_000
    ) -> LineCorrespondence {
        guard !priorLines.isEmpty else {
            return LineCorrespondence(
                priorToCurrentExact: [],
                priorToCurrentProjected: [],
                priorLineCount: 0,
                currentLineCount: currentLines.count,
                wasBounded: false
            )
        }
        guard !currentLines.isEmpty else {
            return LineCorrespondence(
                priorToCurrentExact: Array(repeating: nil, count: priorLines.count),
                priorToCurrentProjected: Array(repeating: 0, count: priorLines.count),
                priorLineCount: priorLines.count,
                currentLineCount: 0,
                wasBounded: false
            )
        }

        // Reading anchors still follow canonically equivalent text.
        let (priorIDs, currentIDs) = internLineIDs(priorLines: priorLines, currentLines: currentLines, key: { $0 })
        let (ops, hitBudget) = computeEditOperations(
            priorIDs: priorIDs,
            currentIDs: currentIDs,
            maxEditBudget: maxEditBudget
        )

        var exact = [Int?](repeating: nil, count: priorLines.count)
        var projected = [Int](repeating: 0, count: priorLines.count)
        var currentCursor = 0

        for op in ops {
            switch op {
            case .equal(let p, let c):
                exact[p] = c
                projected[p] = c
                currentCursor = c + 1
            case .delete(let p):
                projected[p] = min(currentCursor, max(0, currentLines.count - 1))
            case .insert(let c):
                currentCursor = c + 1
            }
        }

        return LineCorrespondence(
            priorToCurrentExact: exact,
            priorToCurrentProjected: projected,
            priorLineCount: priorLines.count,
            currentLineCount: currentLines.count,
            wasBounded: hitBudget
        )
    }

    // MARK: - Core Patience + Bounded Myers Algorithm

    private static func internLineIDs<Key: Hashable>(
        priorLines: [UTF16TextUtilities.LineEntry],
        currentLines: [UTF16TextUtilities.LineEntry],
        allowSuffix: Bool = true,
        key: (String) -> Key
    ) -> ([Int], [Int]) {
        // Avoid hashing unchanged text, especially expensive for non-ASCII lines.
        let (prefix, suffix) = commonEdges(priorCount: priorLines.count, currentCount: currentLines.count, allowSuffix: allowSuffix) {
            key(priorLines[$0].text) == key(currentLines[$1].text)
        }
        var table: [Key: Int] = [:]
        table.reserveCapacity(max(priorLines.count, currentLines.count) - prefix - suffix)

        func intern(_ lines: [UTF16TextUtilities.LineEntry]) -> [Int] {
            // Keep original indices. The edit search trims the matching -1 edges
            // before looking for anchors, and all interior IDs are nonnegative.
            var ids = [Int](repeating: -1, count: lines.count)
            for index in prefix..<(lines.count - suffix) {
                let text = key(lines[index].text)
                if let existing = table[text] {
                    ids[index] = existing
                } else {
                    let id = table.count
                    table[text] = id
                    ids[index] = id
                }
            }
            return ids
        }

        return (intern(priorLines), intern(currentLines))
    }

    private static func commonEdges(
        priorCount: Int,
        currentCount: Int,
        allowSuffix: Bool,
        matches: (Int, Int) -> Bool
    ) -> (prefix: Int, suffix: Int) {
        let shorter = min(priorCount, currentCount)
        var prefix = 0
        while prefix < shorter && matches(prefix, prefix) {
            prefix += 1
        }
        var suffix = 0
        while allowSuffix && suffix < shorter - prefix && matches(priorCount - 1 - suffix, currentCount - 1 - suffix) {
            suffix += 1
        }
        return (prefix, suffix)
    }

    static func computeEditOperations(
        priorIDs: [Int],
        currentIDs: [Int],
        maxEditBudget: Int
    ) -> (ops: [EditOp], hitBudget: Bool) {
        computeEditOperations(priorIDs: priorIDs, currentIDs: currentIDs, maxEditBudget: maxEditBudget, checkCancellation: {})
    }

    static func computeEditOperations(
        priorIDs: [Int],
        currentIDs: [Int],
        maxEditBudget: Int,
        allowSuffix: Bool = true,
        checkCancellation: () throws -> Void
    ) rethrows -> (ops: [EditOp], hitBudget: Bool) {
        let priorCount = priorIDs.count
        let currentCount = currentIDs.count

        let (prefix, suffix) = commonEdges(priorCount: priorCount, currentCount: currentCount, allowSuffix: allowSuffix) {
            priorIDs[$0] == currentIDs[$1]
        }

        var ops: [EditOp] = []
        ops.reserveCapacity(max(priorCount, currentCount) + 16)

        for i in 0..<prefix {
            ops.append(.equal(prior: i, current: i))
        }

        let midPriorStart = prefix
        let midPriorEnd = priorCount - suffix
        let midCurrentStart = prefix
        let midCurrentEnd = currentCount - suffix

        var remainingBudget = max(64, maxEditBudget)
        var hitBudget = false

        if midPriorStart < midPriorEnd || midCurrentStart < midCurrentEnd {
            let anchors = findUniqueAnchors(
                priorIDs: priorIDs,
                priorRange: midPriorStart..<midPriorEnd,
                currentIDs: currentIDs,
                currentRange: midCurrentStart..<midCurrentEnd
            )

            var pCursor = midPriorStart
            var cCursor = midCurrentStart

            for anchor in anchors {
                try checkCancellation()
                if pCursor < anchor.prior || cCursor < anchor.current {
                    let gapHit = try appendMyersGap(
                        priorIDs: priorIDs,
                        pStart: pCursor,
                        pEnd: anchor.prior,
                        currentIDs: currentIDs,
                        cStart: cCursor,
                        cEnd: anchor.current,
                        remainingBudget: &remainingBudget,
                        into: &ops,
                        checkCancellation: checkCancellation
                    )
                    if gapHit { hitBudget = true }
                }
                ops.append(.equal(prior: anchor.prior, current: anchor.current))
                pCursor = anchor.prior + 1
                cCursor = anchor.current + 1
            }

            if pCursor < midPriorEnd || cCursor < midCurrentEnd {
                let tailStart = ops.count
                let tailHit = try appendMyersGap(
                    priorIDs: priorIDs,
                    pStart: pCursor,
                    pEnd: midPriorEnd,
                    currentIDs: currentIDs,
                    cStart: cCursor,
                    cEnd: midCurrentEnd,
                    allowSuffix: allowSuffix,
                    remainingBudget: &remainingBudget,
                    into: &ops,
                    checkCancellation: checkCancellation
                )
                if tailHit {
                    hitBudget = true
                    // A coarse delete/insert fallback cannot distinguish genuine
                    // edits from rows pushed past a preview cutoff.
                    if !allowSuffix { ops.removeSubrange(tailStart...) }
                }
            }
        }

        for offset in 0..<suffix {
            ops.append(
                .equal(
                    prior: priorCount - suffix + offset,
                    current: currentCount - suffix + offset
                )
            )
        }

        return (ops, hitBudget)
    }

    private struct UniqueAnchor {
        let prior: Int
        let current: Int
    }

    /// Finds unique-line anchors using Patience LIS so scattered edits across large files split
    /// into tiny independent sub-windows with semantically clean alignment.
    private static func findUniqueAnchors(
        priorIDs: [Int],
        priorRange: Range<Int>,
        currentIDs: [Int],
        currentRange: Range<Int>
    ) -> [UniqueAnchor] {
        guard !priorRange.isEmpty, !currentRange.isEmpty else { return [] }

        var priorPos: [Int: Int] = [:]
        priorPos.reserveCapacity(priorRange.count)
        for idx in priorRange {
            let id = priorIDs[idx]
            if priorPos[id] == nil {
                priorPos[id] = idx
            } else {
                priorPos[id] = -1 // duplicate
            }
        }

        var currentPos: [Int: Int] = [:]
        currentPos.reserveCapacity(currentRange.count)
        for idx in currentRange {
            let id = currentIDs[idx]
            if currentPos[id] == nil {
                currentPos[id] = idx
            } else {
                currentPos[id] = -1 // duplicate
            }
        }

        var candidates: [UniqueAnchor] = []
        for idx in priorRange {
            let id = priorIDs[idx]
            if let p = priorPos[id], p >= 0, let c = currentPos[id], c >= 0 {
                candidates.append(UniqueAnchor(prior: p, current: c))
            }
        }
        guard candidates.count > 1 else { return candidates }

        // Longest Increasing Subsequence over candidates.current in O(K log K)
        var tailIndices: [Int] = []
        tailIndices.reserveCapacity(candidates.count)
        var predecessor = [Int](repeating: -1, count: candidates.count)

        for i in 0..<candidates.count {
            let target = candidates[i].current
            var lo = 0
            var hi = tailIndices.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if candidates[tailIndices[mid]].current < target {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            if lo > 0 {
                predecessor[i] = tailIndices[lo - 1]
            }
            if lo == tailIndices.count {
                tailIndices.append(i)
            } else {
                tailIndices[lo] = i
            }
        }

        var lis: [UniqueAnchor] = []
        lis.reserveCapacity(tailIndices.count)
        var k = tailIndices.last ?? -1
        while k >= 0 {
            lis.append(candidates[k])
            k = predecessor[k]
        }
        lis.reverse()
        return lis
    }

    /// Runs a strictly bounded Myers shortest-edit-script on a single gap.
    /// Falls back to a clean delete+insert block if the edit budget is exceeded.
    private static func appendMyersGap(
        priorIDs: [Int],
        pStart: Int,
        pEnd: Int,
        currentIDs: [Int],
        cStart: Int,
        cEnd: Int,
        allowSuffix: Bool = true,
        remainingBudget: inout Int,
        into ops: inout [EditOp],
        checkCancellation: () throws -> Void
    ) rethrows -> Bool {
        let n = pEnd - pStart
        let m = cEnd - cStart

        // Trim local common prefix/suffix inside gap
        var localPrefix = 0
        let localMin = min(n, m)
        while localPrefix < localMin && priorIDs[pStart + localPrefix] == currentIDs[cStart + localPrefix] {
            ops.append(.equal(prior: pStart + localPrefix, current: cStart + localPrefix))
            localPrefix += 1
        }

        var localSuffix = 0
        let remMin = localMin - localPrefix
        while allowSuffix && localSuffix < remMin
            && priorIDs[pEnd - 1 - localSuffix] == currentIDs[cEnd - 1 - localSuffix] {
            localSuffix += 1
        }

        let subPStart = pStart + localPrefix
        let subPEnd = pEnd - localSuffix
        let subCStart = cStart + localPrefix
        let subCEnd = cEnd - localSuffix
        let subN = subPEnd - subPStart
        let subM = subCEnd - subCStart

        var hitBudget = false

        if subN == 0 {
            for c in subCStart..<subCEnd {
                ops.append(.insert(current: c))
            }
        } else if subM == 0 {
            for p in subPStart..<subPEnd {
                ops.append(.delete(prior: p))
            }
        } else {
            // Hard cap per-window Myers depth so trace memory stays tiny (< ~16 MB worst case)
            let maxD = min(subN + subM, min(remainingBudget, 2_000))
            if maxD <= 0 {
                for p in subPStart..<subPEnd { ops.append(.delete(prior: p)) }
                for c in subCStart..<subCEnd { ops.append(.insert(current: c)) }
                hitBudget = true
            } else if let (subOps, usedD) = try runBoundedMyers(
                a: priorIDs,
                aStart: subPStart,
                n: subN,
                b: currentIDs,
                bStart: subCStart,
                m: subM,
                maxD: maxD,
                checkCancellation: checkCancellation
            ) {
                remainingBudget = max(0, remainingBudget - usedD)
                ops.append(contentsOf: subOps)
            } else {
                remainingBudget = 0
                for p in subPStart..<subPEnd { ops.append(.delete(prior: p)) }
                for c in subCStart..<subCEnd { ops.append(.insert(current: c)) }
                hitBudget = true
            }
        }

        for offset in 0..<localSuffix {
            ops.append(
                .equal(
                    prior: pEnd - localSuffix + offset,
                    current: cEnd - localSuffix + offset
                )
            )
        }

        return hitBudget
    }

    private static func runBoundedMyers(
        a: [Int],
        aStart: Int,
        n: Int,
        b: [Int],
        bStart: Int,
        m: Int,
        maxD: Int,
        checkCancellation: () throws -> Void
    ) rethrows -> (ops: [EditOp], usedD: Int)? {
        let offset = maxD
        var v = [Int32](repeating: 0, count: 2 * maxD + 1)
        // trace[d] stores the v-slice from step d-1 (for d >= 1), of length 2*(d-1) + 1.
        var trace: [[Int32]] = []
        trace.reserveCapacity(min(maxD + 1, 128))

        var foundD: Int?

        outer: for d in 0...maxD {
            if d.isMultiple(of: 16) { try checkCancellation() }
            if d > 0 {
                let prevRadius = d - 1
                let slice = Array(v[(offset - prevRadius)...(offset + prevRadius)])
                trace.append(slice)
            } else {
                trace.append([])
            }

            var k = -d
            while k <= d {
                let goDown: Bool
                if k == -d {
                    goDown = true
                } else if k == d {
                    goDown = false
                } else {
                    goDown = v[offset + k - 1] < v[offset + k + 1]
                }

                var x: Int
                if goDown {
                    x = Int(v[offset + k + 1])
                } else {
                    x = Int(v[offset + k - 1]) + 1
                }
                var y = x - k

                while x < n && y < m && a[aStart + x] == b[bStart + y] {
                    x += 1
                    y += 1
                }

                v[offset + k] = Int32(x)

                if x >= n && y >= m {
                    foundD = d
                    break outer
                }
                k += 2
            }
        }

        guard let finalD = foundD else {
            return nil
        }

        // Backtrack to reconstruct exact edit operations
        var reversedOps: [EditOp] = []
        reversedOps.reserveCapacity(n + m)
        var x = n
        var y = m

        if finalD > 0 {
            for d in stride(from: finalD, through: 1, by: -1) {
                let prevV = trace[d]
                let prevRadius = d - 1
                let k = x - y

                let prevK: Int
                if k == -d {
                    prevK = k + 1
                } else if k == d {
                    prevK = k - 1
                } else if prevV[(k - 1) + prevRadius] < prevV[(k + 1) + prevRadius] {
                    prevK = k + 1
                } else {
                    prevK = k - 1
                }

                let prevX = Int(prevV[prevK + prevRadius])
                let prevY = prevX - prevK

                while x > prevX && y > prevY {
                    reversedOps.append(.equal(prior: aStart + x - 1, current: bStart + y - 1))
                    x -= 1
                    y -= 1
                }

                if x == prevX {
                    reversedOps.append(.insert(current: bStart + prevY))
                    y = prevY
                } else {
                    reversedOps.append(.delete(prior: aStart + prevX))
                    x = prevX
                }
            }
        }

        while x > 0 && y > 0 {
            reversedOps.append(.equal(prior: aStart + x - 1, current: bStart + y - 1))
            x -= 1
            y -= 1
        }

        reversedOps.reverse()
        return (reversedOps, finalD)
    }

    // MARK: - Hunk Grouping & Intraline Highlights

    private struct HunkGroupingResult {
        let hunks: [DiffHunk]
        let totalHunks: Int
        let changedSections: [String]
        let truncationReason: DiffTruncationReason?
    }

    private static func buildHunks(
        ops: [EditOp],
        priorLines: [UTF16TextUtilities.LineEntry],
        currentLines: [UTF16TextUtilities.LineEntry],
        currentHeadings: [AnchorHeadingEntry],
        limits: DocumentDiffLimits,
        checkCancellation: () throws -> Void
    ) rethrows -> HunkGroupingResult {
        // Identify changed op index ranges, expanding each by contextLines and merging overlapping windows.
        var rawRanges: [Range<Int>] = []
        var idx = 0
        while idx < ops.count {
            if case .equal = ops[idx] {
                idx += 1
                continue
            }
            let changeStart = idx
            while idx < ops.count {
                if case .equal = ops[idx] { break }
                idx += 1
            }
            let changeEnd = idx
            // Reserve room for the first edit when its leading context alone
            // would consume the entire display. Keep later hunk grouping intact.
            let leadingContext: Int
            if rawRanges.isEmpty && min(changeStart, limits.contextLines) >= limits.maxDisplayedLines {
                leadingContext = max(0, limits.maxDisplayedLines - (changeEnd - changeStart))
            } else {
                leadingContext = limits.contextLines
            }
            let expandedStart = max(0, changeStart - leadingContext)
            let expandedEnd = changeEnd + min(ops.count - changeEnd, limits.contextLines)
            if let last = rawRanges.last, expandedStart <= last.upperBound {
                rawRanges[rawRanges.count - 1] = last.lowerBound..<max(last.upperBound, expandedEnd)
            } else {
                rawRanges.append(expandedStart..<expandedEnd)
            }
        }

        let totalHunks = rawRanges.count
        var hunks: [DiffHunk] = []
        var changedSections: [String] = []
        var seenSections: Set<String> = []
        var displayedLineCount = 0
        var truncationReason: DiffTruncationReason?

        for (hunkIndex, opRange) in rawRanges.enumerated() {
            try checkCancellation()
            // Track changed section heading across all hunks for accurate summary
            let sectionTitle = findSectionHeading(
                for: opRange,
                ops: ops,
                currentLines: currentLines,
                currentHeadings: currentHeadings
            )
            if let sectionTitle, !sectionTitle.isEmpty, seenSections.insert(sectionTitle).inserted {
                changedSections.append(sectionTitle)
            }

            guard truncationReason == nil else { continue }
            if hunks.count >= limits.maxHunks {
                truncationReason = .displayHunkLimitReached(totalHunks: totalHunks, shownHunks: hunks.count)
                continue
            }

            let remainingLineBudget = limits.maxDisplayedLines - displayedLineCount
            let sliceEnd = opRange.lowerBound + min(opRange.count, remainingLineBudget)
            let slice = Array(ops[opRange.lowerBound..<sliceEnd])
            if sliceEnd < opRange.upperBound {
                let hasEdit = slice.contains { op in
                    if case .equal = op { return false }
                    return true
                }
                truncationReason = .displayLineLimitReached(
                    shownLines: hasEdit ? limits.maxDisplayedLines : displayedLineCount,
                    limitLines: limits.maxDisplayedLines
                )
                guard hasEdit else { continue }
            }

            let builtLines = try buildDiffLines(
                from: slice,
                hunkIndex: hunkIndex,
                priorLines: priorLines,
                currentLines: currentLines,
                limits: limits,
                checkCancellation: checkCancellation
            )

            let priorNums = builtLines.compactMap(\.priorLineNumber)
            let currentNums = builtLines.compactMap(\.currentLineNumber)
            // A zero-context change starts just after an equal row or at BOF.
            let priorAnchor: Int
            let currentAnchor: Int
            if opRange.lowerBound > 0, case .equal(let p, let c) = ops[opRange.lowerBound - 1] {
                priorAnchor = p + 1
                currentAnchor = c + 1
            } else {
                priorAnchor = 0
                currentAnchor = 0
            }
            let priorStart = priorNums.first ?? priorAnchor
            let priorCount = priorNums.count
            let currentStart = currentNums.first ?? currentAnchor
            let currentCount = currentNums.count
            let addedCount = builtLines.reduce(0) { $0 + ($1.kind == .added ? 1 : 0) }
            let removedCount = builtLines.reduce(0) { $0 + ($1.kind == .removed ? 1 : 0) }

            hunks.append(
                DiffHunk(
                    id: "hunk-\(hunkIndex)-\(priorStart)-\(currentStart)",
                    index: hunkIndex,
                    priorStartLine: priorStart,
                    priorLineCount: priorCount,
                    currentStartLine: currentStart,
                    currentLineCount: currentCount,
                    sectionHeading: sectionTitle,
                    lines: builtLines,
                    addedCount: addedCount,
                    removedCount: removedCount
                )
            )
            displayedLineCount += builtLines.count
        }

        return HunkGroupingResult(
            hunks: hunks,
            totalHunks: totalHunks,
            changedSections: changedSections,
            truncationReason: truncationReason
        )
    }

    private static func findSectionHeading(
        for opRange: Range<Int>,
        ops: [EditOp],
        currentLines: [UTF16TextUtilities.LineEntry],
        currentHeadings: [AnchorHeadingEntry]
    ) -> String? {
        guard !currentHeadings.isEmpty else { return nil }

        // Prefer the first inserted line in the hunk; otherwise use the current line immediately
        // adjoining the first deletion (so indented headings on the line before a change still match).
        var firstInsertIndex: Int?
        var deleteAnchorCurrentIndex: Int?
        var lastSeenCurrentIndex: Int?
        var sawDelete = false

        for i in opRange {
            switch ops[i] {
            case .insert(let c):
                if firstInsertIndex == nil {
                    firstInsertIndex = c
                }
            case .delete:
                sawDelete = true
                if deleteAnchorCurrentIndex == nil, let lastSeenCurrentIndex {
                    deleteAnchorCurrentIndex = lastSeenCurrentIndex
                }
            case .equal(_, let c):
                if sawDelete && deleteAnchorCurrentIndex == nil {
                    deleteAnchorCurrentIndex = c
                }
                lastSeenCurrentIndex = c
            }
            if firstInsertIndex != nil { break }
        }

        guard let lineIdx = firstInsertIndex ?? deleteAnchorCurrentIndex ?? lastSeenCurrentIndex,
              currentLines.indices.contains(lineIdx) else {
            return nil
        }

        // Use the end of the line's content so headings indented on `lineIdx` (e.g. `  <h2>...`) are included.
        let referenceOffset = NSMaxRange(currentLines[lineIdx].contentRange)
        var lo = 0
        var hi = currentHeadings.count - 1
        var best: Int?
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            if currentHeadings[mid].utf16Range.location <= referenceOffset {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard let best else { return nil }
        return currentHeadings[best].headingPath.joined(separator: " › ")
    }

    private static func buildDiffLines(
        from slice: [EditOp],
        hunkIndex: Int,
        priorLines: [UTF16TextUtilities.LineEntry],
        currentLines: [UTF16TextUtilities.LineEntry],
        limits: DocumentDiffLimits,
        checkCancellation: () throws -> Void
    ) rethrows -> [DiffLine] {
        var result: [DiffLine] = []
        result.reserveCapacity(slice.count)

        var i = 0
        while i < slice.count {
            switch slice[i] {
            case .equal(let p, let c):
                let entry = currentLines[c]
                let (display, clipped) = clipLineForDisplay(entry.text, maxUTF16Length: limits.maxLineDisplayLength)
                result.append(
                    DiffLine(
                        id: "h\(hunkIndex)-eq-\(p)-\(c)",
                        kind: .context,
                        priorLineNumber: priorLines[p].lineNumber,
                        currentLineNumber: entry.lineNumber,
                        text: entry.text,
                        displayText: display,
                        isClipped: clipped,
                        priorUTF16Offset: priorLines[p].contentRange.location,
                        currentUTF16Offset: entry.contentRange.location,
                        inlineHighlights: []
                    )
                )
                i += 1

            case .delete, .insert:
                // Collect contiguous run of deletes followed by inserts so we can pair lines for intraline highlights
                var deletedIndices: [Int] = []
                var insertedIndices: [Int] = []
                while i < slice.count {
                    if case .delete(let p) = slice[i] {
                        deletedIndices.append(p)
                        i += 1
                    } else {
                        break
                    }
                }
                while i < slice.count {
                    if case .insert(let c) = slice[i] {
                        insertedIndices.append(c)
                        i += 1
                    } else {
                        break
                    }
                }

                let pairCount = min(deletedIndices.count, insertedIndices.count)
                var deleteHighlights = [[DiffInlineSpan]](repeating: [], count: deletedIndices.count)
                var insertHighlights = [[DiffInlineSpan]](repeating: [], count: insertedIndices.count)

                for pairIdx in 0..<pairCount {
                    if pairIdx.isMultiple(of: 16) { try checkCancellation() }
                    let oldText = priorLines[deletedIndices[pairIdx]].text
                    let newText = currentLines[insertedIndices[pairIdx]].text
                    let (oldSpans, newSpans) = computeInlineHighlights(
                        oldLine: oldText,
                        newLine: newText,
                        maxLineLength: limits.maxInlineDiffLineLength
                    )
                    deleteHighlights[pairIdx] = oldSpans
                    insertHighlights[pairIdx] = newSpans
                }

                for (idx, p) in deletedIndices.enumerated() {
                    let entry = priorLines[p]
                    let (display, clipped) = clipLineForDisplay(entry.text, maxUTF16Length: limits.maxLineDisplayLength)
                    let highlights = clipped ? [] : deleteHighlights[idx]
                    result.append(
                        DiffLine(
                            id: "h\(hunkIndex)-del-\(p)",
                            kind: .removed,
                            priorLineNumber: entry.lineNumber,
                            currentLineNumber: nil,
                            text: entry.text,
                            displayText: display,
                            isClipped: clipped,
                            priorUTF16Offset: entry.contentRange.location,
                            currentUTF16Offset: nil,
                            inlineHighlights: highlights
                        )
                    )
                }

                for (idx, c) in insertedIndices.enumerated() {
                    let entry = currentLines[c]
                    let (display, clipped) = clipLineForDisplay(entry.text, maxUTF16Length: limits.maxLineDisplayLength)
                    let highlights = clipped ? [] : insertHighlights[idx]
                    result.append(
                        DiffLine(
                            id: "h\(hunkIndex)-add-\(c)",
                            kind: .added,
                            priorLineNumber: nil,
                            currentLineNumber: entry.lineNumber,
                            text: entry.text,
                            displayText: display,
                            isClipped: clipped,
                            priorUTF16Offset: nil,
                            currentUTF16Offset: entry.contentRange.location,
                            inlineHighlights: highlights
                        )
                    )
                }
            }
        }

        return result
    }

    private static func clipLineForDisplay(_ text: String, maxUTF16Length: Int) -> (String, Bool) {
        let ns = text as NSString
        guard ns.length > maxUTF16Length else {
            return (text, false)
        }
        let end = UTF16TextUtilities.snapToInsertionBoundary(maxUTF16Length, in: ns)
        let prefix = ns.substring(to: end)
        return (prefix + "…", true)
    }

    // MARK: - Bounded Intraline Token Highlighting

    private struct InlineToken {
        let text: String
        let utf16Range: NSRange
    }

    private static func computeInlineHighlights(
        oldLine: String,
        newLine: String,
        maxLineLength: Int
    ) -> ([DiffInlineSpan], [DiffInlineSpan]) {
        let oldNS = oldLine as NSString
        let newNS = newLine as NSString
        guard oldNS.length > 0, newNS.length > 0,
              oldNS.length <= maxLineLength, newNS.length <= maxLineLength else {
            return ([], [])
        }

        let oldTokens = tokenizeLineForInlineDiff(oldLine)
        let newTokens = tokenizeLineForInlineDiff(newLine)
        guard !oldTokens.isEmpty, !newTokens.isEmpty,
              oldTokens.count + newTokens.count <= 256 else {
            return ([], [])
        }

        var tokenTable: [DiffSourceText: Int] = [:]
        func tokenID(_ token: InlineToken) -> Int {
            let key = DiffSourceText(token.text)
            if let id = tokenTable[key] { return id }
            let id = tokenTable.count
            tokenTable[key] = id
            return id
        }
        let oldIDs = oldTokens.map(tokenID)
        let newIDs = newTokens.map(tokenID)

        guard let (ops, _) = runBoundedMyers(
            a: oldIDs,
            aStart: 0,
            n: oldIDs.count,
            b: newIDs,
            bStart: 0,
            m: newIDs.count,
            maxD: 128, checkCancellation: {}
        ) else {
            return ([], [])
        }

        var equalCount = 0
        var oldRanges: [NSRange] = []
        var newRanges: [NSRange] = []

        for op in ops {
            switch op {
            case .equal:
                equalCount += 1
            case .delete(let idx):
                oldRanges.append(oldTokens[idx].utf16Range)
            case .insert(let idx):
                newRanges.append(newTokens[idx].utf16Range)
            }
        }

        // Skip intraline highlights if the two lines share almost nothing (avoid highlighting whole line)
        let minTokens = max(1, min(oldTokens.count, newTokens.count))
        guard Double(equalCount) / Double(minTokens) >= 0.25 else {
            return ([], [])
        }

        return (mergeSpans(oldRanges), mergeSpans(newRanges))
    }

    private static func tokenizeLineForInlineDiff(_ line: String) -> [InlineToken] {
        var tokens: [InlineToken] = []
        var cursor = line.startIndex
        let utf16View = line.utf16

        func tokenClass(of char: Character) -> Int {
            if char.isWhitespace { return 0 }
            if char.isLetter || char.isNumber || char == "_" { return 1 }
            return 2 // punctuation / symbols split individually
        }

        while cursor < line.endIndex {
            let start = cursor
            let cls = tokenClass(of: line[start])
            cursor = line.index(after: cursor)
            if cls != 2 {
                while cursor < line.endIndex && tokenClass(of: line[cursor]) == cls {
                    cursor = line.index(after: cursor)
                }
            }
            let utf16Start = utf16View.distance(from: utf16View.startIndex, to: start)
            let utf16End = utf16View.distance(from: utf16View.startIndex, to: cursor)
            tokens.append(
                InlineToken(
                    text: String(line[start..<cursor]),
                    utf16Range: NSRange(location: utf16Start, length: utf16End - utf16Start)
                )
            )
        }
        return tokens
    }

    private static func mergeSpans(_ ranges: [NSRange]) -> [DiffInlineSpan] {
        guard !ranges.isEmpty else { return [] }
        var merged: [DiffInlineSpan] = []
        var currentStart = ranges[0].location
        var currentEnd = NSMaxRange(ranges[0])

        for range in ranges.dropFirst() {
            if range.location <= currentEnd {
                currentEnd = max(currentEnd, NSMaxRange(range))
            } else {
                merged.append(DiffInlineSpan(location: currentStart, length: currentEnd - currentStart))
                currentStart = range.location
                currentEnd = NSMaxRange(range)
            }
        }
        merged.append(DiffInlineSpan(location: currentStart, length: currentEnd - currentStart))
        return merged
    }

    // MARK: - Bounded Large-Input Fallback

    private static func makeBoundedFallbackResult(
        prior: String,
        current: String,
        priorBytes: Int,
        currentBytes: Int,
        format: DocumentFormat,
        limits: DocumentDiffLimits,
        reason: DiffTruncationReason,
        knownPriorLines: Int? = nil,
        knownCurrentLines: Int? = nil,
        checkCancellation: () throws -> Void
    ) rethrows -> DocumentDiffResult {
        // Both input guards must be satisfied before diffing the preview. Even a
        // small byte prefix can contain tens of thousands of short lines.
        let previewLineLimit = min(2_000, limits.maxLinesPerSide)
        let priorPreview = previewPrefix(prior, maxBytes: limits.fallbackPreviewBytes, maxLines: previewLineLimit)
        let currentPreview = previewPrefix(current, maxBytes: limits.fallbackPreviewBytes, maxLines: previewLineLimit)

        let previewLimits = DocumentDiffLimits(
            maxInputBytes: limits.fallbackPreviewBytes,
            maxLinesPerSide: previewLineLimit,
            maxEditDistance: min(256, limits.maxEditDistance),
            maxHunks: min(8, limits.maxHunks),
            maxDisplayedLines: min(200, limits.maxDisplayedLines),
            contextLines: limits.contextLines,
            maxLineDisplayLength: limits.maxLineDisplayLength,
            maxInlineDiffLineLength: limits.maxInlineDiffLineLength,
            fallbackPreviewBytes: limits.fallbackPreviewBytes
        )
        let previewDiff = try compare(
            prior: priorPreview,
            current: currentPreview,
            format: format,
            limits: previewLimits,
            priorCut: priorPreview.utf8.count < priorBytes,
            currentCut: currentPreview.utf8.count < currentBytes,
            checkCancellation: checkCancellation
        )

        let summary = DocumentChangeSummary(
            priorBytes: priorBytes,
            currentBytes: currentBytes,
            priorLineCount: knownPriorLines ?? quickLineCount(prior, maxCount: limits.maxLinesPerSide),
            currentLineCount: knownCurrentLines ?? quickLineCount(current, maxCount: limits.maxLinesPerSide),
            addedLines: previewDiff.summary.addedLines,
            removedLines: previewDiff.summary.removedLines,
            totalHunks: previewDiff.summary.totalHunks,
            displayedHunks: previewDiff.summary.displayedHunks,
            omittedHunks: previewDiff.summary.omittedHunks,
            changedSections: previewDiff.summary.changedSections,
            hasChanges: true,
            hasLineEndingOnlyChanges: false
        )

        return DocumentDiffResult(
            format: format,
            hunks: previewDiff.hunks,
            summary: summary,
            isTruncated: true,
            truncationReason: reason,
            isBoundedFallback: true,
            fallbackMessage: reason.message
        )
    }

    private static func previewPrefix(_ string: String, maxBytes: Int, maxLines: Int) -> String {
        var lines = 0
        var completeEnd = string.startIndex
        var endIndex = string.startIndex
        var bytes = 0
        while endIndex < string.endIndex {
            let next = string.index(after: endIndex)
            let stepBytes = string.utf8.distance(from: endIndex, to: next)
            if bytes + stepBytes > maxBytes {
                break
            }
            bytes += stepBytes
            // Swift treats CRLF as one Character, matching splitLines.
            switch string[endIndex] {
            case "\n", "\r", "\r\n":
                lines += 1
                completeEnd = next
            default: break
            }
            endIndex = next
            if lines == maxLines { break }
        }
        // Without even one complete line, report only the bounded summary.
        return endIndex == string.endIndex ? string : String(string[..<completeEnd])
    }

    private static func quickLineCount(_ string: String, maxCount: Int) -> Int {
        var count = 0
        var previous: UInt8?
        for byte in string.utf8 {
            if byte == 0x0D || (byte == 0x0A && previous != 0x0D) {
                count += 1
                if count >= maxCount { return maxCount }
            }
            previous = byte
        }
        if let previous, previous != 0x0A && previous != 0x0D { count += 1 }
        return count
    }
}
