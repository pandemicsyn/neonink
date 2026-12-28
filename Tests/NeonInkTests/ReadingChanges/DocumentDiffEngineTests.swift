import Foundation
import NeonInkCore
import XCTest

final class DocumentDiffEngineTests: XCTestCase {
    func testCancellationDuringEditSearchThrowsInsteadOfReturningPartialChanges() {
        // No common anchors, so the edit search spans many cancellation checkpoints.
        let prior = String(repeating: "before\n", count: 256)
        let current = String(repeating: "after\n", count: 256)
        let limits = DocumentDiffLimits(maxDisplayedLines: 20)
        var checks = 0
        XCTAssertThrowsError(try DocumentDiffEngine.diff(prior: prior, current: current, limits: limits) {
            checks += 1
            if checks == 20 { throw CancellationError() }
        }) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(checks, 20)
        XCTAssertEqual(
            DocumentDiffEngine.diff(prior: prior, current: current, limits: limits, checkCancellation: {}),
            DocumentDiffEngine.diff(prior: prior, current: current, limits: limits)
        )
    }

    // MARK: - Basic & Line Ending Behavior

    func testSourceDiffPreservesUnicodeWhileReadingAnchorsFollowCanonicalEdges() {
        let prior = "Café\r\n🍵\r\n🍵\r\n"
        let current = "Cafe\u{301}\n🍵\nnew\n🍵\n"
        let diff = DocumentDiffEngine.diff(prior: prior, current: current)
        XCTAssertEqual(diff.summary.addedLines, 2)
        XCTAssertEqual(diff.summary.removedLines, 1)
        let inserted = diff.hunks.first?.lines.first { $0.text == "new" }
        XCTAssertEqual(inserted?.currentLineNumber, 3)
        XCTAssertEqual(inserted?.currentUTF16Offset, "Cafe\u{301}\n🍵\n".utf16.count)

        let before = UTF16TextUtilities.splitLines(prior).lines
        let after = UTF16TextUtilities.splitLines(current).lines
        let forward = DocumentDiffEngine.computeLineCorrespondence(priorLines: before, currentLines: after)
        let reverse = DocumentDiffEngine.computeLineCorrespondence(priorLines: after, currentLines: before)
        XCTAssertEqual(forward.priorToCurrentExact, [0, 1, 3])
        XCTAssertEqual(reverse.priorToCurrentExact, [0, 1, nil, 2])
    }

    func testCanonicalSpellingsAreSourceEditsEvenWithIdenticalByteCounts() throws {
        for (before, after) in [("Café", "Cafe\u{301}"), ("a\u{301}\u{323}", "a\u{323}\u{301}")] {
            XCTAssertEqual(before, after)
            XCTAssertNotEqual(DiffSourceText(before), DiffSourceText(after))
            for format in [DocumentFormat.markdown, .html] {
                let result = DocumentDiffEngine.diff(prior: before, current: after, format: format)
                XCTAssertTrue(result.summary.hasChanges)
                XCTAssertFalse(result.summary.hasLineEndingOnlyChanges)
                let lines = try XCTUnwrap(result.hunks.first?.lines)
                XCTAssertEqual(lines.map(\.kind), [.removed, .added])
                XCTAssertEqual(lines.map { Data($0.text.utf8) }, [Data(before.utf8), Data(after.utf8)])
                let sentence = DocumentDiffEngine.diff(prior: "word: " + before, current: "word: " + after)
                let rows = try XCTUnwrap(sentence.hunks.first?.lines)
                XCTAssertTrue(rows.allSatisfy { !$0.inlineHighlights.isEmpty })
            }
        }
    }

    func testTerminalNewlineDoesNotImplyDelimiterConversion() {
        for ending in ["\n", "\r", "\r\n"] {
            let result = DocumentDiffEngine.diff(prior: "one" + ending, current: "one")
            XCTAssertTrue(result.summary.hasLineEndingOnlyChanges)
            XCTAssertEqual(result.fallbackMessage, "Only line breaks changed. The text on each line is the same.")
        }
    }

