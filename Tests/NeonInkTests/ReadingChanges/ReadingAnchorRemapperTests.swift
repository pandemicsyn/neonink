import Foundation
import NeonInkCore
@testable import NeonInkRendering
import XCTest

final class ReadingAnchorRemapperTests: XCTestCase {
    // MARK: - Helpers

    private func renderMarkdown(
        _ markdown: String,
        in root: URL,
        fileName: String = "Plan.md"
    ) async throws -> RenderedMarkdownDocument {
        let fileURL = root.appendingPathComponent(fileName)
        try Data(markdown.utf8).write(to: fileURL, options: .atomic)
        let library = LibraryRecord(displayName: "SyntheticLib", rootPath: root.path)
        let docID = DocumentID(libraryID: library.id, relativePath: fileName)
        let loaded = try DocumentLoader.load(documentID: docID, in: library)
        let ast = try XCTUnwrap(loaded.parsedDocument)
        let snapshot = AppearancePreferences.default.snapshot(for: .light)
        return await MarkdownDocumentRenderer.render(
            document: ast,
            outline: loaded.outline,
            snapshot: snapshot,
            contentWidth: 720
        )
    }

    private func assertValidUTF16Boundary(_ offset: Int, in text: String, file: StaticString = #filePath, line: UInt = #line) {
        let ns = text as NSString
        if ns.length == 0 {
            XCTAssertEqual(offset, 0, file: file, line: line)
            return
        }
        guard (0..<ns.length).contains(offset) else {
            return XCTFail("UTF-16 offset \(offset) outside 0..<\(ns.length)", file: file, line: line)
        }
        let composed = ns.rangeOfComposedCharacterSequence(at: offset)
        XCTAssertEqual(
            composed.location,
            offset,
            "UTF-16 offset \(offset) split a composed character sequence starting at \(composed.location).",
            file: file,
            line: line
        )
    }

    // MARK: - M2 Core Scenario: Insert Section Above Current Paragraph

    func testInsertSectionAboveCurrentParagraphRenderedMarkdown() async throws {
        let root = try makeTempDirectory(prefix: "InsertAboveRendered")
        defer { try? FileManager.default.removeItem(at: root) }

        let targetParagraph = "Drain canary workers for 120 seconds before reversing the schema pointer."

        let priorMarkdown = """
        # Storage Migration Plan

        Summary of the zero-downtime migration from v1 to v2.

        ## Overview

        All active writers dual-write during the cutover window.

        ## Rollout

        Start with 5% of read replicas in us-west.

        \(targetParagraph)

        Confirm replication lag stays below 50ms before expanding traffic.

        ## Post-Cutover

        Archive legacy snapshots after seven days.
        """

        let insertedSection = """
        ## Security Review

        The audit team verified encryption-at-rest keys and token rotation scopes across every staging cluster.

        - Confirm KMS key aliases match the production environment.
        - Verify read-only service accounts cannot invoke cutover endpoints.
        - Capture signed approval logs before starting traffic shifts.

        Additional verification notes covering backup snapshots, audit trails, and automated alerting thresholds for every shard in the fleet.
        """

        let revisedMarkdown = priorMarkdown.replacingOccurrences(
            of: "## Rollout",
            with: "\(insertedSection)\n\n## Rollout"
        )

        let priorRendered = try await renderMarkdown(priorMarkdown, in: root, fileName: "Prior.md")
        let currentRendered = try await renderMarkdown(revisedMarkdown, in: root, fileName: "Current.md")

        let priorNS = priorRendered.attributedString.string as NSString
        let currentNS = currentRendered.attributedString.string as NSString

        let priorTargetRange = priorNS.range(of: targetParagraph)
        let expectedCurrentRange = currentNS.range(of: targetParagraph)
        XCTAssertNotEqual(priorTargetRange.location, NSNotFound)
        XCTAssertNotEqual(expectedCurrentRange.location, NSNotFound)
        XCTAssertGreaterThan(
            expectedCurrentRange.location,
            priorTargetRange.location + 200,
            "Inserted section must significantly shift the paragraph UTF-16 offset."
        )

        let anchor = priorRendered.makeReadingAnchor(
            atCharacterOffset: priorTargetRange.location,
            scrollFraction: 0.52
        )

        // 1. Remap with prior + current rendered documents
        let remappedWithPrior = ReadingAnchorRemapper.remap(
            anchor: anchor,
            from: .renderedMarkdown(priorRendered),
            to: .renderedMarkdown(currentRendered)
        )
        XCTAssertEqual(remappedWithPrior.utf16Offset, expectedCurrentRange.location)
        XCTAssertEqual(remappedWithPrior.anchor.characterOffset, expectedCurrentRange.location)
        XCTAssertEqual(remappedWithPrior.anchor.headingPath, ["Storage Migration Plan", "Rollout"])
        XCTAssertFalse(remappedWithPrior.wasPassageRemoved)
        XCTAssertGreaterThanOrEqual(remappedWithPrior.confidence, 0.9)
        assertValidUTF16Boundary(remappedWithPrior.utf16Offset, in: currentRendered.attributedString.string)

        // 2. Stateless remap (e.g. after app relaunch) also lands on the exact shifted paragraph
        let remappedStateless = ReadingAnchorRemapper.remap(
            anchor: anchor,
            to: .renderedMarkdown(currentRendered)
        )
        XCTAssertEqual(remappedStateless.utf16Offset, expectedCurrentRange.location)
        XCTAssertFalse(remappedStateless.wasPassageRemoved)
        assertValidUTF16Boundary(remappedStateless.utf16Offset, in: currentRendered.attributedString.string)
    }

