import Foundation
import NeonInkCore
import XCTest

final class SourceTextCodecTests: XCTestCase {
    // MARK: - Decode & Normalization

    func testDecodeNormalizesLFCRLFAndCRAndCapturesProfile() throws {
        let lfData = Data("# Title\n\nBody line\n".utf8)
        let lfDecoded = try XCTUnwrap(SourceTextCodec.decode(lfData))
        XCTAssertEqual(lfDecoded.editorText, "# Title\n\nBody line\n")
        XCTAssertFalse(lfDecoded.profile.hasUTF8BOM)
        XCTAssertEqual(lfDecoded.profile.preferredLineEnding, .lf)
        XCTAssertFalse(lfDecoded.profile.hasMixedLineEndings)
        XCTAssertTrue(lfDecoded.profile.hasTrailingNewline)
        XCTAssertEqual(lfDecoded.profile.trailingLineEnding, .lf)
        XCTAssertEqual(lfDecoded.profile.lfCount, 3)
        XCTAssertEqual(lfDecoded.profile.crlfCount, 0)
        XCTAssertEqual(lfDecoded.profile.crCount, 0)

        let crlfData = Data(SourceTextCodec.utf8BOM) + Data("# Title\r\n\r\nBody line\r\n".utf8)
        let crlfDecoded = try XCTUnwrap(SourceTextCodec.decode(crlfData))
        XCTAssertEqual(crlfDecoded.editorText, "# Title\n\nBody line\n")
        XCTAssertTrue(crlfDecoded.profile.hasUTF8BOM)
        XCTAssertEqual(crlfDecoded.profile.preferredLineEnding, .crlf)
        XCTAssertFalse(crlfDecoded.profile.hasMixedLineEndings)
        XCTAssertTrue(crlfDecoded.profile.hasTrailingNewline)
        XCTAssertEqual(crlfDecoded.profile.trailingLineEnding, .crlf)
        XCTAssertEqual(crlfDecoded.profile.crlfCount, 3)

        let crData = Data("One\rTwo\rThree".utf8)
        let crDecoded = try XCTUnwrap(SourceTextCodec.decode(crData))
        XCTAssertEqual(crDecoded.editorText, "One\nTwo\nThree")
        XCTAssertEqual(crDecoded.profile.preferredLineEnding, .cr)
        XCTAssertFalse(crDecoded.profile.hasMixedLineEndings)
        XCTAssertFalse(crDecoded.profile.hasTrailingNewline)
        XCTAssertNil(crDecoded.profile.trailingLineEnding)
        XCTAssertEqual(crDecoded.profile.crCount, 2)

        let emptyDecoded = try XCTUnwrap(SourceTextCodec.decode(Data()))
        XCTAssertEqual(emptyDecoded.editorText, "")
        XCTAssertFalse(emptyDecoded.profile.hasUTF8BOM)
        XCTAssertEqual(emptyDecoded.profile.preferredLineEnding, .lf)
        XCTAssertFalse(emptyDecoded.profile.hasTrailingNewline)

        let bomOnlyDecoded = try XCTUnwrap(SourceTextCodec.decode(Data(SourceTextCodec.utf8BOM)))
        XCTAssertEqual(bomOnlyDecoded.editorText, "")
        XCTAssertTrue(bomOnlyDecoded.profile.hasUTF8BOM)
        XCTAssertFalse(bomOnlyDecoded.profile.hasTrailingNewline)
    }

    func testDecodeRejectsInvalidUTF8WithoutLossyReplacement() {
        let invalidPayloads: [Data] = [
            Data([0x80]), // Stray continuation byte
            Data([0xFF, 0xFE, 0x61, 0x00]), // UTF-16LE BOM + "a"
            Data([0xC2]), // Truncated 2-byte sequence
            Data([0xE2, 0x82]), // Truncated 3-byte sequence
            Data([0xC0, 0xAF]), // Overlong '/'
            Data([0xED, 0xA0, 0x80]), // UTF-16 lone surrogate U+D800
            Data([0x63, 0x61, 0x66, 0xE9]), // Latin-1 "café"
            Data([0xEF, 0xBB, 0xBF, 0x80]), // Valid UTF-8 BOM followed by invalid byte
            Data([0xC2, 0x0D, 0x0A]) // Incomplete multibyte sequence before CRLF
        ]

        for payload in invalidPayloads {
            XCTAssertNil(
                SourceTextCodec.decode(payload),
                "Expected strict UTF-8 decode to reject invalid byte sequence \(Array(payload))."
            )
        }
    }

    // MARK: - Byte-Exact Preservation

