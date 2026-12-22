import Foundation
import NeonInkCore
import NeonInkKit

// MARK: - Conflict Merge Helpers

/// Exact UTF-8-normalized `(draftText, diskText)` pair used to validate conflict diffs and merges.
public struct EditorConflictDiffPair: Equatable, Sendable {
    public let draftText: String
    public let diskText: String

    public init(draftText: String, diskText: String) {
        self.draftText = EditorSourceNormalizer.normalizeToLF(draftText)
        self.diskText = EditorSourceNormalizer.normalizeToLF(diskText)
    }

    public static func == (lhs: EditorConflictDiffPair, rhs: EditorConflictDiffPair) -> Bool {
        SourceTextCodec.utf8BytesEqual(lhs.draftText, rhs.draftText)
            && SourceTextCodec.utf8BytesEqual(lhs.diskText, rhs.diskText)
    }
}

/// A computed conflict diff paired with the exact normalized `(draftText, diskText)` it was derived from.
public struct EditorConflictDiffSnapshot: Equatable, Sendable {
    public let inputPair: EditorConflictDiffPair
    public let result: DocumentDiffResult
    /// True when `result` is truncated, bounded, omits hunks, or has inconsistent totals
    /// so hunk-level merging must be disabled. Computed once at snapshot creation.
    public let isIncompleteComparison: Bool
    /// True only when `result` represents a complete, unclipped comparison safe for hunk merging.
    public let canMergeHunks: Bool

    public init(inputPair: EditorConflictDiffPair, result: DocumentDiffResult) {
        self.inputPair = inputPair
        self.result = result
        let incomplete = EditorConflictMerger.isIncompleteResult(result)
        self.isIncompleteComparison = incomplete
        self.canMergeHunks = result.summary.hasChanges
            && !result.summary.hasLineEndingOnlyChanges
            && !result.hunks.isEmpty
            && !incomplete
    }

    /// Returns true only when this snapshot matches the exact UTF-8 bytes of `currentPair`.
    public func matches(_ currentPair: EditorConflictDiffPair) -> Bool {
        inputPair == currentPair
    }

    /// Returns true only when this snapshot matches the exact LF-normalized UTF-8 bytes of `draftText` and `diskText`.
    public func matches(draftText: String, diskText: String) -> Bool {
        matches(EditorConflictDiffPair(draftText: draftText, diskText: diskText))
    }

    /// Calm, concise guidance shown when hunk-level merging is unavailable for an incomplete comparison.
    public var incompleteComparisonGuidance: String? {
        guard isIncompleteComparison else { return nil }
        switch result.truncationReason {
        case .inputExceedsByteLimit:
            return "This file is too large for section merging. Compare and edit the full source side by side."
        case .lineCountExceeded:
            return "This file has too many lines for section merging. Compare and edit the full source side by side."
        case .editComplexityLimitReached:
            return "Too many lines differ for section merging. Compare and edit the full source side by side."
        case .displayHunkLimitReached(let totalHunks, let shownHunks):
            return "Only \(shownHunks) of \(totalHunks) changed sections are shown, so section merging is off. Compare and edit the full source side by side."
        case .displayLineLimitReached:
            return "This comparison was clipped to stay responsive, so section merging is off. Compare and edit the full source side by side."
        case nil:
            return "This comparison is incomplete, so section merging is off. Compare and edit the full source side by side."
        }
    }
}

/// Deterministic helpers for comparing and merging "Your draft" with "On disk" in `EditorConflictView`.
public enum EditorConflictMerger {
    /// Evaluates authoritative `DocumentDiffResult` flags, summary totals, and hunk bounds in O(hunks)
    /// without rescanning full document text.
    static func isIncompleteResult(_ result: DocumentDiffResult) -> Bool {
        if result.isTruncated || result.truncationReason != nil || result.isBoundedFallback {
            return true
        }
        guard result.summary.hasChanges, !result.summary.hasLineEndingOnlyChanges else {
            return false
        }
        if result.hunks.isEmpty
            || result.summary.omittedHunks > 0
            || result.summary.displayedHunks != result.summary.totalHunks
            || result.hunks.count != result.summary.totalHunks {
            return true
        }

        var hunkAdded = 0
        var hunkRemoved = 0
        for hunk in result.hunks {
            guard hasValidHunkHeader(
                hunk,
                priorLineCount: result.summary.priorLineCount,
                currentLineCount: result.summary.currentLineCount
            ) else {
                return true
            }
            hunkAdded += hunk.addedCount
            hunkRemoved += hunk.removedCount
        }

        return hunkAdded != result.summary.addedLines || hunkRemoved != result.summary.removedLines
    }

    /// Extracts the added/changed disk-side lines from a diff hunk for copying to the clipboard.
    /// Returns an empty string for removal-only hunks so unchanged context lines are not copied.
    public static func diskCopyText(for hunk: DiffHunk) -> String {
        let addedLines = hunk.lines.filter { $0.kind == .added }
        guard !addedLines.isEmpty else {
            return ""
        }
        return addedLines.map(\.text).joined(separator: "\n")
    }

