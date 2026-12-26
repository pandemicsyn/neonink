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

    func testInsertionAndDeletionBetweenCanonicallyEqualEdgesKeepOriginalIndices() {
        let prior = "Café\r\n🍵\r\n🍵\r\n"
        let current = "Cafe\u{301}\n🍵\nnew\n🍵\n"
        let diff = DocumentDiffEngine.diff(prior: prior, current: current)
        XCTAssertEqual(diff.summary.addedLines, 1)
        XCTAssertEqual(diff.summary.removedLines, 0)
        XCTAssertEqual(diff.hunks.first?.jumpTargetCurrentLineNumber, 3)
        XCTAssertEqual(diff.hunks.first?.jumpTargetCurrentUTF16Offset, "Cafe\u{301}\n🍵\n".utf16.count)

        let before = UTF16TextUtilities.splitLines(prior).lines
        let after = UTF16TextUtilities.splitLines(current).lines
        let forward = DocumentDiffEngine.computeLineCorrespondence(priorLines: before, currentLines: after)
        let reverse = DocumentDiffEngine.computeLineCorrespondence(priorLines: after, currentLines: before)
        XCTAssertEqual(forward.priorToCurrentExact, [0, 1, 3])
        XCTAssertEqual(reverse.priorToCurrentExact, [0, 1, nil, 2])
    }

    func testRepeatedLinesAtBothEdgesDoNotHideInteriorMatches() {
        let before = UTF16TextUtilities.splitLines("same\nold\nsame\nold\nsame").lines
        let after = UTF16TextUtilities.splitLines("same\nnew\nsame\nnew\nsame").lines
        let mapping = DocumentDiffEngine.computeLineCorrespondence(priorLines: before, currentLines: after)
        XCTAssertEqual(mapping.priorToCurrentExact, [0, nil, 2, nil, 4])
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

    func testInsertSectionAboveProducesAccurateHunkLineNumbersUTF16OffsetsAndSectionHeader() {
        let prior = """
        # Migration Plan

        ## Overview

        Dual-write begins at 09:00 UTC.

        ## Rollout

        Start with 5% traffic in us-west.
        Confirm replication lag stays under 50ms.
        """

        let current = """
        # Migration Plan

        ## Overview

        Dual-write begins at 09:00 UTC.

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

        let hunk = result.hunks[0]
        XCTAssertEqual(hunk.addedCount, 5)
        XCTAssertEqual(hunk.removedCount, 0)

        // Verify every currentUTF16Offset points to the exact line text in `current`
        let currentNS = current as NSString
        for line in hunk.lines {
            if let offset = line.currentUTF16Offset {
                let lineLength = (line.text as NSString).length
                let slice = currentNS.substring(with: NSRange(location: offset, length: lineLength))
                XCTAssertEqual(slice, line.text, "currentUTF16Offset must match exact UTF-16 coordinates.")
            }
        }
    }

    func testHTMLSourceDiffExtractsHTMLSectionHeadingAndIgnoresScripts() {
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
        XCTAssertEqual(result.hunks[0].sectionHeading, "Quarterly Benchmark › Latency Summary")
        XCTAssertEqual(result.summary.changedSections, ["Quarterly Benchmark › Latency Summary"])
    }

    // MARK: - Intraline Highlights & Unicode

    func testIntralineHighlightsProduceValidUTF16SpansWithEmoji() throws {
        let prior = "Status 🚀: rollout pauses if error rate exceeds 1.5% in staging."
        let current = "Status 🚀: rollout pauses if error rate exceeds 0.25% in production."

        let result = DocumentDiffEngine.diff(prior: prior, current: current, format: .markdown)
        XCTAssertEqual(result.hunks.count, 1)

        let removedLine = try XCTUnwrap(result.hunks[0].lines.first(where: { $0.kind == .removed }))
        let addedLine = try XCTUnwrap(result.hunks[0].lines.first(where: { $0.kind == .added }))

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
        // ~2 MiB synthetic document (~16,000 lines)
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
        XCTAssertFalse(result.hunks.isEmpty)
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
        XCTAssertFalse(result.hunks.isEmpty)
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

        let addedLine = try XCTUnwrap(result.hunks[0].lines.first(where: { $0.kind == .added }))
        XCTAssertTrue(addedLine.isClipped)
        XCTAssertTrue(addedLine.displayText.hasSuffix("…"))
        let clippedPrefix = String(addedLine.displayText.dropLast())
        XCTAssertTrue(currentHTML.hasPrefix(clippedPrefix), "Clipped display text must preserve whole composed characters without splitting emoji.")
        XCTAssertFalse(clippedPrefix.contains("\u{FFFD}"), "Clipped display text must not contain replacement characters from a split surrogate pair.")
        XCTAssertTrue(addedLine.inlineHighlights.isEmpty, "Clipped/oversized single lines must skip intraline diff.")
        XCTAssertLessThanOrEqual((addedLine.displayText as NSString).length, 124)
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