    func testNoOpEditReturnsExactBaseBytesIncludingSlicedData() throws {
        var raw = Data(SourceTextCodec.utf8BOM)
        raw.append(Data("---\r\ntitle: Cafe\u{0301}  \r\n---\n\nParagraph with trailing spaces   \r\nFinal line without newline".utf8))

        // Wrap inside a larger Data and slice so baseRawData has a non-zero startIndex.
        var padded = Data([0x00, 0x01, 0x02, 0x03])
        padded.append(raw)
        padded.append(Data([0x04, 0x05]))
        let sliced = padded[4..<(4 + raw.count)]

        let decoded = try XCTUnwrap(SourceTextCodec.decode(sliced))
        let encoded = SourceTextCodec.encode(
            editedText: decoded.editorText,
            baseEditorText: decoded.editorText,
            baseRawData: sliced,
            profile: decoded.profile
        )
        XCTAssertEqual(encoded, raw)
    }

    func testPreservesUTF8BOMAndUniformLineEndingsAcrossEdits() throws {
        let raw = Data(SourceTextCodec.utf8BOM) + Data("# Plan\r\n\r\nStep one\r\nStep two\r\n".utf8)
        let decoded = try XCTUnwrap(SourceTextCodec.decode(raw))

        let edited = "# Plan\n\nStep one\nStep 1.5\nStep two (updated)\n"
        let encoded = SourceTextCodec.encode(
            editedText: edited,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )

        let expected = Data(SourceTextCodec.utf8BOM) + Data("# Plan\r\n\r\nStep one\r\nStep 1.5\r\nStep two (updated)\r\n".utf8)
        XCTAssertEqual(encoded, expected)

        // Deleting all content in a BOM file preserves the UTF-8 BOM.
        let cleared = SourceTextCodec.encode(
            editedText: "",
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )
        XCTAssertEqual(cleared, Data(SourceTextCodec.utf8BOM))
    }

    func testPreservesMixedLineEndingsOnUntouchedAndReplacedLines() throws {
        let raw = Data("Header\r\nBody LF\nClassic CR\rFooter\r\n".utf8)
        let decoded = try XCTUnwrap(SourceTextCodec.decode(raw))
        XCTAssertTrue(decoded.profile.hasMixedLineEndings)
        XCTAssertEqual(decoded.profile.preferredLineEnding, .crlf)

        // Replace the LF line and insert a new line before Footer.
        let edited = "Header\nBody LF updated\nClassic CR\nInserted line\nFooter\n"
        let encoded = SourceTextCodec.encode(
            editedText: edited,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )

        let expected = Data("Header\r\nBody LF updated\nClassic CR\rInserted line\r\nFooter\r\n".utf8)
        XCTAssertEqual(encoded, expected)
    }

    func testPreservesTrailingSpacesFrontmatterAndCodeBlocks() throws {
        let rawString = [
            "---",
            "title: Rollout Plan  ",
            "tags: [ops, db]",
            "---",
            "",
            "Line with hard break  ",
            "",
            "```swift",
            "\tlet keepTabs = true   ",
            "    ",
            "```",
            "",
            "Editable summary."
        ].joined(separator: "\r\n") + "\r\n"
        let raw = Data(rawString.utf8)
        let decoded = try XCTUnwrap(SourceTextCodec.decode(raw))

        let edited = decoded.editorText.replacingOccurrences(of: "Editable summary.", with: "Updated summary.")
        let encoded = SourceTextCodec.encode(
            editedText: edited,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )

        let expectedString = rawString.replacingOccurrences(of: "Editable summary.", with: "Updated summary.")
        XCTAssertEqual(encoded, Data(expectedString.utf8))
    }

    func testPreservesAbsenceAndExplicitAdditionOrRemovalOfFinalNewline() throws {
        let rawNoEOF = Data("Alpha\r\nBeta".utf8)
        let decodedNoEOF = try XCTUnwrap(SourceTextCodec.decode(rawNoEOF))
        XCTAssertFalse(decodedNoEOF.profile.hasTrailingNewline)

        // Edit last line without adding a final newline.
        let editedStillNoEOF = SourceTextCodec.encode(
            editedText: "Alpha\nBeta revised",
            baseEditorText: decodedNoEOF.editorText,
            baseRawData: rawNoEOF,
            profile: decodedNoEOF.profile
        )
        XCTAssertEqual(editedStillNoEOF, Data("Alpha\r\nBeta revised".utf8))

        // Append a line without a final newline -> prior last line gets CRLF, new last line has none.
        let appendedNoEOF = SourceTextCodec.encode(
            editedText: "Alpha\nBeta\nGamma",
            baseEditorText: decodedNoEOF.editorText,
            baseRawData: rawNoEOF,
            profile: decodedNoEOF.profile
        )
        XCTAssertEqual(appendedNoEOF, Data("Alpha\r\nBeta\r\nGamma".utf8))

        // Explicitly add a final newline -> encoded with preferred CRLF.
        let addedEOF = SourceTextCodec.encode(
            editedText: "Alpha\nBeta\n",
            baseEditorText: decodedNoEOF.editorText,
            baseRawData: rawNoEOF,
            profile: decodedNoEOF.profile
        )
        XCTAssertEqual(addedEOF, Data("Alpha\r\nBeta\r\n".utf8))

        // Explicitly remove an existing final newline.
        let rawWithEOF = Data("Alpha\r\nBeta\r\n".utf8)
        let decodedWithEOF = try XCTUnwrap(SourceTextCodec.decode(rawWithEOF))
        let removedEOF = SourceTextCodec.encode(
            editedText: "Alpha\nBeta",
            baseEditorText: decodedWithEOF.editorText,
            baseRawData: rawWithEOF,
            profile: decodedWithEOF.profile
        )
        XCTAssertEqual(removedEOF, Data("Alpha\r\nBeta".utf8))
    }