    /// Applies `hunk` from `snapshot` only when `snapshot` still matches the exact UTF-8 bytes
    /// of `(draftText, diskText)`, represents a complete unclipped comparison, and `hunk` validates
    /// against both live documents. Returns `nil` when stale, incomplete, or unsafe.
    public static func applyDiskHunk(
        _ hunk: DiffHunk,
        from snapshot: EditorConflictDiffSnapshot,
        toDraft draftText: String,
        diskText: String
    ) -> String? {
        let livePair = EditorConflictDiffPair(draftText: draftText, diskText: diskText)
        guard snapshot.matches(livePair),
              snapshot.canMergeHunks,
              let hunkIndex = snapshot.result.hunks.firstIndex(of: hunk) else {
            return nil
        }
        let precedingDelta = snapshot.result.hunks[..<hunkIndex].reduce(0) {
            $0 + ($1.currentLineCount - $1.priorLineCount)
        }
        return applyValidatedDiskHunk(
            hunk,
            normalizedDraft: livePair.draftText,
            normalizedDisk: livePair.diskText,
            expectedLineCounts: (snapshot.result.summary.priorLineCount, snapshot.result.summary.currentLineCount),
            precedingLineDelta: precedingDelta
        )
    }

    /// Replaces the draft lines spanned by `hunk` (computed with `prior: draftText, current: diskText`)
    /// with the corresponding disk lines, returning an exact LF-normalized merged draft.
    /// If `hunk` is clipped, out of bounds, unanchored, or mismatched, returns the LF-normalized draft unchanged.
    public static func applyDiskHunk(
        _ hunk: DiffHunk,
        toDraft draftText: String,
        diskText: String
    ) -> String {
        let normalizedDraft = EditorSourceNormalizer.normalizeToLF(draftText)
        let normalizedDisk = EditorSourceNormalizer.normalizeToLF(diskText)
        return applyValidatedDiskHunk(
            hunk,
            normalizedDraft: normalizedDraft,
            normalizedDisk: normalizedDisk,
            expectedLineCounts: nil,
            precedingLineDelta: nil
        ) ?? normalizedDraft
    }

    private struct ValidatedHunkRange {
        let priorRange: Range<Int>
        let diskRange: Range<Int>
    }

    private static func applyValidatedDiskHunk(
        _ hunk: DiffHunk,
        normalizedDraft: String,
        normalizedDisk: String,
        expectedLineCounts: (prior: Int, current: Int)?,
        precedingLineDelta: Int?
    ) -> String? {
        let draftEntries = UTF16TextUtilities.splitLines(normalizedDraft).lines
        let diskEntries = UTF16TextUtilities.splitLines(normalizedDisk).lines

        if let expectedLineCounts,
           draftEntries.count != expectedLineCounts.prior || diskEntries.count != expectedLineCounts.current {
            return nil
        }

        guard let validated = validatedHunkRange(
            hunk,
            draftEntries: draftEntries,
            diskEntries: diskEntries,
            precedingLineDelta: precedingLineDelta
        ) else {
            return nil
        }

        var draftLineTexts = draftEntries.map(\.text)
        let replacementTexts = diskEntries[validated.diskRange].map(\.text)
        let touchesEndOfDraft = validated.priorRange.upperBound == draftLineTexts.count
        let touchesEndOfDisk = validated.diskRange.upperBound == diskEntries.count

        draftLineTexts.replaceSubrange(validated.priorRange, with: replacementTexts)

        guard !draftLineTexts.isEmpty else {
            return ""
        }

        let shouldKeepTrailingNewline: Bool
        if normalizedDraft.isEmpty {
            shouldKeepTrailingNewline = normalizedDisk.hasSuffix("\n")
        } else if touchesEndOfDraft && touchesEndOfDisk {
            shouldKeepTrailingNewline = normalizedDisk.hasSuffix("\n") || normalizedDraft.hasSuffix("\n")
        } else {
            shouldKeepTrailingNewline = normalizedDraft.hasSuffix("\n")
        }

        let joined = draftLineTexts.joined(separator: "\n")
        return shouldKeepTrailingNewline ? joined + "\n" : joined
    }

    private static func hasValidHunkHeader(
        _ hunk: DiffHunk,
        priorLineCount: Int,
        currentLineCount: Int
    ) -> Bool {
        guard !hunk.lines.isEmpty,
              hunk.addedCount > 0 || hunk.removedCount > 0,
              hunk.priorLineCount >= 0,
              hunk.currentLineCount >= 0,
              hunk.addedCount >= 0,
              hunk.removedCount >= 0,
              hunk.priorLineCount > 0 || hunk.currentLineCount > 0 else {
            return false
        }
        if hunk.priorLineCount > 0 {
            guard hunk.priorStartLine >= 1,
                  hunk.priorStartLine - 1 + hunk.priorLineCount <= priorLineCount else {
                return false
            }
        }
        if hunk.currentLineCount > 0 {
            guard hunk.currentStartLine >= 1,
                  hunk.currentStartLine - 1 + hunk.currentLineCount <= currentLineCount else {
                return false
            }
        }
        return true
    }