    /// Fails when the anchor is missing or repeated, so an insertion can never silently change nothing.
    private func inserting(
        _ block: String, after anchor: String, in document: String, file: StaticString = #filePath, line: UInt = #line
    ) -> String {
        XCTAssertEqual(document.components(separatedBy: anchor).count, 2, "Expected one insertion point", file: file, line: line)
        return document.replacingOccurrences(of: anchor, with: anchor + block)
    }

    // MARK: - Repeated Passages & Repeated Headings

    func testInsertSectionAboveWithIdenticalRepeatedSnippetDisambiguatesCorrectOccurrence() {
        let repeatedLine = "Verify checksums before continuing to the next stage."

        let priorMarkdown = """
        # Release Runbook

        ## Stage One

        Prepare artifacts for staging verification.
        \(repeatedLine)
        Publish staging status to the team channel.

        ## Stage Two

        Deploy canary containers to production.
        \(repeatedLine)
        Monitor error budgets for fifteen minutes.
        """

        // Insert a brand-new section ABOVE Stage One that ALSO contains the exact same repeated sentence
        let currentMarkdown = inserting("""

        ## Preflight Notice

        Confirm automated backups completed overnight.
        \(repeatedLine)
        Record the backup snapshot identifier.

        """, after: "# Release Runbook\n", in: priorMarkdown)

        let priorSnapshot = AnchorDocumentSnapshot.markdownSource(priorMarkdown)
        let currentSnapshot = AnchorDocumentSnapshot.markdownSource(currentMarkdown)

        // User was reading the occurrence inside Stage Two
        let priorNS = priorMarkdown as NSString
        let stageTwoRange = priorNS.range(of: "## Stage Two")
        let priorTarget = priorNS.range(
            of: repeatedLine,
            options: [],
            range: NSRange(location: stageTwoRange.location, length: priorNS.length - stageTwoRange.location)
        )
        XCTAssertNotEqual(priorTarget.location, NSNotFound)

        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: priorTarget.location, scrollFraction: 0.78)
        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: priorSnapshot, to: currentSnapshot)

        let currentNS = currentMarkdown as NSString
        let currentStageTwo = currentNS.range(of: "## Stage Two")
        let expectedRange = currentNS.range(
            of: repeatedLine,
            options: [],
            range: NSRange(location: currentStageTwo.location, length: currentNS.length - currentStageTwo.location)
        )

        XCTAssertEqual(result.utf16Offset, expectedRange.location)
        XCTAssertEqual(result.anchor.headingPath, ["Release Runbook", "Stage Two"])
        XCTAssertFalse(result.wasPassageRemoved)
        XCTAssertFalse(result.wasAmbiguous)
    }

    func testRepeatedHeadingsAndRepeatedParagraphsInsideSameSection() {
        let repeatedItem = "Run automated rollback verification."

        let priorMarkdown = """
        # Operations

        ## Checklist

        Alpha preface.
        \(repeatedItem)
        Alpha epilogue.

        ## Checklist

        Beta preface.
        \(repeatedItem)
        Middle commentary separating identical items.
        \(repeatedItem)
        Beta epilogue.
        """

        // Insert a long block above both Checklist sections
        let currentMarkdown = inserting("""

        ## Executive Context

        New introductory section shifting all repeated Checklist sections down significantly.

        """, after: "# Operations\n", in: priorMarkdown)

        let priorSnapshot = AnchorDocumentSnapshot.markdownSource(priorMarkdown)
        let currentSnapshot = AnchorDocumentSnapshot.markdownSource(currentMarkdown)

        // Locate the SECOND occurrence inside the SECOND `## Checklist` (right before "Beta epilogue.")
        let priorNS = priorMarkdown as NSString
        let betaEpilogue = priorNS.range(of: "Beta epilogue.")
        let priorTarget = priorNS.range(
            of: repeatedItem,
            options: [.backwards],
            range: NSRange(location: 0, length: betaEpilogue.location)
        )
        XCTAssertNotEqual(priorTarget.location, NSNotFound)

        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: priorTarget.location, scrollFraction: 0.88)
        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: priorSnapshot, to: currentSnapshot)

        let currentNS = currentMarkdown as NSString
        let currentBetaEpilogue = currentNS.range(of: "Beta epilogue.")
        let expectedRange = currentNS.range(
            of: repeatedItem,
            options: [.backwards],
            range: NSRange(location: 0, length: currentBetaEpilogue.location)
        )

        XCTAssertEqual(result.utf16Offset, expectedRange.location)
        XCTAssertFalse(result.wasPassageRemoved)
    }

    // MARK: - Removed Passages & Fuzzy Recovery

    func testRemovedPassageRelocatesToSurvivingNeighborAndFlagsRemoval() {
        let removedParagraph = "Legacy manual failover script runs from the bastion host."
        let followingParagraph = "Automated health probes promote the standby replica within ten seconds."

        let priorMarkdown = """
        # Failover Guide

        ## Procedure

        Confirm primary telemetry has stopped reporting heartbeats.

        \(removedParagraph)

        \(followingParagraph)
        """

        let currentMarkdown = """
        # Failover Guide

        ## Prerequisites

        Added prerequisites section above the failover procedure.

        ## Procedure

        Confirm primary telemetry has stopped reporting heartbeats.

        \(followingParagraph)
        """

        let priorSnapshot = AnchorDocumentSnapshot.markdownSource(priorMarkdown)
        let currentSnapshot = AnchorDocumentSnapshot.markdownSource(currentMarkdown)

        let priorNS = priorMarkdown as NSString
        let removedRange = priorNS.range(of: removedParagraph)
        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: removedRange.location, scrollFraction: 0.65)

        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: priorSnapshot, to: currentSnapshot)

        let expectedNeighborRange = (currentMarkdown as NSString).range(of: followingParagraph)
        XCTAssertTrue(result.wasPassageRemoved)
        XCTAssertEqual(result.strategy, .removedPassageNeighbor)
        XCTAssertEqual(result.utf16Offset, expectedNeighborRange.location)
        assertValidUTF16Boundary(result.utf16Offset, in: currentMarkdown)
    }

    func testRemovedEntireSubsectionFallsBackToParentHeading() {
        let priorMarkdown = """
        # Architecture

        ## Storage Engine

        ### Legacy WAL Format

        Old write-ahead log notes that will be deleted altogether.

        ## Query Planner

        Cost-based optimizer details.
        """

        let currentMarkdown = """
        # Architecture

        ## Storage Engine

        Streamlined storage overview after removing the legacy WAL subsection.

        ## Query Planner

        Cost-based optimizer details.
        """

        let priorSnapshot = AnchorDocumentSnapshot.markdownSource(priorMarkdown)
        let currentSnapshot = AnchorDocumentSnapshot.markdownSource(currentMarkdown)

        let oldRange = (priorMarkdown as NSString).range(of: "Old write-ahead log notes")
        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: oldRange.location, scrollFraction: 0.45)

        // Stateless remap (no prior snapshot) falls back cleanly to surviving parent heading `## Storage Engine`
        let result = ReadingAnchorRemapper.remap(anchor: anchor, to: currentSnapshot)
        let expectedHeadingRange = (currentMarkdown as NSString).range(of: "## Storage Engine")

        XCTAssertTrue(result.wasPassageRemoved)
        XCTAssertEqual(result.strategy, .headingFallback)
        XCTAssertEqual(result.utf16Offset, expectedHeadingRange.location)
    }

    func testPartiallyEditedParagraphRecoversViaFuzzyMatch() {
        let priorMarkdown = """
        # Launch Plan

        ## Rollback

        Pause traffic shifting immediately if p99 latency exceeds 250ms for two consecutive minutes across primary shards.

        ## Notes

        Closing remarks.
        """

        let currentMarkdown = """
        # Launch Plan

        ## Pre-Launch Checks

        Added pre-launch checklist above rollback.

        ## Rollback

        Halt traffic shifting immediately whenever p99 latency exceeds 200ms for three consecutive minutes across primary shards.

        ## Notes

        Closing remarks.
        """

        let priorSnapshot = AnchorDocumentSnapshot.markdownSource(priorMarkdown)
        let currentSnapshot = AnchorDocumentSnapshot.markdownSource(currentMarkdown)

        let priorRange = (priorMarkdown as NSString).range(of: "Pause traffic shifting immediately")
        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: priorRange.location, scrollFraction: 0.5)

        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: priorSnapshot, to: currentSnapshot)
        let revisedRange = (currentMarkdown as NSString).range(of: "Halt traffic shifting immediately")

        XCTAssertFalse(result.wasPassageRemoved)
        XCTAssertEqual(result.strategy, .fuzzyParagraphMatch)
        XCTAssertEqual(result.utf16Offset, revisedRange.location)
    }

    // MARK: - Unicode, Emoji Surrogate Pairs & UTF-16 Boundary Safety

    func testUnicodeSurrogatePairsCombiningMarksAndUTF16BoundarySafety() {
        // Contains surrogate-pair emojis (🚀, 👨‍👩‍👧‍👦), CJK, NFC café, and curly quotes
        let priorMarkdown = """
        # 日本語ガイド 🚀

        ## カフェ設定

        Deploy 👨‍👩‍👧‍👦 “café” telemetry with\u{00A0}zero downtime.
        """

        // Revised version inserts emoji-heavy preamble above AND changes NFC café -> NFD cafe\u{0301} + straight quotes + normal space
        let currentMarkdown = """
        # 日本語ガイド 🚀

        ## 新しい導入 🧪✨

        👨‍👩‍👧‍👦 🚀 Preamble packed with multi-unit UTF-16 emojis and 漢字 characters.

        ## カフェ設定

        Deploy 👨‍👩‍👧‍👦 "cafe\u{0301}" telemetry with zero downtime.
        """

        let priorSnapshot = AnchorDocumentSnapshot.markdownSource(priorMarkdown)
        let currentSnapshot = AnchorDocumentSnapshot.markdownSource(currentMarkdown)

        let priorNS = priorMarkdown as NSString
        let targetRange = priorNS.range(of: "Deploy 👨‍👩‍👧‍👦")
        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: targetRange.location, scrollFraction: 0.8)

        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: priorSnapshot, to: currentSnapshot)
        let expectedRange = (currentMarkdown as NSString).range(of: "Deploy 👨‍👩‍👧‍👦")

        XCTAssertEqual(result.utf16Offset, expectedRange.location)
        XCTAssertFalse(result.wasPassageRemoved)
        assertValidUTF16Boundary(result.utf16Offset, in: currentMarkdown)

        // Deliberately supply a mid-surrogate UTF-16 offset (inside 🚀) with no snippet;
        // remapper must snap to a clean composed character boundary and never split the surrogate pair.
        let rocketRange = (currentMarkdown as NSString).range(of: "🚀")
        XCTAssertEqual(rocketRange.length, 2, "🚀 must be a 2-unit UTF-16 surrogate pair.")
        let midSurrogateAnchor = ReadingAnchor(
            headingPath: [],
            snippet: "",
            characterOffset: rocketRange.location + 1,
            scrollFraction: 0
        )
        let snapped = ReadingAnchorRemapper.remap(anchor: midSurrogateAnchor, to: currentSnapshot)
        XCTAssertEqual(snapped.utf16Offset, rocketRange.location)
        assertValidUTF16Boundary(snapped.utf16Offset, in: currentMarkdown)
    }

    // MARK: - HTML Source Anchor Relocation

    func testHTMLSourceAnchorRelocationWithInsertedSectionAndIgnoredScripts() {
        let targetHTMLParagraph = "<p>Median parse latency dropped from 142ms to 38ms across the 2 MiB corpus.</p>"

        let priorHTML = """
        <!doctype html>
        <html>
        <head>
          <title>Benchmark Report</title>
          <style>/* <h2>Ignored Style Heading</h2> */ body { font-family: sans-serif; }</style>
          <script>const fake = "<h2>Ignored Script Heading</h2>";</script>
        </head>
        <body>
          <h1>Reader Benchmark Report</h1>
          <h2>Latency Summary</h2>
          \(targetHTMLParagraph)
          <h2>Memory Profile</h2>
          <p>Peak resident memory stayed below 85 MiB.</p>
        </body>
        </html>
        """

        let currentHTML = inserting("""
          <!-- <h2>Commented Heading</h2> -->
          <section>
            <h2>Executive Highlights</h2>
            <p>Added high-level summary before the latency breakdown.</p>
          </section>

        """, after: "<h1>Reader Benchmark Report</h1>\n", in: priorHTML)

        let priorSnapshot = AnchorDocumentSnapshot.htmlSource(priorHTML)
        let currentSnapshot = AnchorDocumentSnapshot.htmlSource(currentHTML)

        // Verify <script>, <style>, and HTML comments did not pollute extracted headings
        XCTAssertEqual(
            priorSnapshot.headings.map(\.title),
            ["Reader Benchmark Report", "Latency Summary", "Memory Profile"]
        )
        XCTAssertEqual(
            currentSnapshot.headings.map(\.title),
            ["Reader Benchmark Report", "Executive Highlights", "Latency Summary", "Memory Profile"]
        )

        let priorTarget = (priorHTML as NSString).range(of: targetHTMLParagraph)
        let expectedCurrent = (currentHTML as NSString).range(of: targetHTMLParagraph)
        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: priorTarget.location, scrollFraction: 0.55)

        let result = ReadingAnchorRemapper.remap(
            anchor: anchor,
            from: priorSnapshot,
            to: currentSnapshot
        )

        XCTAssertEqual(result.utf16Offset, expectedCurrent.location)
        XCTAssertEqual(result.anchor.headingPath, ["Reader Benchmark Report", "Latency Summary"])
        XCTAssertFalse(result.wasPassageRemoved)
        assertValidUTF16Boundary(result.utf16Offset, in: currentHTML)
    }

    // MARK: - Edge Cases & Large Input

    func testEmptyAndOutOfBoundsFallbacks() {
        let targetSnapshot = AnchorDocumentSnapshot.markdownSource("# Title\n\nShort body paragraph.\n")
        let emptySnapshot = AnchorDocumentSnapshot.markdownSource("")

        var staleAnchor = ReadingAnchor(
            headingPath: ["Missing"],
            snippet: "Deleted sentence",
            characterOffset: 99_999,
            scrollFraction: 0.5
        )

        let emptyResult = ReadingAnchorRemapper.remap(anchor: staleAnchor, to: emptySnapshot)
        XCTAssertEqual(emptyResult.strategy, .emptyDocument)
        XCTAssertEqual(emptyResult.utf16Offset, 0)
        XCTAssertTrue(emptyResult.wasPassageRemoved)

        for (fraction, offset) in [(0.5, 15), (0.9, 27)] {
            staleAnchor.scrollFraction = fraction
            let scrollFallback = ReadingAnchorRemapper.remap(anchor: staleAnchor, to: targetSnapshot)
            XCTAssertEqual(scrollFallback.strategy, .scrollFractionFallback)
            XCTAssertTrue(scrollFallback.wasPassageRemoved)
            XCTAssertEqual(scrollFallback.utf16Offset, offset)
            assertValidUTF16Boundary(scrollFallback.utf16Offset, in: targetSnapshot.text)
        }
    }

    func testMarkdownAndHTMLNumberRepeatedHeadingPathsTheSameWay() {
        let titles = [(1, "Plan"), (3, "Risks"), (2, "Risks"), (3, "Cost"), (2, "risks"), (1, "Plan"), (2, "Risks")]
        let markdown = titles.map { String(repeating: "#", count: $0) + " " + $1 }
        let html = titles.map { "<h\($0)>\($1)</h\($0)>" }
        for (lines, headings) in [
            (markdown, SourceHeadingExtractor.extractMarkdownHeadings(from: markdown.joined(separator: "\n"))),
            (html, SourceHeadingExtractor.extractHTMLHeadings(from: html.joined(separator: "\n")))
        ] {
            let text = lines.joined(separator: "\n") as NSString
            XCTAssertEqual(headings.map(\.headingPath), [
                ["Plan"], ["Plan", "Risks"], ["Plan", "Risks"], ["Plan", "Risks", "Cost"], ["Plan", "risks"], ["Plan"], ["Plan", "Risks"]
            ])
            XCTAssertEqual(headings.map(\.pathOccurrenceIndex), [0, 0, 1, 0, 2, 1, 3])
            XCTAssertEqual(headings.map(\.index), Array(0..<7))
            XCTAssertEqual(headings.map { text.substring(with: $0.utf16Range) }, lines)
        }
    }

    func testSavedAnchorDoesNotAssumeFirstHeadingOccurrence() {
        let text = "## Survey\n\n🪸 Low tide\n\n## Survey\n\n🪸 Low tide"
        let snapshot = AnchorDocumentSnapshot.markdownSource(text)
        let offset = (text as NSString).range(of: "🪸", options: .backwards).location
        var anchor = snapshot.makeReadingAnchor(atUTF16Offset: offset, scrollFraction: 0)
        XCTAssertEqual(ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot).utf16Offset, offset)
        anchor.snippet = ""
        XCTAssertEqual(snapshot.headings.count, 2)
        let secondHeading = (text as NSString).range(of: "## Survey", options: .backwards).location
        XCTAssertEqual(ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot).utf16Offset, secondHeading)
    }

    func testSavedAnchorRecoversEditedLineInRepeatedOrRenamedSection() {
        let prefix = "The tide has turned and the wind is blowing "
        let section = "## Survey\n\n" + prefix + "west.\n\n"
        for heading in ["## Survey", "## Morning", ""] {
            let text = (section + section).replacingOccurrences(of: "## Survey", with: heading)
            let snapshot = AnchorDocumentSnapshot.markdownSource(text)
            let offset = (text as NSString).range(of: prefix, options: .backwards).location
            let anchor = ReadingAnchor(headingPath: ["Survey"], snippet: prefix + "east.", characterOffset: offset - 2)
            let result = ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot)
            XCTAssertEqual(result.utf16Offset, offset)
            XCTAssertEqual(result.strategy, .fuzzyParagraphMatch)
        }
    }

    func testSavedAnchorBeyondCandidateLimit() {
        let text = String(repeating: "Low tide\n\n", count: 900)
        let snapshot = AnchorDocumentSnapshot.markdownSource(text)
        let offset = (text as NSString).range(of: "Low tide", options: .backwards).location
        let anchor = snapshot.makeReadingAnchor(atUTF16Offset: offset, scrollFraction: 0.99)
        XCTAssertEqual(ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot).utf16Offset, offset)

        let prior = AnchorDocumentSnapshot.markdownSource("!" + text)
        let shifted = prior.makeReadingAnchor(atUTF16Offset: offset + 1, scrollFraction: 0.99)
        XCTAssertEqual(ReadingAnchorRemapper.remap(anchor: shifted, to: snapshot).utf16Offset, offset)
    }

    func testContextCanBeatAnExactHitAtTheLateSearchPivot() {
        let repeats = String(repeating: "Low tide\n", count: 900)
        let current = repeats + "Low tide\nLow tide elsewhere\nEnd"
        let prior = AnchorDocumentSnapshot.markdownSource("Low tide\n" + current)
        let anchor = ReadingAnchor(snippet: "Low tide", characterOffset: repeats.utf16.count + 9)
        let context = ReadingAnchorRemapper.captureContext(for: anchor, in: prior)
        // A saved context without a line projection still has the distinctive suffix.
        let result = ReadingAnchorRemapper.remap(context: context, from: nil, to: .markdownSource(current))
        XCTAssertEqual(result.utf16Offset, repeats.utf16.count)
    }

    func testNormalizedMatchOffsetsAfterACombiningMarkAtLineStart() {
        let text = "a\n\u{0301} 🚀\n" + String(repeating: "a-b\n", count: 100)
        let snapshot = AnchorDocumentSnapshot.markdownSource(text)
        for options: NSString.CompareOptions in [[], .backwards] {
            let expected = (text as NSString).range(of: "a-b", options: options)
            let anchor = ReadingAnchor(snippet: "a–b", characterOffset: expected.location)
            let result = ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot)
            XCTAssertEqual(result.strategy, .normalizedMatch)
            XCTAssertEqual(result.matchedRange, expected)
        }
    }

    func testSavedPositionDistinguishesCloseScoresInLongNote() {
        let snapshot = AnchorDocumentSnapshot.markdownSource("X\n\nX\n\n" + String(repeating: "a", count: 200_000))
        let result = ReadingAnchorRemapper.remap(anchor: ReadingAnchor(snippet: "X", characterOffset: 3), to: snapshot)
        XCTAssertEqual(result.utf16Offset, 3)
        XCTAssertTrue(result.wasAmbiguous)
    }

    func testLateNormalizedRepeatKeepsItsPosition() {
        let text = "# Plan\n" + String(repeating: "a–b\n", count: 100)
        let offset = (text as NSString).range(of: "a–b", options: .backwards).location
        let anchor = AnchorDocumentSnapshot.markdownSource(text).makeReadingAnchor(atUTF16Offset: offset, scrollFraction: 0)
        let result = ReadingAnchorRemapper.remap(anchor: anchor, to: .markdownSource(text.replacingOccurrences(of: "–", with: "-")))
        XCTAssertEqual(result.strategy, .normalizedMatch)
        XCTAssertEqual(result.utf16Offset, offset)
    }

    func testShortRepeatUsesExactOrdinalBeforeNearbyMatch() {
        let snapshot = AnchorDocumentSnapshot.markdownSource("a a a")
        let context = ReadingAnchorRemapper.captureContext(atUTF16Offset: 4, scrollFraction: 1, in: snapshot)
        XCTAssertEqual(context.snippetOccurrenceInDocument, 2)
        XCTAssertEqual(ReadingAnchorRemapper.remap(context: context, from: snapshot, to: snapshot).utf16Offset, 4)
    }

    func testOverlappingRepeatKeepsExactStart() {
        let snapshot = AnchorDocumentSnapshot.markdownSource(String(repeating: "a", count: 320))
        let anchor = snapshot.makeReadingAnchor(atUTF16Offset: 100, scrollFraction: 0)
        XCTAssertEqual(ReadingAnchorRemapper.captureContext(for: anchor, in: snapshot).anchor.characterOffset, 100)
        XCTAssertEqual(ReadingAnchorRemapper.remap(anchor: anchor, to: snapshot).utf16Offset, 100)
    }

    func testRemovedPassageUsesRepeatedNeighborClosestToProjection() {
        let prefix = "# Plan\n\nSee summary here\n\nMore details\n\n"
        let prior = AnchorDocumentSnapshot.markdownSource(prefix + "Gone\nSee summary here")
        let anchor = prior.makeReadingAnchor(atUTF16Offset: prefix.utf16.count, scrollFraction: 0)
        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: prior, to: .markdownSource(prefix + "See summary here"))
        XCTAssertEqual(result.strategy, .removedPassageNeighbor)
        XCTAssertTrue(result.wasPassageRemoved)
        XCTAssertEqual(result.utf16Offset, prefix.utf16.count)
    }

    func testMultipleSurvivingLinesAloneDoNotCountAsAnEditedPassage() {
        let prefix = "# Plan\n\n"
        let neighbors = "See summary here\nMore details"
        let prior = AnchorDocumentSnapshot.markdownSource(prefix + "Gone\n" + neighbors)
        let anchor = prior.makeReadingAnchor(atUTF16Offset: prefix.utf16.count, scrollFraction: 0)
        let removed = ReadingAnchorRemapper.remap(anchor: anchor, from: prior, to: .markdownSource(prefix + neighbors))
        XCTAssertEqual(removed.strategy, .removedPassageNeighbor)
        XCTAssertTrue(removed.wasPassageRemoved)
        XCTAssertEqual(removed.utf16Offset, prefix.utf16.count)

        let revised = ReadingAnchorRemapper.remap(anchor: anchor, from: prior, to: .markdownSource(prefix + "Revised\n" + neighbors))
        XCTAssertEqual(revised.strategy, .fuzzyParagraphMatch)
        XCTAssertFalse(revised.wasPassageRemoved)
    }

    func testSurvivingSuffixInOriginalSectionBeatsPrefixElsewhere() {
        let prefix = String(repeating: "p", count: 20)
        let suffix = String(repeating: "s", count: 20)
        let start = "# A\n" + prefix + String(repeating: "a", count: 20) + "\n\n# B\n"
        let prior = AnchorDocumentSnapshot.markdownSource(start + prefix + suffix)
        let anchor = prior.makeReadingAnchor(atUTF16Offset: start.utf16.count, scrollFraction: 0)
        let current = AnchorDocumentSnapshot.markdownSource(start + String(repeating: "b", count: 20) + suffix)
        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: prior, to: current)
        XCTAssertEqual(result.strategy, .fuzzyParagraphMatch)
        XCTAssertEqual(result.utf16Offset, start.utf16.count + 20)
    }

    func testReadingPositionDecodingAndProjectionRespectBounds() throws {
        for (fraction, expected) in [(0.0, 0), (1.0, 2), (1e30, 2), (-1e30, 0)] {
            let json = #"{"characterOffset":-1,"scrollFraction":\#(fraction),"snippet":"","headingPath":[],"coordinateSpace":"editor"}"#
            let anchor = try JSONDecoder().decode(ReadingAnchor.self, from: Data(json.utf8))
            XCTAssertEqual(anchor.characterOffset, 0)
            XCTAssertEqual(anchor.coordinateSpace, .editor)
            XCTAssertEqual(anchor.scrollFraction, Double(expected) / 2)
            XCTAssertEqual(ReadingAnchorRemapper.remap(anchor: anchor, to: .markdownSource("abc")).utf16Offset, expected)
        }
        var changed = ReadingAnchor()
        changed.snippet = "X"
        changed.scrollFraction = .nan
        let repeated = ReadingAnchorRemapper.remap(anchor: changed, to: .markdownSource("X X"))
        XCTAssertTrue(repeated.wasAmbiguous)
        XCTAssertEqual(repeated.utf16Offset, 0)
        changed.snippet = ""
        changed.scrollFraction = 1e30
        XCTAssertEqual(ReadingAnchorRemapper.remap(anchor: changed, to: .markdownSource("abc")).utf16Offset, 2)
    }

    func testExtremeUTF16RangesClampBeforeSnapping() {
        let huge = NSRange(location: 1, length: Int.max)
        XCTAssertEqual(UTF16TextUtilities.safeRange(huge, in: "ab"), NSRange(location: 1, length: 1))
        XCTAssertEqual(UTF16TextUtilities.safeSubstring(in: "ab", range: huge), "b")
        XCTAssertEqual(UTF16TextUtilities.safeSubstring(in: "ab", range: NSRange(location: -1, length: 2)), "a")
        XCTAssertEqual(UTF16TextUtilities.safeSubstring(in: "🚀b", range: huge), "🚀b")
    }

    func testIgnoredHTMLCannotConsumeHeadingsOrShiftTheirRanges() {
        let first = "<h2>Visible</h2>"
        let second = "<h3>Neon<strong>Ink</strong><br>Guide</h3>"
        let source = "<!-- 🚀 <h2> -->" + first + "<script>'<h3>'</script><style><h3></style>" + second
        let headings = SourceHeadingExtractor.extractHTMLHeadings(from: source)
        XCTAssertEqual(headings.map(\.utf16Range), [first, second].map { (source as NSString).range(of: $0) })
        XCTAssertEqual(headings.last?.headingPath, ["Visible", "NeonInk Guide"])
    }

    func testHTMLEntitiesDecodeOnlyOnce() {
        let headings = SourceHeadingExtractor.extractHTMLHeadings(from: "<h2>Write &amp;lt; and &amp;#65; then &#65; &#x1F680;</h2>")
        XCTAssertEqual(headings.map(\.title), ["Write &lt; and &#65; then A 🚀"])
    }

    func testLargeDocumentAnchorRelocationRemainsFastAndAccurate() {
        var sections: [String] = ["# Synthetic Large Manual\n"]
        sections.reserveCapacity(1_500)
        for i in 0..<1_400 {
            sections.append("## Section \(i)\n\nTelemetry sample \(i): steady calibration metrics recorded cleanly across all nodes in cluster \(i % 16).\n")
        }
        let targetLine = "Unique final verification paragraph for cluster 9999 after prolonged burn-in."
        sections.append("## Final Verification\n\n\(targetLine)\n")
        let priorDoc = sections.joined(separator: "\n")

        let insertedAbove = "## Newly Inserted Audit Section\n\n" + String(repeating: "Audit compliance entry verified.\n", count: 80) + "\n"
        let currentDoc = insertedAbove + priorDoc

        let priorSnapshot = AnchorDocumentSnapshot.markdownSource(priorDoc)
        let currentSnapshot = AnchorDocumentSnapshot.markdownSource(currentDoc)

        let priorTarget = (priorDoc as NSString).range(of: targetLine)
        let expectedCurrent = (currentDoc as NSString).range(of: targetLine)
        let anchor = priorSnapshot.makeReadingAnchor(atUTF16Offset: priorTarget.location, scrollFraction: 0.99)

        let start = CFAbsoluteTimeGetCurrent()
        let result = ReadingAnchorRemapper.remap(anchor: anchor, from: priorSnapshot, to: currentSnapshot)
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        XCTAssertEqual(result.utf16Offset, expectedCurrent.location)
        XCTAssertFalse(result.wasPassageRemoved)
        XCTAssertLessThan(elapsed, 2.0, "Large document anchor relocation should stay responsive (took \(elapsed)s).")
    }
}