    func testByteComparisonsPreserveDecomposedUnicodeAndDetectCanonicalChanges() throws {
        let nfdCafe = "cafe\u{0301}" // 63 61 66 65 CC 81
        let nfcCafe = "caf\u{00E9}" // 63 61 66 C3 A9
        let nfdNaive = "nai\u{0308}ve"

        // Sanity check: Swift String == treats NFD and NFC as equal, while byte comparison does not.
        XCTAssertEqual(nfdCafe, nfcCafe)
        XCTAssertFalse(SourceTextCodec.utf8BytesEqual(nfdCafe, nfcCafe))

        let raw = Data("\(nfdCafe)\r\n\(nfdNaive)\r\nnotes\r\n".utf8)
        let decoded = try XCTUnwrap(SourceTextCodec.decode(raw))

        // 1. Editing another line keeps decomposed Unicode bytes verbatim.
        let editedOtherLine = "\(nfdCafe)\n\(nfdNaive)\nupdated notes\n"
        let encodedPreserved = SourceTextCodec.encode(
            editedText: editedOtherLine,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )
        XCTAssertEqual(encodedPreserved, Data("\(nfdCafe)\r\n\(nfdNaive)\r\nupdated notes\r\n".utf8))

        // 2. Changing NFD to NFC on line 1 (canonically equal!) must emit the new NFC bytes
        // while keeping line 2's untouched NFD bytes intact.
        let editedCanonicalOnly = "\(nfcCafe)\n\(nfdNaive)\nnotes\n"
        let encodedCanonicalChange = SourceTextCodec.encode(
            editedText: editedCanonicalOnly,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )
        XCTAssertEqual(encodedCanonicalChange, Data("\(nfcCafe)\r\n\(nfdNaive)\r\nnotes\r\n".utf8))

        // 3. A document containing both NFC and NFD forms on distinct lines keeps each distinct.
        let bothRaw = Data("\(nfcCafe)\n\(nfdCafe)\r\ntail\n".utf8)
        let bothDecoded = try XCTUnwrap(SourceTextCodec.decode(bothRaw))
        let bothEncoded = SourceTextCodec.encode(
            editedText: "\(nfcCafe)\n\(nfdCafe)\ntail2\n",
            baseEditorText: bothDecoded.editorText,
            baseRawData: bothRaw,
            profile: bothDecoded.profile
        )
        XCTAssertEqual(bothEncoded, Data("\(nfcCafe)\n\(nfdCafe)\r\ntail2\n".utf8))
    }

    func testUnnormalizedCRLFInEditedTextNeverProducesDoubledCR() throws {
        let raw = Data("First\r\nSecond\r\n".utf8)
        let decoded = try XCTUnwrap(SourceTextCodec.decode(raw))

        let pastedCRLF = "First\r\nInserted\r\nSecond\r\n"
        let encoded = SourceTextCodec.encode(
            editedText: pastedCRLF,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )
        XCTAssertEqual(encoded, Data("First\r\nInserted\r\nSecond\r\n".utf8))
    }