    private static func validatedHunkRange(
        _ hunk: DiffHunk,
        draftEntries: [UTF16TextUtilities.LineEntry],
        diskEntries: [UTF16TextUtilities.LineEntry],
        precedingLineDelta: Int?
    ) -> ValidatedHunkRange? {
        guard hasValidHunkHeader(
            hunk,
            priorLineCount: draftEntries.count,
            currentLineCount: diskEntries.count
        ) else {
            return nil
        }

        var actualPriorCount = 0
        var actualCurrentCount = 0
        var actualAddedCount = 0
        var actualRemovedCount = 0
        var expectedPriorLine = hunk.priorStartLine
        var expectedCurrentLine = hunk.currentStartLine

        for line in hunk.lines {
            switch line.kind {
            case .context:
                guard let priorNum = line.priorLineNumber,
                      let currentNum = line.currentLineNumber,
                      priorNum == expectedPriorLine,
                      currentNum == expectedCurrentLine,
                      draftEntries.indices.contains(priorNum - 1),
                      diskEntries.indices.contains(currentNum - 1),
                      draftEntries[priorNum - 1].text == line.text,
                      diskEntries[currentNum - 1].text == line.text else {
                    return nil
                }
                actualPriorCount += 1
                actualCurrentCount += 1
                expectedPriorLine += 1
                expectedCurrentLine += 1
            case .removed:
                guard let priorNum = line.priorLineNumber,
                      line.currentLineNumber == nil,
                      priorNum == expectedPriorLine,
                      draftEntries.indices.contains(priorNum - 1),
                      draftEntries[priorNum - 1].text == line.text else {
                    return nil
                }
                actualPriorCount += 1
                actualRemovedCount += 1
                expectedPriorLine += 1
            case .added:
                guard line.priorLineNumber == nil,
                      let currentNum = line.currentLineNumber,
                      currentNum == expectedCurrentLine,
                      diskEntries.indices.contains(currentNum - 1),
                      diskEntries[currentNum - 1].text == line.text else {
                    return nil
                }
                actualCurrentCount += 1
                actualAddedCount += 1
                expectedCurrentLine += 1
            }
        }

        guard actualPriorCount == hunk.priorLineCount,
              actualCurrentCount == hunk.currentLineCount,
              actualAddedCount == hunk.addedCount,
              actualRemovedCount == hunk.removedCount else {
            return nil
        }

        let priorStart: Int
        let priorEnd: Int
        let diskStart: Int
        let diskEnd: Int

        if hunk.priorLineCount > 0 && hunk.currentLineCount > 0 {
            priorStart = hunk.priorStartLine - 1
            priorEnd = priorStart + hunk.priorLineCount
            diskStart = hunk.currentStartLine - 1
            diskEnd = diskStart + hunk.currentLineCount
            if let precedingLineDelta, diskStart - priorStart != precedingLineDelta {
                return nil
            }
        } else if hunk.priorLineCount == 0 && hunk.currentLineCount > 0 {
            diskStart = hunk.currentStartLine - 1
            diskEnd = diskStart + hunk.currentLineCount
            if draftEntries.isEmpty {
                priorStart = 0
            } else if let precedingLineDelta {
                priorStart = diskStart - precedingLineDelta
            } else if hunk.index == 0 {
                priorStart = diskStart
            } else {
                return nil
            }
            priorEnd = priorStart
        } else if hunk.priorLineCount > 0 && hunk.currentLineCount == 0 {
            priorStart = hunk.priorStartLine - 1
            priorEnd = priorStart + hunk.priorLineCount
            if diskEntries.isEmpty {
                diskStart = 0
            } else if let precedingLineDelta {
                diskStart = priorStart + precedingLineDelta
            } else if hunk.index == 0 {
                diskStart = priorStart
            } else {
                return nil
            }
            diskEnd = diskStart
        } else {
            return nil
        }

        guard priorStart >= 0,
              priorEnd >= priorStart,
              priorEnd <= draftEntries.count,
              diskStart >= 0,
              diskEnd >= diskStart,
              diskEnd <= diskEntries.count else {
            return nil
        }

        let startBoundaryMatches: Bool
        if priorStart == 0 && diskStart == 0 {
            startBoundaryMatches = true
        } else if priorStart > 0 && diskStart > 0 {
            startBoundaryMatches = draftEntries[priorStart - 1].text == diskEntries[diskStart - 1].text
        } else {
            startBoundaryMatches = false
        }

        let endBoundaryMatches: Bool
        if priorEnd == draftEntries.count && diskEnd == diskEntries.count {
            endBoundaryMatches = true
        } else if priorEnd < draftEntries.count && diskEnd < diskEntries.count {
            endBoundaryMatches = draftEntries[priorEnd].text == diskEntries[diskEnd].text
        } else {
            endBoundaryMatches = false
        }

        guard startBoundaryMatches, endBoundaryMatches else {
            return nil
        }

        return ValidatedHunkRange(
            priorRange: priorStart..<priorEnd,
            diskRange: diskStart..<diskEnd
        )
    }
}
