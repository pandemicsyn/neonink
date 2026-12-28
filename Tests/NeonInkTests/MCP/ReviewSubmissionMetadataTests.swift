import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewSubmissionMetadataTests: XCTestCase {
    private let sampleUUID = "550e8400-e29b-41d4-a716-446655440000"
    private let sampleUUIDUpper = "550E8400-E29B-41D4-A716-446655440000"

    func testCanonicalPairsDeriveActionsAndRoundTripWithoutURLs() throws {
        let session = try XCTUnwrap(ReviewSessionReference(provider: " Codex ", id: sampleUUIDUpper))
        XCTAssertEqual(session.provider, "codex")
        XCTAssertEqual(session.id, sampleUUID)
        XCTAssertEqual(session.codexURL?.absoluteString, "codex://threads/\(sampleUUID)")
        XCTAssertNil(session.claudeResumeCommand)
        let data = try JSONEncoder().encode(session)
        XCTAssertEqual(try JSONDecoder().decode(ReviewSessionReference.self, from: data), session)
        let stored = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(stored, ["provider": "codex", "id": sampleUUID])
        for provider in ["claude-code", "CLAUDE"] {
            let claude = try XCTUnwrap(ReviewSessionReference(provider: provider, id: sampleUUIDUpper))
            XCTAssertEqual(claude.claudeResumeCommand, "claude --resume \(sampleUUID)")
            XCTAssertNil(claude.codexURL)
        }
        for value in ["", " ", "a:b", "--flag", "id\u{202E}", "a\0b", "abc\nx", "abcé", "https://evil.example"] {
            XCTAssertNil(ReviewSessionReference(provider: value, id: sampleUUID))
            XCTAssertNil(ReviewSessionReference(provider: "codex", id: value))
        }
    }

    func testOnlyHyphenatedUUIDsEnableSessionActions() throws {
        let mixed = try XCTUnwrap(ReviewSessionReference(provider: "codex", id: "550e8400-E29B-41d4-A716-446655440000"))
        XCTAssertEqual(mixed.id, sampleUUID)
        XCTAssertNotNil(mixed.codexURL)
        for id in [
            sampleUUID.replacingOccurrences(of: "-", with: ""),
            "550e840-0e29b-41d4-a716-446655440000",
            "550e8400-e29b-41d4-a716-44665544000g",
            String(repeating: "Z", count: 36)
        ] {
            let codex = try XCTUnwrap(ReviewSessionReference(provider: "codex", id: id))
            XCTAssertEqual(codex.id, id)
            XCTAssertNil(codex.codexURL)
            XCTAssertNil(try XCTUnwrap(ReviewSessionReference(provider: "claude", id: id)).claudeResumeCommand)
        }
    }

    func testLegacyMetadataKeepsProseWithoutInferringMissingSessionFields() throws {
        for raw in [#"{"id":"x"}"#, #"{"provider":"codex"}"#, #"{"url":"codex://threads/\#(sampleUUID)"}"#] {
            let data = Data(#"{"title":" Plan ","session":\#(raw)}"#.utf8)
            let metadata = try JSONDecoder().decode(ReviewSubmissionMetadata.self, from: data)
            XCTAssertEqual(metadata.title, "Plan")
            XCTAssertNil(metadata.session)
        }
    }

    func testMetadataSanitizesControlsVisualSpoofingBoundsUTF8AndCollapsesEmpties() {
        let dirtyTitle = "  Plan\r\nUpdate\t\u{0000}\u{001B}[31m\u{202E}Rollback\u{180E}\u{200B}\u{FEFF}\u{E0041}  "
        let dirtyMessage = "  First line\r\nSecond line\rThird\tline \u{0007}\u{007F}\u{0085}\u{2066}spoof\u{2069}\u{2028}\u{2029}\u{3164}  "
        let dirtyAgent = "  Codex\nCLI\u{200F}\u{00AD}  "

        let meta = ReviewSubmissionMetadata(
            title: dirtyTitle,
            message: dirtyMessage,
            agent: dirtyAgent,
            session: ReviewSessionReference(provider: "codex", id: sampleUUID)
        )

        XCTAssertFalse(meta.isEmpty)
        XCTAssertEqual(meta.title, "Plan Update [31mRollback")
        XCTAssertEqual(meta.message, "First line\nSecond line\nThird line spoof")
        XCTAssertEqual(meta.agent, "Codex CLI")
        XCTAssertEqual(meta.session?.codexURL?.absoluteString, "codex://threads/\(sampleUUID)")
        // Separators between visible text cannot be removed by trimming alone.
        XCTAssertEqual(ReviewSubmissionMetadata(message: "Alpha\u{2028}Beta\u{2029}Gamma").message, "AlphaBetaGamma")

        // Multi-byte UTF-8 bounding respects exact byte caps on Character boundaries.
        let longTitle = String(repeating: "あ", count: 60) // 180 UTF-8 bytes
        let longMessage = String(repeating: "🚀", count: 300) // 1200 UTF-8 bytes
        let longAgent = String(repeating: "é", count: 60) // 120 UTF-8 bytes

        let bounded = ReviewSubmissionMetadata(
            title: longTitle,
            message: longMessage,
            agent: longAgent
        )
        XCTAssertEqual(bounded.title?.utf8.count, 159) // 53 * 3 <= 160
        XCTAssertEqual(bounded.message?.utf8.count, 1000) // 250 * 4 == 1000
        XCTAssertEqual(bounded.agent?.utf8.count, 80) // 40 * 2 == 80
        // A bare "e" would fit in the last byte, but its accent would not.
        let asciiPrefix = String(repeating: "a", count: 159)
        XCTAssertEqual(ReviewSubmissionMetadata(title: asciiPrefix + "e\u{301}").title, asciiPrefix)

        // Empty, whitespace-only, control-only, and invalid-session fields collapse to nil / isEmpty.
        let empty = ReviewSubmissionMetadata(
            title: "   \t\r\n  ",
            message: "\u{0000}\u{202E}\u{200B}",
            agent: "  ",
            session: ReviewSessionReference(provider: "codex", id: "https://evil.example")
        )
        XCTAssertTrue(empty.isEmpty)
        XCTAssertNil(empty.title)
        XCTAssertNil(empty.message)
        XCTAssertNil(empty.agent)
        XCTAssertNil(empty.session)
    }
}
