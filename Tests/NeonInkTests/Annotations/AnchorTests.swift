import Foundation
import NeonInkCore
import XCTest

final class AnchorTests: XCTestCase {
    // MARK: - Helpers

    private func assertValidUTF16Range(
        _ range: NSRange,
        in text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let ns = text as NSString
        XCTAssertNotEqual(range.location, NSNotFound, file: file, line: line)
        XCTAssertGreaterThanOrEqual(range.location, 0, file: file, line: line)
        XCTAssertGreaterThan(range.length, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(range.location + range.length, ns.length, file: file, line: line)

        for boundary in [range.location, range.location + range.length] {
            if boundary == 0 || boundary == ns.length {
                continue
            }
            let splitsCRLF = ns.character(at: boundary - 1) == 0x0D && ns.character(at: boundary) == 0x0A
            XCTAssertFalse(splitsCRLF, "Boundary \(boundary) split CRLF.", file: file, line: line)
            let composed = ns.rangeOfComposedCharacterSequence(at: boundary)
            XCTAssertEqual(
                composed.location,
                boundary,
                "Boundary \(boundary) split composed character sequence at \(composed).",
                file: file,
                line: line
            )
        }
    }

    private func rangeOf(_ substring: String, in text: String, occurrence: Int = 0) throws -> NSRange {
        let ns = text as NSString
        var searchStart = 0
        var seen = 0
        var match: NSRange?
        while searchStart < ns.length {
            let found = ns.range(
                of: substring,
                options: .literal,
                range: NSRange(location: searchStart, length: ns.length - searchStart)
            )
            if found.location == NSNotFound {
                break
            }
            if seen == occurrence {
                match = found
                break
            }
            seen += 1
            searchStart = found.location + 1
        }
        return try XCTUnwrap(match, "Substring \(substring) occurrence \(occurrence) not found")
    }

    // MARK: - API, Codable & Surface Kinds

    func testCodableHashableAndSurfaceKindsRoundTrip() throws {
        let surfaces: [AnchorSurfaceKind] = [
            .renderedMarkdown,
            .markdownSource,
            .htmlVisibleText
        ]
        let text = "Alpha intro. Drain canary workers for 120 seconds. Beta outro."
        let range = try rangeOf("Drain canary workers for 120 seconds.", in: text)

        for surface in surfaces {
            let anchor = try XCTUnwrap(
                TextQuoteAnchor.capture(in: text, range: range, surface: surface, revision: "rev-1")
            )
            XCTAssertEqual(anchor.surface, surface)
            XCTAssertEqual(anchor.anchoredRevision, "rev-1")
            XCTAssertEqual(anchor.quote, "Drain canary workers for 120 seconds.")
            XCTAssertEqual(anchor.prefix, "Alpha intro. ")
            XCTAssertEqual(anchor.suffix, " Beta outro.")
            XCTAssertEqual(anchor.utf16Range, range)

            let encoded = try JSONEncoder().encode(anchor)
            let decoded = try JSONDecoder().decode(TextQuoteAnchor.self, from: encoded)
            XCTAssertEqual(decoded, anchor)
            XCTAssertEqual(decoded.hashValue, anchor.hashValue)
            XCTAssertEqual(decoded.resolve(in: text, revision: "rev-1"), .attached(range))
        }

        let resolutions: Set<AnchorResolution> = [
            .attached(range),
            .ambiguous([range, NSRange(location: 0, length: 5)]),
            .missing
        ]
        XCTAssertEqual(resolutions.count, 3)
    }

    // MARK: - Validation & Bounds

    func testCaptureRejectsInvalidRangesRevisionsAndInputs() {
        let text = "Migration rollback verification steps."
        let validRange = NSRange(location: 0, length: 9)

        // Invalid revisions
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: validRange, surface: .renderedMarkdown, revision: ""))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: validRange, surface: .renderedMarkdown, revision: "   \n\t "))
        XCTAssertNil(
            TextQuoteAnchor.capture(
                in: text,
                range: validRange,
                surface: .renderedMarkdown,
                revision: String(repeating: "r", count: TextQuoteAnchor.maxRevisionUTF16Length + 1)
            )
        )

        // Empty / whitespace-only text and quote
        XCTAssertNil(TextQuoteAnchor.capture(in: "", range: NSRange(location: 0, length: 0), surface: .markdownSource, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: "   \n\t  ", range: NSRange(location: 0, length: 3), surface: .markdownSource, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: "a   b", range: NSRange(location: 1, length: 3), surface: .markdownSource, revision: "rev-1"))

        // Invalid, out-of-bounds, and overflowing ranges
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: NSNotFound, length: 4), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: -1, length: 4), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: 0, length: 0), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: 0, length: -2), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: 100, length: 5), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: 10, length: 100), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: Int.max, length: 1), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: text, range: NSRange(location: 1, length: Int.max), surface: .renderedMarkdown, revision: "rev-1"))

        // Oversized quote
        let oversizedQuoteText = String(repeating: "a", count: TextQuoteAnchor.maxQuoteUTF16Length + 10)
        XCTAssertNil(
            TextQuoteAnchor.capture(
                in: oversizedQuoteText,
                range: NSRange(location: 0, length: TextQuoteAnchor.maxQuoteUTF16Length + 1),
                surface: .markdownSource,
                revision: "rev-1"
            )
        )
        XCTAssertNotNil(
            TextQuoteAnchor.capture(
                in: oversizedQuoteText,
                range: NSRange(location: 0, length: TextQuoteAnchor.maxQuoteUTF16Length),
                surface: .markdownSource,
                revision: "rev-1"
            )
        )
    }

    func testResolveRejectsInvalidRevisionsAndMalformedAnchors() throws {
        let text = "Verify rollback steps before cutover."
        let range = try rangeOf("rollback steps", in: text)
        let validAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: text, range: range, surface: .renderedMarkdown, revision: "rev-1")
        )

        XCTAssertEqual(validAnchor.resolve(in: text, revision: ""), .missing)
        XCTAssertEqual(validAnchor.resolve(in: text, revision: " \t\n "), .missing)
        XCTAssertEqual(
            validAnchor.resolve(
                in: text,
                revision: String(repeating: "x", count: TextQuoteAnchor.maxRevisionUTF16Length + 1)
            ),
            .missing
        )
        XCTAssertEqual(validAnchor.resolve(in: "", revision: "rev-2"), .missing)

        let badRevisionAnchor = TextQuoteAnchor(
            quote: "rollback",
            prefix: "",
            suffix: "",
            anchoredRevision: "   ",
            surface: .renderedMarkdown,
            utf16Range: range
        )
        XCTAssertEqual(badRevisionAnchor.resolve(in: text, revision: "rev-2"), .missing)

        let badRangeAnchor = TextQuoteAnchor(
            quote: "rollback",
            prefix: "",
            suffix: "",
            anchoredRevision: "rev-1",
            surface: .renderedMarkdown,
            utf16Range: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertEqual(badRangeAnchor.resolve(in: text, revision: "rev-2"), .missing)

        let whitespaceQuoteAnchor = TextQuoteAnchor(
            quote: "   \n ",
            prefix: "",
            suffix: "",
            anchoredRevision: "rev-1",
            surface: .renderedMarkdown,
            utf16Range: NSRange(location: 0, length: 5)
        )
        XCTAssertEqual(whitespaceQuoteAnchor.resolve(in: text, revision: "rev-2"), .missing)

        let oversizedPrefixAnchor = TextQuoteAnchor(
            quote: "rollback",
            prefix: String(repeating: "p", count: TextQuoteAnchor.maxContextUTF16Length + 1),
            suffix: "",
            anchoredRevision: "rev-1",
            surface: .renderedMarkdown,
            utf16Range: range
        )
        XCTAssertEqual(oversizedPrefixAnchor.resolve(in: text, revision: "rev-2"), .missing)
    }

    func testOversizedDocumentRejectedWithoutExcessiveWork() {
        let oversized = String(repeating: "x", count: TextQuoteAnchor.maxDocumentUTF16Length + 1)
        XCTAssertNil(
            TextQuoteAnchor.capture(
                in: oversized,
                range: NSRange(location: 0, length: 10),
                surface: .markdownSource,
                revision: "rev-1"
            )
        )

        let validAnchor = TextQuoteAnchor(
            quote: "xxxxxxxxxx",
            prefix: "",
            suffix: "",
            anchoredRevision: "rev-1",
            surface: .markdownSource,
            utf16Range: NSRange(location: 0, length: 10)
        )
        XCTAssertEqual(validAnchor.resolve(in: oversized, revision: "rev-2"), .missing)
    }

    // MARK: - Immutability, Same-Revision Defense & Reattachment

    func testSameRevisionDoesNotBlindlyTrustMismatchedText() throws {
        let v1 = "Header.\nTarget sentence.\nFooter."
        let range = try rangeOf("Target sentence.", in: v1)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: v1, range: range, surface: .renderedMarkdown, revision: "rev-1")
        )

        // Text shifted even though caller reused the same revision string
        let shifted = "Inserted preamble block.\n\n" + v1
        let expectedRange = try rangeOf("Target sentence.", in: shifted)
        XCTAssertEqual(anchor.resolve(in: shifted, revision: "rev-1"), .attached(expectedRange))

        // Text deleted even though caller reused the same revision string
        XCTAssertEqual(anchor.resolve(in: "Header.\nFooter.", revision: "rev-1"), .missing)
    }

    func testMovedPassageAndReattachmentViaFreshCapture() throws {
        let v1 = """
        # Migration Plan

        Start with 5% canary traffic.

        Drain canary workers for 120 seconds before reversing the schema pointer.

        Confirm replication lag stays below 50ms.
        """
        let v1Range = try rangeOf("Drain canary workers for 120 seconds before reversing the schema pointer.", in: v1)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: v1, range: v1Range, surface: .renderedMarkdown, revision: "rev-1")
        )

        // Revision 2 inserts a section above; anchor stays immutable while resolve finds shifted range
        let v2 = "# Security Audit\n\nAll staging keys verified.\n\n" + v1
        let expectedV2Range = try rangeOf(anchor.quote, in: v2)
        XCTAssertEqual(anchor.resolve(in: v2, revision: "rev-2"), .attached(expectedV2Range))
        XCTAssertEqual(anchor.anchoredRevision, "rev-1")
        XCTAssertEqual(anchor.utf16Range, v1Range)

        // Revision 3 rewrites the passage -> original anchor reports missing
        let v3 = """
        # Migration Plan

        Drain canary workers for 180 seconds before flipping the schema pointer.
        """
        XCTAssertEqual(anchor.resolve(in: v3, revision: "rev-3"), .missing)

        // Reattach via fresh capture at the revised passage
        let newTargetRange = try rangeOf("Drain canary workers for 180 seconds before flipping the schema pointer.", in: v3)
        let reattached = try XCTUnwrap(
            anchor.reattaching(in: v3, range: newTargetRange, revision: "rev-3")
        )
        XCTAssertEqual(reattached.anchoredRevision, "rev-3")
        XCTAssertEqual(reattached.surface, .renderedMarkdown)
        XCTAssertEqual(reattached.utf16Range, newTargetRange)
        XCTAssertEqual(reattached.resolve(in: v3, revision: "rev-3"), .attached(newTargetRange))

        // Original anchor remains completely immutable
        XCTAssertEqual(anchor.anchoredRevision, "rev-1")
        XCTAssertEqual(anchor.utf16Range, v1Range)
    }

    // MARK: - Unicode, Combining Characters & Exact UTF-16 Boundaries

    func testCaptureRejectsMidUnicodeAndMidCRLFBoundaries() {
        // Combining acute accent: "e\u{0301}" spans UTF-16 [0, 2)
        let combining = "e\u{0301}x"
        XCTAssertNil(TextQuoteAnchor.capture(in: combining, range: NSRange(location: 0, length: 1), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: combining, range: NSRange(location: 1, length: 2), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNotNil(TextQuoteAnchor.capture(in: combining, range: NSRange(location: 0, length: 2), surface: .renderedMarkdown, revision: "rev-1"))

        // Multi-combining sequence: "a\u{0301}\u{0327}" spans UTF-16 [0, 3)
        let multiCombining = "a\u{0301}\u{0327}b"
        XCTAssertNil(TextQuoteAnchor.capture(in: multiCombining, range: NSRange(location: 0, length: 2), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNotNil(TextQuoteAnchor.capture(in: multiCombining, range: NSRange(location: 0, length: 3), surface: .renderedMarkdown, revision: "rev-1"))

        // Surrogate pair emoji: "🚀" spans UTF-16 [0, 2)
        let surrogate = "🚀 launch"
        XCTAssertNil(TextQuoteAnchor.capture(in: surrogate, range: NSRange(location: 0, length: 1), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: surrogate, range: NSRange(location: 1, length: 2), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNotNil(TextQuoteAnchor.capture(in: surrogate, range: NSRange(location: 0, length: 2), surface: .renderedMarkdown, revision: "rev-1"))

        // ZWJ family emoji: "👨‍👩‍👧‍👦" spans UTF-16 [0, 11)
        let zwj = "👨‍👩‍👧‍👦 team"
        for split in 1..<11 {
            XCTAssertNil(TextQuoteAnchor.capture(in: zwj, range: NSRange(location: 0, length: split), surface: .renderedMarkdown, revision: "rev-1"))
            XCTAssertNil(TextQuoteAnchor.capture(in: zwj, range: NSRange(location: split, length: 11 - split), surface: .renderedMarkdown, revision: "rev-1"))
        }
        XCTAssertNotNil(TextQuoteAnchor.capture(in: zwj, range: NSRange(location: 0, length: 11), surface: .renderedMarkdown, revision: "rev-1"))

        // Variation selector, skin-tone modifier, flag
        let modifiers = "☀️ 👋🏽 🇺🇸 ok"
        XCTAssertNil(TextQuoteAnchor.capture(in: modifiers, range: NSRange(location: 0, length: 1), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: modifiers, range: NSRange(location: 3, length: 2), surface: .renderedMarkdown, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: modifiers, range: NSRange(location: 8, length: 2), surface: .renderedMarkdown, revision: "rev-1"))

        // CRLF ("\r\n") must not be split
        let crlf = "line1\r\nline2"
        XCTAssertNil(TextQuoteAnchor.capture(in: crlf, range: NSRange(location: 0, length: 6), surface: .markdownSource, revision: "rev-1"))
        XCTAssertNil(TextQuoteAnchor.capture(in: crlf, range: NSRange(location: 6, length: 6), surface: .markdownSource, revision: "rev-1"))
        XCTAssertNotNil(TextQuoteAnchor.capture(in: crlf, range: NSRange(location: 0, length: 5), surface: .markdownSource, revision: "rev-1"))
        XCTAssertNotNil(TextQuoteAnchor.capture(in: crlf, range: NSRange(location: 0, length: 7), surface: .markdownSource, revision: "rev-1"))
    }

    func testCombiningCharacterDoesNotCauseOffByOneOrFalseMatch() throws {
        // "cafe\u{0301}" has UTF-16 length 5; bare "cafe" must not match its first 4 code units
        let v1 = "Visit cafe\u{0301} first, then the plain cafe later."
        let cafeRange = try rangeOf("cafe", in: v1, occurrence: 1)
        let contextualAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: v1, range: cafeRange, surface: .renderedMarkdown, revision: "rev-1")
        )
        let bareAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: cafeRange,
                surface: .renderedMarkdown,
                revision: "rev-1",
                contextLength: 0
            )
        )
        XCTAssertEqual(contextualAnchor.quote, "cafe")
        assertValidUTF16Range(contextualAnchor.utf16Range, in: v1)

        // When both surrounding contexts vanish on a short quote, do not silently reattach to an unrelated hit.
        let v2Rewritten = "🚀 👨‍👩‍👧‍👦 cafe\u{0301} menu and plain cafe here."
        XCTAssertEqual(contextualAnchor.resolve(in: v2Rewritten, revision: "rev-2"), .missing)

        // Bare quote matching (no original context) and context-preserved matching must still ignore "cafe\u{0301}".
        let expectedV2Range = try rangeOf("cafe", in: v2Rewritten, occurrence: 1)
        let bareResolution = bareAnchor.resolve(in: v2Rewritten, revision: "rev-2")
        XCTAssertEqual(bareResolution, .attached(expectedV2Range))
        if case .attached(let resolved) = bareResolution {
            assertValidUTF16Range(resolved, in: v2Rewritten)
            XCTAssertEqual((v2Rewritten as NSString).substring(with: resolved), "cafe")
        }

        let v2WithSuffix = "🚀 👨‍👩‍👧‍👦 cafe\u{0301} menu and plain cafe later."
        let expectedV2SuffixRange = try rangeOf("cafe", in: v2WithSuffix, occurrence: 1)
        XCTAssertEqual(contextualAnchor.resolve(in: v2WithSuffix, revision: "rev-2"), .attached(expectedV2SuffixRange))

        // If only "cafe\u{0301}" remains, bare "cafe" anchor must report .missing rather than splitting e+\u{0301}
        let v3 = "Only cafe\u{0301} remains."
        XCTAssertEqual(contextualAnchor.resolve(in: v3, revision: "rev-3"), .missing)
        XCTAssertEqual(bareAnchor.resolve(in: v3, revision: "rev-3"), .missing)
    }

    func testContextSlicingSnapsCleanlyAroundMultiUnitUnicode() throws {
        // Place a 11-unit ZWJ emoji and a 2-unit combining sequence right across the 64-unit context edges
        let beforeFiller = String(repeating: "b", count: 60)
        let afterFiller = String(repeating: "a", count: 60)
        let text = "xxxx👨‍👩‍👧‍👦" + beforeFiller + "TARGET" + afterFiller + "e\u{0301}👨‍👩‍👧‍👦yyyy"
        let targetRange = try rangeOf("TARGET", in: text)

        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: text, range: targetRange, surface: .renderedMarkdown, revision: "rev-1")
        )
        XCTAssertEqual(anchor.quote, "TARGET")
        XCTAssertLessThanOrEqual(anchor.prefix.utf16.count, TextQuoteAnchor.defaultContextUTF16Length)
        XCTAssertLessThanOrEqual(anchor.suffix.utf16.count, TextQuoteAnchor.defaultContextUTF16Length)
        // Prefix must not start inside the ZWJ family emoji; suffix must not end inside the combining/ZWJ sequence
        XCTAssertEqual(anchor.prefix, beforeFiller)
        XCTAssertEqual(anchor.suffix, afterFiller + "e\u{0301}")

        // Shifted document with emoji prefix resolves with exact UTF-16 offset
        let shifted = "🇺🇸☀️👋🏽 " + text
        let expectedShifted = try rangeOf("TARGET", in: shifted)
        XCTAssertEqual(anchor.resolve(in: shifted, revision: "rev-2"), .attached(expectedShifted))
    }

    // MARK: - Identical & Repeated Passages (Exact Contextual Uniqueness)

    func testRepeatedParagraphsDisambiguatedByFullAndSingleSideContext() throws {
        let repeated = "Verify checksums before continuing to the next stage."
        let v1 = """
        ## Stage 1
        \(repeated)
        Proceed to staging.

        ## Stage 2
        \(repeated)
        Proceed to production.
        """
        let stage2Range = try rangeOf(repeated, in: v1, occurrence: 1)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: v1, range: stage2Range, surface: .renderedMarkdown, revision: "rev-1")
        )

        // 1. Inserted content above -> full context uniquely attaches to Stage 2
        let v2 = "## Stage 0\nPrep cluster.\n\n" + v1
        let expectedV2 = try rangeOf(repeated, in: v2, occurrence: 1)
        XCTAssertEqual(anchor.resolve(in: v2, revision: "rev-2"), .attached(expectedV2))

        // 2. Suffix edited -> unique prefix still attaches to Stage 2
        let v3 = v1.replacingOccurrences(of: "Proceed to production.", with: "Deploy canary traffic.")
        let expectedV3 = try rangeOf(repeated, in: v3, occurrence: 1)
        XCTAssertEqual(anchor.resolve(in: v3, revision: "rev-3"), .attached(expectedV3))

        // 3. Prefix edited -> unique suffix still attaches to Stage 2
        let v4 = v1.replacingOccurrences(of: "## Stage 2", with: "## Stage 2 (Final)")
        let expectedV4 = try rangeOf(repeated, in: v4, occurrence: 1)
        XCTAssertEqual(anchor.resolve(in: v4, revision: "rev-4"), .attached(expectedV4))
    }

    func testIdenticalRepeatedPassagesNeverGuessAndReportAmbiguous() throws {
        let repeated = "Verify checksums before continuing to the next stage."
        let sharedPrefix = "## Rollout Checklist\nConfirm cluster health metrics and active quorum state before running this step.\n"
        let sharedSuffix = "\nRecord the verification digest and timestamp in the deployment audit ledger immediately."
        let block = sharedPrefix + repeated + sharedSuffix

        let rangeInBlock = try rangeOf(repeated, in: block)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: block, range: rangeInBlock, surface: .renderedMarkdown, revision: "rev-1")
        )

        // 1. Two completely identical blocks (>64 UTF-16 units on both sides) -> even full context is ambiguous
        let duplicatedFull = block + "\n\n" + block
        let dup0 = try rangeOf(repeated, in: duplicatedFull, occurrence: 0)
        let dup1 = try rangeOf(repeated, in: duplicatedFull, occurrence: 1)
        XCTAssertEqual(anchor.resolve(in: duplicatedFull, revision: "rev-2"), .ambiguous([dup0, dup1]))

        // 2. Conflicting single-side context: occurrence 0 matches suffix, occurrence 1 matches prefix -> ambiguous
        let altPrefix = "## Pre-Flight Checklist\nInspect read replica replication lag and staging telemetry counters before proceeding.\n"
        let altSuffix = "\nHold canary traffic expansion until latency histograms stabilize across all regional shards."
        let swapped = (altPrefix + repeated + sharedSuffix) + "\n\n" + (sharedPrefix + repeated + altSuffix)
        let swap0 = try rangeOf(repeated, in: swapped, occurrence: 0)
        let swap1 = try rangeOf(repeated, in: swapped, occurrence: 1)
        XCTAssertEqual(anchor.resolve(in: swapped, revision: "rev-3"), .ambiguous([swap0, swap1]))

        // 3. Both surrounding contexts edited -> two bare quote matches -> ambiguous
        let bothEdited = """
        ## Alpha
        \(repeated)
        End alpha.

        ## Beta
        \(repeated)
        End beta.
        """
        let bare0 = try rangeOf(repeated, in: bothEdited, occurrence: 0)
        let bare1 = try rangeOf(repeated, in: bothEdited, occurrence: 1)
        XCTAssertEqual(anchor.resolve(in: bothEdited, revision: "rev-4"), .ambiguous([bare0, bare1]))
    }

    func testOverlappingRepeatedQuoteReportsAmbiguous() throws {
        let v1 = "foo foo"
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: NSRange(location: 0, length: 7),
                surface: .markdownSource,
                revision: "rev-1"
            )
        )

        let v2 = "foo foo foo"
        XCTAssertEqual(
            anchor.resolve(in: v2, revision: "rev-2"),
            .ambiguous([NSRange(location: 0, length: 7), NSRange(location: 4, length: 7)])
        )
    }

    // MARK: - Regenerated HTML & Newline Variations

    func testRegeneratedHTMLWithNewlineAndWhitespaceChanges() throws {
        let htmlV1 = """
        Benchmark Report
        Run A
        Latency p99: 42ms
        Throughput: 12,400 req/s
        Status: Pass

        Run B
        Latency p99: 42ms
        Throughput: 12,400 req/s
        Status: Pass
        """
        let quoteV1 = "Latency p99: 42ms\nThroughput: 12,400 req/s"
        let runBRange = try rangeOf(quoteV1, in: htmlV1, occurrence: 1)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: htmlV1, range: runBRange, surface: .htmlVisibleText, revision: "html-v1")
        )

        // Regenerated HTML adds a banner, switches to CRLF + blank lines, extra spaces, tabs, and NBSP
        let htmlV2 =
            "Benchmark Report (Regenerated)\r\n\r\n" +
            "Run A\r\n\r\nLatency p99:  42ms\r\n\r\nThroughput:\t12,400\u{00A0}req/s\r\nStatus: Pass\r\n\r\n" +
            "Run B\r\n\r\nLatency p99:  42ms\r\n\r\nThroughput:\t12,400\u{00A0}req/s\r\nStatus: Pass"

        let expectedQuoteV2 = "Latency p99:  42ms\r\n\r\nThroughput:\t12,400\u{00A0}req/s"
        let expectedRange = try rangeOf(expectedQuoteV2, in: htmlV2, occurrence: 1)
        let resolution = anchor.resolve(in: htmlV2, revision: "html-v2")
        XCTAssertEqual(resolution, .attached(expectedRange))
        if case .attached(let resolved) = resolution {
            assertValidUTF16Range(resolved, in: htmlV2)
            XCTAssertEqual((htmlV2 as NSString).substring(with: resolved), expectedQuoteV2)
        }
    }

    func testRegeneratedHTMLWithCRLFAndIdenticalBlocksStaysAmbiguous() throws {
        let blockPrefix = "Benchmark Section\nCluster verification report with standardized warmup measurements.\n"
        let blockSuffix = "\nRecorded across all worker pools after steady-state saturation completed."
        let htmlV1 = blockPrefix + "Metric: 99.9%" + blockSuffix
        let range = try rangeOf("Metric: 99.9%", in: htmlV1, occurrence: 0)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: htmlV1, range: range, surface: .htmlVisibleText, revision: "html-v1")
        )

        let regeneratedBlock =
            "Benchmark Section\r\n\r\nCluster verification report with standardized warmup measurements.\r\n\r\n" +
            "Metric: 99.9%\r\n\r\n" +
            "Recorded across all worker pools after steady-state saturation completed."
        let htmlV2 = "Banner\r\n\r\n" + regeneratedBlock + "\r\n\r\n" + regeneratedBlock
        let r0 = try rangeOf("Metric: 99.9%", in: htmlV2, occurrence: 0)
        let r1 = try rangeOf("Metric: 99.9%", in: htmlV2, occurrence: 1)
        XCTAssertEqual(anchor.resolve(in: htmlV2, revision: "html-v2"), .ambiguous([r0, r1]))
    }

    func testQuoteWithLeadingAndTrailingWhitespaceAcrossNewlineNormalization() throws {
        let v1 = "Alpha  beta\ngamma  delta"
        let quoteRange = try rangeOf(" beta\ngamma ", in: v1)
        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: v1, range: quoteRange, surface: .markdownSource, revision: "rev-1")
        )

        let v2 = "Intro\r\nAlpha\r\nbeta\r\n\r\ngamma\tdelta"
        let expected = try rangeOf("beta\r\n\r\ngamma", in: v2)
        XCTAssertEqual(anchor.resolve(in: v2, revision: "rev-2"), .attached(expected))
    }

    // MARK: - Large Repeated Passages & Bounded Work

    func testLargeRepeatedPassagesUniqueTargetAndBoundedAmbiguity() throws {
        let repeatedParagraph = "Standard rollout checklist paragraph. Verify checksums before continuing to the next stage."
        let totalBlocks = 5_000
        let targetIndex = 4_800

        var blocks: [String] = []
        blocks.reserveCapacity(totalBlocks)
        for index in 0..<totalBlocks {
            blocks.append("## Cluster \(index)\n\(repeatedParagraph)\nEnd Cluster \(index).")
        }
        let v1 = blocks.joined(separator: "\n\n")
        let targetMarker = "## Cluster \(targetIndex)\n\(repeatedParagraph)"
        let markerRange = try rangeOf(targetMarker, in: v1)
        let prefixHeaderLen = ("## Cluster \(targetIndex)\n" as NSString).length
        let quoteRangeV1 = NSRange(
            location: markerRange.location + prefixHeaderLen,
            length: (repeatedParagraph as NSString).length
        )

        let anchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: v1, range: quoteRangeV1, surface: .renderedMarkdown, revision: "rev-1")
        )

        // Prepend 100 new clusters and verify exact unique relocation near the end of a ~750 KiB document
        var prepended: [String] = []
        prepended.reserveCapacity(100)
        for index in 0..<100 {
            prepended.append("## Prep \(index)\n\(repeatedParagraph)\nEnd Prep \(index).")
        }
        let v2 = prepended.joined(separator: "\n\n") + "\n\n" + v1
        let expectedV2Marker = try rangeOf(targetMarker, in: v2)
        let expectedV2Range = NSRange(
            location: expectedV2Marker.location + prefixHeaderLen,
            length: (repeatedParagraph as NSString).length
        )
        XCTAssertEqual(anchor.resolve(in: v2, revision: "rev-2"), .attached(expectedV2Range))

        // Large document with 4,000 completely identical blocks returns bounded .ambiguous
        let identicalDoc = Array(repeating: repeatedParagraph, count: 4_000).joined(separator: "\n\n")
        let firstRange = NSRange(location: 0, length: (repeatedParagraph as NSString).length)
        let identicalAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: identicalDoc, range: firstRange, surface: .renderedMarkdown, revision: "rev-1")
        )
        let ambiguousResolution = identicalAnchor.resolve(in: identicalDoc, revision: "rev-2")
        if case .ambiguous(let matches) = ambiguousResolution {
            XCTAssertEqual(matches.count, TextQuoteAnchor.maxAmbiguousMatches)
            for idx in 1..<matches.count {
                XCTAssertGreaterThan(matches[idx].location, matches[idx - 1].location)
            }
            for match in matches {
                assertValidUTF16Range(match, in: identicalDoc)
            }
        } else {
            XCTFail("Expected bounded .ambiguous resolution, got \(ambiguousResolution)")
        }
    }

    func testLateNormalizedContextSurvivesQuoteCandidateOverflow() throws {
        let original = "Before beta gamma after"
        let anchor = try XCTUnwrap(TextQuoteAnchor.capture(
            in: original,
            range: try rangeOf("beta gamma", in: original),
            surface: .htmlVisibleText,
            revision: "rev-1"
        ))
        let distractors = String(repeating: "other beta gamma text\n", count: TextQuoteAnchor.maxAmbiguousMatches + 1)
        let revised = distractors + "Before\tbeta\r\ngamma changed"
        let expected = AnchorResolution.attached(try rangeOf("beta\r\ngamma", in: revised))
        XCTAssertEqual(anchor.resolve(in: revised, revision: "rev-2"), expected)
        XCTAssertEqual(TextQuoteAnchor.resolveBatch([anchor, anchor], in: revised, revision: "rev-2"), [expected, expected])
    }

    func testAdversarialRepeatedPatternResolvesInLinearTime() {
        let doc = String(repeating: "a", count: 200_000)
        let needle = String(repeating: "a", count: 4_000) + "b"
        let anchor = TextQuoteAnchor(
            quote: needle,
            prefix: "",
            suffix: "",
            anchoredRevision: "rev-1",
            surface: .markdownSource,
            utf16Range: NSRange(location: 0, length: needle.utf16.count)
        )
        XCTAssertEqual(anchor.resolve(in: doc, revision: "rev-2"), .missing)
    }

    // MARK: - Batch Resolution Parity

    func testBatchResolutionMatchesSingleResolutionAcrossSemantics() throws {
        let v1 = """
        Header line.
        Drain canary workers for 120 seconds.
        Visit cafe\u{0301} first, then plain cafe later.
        ## Stage 1
        Verify checksums before continuing.
        Proceed to staging.
        ## Stage 2 — Production Rollout Verification Checklist Section Header
        Verify checksums before continuing.
        Proceed to production.
        foo foo
        Alpha  beta\ngamma  delta
        Deleted paragraph to test missing fast-skip.
        """

        let exactAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: try rangeOf("Drain canary workers for 120 seconds.", in: v1),
                surface: .renderedMarkdown,
                revision: "rev-1"
            )
        )
        let combiningAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: try rangeOf("cafe", in: v1, occurrence: 1),
                surface: .renderedMarkdown,
                revision: "rev-1"
            )
        )
        let bareCombiningAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: try rangeOf("cafe", in: v1, occurrence: 1),
                surface: .renderedMarkdown,
                revision: "rev-1",
                contextLength: 0
            )
        )
        let singleSideAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: try rangeOf("Verify checksums before continuing.", in: v1, occurrence: 1),
                surface: .renderedMarkdown,
                revision: "rev-1"
            )
        )
        let overlappingAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: try rangeOf("foo foo", in: v1),
                surface: .markdownSource,
                revision: "rev-1"
            )
        )
        let whitespaceAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: try rangeOf(" beta\ngamma ", in: v1),
                surface: .htmlVisibleText,
                revision: "rev-1",
                contextLength: 6 // "Alpha " and " delta" survive normalization.
            )
        )
        let missingAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1,
                range: try rangeOf("Deleted paragraph to test missing fast-skip.", in: v1),
                surface: .renderedMarkdown,
                revision: "rev-1"
            )
        )
        let invalidAnchor = TextQuoteAnchor(
            quote: "   \n",
            prefix: "",
            suffix: "",
            anchoredRevision: "rev-1",
            surface: .markdownSource,
            utf16Range: NSRange(location: 0, length: 4)
        )

        let v2 = """
        Inserted preamble block.
        Header line.
        Drain canary workers for 120 seconds.
        🚀 cafe\u{0301} menu and plain cafe here.
        ## Stage 1
        Verify checksums before continuing.
        Proceed to staging.
        ## Stage 2 — Production Rollout Verification Checklist Section Header
        Verify checksums before continuing.
        Deploy canary traffic.
        foo foo foo
        Alpha\r\nbeta\r\n\r\ngamma\tdelta
        """

        // Place missingAnchor first so normalized text is materialized before later exact/normalized anchors.
        let batch = [
            missingAnchor,
            exactAnchor,
            combiningAnchor,
            bareCombiningAnchor,
            singleSideAnchor,
            overlappingAnchor,
            whitespaceAnchor,
            invalidAnchor,
            missingAnchor
        ]

        let expectedV2 = batch.map { $0.resolve(in: v2, revision: "rev-2") }
        let actualV2 = TextQuoteAnchor.resolveBatch(batch, in: v2, revision: "rev-2")
        XCTAssertEqual(actualV2, expectedV2)

        var resolver = TextQuoteAnchorBatchResolver(text: v2, revision: "rev-2")
        XCTAssertEqual(batch.map { resolver.resolve($0) }, expectedV2)

        // Verify explicit outcomes as well as single-vs-batch parity.
        XCTAssertEqual(actualV2[0], .missing)
        XCTAssertEqual(actualV2[1], .attached(try rangeOf("Drain canary workers for 120 seconds.", in: v2)))
        XCTAssertEqual(actualV2[2], .missing)
        XCTAssertEqual(actualV2[3], .attached(try rangeOf("cafe", in: v2, occurrence: 1)))
        XCTAssertEqual(actualV2[4], .attached(try rangeOf("Verify checksums before continuing.", in: v2, occurrence: 1)))
        if case .ambiguous(let overlapMatches) = actualV2[5] {
            XCTAssertEqual(overlapMatches.count, 2)
        } else {
            XCTFail("Expected ambiguous overlapping resolution, got \(actualV2[5])")
        }
        XCTAssertEqual(actualV2[6], .attached(try rangeOf("beta\r\n\r\ngamma", in: v2)))
        let unrelated = "Elsewhere beta\r\n\r\ngamma today"
        XCTAssertEqual(whitespaceAnchor.resolve(in: unrelated, revision: "rev-2"), .missing)
        XCTAssertEqual(TextQuoteAnchor.resolveBatch([whitespaceAnchor], in: unrelated, revision: "rev-2"), [.missing])
        XCTAssertEqual(actualV2[7], .missing)
        XCTAssertEqual(actualV2[8], .missing)

        // Same-revision fast path and stale same-revision defense match single resolution.
        XCTAssertEqual(
            TextQuoteAnchor.resolveBatch(batch, in: v1, revision: "rev-1"),
            batch.map { $0.resolve(in: v1, revision: "rev-1") }
        )
        XCTAssertEqual(
            TextQuoteAnchor.resolveBatch(batch, in: v2, revision: "rev-1"),
            batch.map { $0.resolve(in: v2, revision: "rev-1") }
        )

        // Empty batch, invalid revision, and oversized document bounds match single resolution.
        XCTAssertEqual(TextQuoteAnchor.resolveBatch([], in: v2, revision: "rev-2"), [])
        XCTAssertEqual(
            TextQuoteAnchor.resolveBatch(batch, in: v2, revision: "   "),
            Array(repeating: .missing, count: batch.count)
        )
        let oversized = String(repeating: "x", count: TextQuoteAnchor.maxDocumentUTF16Length + 1)
        XCTAssertEqual(
            TextQuoteAnchor.resolveBatch([exactAnchor, missingAnchor], in: oversized, revision: "rev-2"),
            [.missing, .missing]
        )
    }

    func testBatchResolutionPreservesWhitespaceOnlyContextAndRepeatedAmbiguity() {
        let doc = "Lead  target\r\nword  tail\n\nLead  target\r\nword  tail"
        let bareWhitespaceContext = TextQuoteAnchor(
            quote: " target\nword ",
            prefix: "  ",
            suffix: "  ",
            anchoredRevision: "rev-1",
            surface: .markdownSource,
            utf16Range: NSRange(location: 4, length: 13)
        )
        let missing = TextQuoteAnchor(
            quote: "nonexistent passage",
            prefix: "before ",
            suffix: " after",
            anchoredRevision: "rev-1",
            surface: .markdownSource,
            utf16Range: NSRange(location: 0, length: 19)
        )
        let batch = [missing, bareWhitespaceContext]
        let expected = batch.map { $0.resolve(in: doc, revision: "rev-2") }
        let actual = TextQuoteAnchor.resolveBatch(batch, in: doc, revision: "rev-2")
        XCTAssertEqual(actual, expected)
        if case .ambiguous(let matches) = actual[1] {
            XCTAssertEqual(matches.count, 2)
        } else {
            XCTFail("Expected ambiguous normalized matches, got \(actual[1])")
        }
    }

    // MARK: - Contextless Fallback Guard & Custom Context / Range-Hint Controls

    func testShortContextlessQuoteRejectsFalseHitWhileRetainingLongFallbackAndContextPaths() throws {
        // 1. Short quote ("rollback") inside a paragraph that later disappears while an unrelated mention remains.
        let v1 = """
        # Plan

        How do we rollback if the migration fails?

        Unrelated appendix section.
        """
        let shortRange = try rangeOf("rollback", in: v1)
        let shortAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: v1, range: shortRange, surface: .renderedMarkdown, revision: "rev-1")
        )

        // Same-revision fast path still attaches immediately.
        XCTAssertEqual(shortAnchor.resolve(in: v1, revision: "rev-1"), .attached(shortRange))

        // Original paragraph deleted; single unrelated mention of "rollback" must NOT silently reattach.
        let v2SingleUnrelated = """
        # Plan

        Automated rollback scripts live under scripts/ops.
        """
        XCTAssertEqual(shortAnchor.resolve(in: v2SingleUnrelated, revision: "rev-2"), .missing)
        XCTAssertEqual(
            TextQuoteAnchor.resolveBatch([shortAnchor], in: v2SingleUnrelated, revision: "rev-2"),
            [.missing]
        )

        // Multiple unrelated mentions of a short quote still report deterministic .ambiguous (never silently attach).
        let v2MultipleUnrelated = """
        # Plan

        Automated rollback scripts live under scripts/ops.
        Manual rollback procedures live under docs/ops.
        """
        let r0 = try rangeOf("rollback", in: v2MultipleUnrelated, occurrence: 0)
        let r1 = try rangeOf("rollback", in: v2MultipleUnrelated, occurrence: 1)
        XCTAssertEqual(shortAnchor.resolve(in: v2MultipleUnrelated, revision: "rev-2"), .ambiguous([r0, r1]))

        // Single-side context (even whitespace-normalized) still attaches short quotes cleanly.
        let v2SuffixMatch = """
        # Plan

        Can we\trollback  if the migration fails?

        Unrelated appendix section.
        """
        let expectedSuffixRange = try rangeOf("rollback", in: v2SuffixMatch)
        XCTAssertEqual(shortAnchor.resolve(in: v2SuffixMatch, revision: "rev-2"), .attached(expectedSuffixRange))

        // Whitespace padding inside a short quote cannot bypass the normalized minimum length threshold.
        let paddedShort = TextQuoteAnchor(
            quote: "          rollback          ",
            prefix: "Before paragraph ",
            suffix: " after paragraph",
            anchoredRevision: "rev-1",
            surface: .markdownSource,
            utf16Range: NSRange(location: 17, length: 28)
        )
        XCTAssertGreaterThanOrEqual(paddedShort.quote.utf16.count, TextQuoteAnchor.minContextlessFallbackQuoteUTF16Length)
        XCTAssertEqual(paddedShort.resolve(in: v2SingleUnrelated, revision: "rev-2"), .missing)

        // 2. Long quote (>= minContextlessFallbackQuoteUTF16Length) still falls back when unique, and reports .ambiguous when repeated.
        let longQuote = "Drain canary workers for 120 seconds before reversing."
        XCTAssertGreaterThanOrEqual(longQuote.utf16.count, TextQuoteAnchor.minContextlessFallbackQuoteUTF16Length)
        let longV1 = "Old intro paragraph.\n\(longQuote)\nOld outro paragraph."
        let longAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: longV1,
                range: try rangeOf(longQuote, in: longV1),
                surface: .renderedMarkdown,
                revision: "rev-1"
            )
        )

        let longV2Exact = "Completely new preamble.\n\(longQuote)\nCompletely new ending."
        XCTAssertEqual(
            longAnchor.resolve(in: longV2Exact, revision: "rev-2"),
            .attached(try rangeOf(longQuote, in: longV2Exact))
        )

        let longV2Normalized = "Brand new header.\r\nDrain  canary\tworkers\r\nfor 120 seconds before reversing.\r\nBrand new footer."
        XCTAssertEqual(
            longAnchor.resolve(in: longV2Normalized, revision: "rev-2"),
            .attached(try rangeOf("Drain  canary\tworkers\r\nfor 120 seconds before reversing.", in: longV2Normalized))
        )

        let longV2Duplicate = "First block.\n\(longQuote)\nMiddle.\n\(longQuote)\nEnd."
        let l0 = try rangeOf(longQuote, in: longV2Duplicate, occurrence: 0)
        let l1 = try rangeOf(longQuote, in: longV2Duplicate, occurrence: 1)
        XCTAssertEqual(longAnchor.resolve(in: longV2Duplicate, revision: "rev-2"), .ambiguous([l0, l1]))

        // 3. Originally contextless short quote (entire document) still attaches when unique.
        let entireDocAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: "rollback",
                range: NSRange(location: 0, length: 8),
                surface: .markdownSource,
                revision: "rev-1"
            )
        )
        XCTAssertEqual(
            entireDocAnchor.resolve(in: v2SingleUnrelated, revision: "rev-2"),
            .attached(try rangeOf("rollback", in: v2SingleUnrelated))
        )
    }

    func testCaptureCustomContextLengthAndIgnoringRangeHint() throws {
        // Build two blocks whose immediate 80-char surroundings are identical, distinguished only beyond 80 chars.
        let sharedPad = String(repeating: "x", count: 80)
        let target = "Check latency budget carefully."
        let block1 = "UNIQUE_SECTION_ALPHA " + sharedPad + target + sharedPad + " TAIL_ALPHA"
        let block2 = "UNIQUE_SECTION_BETA  " + sharedPad + target + sharedPad + " TAIL_BETA"
        let doc = block1 + "\n\n" + block2

        let target2Range = try rangeOf(target, in: doc, occurrence: 1)
        let defaultAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(in: doc, range: target2Range, surface: .renderedMarkdown, revision: "rev-1")
        )
        XCTAssertEqual(defaultAnchor.prefix.utf16.count, TextQuoteAnchor.defaultContextUTF16Length)
        XCTAssertEqual(defaultAnchor.suffix.utf16.count, TextQuoteAnchor.defaultContextUTF16Length)

        // Same-revision fast path attaches by range hint, while ignoringRangeHint exposes contextual ambiguity.
        XCTAssertEqual(defaultAnchor.resolve(in: doc, revision: "rev-1"), .attached(target2Range))
        let target1Range = try rangeOf(target, in: doc, occurrence: 0)
        XCTAssertEqual(
            defaultAnchor.resolve(in: doc, revision: "rev-1", ignoringRangeHint: true),
            .ambiguous([target1Range, target2Range])
        )

        // Expanding contextLength to 128 captures UNIQUE_SECTION_BETA and resolves uniquely without the range hint.
        let expandedAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: doc,
                range: target2Range,
                surface: .renderedMarkdown,
                revision: "rev-1",
                contextLength: 128
            )
        )
        XCTAssertGreaterThan(expandedAnchor.prefix.utf16.count, 80)
        XCTAssertTrue(expandedAnchor.prefix.contains("UNIQUE_SECTION_BETA"))

        var batchResolver = TextQuoteAnchorBatchResolver(text: doc, revision: "rev-1")
        XCTAssertEqual(batchResolver.resolve(defaultAnchor), .attached(target2Range))
        XCTAssertEqual(
            batchResolver.resolve(defaultAnchor, ignoringRangeHint: true),
            .ambiguous([target1Range, target2Range])
        )
        XCTAssertEqual(batchResolver.resolve(expandedAnchor, ignoringRangeHint: true), .attached(target2Range))

        // Out-of-bounds contextLength clamps safely to 0...maxContextUTF16Length.
        let zeroContext = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: doc,
                range: target2Range,
                surface: .renderedMarkdown,
                revision: "rev-1",
                contextLength: -10
            )
        )
        XCTAssertEqual(zeroContext.prefix, "")
        XCTAssertEqual(zeroContext.suffix, "")

        let hugeText = String(repeating: "a", count: 700) + "TARGET" + String(repeating: "b", count: 700)
        let clampedContext = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: hugeText,
                range: try rangeOf("TARGET", in: hugeText),
                surface: .renderedMarkdown,
                revision: "rev-1",
                contextLength: 10_000
            )
        )
        XCTAssertEqual(clampedContext.prefix.utf16.count, TextQuoteAnchor.maxContextUTF16Length)
        XCTAssertEqual(clampedContext.suffix.utf16.count, TextQuoteAnchor.maxContextUTF16Length)
    }
}