    func testLargeDocumentAndBudgetExceededEditsRoundTripCleanly() throws {
        let lineCount = 4_000
        let baseLines = (0..<lineCount).map { "Line \($0): benchmark prose for neon ink." }
        let raw = Data(baseLines.joined(separator: "\r\n").appending("\r\n").utf8)
        let decoded = try XCTUnwrap(SourceTextCodec.decode(raw))

        // Scattered edit in a large CRLF document.
        var scatteredLines = baseLines
        scatteredLines[12] = "Line 12: edited near top."
        scatteredLines[lineCount - 15] = "Line \(lineCount - 15): edited near bottom."
        let scatteredEdited = scatteredLines.joined(separator: "\n") + "\n"
        let scatteredEncoded = SourceTextCodec.encode(
            editedText: scatteredEdited,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )
        XCTAssertEqual(scatteredEncoded, Data(scatteredLines.joined(separator: "\r\n").appending("\r\n").utf8))

        // Complete rewrite exceeding Myers edit budget still falls back cleanly and round-trips exactly.
        let rewrittenLines = (0..<2_600).map { "Completely rewritten line #\($0)" }
        let rewrittenEdited = rewrittenLines.joined(separator: "\n") + "\n"
        let rewrittenEncoded = SourceTextCodec.encode(
            editedText: rewrittenEdited,
            baseEditorText: decoded.editorText,
            baseRawData: raw,
            profile: decoded.profile
        )
        XCTAssertEqual(rewrittenEncoded, Data(rewrittenLines.joined(separator: "\r\n").appending("\r\n").utf8))
    }

    func testRewriteBeyondTheEditBudgetKeepsUntouchedLineEndings() throws {
        func document(_ middle: [String]) -> Data {
            Data(("Top LF\nTop CR\r" + middle.map { $0 + "\r\n" }.joined() + "End CR\rEnd LF\n").utf8)
        }
        let raw = document((0..<4_000).map { "Line \($0)" })
        let decoded = try XCTUnwrap(SourceTextCodec.decode(raw))
        let rewritten = (0..<2_600).map { "Rewritten \($0)" }
        let edited = (["Top LF", "Top CR"] + rewritten + ["End CR", "End LF"]).joined(separator: "\n") + "\n"
        let encoded = SourceTextCodec.encode(
            editedText: edited, baseEditorText: decoded.editorText, baseRawData: raw, profile: decoded.profile
        )
        XCTAssertEqual(encoded, document(rewritten))
    }

    func testSourceEncodingProfileNormalizesMixedFlagAndDecodesMinimalAndFullV1Payloads() throws {
        // Explicit init cannot produce inconsistent hasMixedLineEndings with zero or single-style counts.
        let zeroCountProfile = SourceEncodingProfile(
            hasUTF8BOM: true,
            preferredLineEnding: .lf,
            lfCount: 0,
            crlfCount: 0,
            crCount: 0
        )
        XCTAssertFalse(zeroCountProfile.hasMixedLineEndings)

        let singleStyleProfile = SourceEncodingProfile(
            hasUTF8BOM: false,
            preferredLineEnding: .crlf,
            lfCount: 0,
            crlfCount: 4,
            crCount: 0
        )
        XCTAssertFalse(singleStyleProfile.hasMixedLineEndings)

        let derivedMixedProfile = SourceEncodingProfile(
            hasUTF8BOM: false,
            preferredLineEnding: .crlf,
            lfCount: 2,
            crlfCount: 3,
            crCount: 0
        )
        XCTAssertTrue(derivedMixedProfile.hasMixedLineEndings)

        // Full v1 JSON round-trip preserves all fields.
        let encoded = try JSONEncoder().encode(derivedMixedProfile)
        let decodedFull = try JSONDecoder().decode(SourceEncodingProfile.self, from: encoded)
        XCTAssertEqual(decodedFull, derivedMixedProfile)

        // Minimal JSON omitting optional diagnostic count/trailing fields still decodes cleanly.
        let minimalJSON = Data(#"{"hasUTF8BOM":true,"preferredLineEnding":"crlf","hasMixedLineEndings":true}"#.utf8)
        let decodedMinimal = try JSONDecoder().decode(SourceEncodingProfile.self, from: minimalJSON)
        XCTAssertTrue(decodedMinimal.hasUTF8BOM)
        XCTAssertEqual(decodedMinimal.preferredLineEnding, .crlf)
        XCTAssertTrue(decodedMinimal.hasMixedLineEndings)
        XCTAssertEqual(try JSONDecoder().decode(SourceEncodingProfile.self, from: JSONEncoder().encode(decodedMinimal)), decodedMinimal)
        XCTAssertFalse(decodedMinimal.hasTrailingNewline)
        XCTAssertNil(decodedMinimal.trailingLineEnding)
        XCTAssertEqual(decodedMinimal.lfCount, 0)
        XCTAssertEqual(decodedMinimal.crlfCount, 0)
        XCTAssertEqual(decodedMinimal.crCount, 0)

        // Negative line-ending counts are rejected fail-closed on decode.
        for field in ["lfCount", "crlfCount", "crCount"] {
            let json = Data(#"{"hasUTF8BOM":false,"preferredLineEnding":"lf","\#(field)":-1}"#.utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(SourceEncodingProfile.self, from: json)) { error in
                guard case DecodingError.dataCorrupted(let context) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(context.debugDescription, "SourceEncodingProfile \(field) must be non-negative.")
            }
        }
    }
}