    func testRepeatedLinesAtBothEdgesDoNotHideInteriorMatches() {
        let before = UTF16TextUtilities.splitLines("same\nold\nsame\nold\nsame").lines
        let after = UTF16TextUtilities.splitLines("same\nnew\nsame\nnew\nsame").lines
        let mapping = DocumentDiffEngine.computeLineCorrespondence(priorLines: before, currentLines: after)
        XCTAssertEqual(mapping.priorToCurrentExact, [0, nil, 2, nil, 4])
    }

    func testLaterGapsStopMatchingOnceTheEditBudgetIsSpent() {
        // The first gap needs 80 edits. Only a remaining budget can match the repeats after the anchor.
        let old = (0..<40).map { "old \($0)" } + ["anchor", "x", "same", "same"]
        let new = (0..<40).map { "new \($0)" } + ["anchor", "same", "same", "z"]
        let before = UTF16TextUtilities.splitLines(old.joined(separator: "\n")).lines
        let after = UTF16TextUtilities.splitLines(new.joined(separator: "\n")).lines
        for (budget, repeats) in [(64, [nil, nil]), (2_000, [41, 42])] as [(Int, [Int?])] {
            let mapping = DocumentDiffEngine.computeLineCorrespondence(priorLines: before, currentLines: after, maxEditBudget: budget)
            XCTAssertEqual(Array(mapping.priorToCurrentExact[40...]), [40, nil] + repeats)
            XCTAssertEqual(mapping.wasBounded, budget == 64)
        }
    }

    func testIdenticalMarkdownAndHTMLReportNoChanges() {
        let md = "# Spec\n\nNo changes here.\n"
        let mdDiff = DocumentDiffEngine.diff(prior: md, current: md, format: .markdown)
        XCTAssertFalse(mdDiff.summary.hasChanges)
        XCTAssertFalse(mdDiff.summary.hasLineEndingOnlyChanges)
        XCTAssertTrue(mdDiff.hunks.isEmpty)
        XCTAssertFalse(mdDiff.isTruncated)
        XCTAssertFalse(mdDiff.isBoundedFallback)

        let html = "<!doctype html><html><body><h1>Report</h1><p>Stable</p></body></html>"
        let htmlDiff = DocumentDiffEngine.diff(prior: html, current: html, format: .html)
        XCTAssertFalse(htmlDiff.summary.hasChanges)
        XCTAssertTrue(htmlDiff.hunks.isEmpty)
    }

    func testLineEndingOnlyChangesAreDetectedWithoutNoisyHunks() {
        let lf = "# Plan\n\nLine one\nLine two\n"
        let crlf = "# Plan\r\n\r\nLine one\r\nLine two\r\n"

        let result = DocumentDiffEngine.diff(prior: lf, current: crlf, format: .markdown)
        XCTAssertTrue(result.summary.hasChanges)
        XCTAssertTrue(result.summary.hasLineEndingOnlyChanges)
        XCTAssertTrue(result.hunks.isEmpty)
        XCTAssertEqual(result.summary.addedLines, 0)
        XCTAssertEqual(result.summary.removedLines, 0)
        XCTAssertNotNil(result.fallbackMessage)
    }

    // MARK: - Markdown & HTML Hunks, Section Context & UTF-16 Offsets

    func testInsertSectionAboveProducesAccurateHunkLineNumbersUTF16OffsetsAndSectionHeader() throws {
        let prior = """
        # Migration Plan

        ## Overview

        🚦 Dual-write begins at 09:00 UTC.

        ## Rollout

        Start with 5% traffic in us-west.
        Confirm replication lag stays under 50ms.
        """

        let current = """
        # Migration Plan

        ## Overview

        🚦 Dual-write begins at 09:00 UTC.

        ## Rollback Steps

        If write errors exceed 0.5%, flip the read router back to v1 immediately.
        Preserve failed write logs for post-mortem review.

        ## Rollout

        Start with 5% traffic in us-west.
        Confirm replication lag stays under 50ms.
        """

        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .markdown)
        XCTAssertTrue(result.summary.hasChanges)
        XCTAssertFalse(result.isTruncated)
        XCTAssertEqual(result.hunks.count, 1)
        XCTAssertEqual(result.summary.addedLines, 5)
        XCTAssertEqual(result.summary.removedLines, 0)

        let hunk = try XCTUnwrap(result.hunks.first)
        XCTAssertEqual(hunk.addedCount, 5)
        XCTAssertEqual(hunk.removedCount, 0)
        XCTAssertEqual(hunk.sectionHeading, "Migration Plan › Rollback Steps")
        XCTAssertEqual(hunk.lines.first { $0.text == "## Rollback Steps" }?.currentLineNumber, 7)

        // Every line of an insertion, context included, exists in `current`. The emoji above
        // makes UTF-16 offsets differ from character counts.
        let currentLines = UTF16TextUtilities.splitLines(current).lines
        XCTAssertTrue(hunk.lines.contains { $0.kind == .context })
        for line in hunk.lines {
            let entry = try XCTUnwrap(currentLines.first { $0.lineNumber == line.currentLineNumber }, line.text)
            XCTAssertEqual(line.text, entry.text)
            XCTAssertEqual(try XCTUnwrap(line.currentUTF16Offset, line.text), entry.contentRange.location, line.text)
        }
    }

    func testHTMLSourceDiffExtractsHTMLSectionHeadingAndIgnoresScripts() throws {
        let priorHTML = """
        <!doctype html>
        <html>
        <head>
          <script>const ignored = "<h2>Script Heading</h2>";</script>
        </head>
        <body>
          <h1>Quarterly Benchmark</h1>
          <h2>Latency Summary</h2>
          <p>Median render time: 42ms</p>
          <p>99th percentile: 95ms</p>
        </body>
        </html>
        """

        let currentHTML = """
        <!doctype html>
        <html>
        <head>
          <script>const ignored = "<h2>Script Heading</h2>";</script>
        </head>
        <body>
          <h1>Quarterly Benchmark</h1>
          <h2>Latency Summary</h2>
          <p>Median render time: 28ms</p>
          <p>99th percentile: 61ms</p>
        </body>
        </html>
        """

        let result = DocumentDiffEngine.diff(prior: priorHTML, current: currentHTML, format: .html)
        XCTAssertEqual(result.format, .html)
        XCTAssertEqual(result.hunks.count, 1)
        XCTAssertEqual(result.summary.addedLines, 2)
        XCTAssertEqual(result.summary.removedLines, 2)
        let hunk = try XCTUnwrap(result.hunks.first)
        XCTAssertEqual(hunk.sectionHeading, "Quarterly Benchmark › Latency Summary")
        XCTAssertEqual(result.summary.changedSections, ["Quarterly Benchmark › Latency Summary"])
    }

    // MARK: - Intraline Highlights & Unicode

    func testIntralineHighlightsProduceValidUTF16SpansWithEmoji() throws {
        let prior = "Status 🚀: rollout pauses if error rate exceeds 1.5% in staging."
        let current = "Status 🚀: rollout pauses if error rate exceeds 0.25% in production."

        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .markdown)
        XCTAssertEqual(result.hunks.count, 1)

        let hunk = try XCTUnwrap(result.hunks.first)
        let removedLine = try XCTUnwrap(hunk.lines.first(where: { $0.kind == .removed }))
        let addedLine = try XCTUnwrap(hunk.lines.first(where: { $0.kind == .added }))

        XCTAssertFalse(removedLine.inlineHighlights.isEmpty)
        XCTAssertFalse(addedLine.inlineHighlights.isEmpty)

        let removedNS = removedLine.displayText as NSString
        let addedNS = addedLine.displayText as NSString

        let removedTokens = removedLine.inlineHighlights.map { removedNS.substring(with: $0.nsRange) }
        let addedTokens = addedLine.inlineHighlights.map { addedNS.substring(with: $0.nsRange) }

        XCTAssertTrue(removedTokens.joined(separator: " ").contains("staging"))
        XCTAssertTrue(addedTokens.joined(separator: " ").contains("production"))
        XCTAssertFalse(removedTokens.joined().contains("🚀"), "Unchanged emoji must not be highlighted.")
    }

    // MARK: - Patience Anchoring on Scattered Edits

    func testScatteredEditsWithRepeatedBlankLinesProduceCleanHunks() {
        var priorLines: [String] = []
        for i in 1...60 {
            priorLines.append("Section \(i) baseline sentence.")
            priorLines.append("")
        }
        var currentLines = priorLines
        currentLines[4] = "Section 3 updated sentence."
        currentLines[54] = "Section 28 updated sentence."
        currentLines[104] = "Section 53 updated sentence."

        let result = DocumentDiffEngine.diff(
            prior: priorLines.joined(separator: "\n"),
            current: currentLines.joined(separator: "\n"),
            format: .markdown
        )

        XCTAssertEqual(result.hunks.count, 3)
        XCTAssertEqual(result.summary.addedLines, 3)
        XCTAssertEqual(result.summary.removedLines, 3)
        XCTAssertFalse(result.isTruncated)
    }

    // MARK: - Large Input Safety, Budgets & Clipping

    func testLargeTwoMiBMarkdownLocalizedEditCompletesFastAndAccurately() {
        let block = "Calibration telemetry reading 21.5°C: steady sensor drift verified across 128 channels.\n"
        var lines = [String](repeating: block, count: 22_000)
        let prior = lines.joined()
        XCTAssertGreaterThan(prior.utf8.count, 1_800_000)
        XCTAssertLessThanOrEqual(prior.utf8.count, 2 * 1024 * 1024)

        lines[11_000] = "Calibration telemetry reading 22.8°C: recalibrated after thermal cycle across 128 channels.\n"
        let current = lines.joined()

        let start = CFAbsoluteTimeGetCurrent()
        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .markdown)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertFalse(result.isBoundedFallback)
        XCTAssertFalse(result.isTruncated)
        XCTAssertEqual(result.hunks.count, 1)
        XCTAssertEqual(result.summary.addedLines, 1)
        XCTAssertEqual(result.summary.removedLines, 1)
        XCTAssertLessThan(elapsed, 1.5, "2 MiB localized diff should stay fast (took \(elapsed)s).")
    }

    func testQuickCountsMatchSplitLinesAndRespectCap() {
        for text in ["", "a\rb\rc", "a\r\nb\rc\n", "a\r", "\r\r\n", String(repeating: "x\r", count: 600)] {
            let limits = DocumentDiffLimits(maxInputBytes: 1_024, maxLinesPerSide: 100)
            let expected = min(100, UTF16TextUtilities.splitLines(text).lines.count)
            let same = DocumentDiffEngine.diff(prior: text, current: text, limits: limits)
            XCTAssertEqual(same.summary.priorLineCount, expected)
            XCTAssertEqual(same.summary.currentLineCount, expected)
            let bounded = DocumentDiffEngine.diff(prior: text, current: String(repeating: "z", count: 1_025), limits: limits)
            XCTAssertEqual(bounded.summary.priorLineCount, expected)
        }
    }

    func testPreviewCutoffDoesNotInventTailEdits() {
        let limits = DocumentDiffLimits(maxInputBytes: 1_024, fallbackPreviewBytes: 1_024)
        let long = String(repeating: "x", count: 3_000)
        for tail in [long, String(repeating: "x\n", count: 1_500), String(repeating: "z", count: 1_019) + "\n" + long] {
            for (a, b) in [("old", "newer"), ("newer", "old")] {
                let diff = DocumentDiffEngine.diff(prior: a + "\n" + tail, current: b + "\n" + tail, limits: limits)
                XCTAssertTrue(diff.isBoundedFallback)
                XCTAssertEqual(diff.summary.addedLines, 1)
                XCTAssertEqual(diff.summary.removedLines, 1)
                XCTAssertEqual(diff.hunks.flatMap(\.lines).filter { $0.kind != .context }.map(\.text), [a, b])
            }
        }
        let single = DocumentDiffEngine.diff(prior: "old" + long, current: "new" + long, limits: limits)
        XCTAssertTrue(single.summary.hasChanges)
        XCTAssertTrue(single.isBoundedFallback)
        XCTAssertTrue(single.hunks.isEmpty)
    }

    func testPreviewDoesNotAnchorRepeatedLinesToArtificialEnd() {
        let tail = String(repeating: "x\n", count: 3_000)
        let edited = "new\n" + tail
        for bytes in [1_024, 8_192] { // Exercise both byte and line cutoffs.
            let limits = DocumentDiffLimits(maxInputBytes: 1_024, fallbackPreviewBytes: bytes)
            let insertion = DocumentDiffEngine.diff(prior: tail, current: edited, limits: limits)
            let deletion = DocumentDiffEngine.diff(prior: edited, current: tail, limits: limits)
            XCTAssertEqual(insertion.summary.addedLines, 1)
            XCTAssertEqual(insertion.summary.removedLines, 0)
            XCTAssertEqual(deletion.summary.addedLines, 0)
            XCTAssertEqual(deletion.summary.removedLines, 1)
            XCTAssertEqual(insertion.hunks.flatMap(\.lines).filter { $0.kind != .context }.map(\.text), ["new"])
            XCTAssertEqual(deletion.hunks.flatMap(\.lines).filter { $0.kind != .context }.map(\.text), ["new"])
        }
    }

    func testPreviewKeepsAnchoredEditsButOmitsUnresolvedCutoffGap() {
        let tail = String(repeating: "x\n", count: 1_500)
        // This insertion pushes 301 repeated lines out of a 1 KiB preview,
        // beyond the preview's 256-operation edit search.
        let insertion = String(repeating: "z", count: 601) + "\n"
        let diff = DocumentDiffEngine.diff(
            prior: "old\nanchor\n" + tail, current: "new\nanchor\n" + insertion + tail,
            limits: DocumentDiffLimits(maxInputBytes: 1_024, fallbackPreviewBytes: 1_024)
        )
        XCTAssertTrue(diff.isBoundedFallback)
        XCTAssertEqual(diff.summary.removedLines, 1)
        XCTAssertEqual(diff.summary.addedLines, 1)
        XCTAssertEqual(diff.hunks.flatMap(\.lines).filter { $0.kind != .context }.map(\.text), ["old", "new"])
    }

    func testPreviewRetainsOmittedHunks() {
        func source(_ label: String) -> String {
            (0..<90).map { $0.isMultiple(of: 10) ? label : "same \($0)" }.joined(separator: "\n")
                + "\n" + String(repeating: "x", count: 2_000)
        }
        let diff = DocumentDiffEngine.diff(prior: source("old"), current: source("new"),
                                           limits: DocumentDiffLimits(maxInputBytes: 1_024, fallbackPreviewBytes: 1_024))
        XCTAssertTrue(diff.isBoundedFallback)
        XCTAssertEqual(diff.summary.totalHunks, 9)
        XCTAssertEqual(diff.summary.displayedHunks, 8)
        XCTAssertEqual(diff.summary.omittedHunks, 1)
        XCTAssertEqual(diff.summary.addedLines, 9)
    }

    func testDisplayLimitOmitsContextOnlyStopsAndCountsActualRows() {
        let limits = DocumentDiffLimits(maxDisplayedLines: 20)
        func source(_ label: String, changes: Set<Int>) -> String {
            (0..<45).map { changes.contains($0) ? "\(label) \($0)" : "same \($0)" }.joined(separator: "\n")
        }
        for (changes, shown) in [(Set(3...8).union([17]), 18), (Set([3, 12, 21, 30]), 20)] {
            let diff = DocumentDiffEngine.diff(prior: source("old", changes: changes), current: source("new", changes: changes), limits: limits)
            XCTAssertEqual(diff.summary.omittedHunks, 1)
            XCTAssertTrue(diff.hunks.allSatisfy { $0.addedCount + $0.removedCount > 0 })
            XCTAssertEqual(diff.hunks.flatMap(\.lines).count, shown)
            XCTAssertEqual(diff.truncationReason, .displayLineLimitReached(shownLines: shown, limitLines: 20))
            XCTAssertEqual(diff.fallbackMessage, "Showing the first \(shown) lines of the comparison to keep scrolling responsive.")
        }
    }

    func testDisplayClipRoundsDownBeforeLongCombiningSequence() throws {
        let cluster = "a" + String(repeating: "\u{301}", count: 5_000)
        let diff = DocumentDiffEngine.diff(prior: cluster + "old", current: cluster + "new", limits: DocumentDiffLimits(maxLineDisplayLength: 80))
        let lines = try XCTUnwrap(diff.hunks.first?.lines)
        XCTAssertEqual(lines.map(\.displayText), ["…", "…"])
        XCTAssertTrue(lines.allSatisfy { $0.isClipped && $0.text.utf16.count == 5_004 })
    }

    func testLeadingContextCannotConsumeEntireDisplayBudget() throws {
        let prefix = String(repeating: "same\n", count: 30)
        for context in [20, Int.max] {
            let limits = DocumentDiffLimits(maxDisplayedLines: 20, contextLines: context)
            let diff = DocumentDiffEngine.diff(prior: prefix + "old\nend", current: prefix + "new\nend", limits: limits)
            let hunk = try XCTUnwrap(diff.hunks.first)
            XCTAssertEqual(hunk.lines.count, 20)
            XCTAssertEqual(hunk.lines.filter { $0.kind != .context }.map(\.text), ["old", "new"])
            XCTAssertEqual(hunk.jumpTargetCurrentLineNumber, 31)
            XCTAssertEqual(diff.summary.omittedHunks, 0)
            XCTAssertEqual(diff.truncationReason, .displayLineLimitReached(shownLines: 20, limitLines: 20))
        }
    }

    func testLargeDisplayLimitsDoNotOverflow() {
        let prefix = String(repeating: "same\n", count: 5)
        for context in [3, Int.max] {
            let limits = DocumentDiffLimits(maxDisplayedLines: .max, contextLines: context)
            let diff = DocumentDiffEngine.diff(prior: prefix + "old", current: prefix + "new", limits: limits)
            XCTAssertEqual(diff.hunks.first?.lines.count, min(context, 5) + 2)
            XCTAssertFalse(diff.isTruncated)
        }
    }

    func testZeroContextHeadersAnchorEmptySideAfterPrecedingLine() {
        let limits = DocumentDiffLimits(contextLines: 0)
        for (index, text) in ["X\nA\nB", "A\nX\nB", "A\nB\nX"].enumerated() {
            let insert = DocumentDiffEngine.diff(prior: "A\nB", current: text, limits: limits)
            let delete = DocumentDiffEngine.diff(prior: text, current: "A\nB", limits: limits)
            XCTAssertEqual(insert.hunks.first?.headerRangeLabel, "@@ -\(index),0 +\(index + 1),1 @@")
            XCTAssertEqual(delete.hunks.first?.headerRangeLabel, "@@ -\(index + 1),1 +\(index),0 @@")
            XCTAssertEqual(delete.hunks.first?.jumpTargetCurrentLineNumber, max(1, index))
        }
    }

    func testFallbackBoundsDensePreviewsByLineCountForBothInputGuards() {
        let limits = DocumentDiffLimits.default
        for ending in ["\n", "\r", "\r\n"] {
            let tail = String(repeating: "x" + ending, count: limits.maxLinesPerSide)
            let prior = "old" + ending + tail
            let current = "new" + ending + tail
            let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .markdown)
            XCTAssertTrue(result.isBoundedFallback)
            XCTAssertEqual(result.truncationReason, .lineCountExceeded(
                priorLines: limits.maxLinesPerSide, currentLines: limits.maxLinesPerSide, limitLines: limits.maxLinesPerSide
            ))
            XCTAssertEqual(result.hunks.count, 1)
            XCTAssertEqual(result.summary.addedLines, 1)
            XCTAssertEqual(result.summary.removedLines, 1)
        }

        let dense = String(repeating: "x\n", count: 2_001)
        let oversized = dense + String(repeating: "z", count: limits.maxInputBytes)
        let result = DocumentDiffEngine.diff(prior: oversized, current: "new\n" + dense, format: .markdown)
        XCTAssertTrue(result.isBoundedFallback)
        XCTAssertEqual(result.truncationReason, .inputExceedsByteLimit(
            priorBytes: oversized.utf8.count, currentBytes: dense.utf8.count + 4, limitBytes: limits.maxInputBytes
        ))
        let opening = result.hunks.first?.lines.first { $0.kind == .added }
        XCTAssertEqual(opening?.text, "new")
        XCTAssertEqual(opening?.currentLineNumber, 1)
    }

    func testOversizedInputTriggersImmediateBoundedFallback() {
        let tightLimits = DocumentDiffLimits(maxInputBytes: 4_096, fallbackPreviewBytes: 1_024)
        let prior = String(repeating: "Alpha line with steady content.\n", count: 200)
        let current = "Changed opening line.\n" + String(repeating: "Alpha line with steady content.\n", count: 200)

        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .markdown, limits: tightLimits)
        XCTAssertTrue(result.isBoundedFallback)
        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(
            result.truncationReason,
            .inputExceedsByteLimit(
                priorBytes: prior.utf8.count,
                currentBytes: current.utf8.count,
                limitBytes: tightLimits.maxInputBytes
            )
        )
        XCTAssertNotNil(result.fallbackMessage)
        // Bounded preview still surfaces the change in the first 1 KiB
        let opening = result.hunks.first?.lines.first { $0.kind == .added }
        XCTAssertEqual(opening?.text, "Changed opening line.")
        XCTAssertEqual(opening?.currentLineNumber, 1)
    }

    func testPathologicalCompletelyDifferentInputRespectsEditComplexityBudget() {
        let prior = (0..<1_500).map { "prior-only-line-\($0)" }.joined(separator: "\n")
        let current = (0..<1_500).map { "current-only-line-\($0)" }.joined(separator: "\n")
        let tightLimits = DocumentDiffLimits(
            maxEditDistance: 128,
            maxDisplayedLines: 200
        )

        let start = CFAbsoluteTimeGetCurrent()
        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .markdown, limits: tightLimits)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(result.truncationReason, .editComplexityLimitReached(budget: 128))
        let totalDisplayed = result.hunks.reduce(0) { $0 + $1.lines.count }
        XCTAssertLessThanOrEqual(totalDisplayed, tightLimits.maxDisplayedLines)
        XCTAssertLessThan(elapsed, 1.0, "Adversarial diff must respect complexity cap rapidly.")
    }

    func testMinifiedSingleLineHTMLClipsDisplayTextSafelyWithoutSplittingEmoji() throws {
        let prefix = "<html><body><div>" + String(repeating: "🚀", count: 1_500)
        let priorHTML = prefix + "old</div></body></html>"
        let currentHTML = prefix + "new</div></body></html>"

        let limits = DocumentDiffLimits(
            maxLineDisplayLength: 120,
            maxInlineDiffLineLength: 100
        )

        let result = DocumentDiffEngine.diff(prior: priorHTML, current: currentHTML, format: .html, limits: limits)
        XCTAssertEqual(result.hunks.count, 1)

        let hunk = try XCTUnwrap(result.hunks.first)
        let addedLine = try XCTUnwrap(hunk.lines.first(where: { $0.kind == .added }))
        XCTAssertTrue(addedLine.isClipped)
        XCTAssertTrue(addedLine.displayText.hasSuffix("…"))
        let clippedPrefix = String(addedLine.displayText.dropLast())
        // The 120-unit limit falls inside the 52nd rocket, so the prefix ends before it.
        XCTAssertEqual(clippedPrefix, "<html><body><div>" + String(repeating: "🚀", count: 51))
        XCTAssertTrue(addedLine.inlineHighlights.isEmpty, "Clipped/oversized single lines must skip intraline diff.")
        XCTAssertEqual(addedLine.displayText.utf16.count, limits.maxLineDisplayLength)
    }

    func testDisplayHunkLimitTruncatesCleanlyWithAccurateSummaryTotals() {
        var priorLines: [String] = []
        var currentLines: [String] = []
        for section in 0..<12 {
            priorLines.append("## Section \(section)")
            currentLines.append("## Section \(section)")
            for row in 0..<8 {
                let text = "Row \(section)-\(row) baseline"
                priorLines.append(text)
                currentLines.append(row == 4 ? "Row \(section)-\(row) revised" : text)
            }
        }

        let limits = DocumentDiffLimits(maxHunks: 3, contextLines: 1)
        let result = DocumentDiffEngine.diff(
            prior: priorLines.joined(separator: "\n"),
            current: currentLines.joined(separator: "\n"),
            format: .markdown,
            limits: limits
        )

        XCTAssertEqual(result.hunks.count, 3)
        XCTAssertEqual(result.summary.totalHunks, 12)
        XCTAssertEqual(result.summary.displayedHunks, 3)
        XCTAssertEqual(result.summary.omittedHunks, 9)
        XCTAssertEqual(result.summary.changedSections.count, 12)
        XCTAssertTrue(result.isTruncated)
        XCTAssertEqual(result.truncationReason, .displayHunkLimitReached(totalHunks: 12, shownHunks: 3))
    }
}
