import Foundation
@testable import NeonInkCore
import XCTest

final class ReviewSubmissionMetadataTests: XCTestCase {
    private let sampleUUID = "550e8400-e29b-41d4-a716-446655440000"
    private let sampleUUIDUpper = "550E8400-E29B-41D4-A716-446655440000"
    private let otherUUID = "0194b1c2-3d4e-7f5a-8b9c-0d1e2f3a4b5c"

    // MARK: - Codex Session Canonicalization & Inference

    func testCodexBareUUIDAndCanonicalLinkCanonicalizeEquallyAndExposeCodexURL() throws {
        let fromBareUUID = ReviewSessionReference(provider: "  Codex  ", id: " \(sampleUUIDUpper)\n")
        let fromLinkOnly = ReviewSessionReference(url: "  codex://threads/\(sampleUUIDUpper)  ")
        let fromProviderAndLink = ReviewSessionReference(
            provider: "codex",
            url: "codex://threads/\(sampleUUID)"
        )
        let fromIDAndLink = ReviewSessionReference(
            id: sampleUUID,
            url: "codex://threads/\(sampleUUID)"
        )
        let fromAllThree = ReviewSessionReference(
            provider: "codex",
            id: sampleUUID,
            url: "codex://threads/\(sampleUUID)"
        )

        let expectedURLString = "codex://threads/\(sampleUUID)"
        for ref in [fromBareUUID, fromLinkOnly, fromProviderAndLink, fromIDAndLink, fromAllThree] {
            XCTAssertFalse(ref.isEmpty)
            XCTAssertEqual(ref.provider, "codex")
            XCTAssertEqual(ref.id, sampleUUID)
            XCTAssertEqual(ref.url, expectedURLString)
            XCTAssertEqual(ref.codexURL?.absoluteString, expectedURLString)
            XCTAssertNil(ref.claudeResumeCommand)
        }

        XCTAssertEqual(fromBareUUID, fromLinkOnly)
        XCTAssertEqual(fromBareUUID, fromProviderAndLink)
        XCTAssertEqual(fromBareUUID, fromIDAndLink)
        XCTAssertEqual(fromBareUUID, fromAllThree)
        XCTAssertEqual(fromBareUUID.hashValue, fromLinkOnly.hashValue)

        // Codable round-trip preserves exact canonical values.
        let encoded = try JSONEncoder().encode(fromBareUUID)
        let decoded = try JSONDecoder().decode(ReviewSessionReference.self, from: encoded)
        XCTAssertEqual(decoded, fromBareUUID)
        XCTAssertEqual(decoded.codexURL?.absoluteString, expectedURLString)
    }

    func testCodexRejectsMismatchesAndUntrustedOrVariantURLs() throws {
        // Mismatched UUID between id and url.
        let idMismatch = ReviewSessionReference(
            provider: "codex",
            id: sampleUUID,
            url: "codex://threads/\(otherUUID)"
        )
        XCTAssertTrue(idMismatch.isEmpty)
        XCTAssertNil(idMismatch.codexURL)
        XCTAssertNil(idMismatch.url)

        let idMismatchNoProvider = ReviewSessionReference(
            id: sampleUUID,
            url: "codex://threads/\(otherUUID)"
        )
        XCTAssertTrue(idMismatchNoProvider.isEmpty)
        XCTAssertNil(idMismatchNoProvider.codexURL)

        // Non-UUID id with Codex link.
        let nonUUIDIDMismatch = ReviewSessionReference(
            provider: "codex",
            id: "sess_123",
            url: "codex://threads/\(sampleUUID)"
        )
        XCTAssertTrue(nonUUIDIDMismatch.isEmpty)
        XCTAssertNil(nonUUIDIDMismatch.codexURL)

        // Mismatched provider with Codex link.
        let providerMismatchClaude = ReviewSessionReference(
            provider: "claude-code",
            id: sampleUUID,
            url: "codex://threads/\(sampleUUID)"
        )
        XCTAssertTrue(providerMismatchClaude.isEmpty)
        XCTAssertNil(providerMismatchClaude.codexURL)
        XCTAssertNil(providerMismatchClaude.claudeResumeCommand)
        XCTAssertNil(providerMismatchClaude.url)

        let providerMismatchOther = ReviewSessionReference(
            provider: "opencode",
            url: "codex://threads/\(sampleUUID)"
        )
        XCTAssertTrue(providerMismatchOther.isEmpty)
        XCTAssertNil(providerMismatchOther.codexURL)

        let invalidProviderWithCodexLink = ReviewSessionReference(
            provider: "bad provider!",
            url: "codex://threads/\(sampleUUID)"
        )
        XCTAssertTrue(invalidProviderWithCodexLink.isEmpty)
        XCTAssertNil(invalidProviderWithCodexLink.codexURL)

        // Disallowed Codex routes, query/fragment/userinfo/ports/encoded/arbitrary URLs.
        let invalidURLs = [
            "codex://threads/new",
            "codex://threads/\(sampleUUID)?foo=bar",
            "codex://threads/\(sampleUUID)#section",
            "codex://user@threads/\(sampleUUID)",
            "codex://user:pass@threads/\(sampleUUID)",
            "codex://threads:443/\(sampleUUID)",
            "codex://threads/%3550e8400-e29b-41d4-a716-446655440000",
            "codex://threads/\(sampleUUID)%2fextra",
            "codex://threads/\(sampleUUID)/",
            "codex://threads/\(sampleUUID)/messages",
            "codex://threads/..",
            "codex://settings",
            "codex://new",
            "CODEX://threads/\(sampleUUID)",
            "codex://THREADS/\(sampleUUID)",
            "codex:///threads/\(sampleUUID)",
            "https://codex.openai.com/threads/\(sampleUUID)",
            "http://example.com/\(sampleUUID)",
            "file:///etc/passwd",
            "javascript:alert(1)",
            "ssh://host/threads/\(sampleUUID)",
            "codex://threads/\(sampleUUID)\u{0000}",
            "codex://threads/\(sampleUUID)\u{202E}"
        ]

        for badURL in invalidURLs {
            let linkOnly = ReviewSessionReference(url: badURL)
            XCTAssertTrue(linkOnly.isEmpty, "Expected empty for link-only bad URL: \(badURL)")
            XCTAssertNil(linkOnly.url, "URL must be rejected: \(badURL)")
            XCTAssertNil(linkOnly.codexURL, "codexURL must be nil: \(badURL)")

            // Even when paired with provider="codex" and a valid UUID, a bad explicit URL is rejected
            // rather than silently synthesizing a canonical URL, keeping Codable round-trips invariant.
            let withCodexAndID = ReviewSessionReference(provider: "codex", id: sampleUUID, url: badURL)
            XCTAssertTrue(withCodexAndID.isEmpty, "Expected empty for codex + bad URL: \(badURL)")
            XCTAssertNil(withCodexAndID.url)
            XCTAssertNil(withCodexAndID.codexURL)

            let roundTripped = try JSONDecoder().decode(
                ReviewSessionReference.self,
                from: try JSONEncoder().encode(withCodexAndID)
            )
            XCTAssertEqual(roundTripped, withCodexAndID)
        }
    }

    // MARK: - Claude Code & Other Providers

    func testClaudeCodeAndOtherProviderCopyOnlySemantics() {
        let claudeCode = ReviewSessionReference(provider: "Claude-Code", id: sampleUUIDUpper)
        XCTAssertEqual(claudeCode.provider, "claude-code")
        XCTAssertEqual(claudeCode.id, sampleUUID)
        XCTAssertNil(claudeCode.url)
        XCTAssertNil(claudeCode.codexURL)
        XCTAssertEqual(claudeCode.claudeResumeCommand, "claude --resume \(sampleUUID)")

        let claudeShort = ReviewSessionReference(provider: "claude", id: sampleUUID)
        XCTAssertEqual(claudeShort.provider, "claude")
        XCTAssertEqual(claudeShort.id, sampleUUID)
        XCTAssertNil(claudeShort.url)
        XCTAssertNil(claudeShort.codexURL)
        XCTAssertEqual(claudeShort.claudeResumeCommand, "claude --resume \(sampleUUID)")

        // Non-UUID id for Claude Code stays copy-only (no resume command).
        let claudeOpaque = ReviewSessionReference(provider: "claude-code", id: "session_abc-123")
        XCTAssertEqual(claudeOpaque.provider, "claude-code")
        XCTAssertEqual(claudeOpaque.id, "session_abc-123")
        XCTAssertNil(claudeOpaque.claudeResumeCommand)
        XCTAssertNil(claudeOpaque.codexURL)

        // Arbitrary URL on Claude Code is stripped while safe provider + UUID survive.
        let claudeWithArbitraryURL = ReviewSessionReference(
            provider: "claude-code",
            id: sampleUUID,
            url: "https://claude.ai/chat/\(sampleUUID)"
        )
        XCTAssertEqual(claudeWithArbitraryURL.provider, "claude-code")
        XCTAssertEqual(claudeWithArbitraryURL.id, sampleUUID)
        XCTAssertNil(claudeWithArbitraryURL.url)
        XCTAssertNil(claudeWithArbitraryURL.codexURL)
        XCTAssertEqual(claudeWithArbitraryURL.claudeResumeCommand, "claude --resume \(sampleUUID)")

        // Other provider with safe opaque ID is copy-only and drops arbitrary URLs.
        let otherProvider = ReviewSessionReference(
            provider: "OpenCode",
            id: "ses_01JABC-def.9",
            url: "https://evil.example/session"
        )
        XCTAssertEqual(otherProvider.provider, "opencode")
        XCTAssertEqual(otherProvider.id, "ses_01JABC-def.9")
        XCTAssertNil(otherProvider.url)
        XCTAssertNil(otherProvider.codexURL)
        XCTAssertNil(otherProvider.claudeResumeCommand)

        // Bare UUID without provider does not guess Codex or Claude.
        let bareUUID = ReviewSessionReference(id: sampleUUID)
        XCTAssertNil(bareUUID.provider)
        XCTAssertEqual(bareUUID.id, sampleUUID)
        XCTAssertNil(bareUUID.url)
        XCTAssertNil(bareUUID.codexURL)
        XCTAssertNil(bareUUID.claudeResumeCommand)

        // Codex with non-UUID safe ID stays copy-only and does not open a URL.
        let codexNonUUID = ReviewSessionReference(provider: "codex", id: "thread_opaque_1")
        XCTAssertEqual(codexNonUUID.provider, "codex")
        XCTAssertEqual(codexNonUUID.id, "thread_opaque_1")
        XCTAssertNil(codexNonUUID.url)
        XCTAssertNil(codexNonUUID.codexURL)
    }

    func testMachineIDsAreNeverTruncatedAndRejectUnsafeOrControlCharacters() {
        // Exact bounds accepted.
        let exactProvider = String(repeating: "p", count: 64)
        let exactID = String(repeating: "a", count: 256)
        let atBounds = ReviewSessionReference(provider: exactProvider, id: exactID)
        XCTAssertEqual(atBounds.provider, exactProvider)
        XCTAssertEqual(atBounds.id, exactID)

        // Over-limit machine IDs rejected (never truncated).
        let overProvider = String(repeating: "p", count: 65)
        let overID = String(repeating: "a", count: 257)
        let overBounds = ReviewSessionReference(provider: overProvider, id: overID)
        XCTAssertNil(overBounds.provider)
        XCTAssertNil(overBounds.id)
        XCTAssertTrue(overBounds.isEmpty)

        // Shell metacharacters, flag-like prefixes, path traversal, URLs in id, and control/spoofing chars rejected.
        let unsafeIDs = [
            "\(sampleUUID); rm -rf /",
            "\(sampleUUID) && whoami",
            "claude --resume \(sampleUUID)",
            "--exec=evil",
            "-rf",
            "../secret",
            ".hidden",
            "a/b",
            "a:b",
            "codex://threads/\(sampleUUID)",
            "abc\u{0000}def",
            "abc\ndef",
            "abc\u{001B}[31mdef",
            "abc\u{202E}def",
            "abc\u{200B}def",
            "\u{000B}abc",
            "abc\u{0085}"
        ]
        for badID in unsafeIDs {
            let ref = ReviewSessionReference(provider: "opencode", id: badID)
            XCTAssertNil(ref.id, "Unsafe ID should be rejected: \(badID.debugDescription)")
            XCTAssertNil(ref.claudeResumeCommand)
            XCTAssertNil(ref.codexURL)
        }

        let unsafeProviders = [
            "bad provider",
            "-codex",
            ".codex",
            "codex/cli",
            "codex;id",
            "cod\u{202E}ex",
            "codex\u{0000}"
        ]
        for badProvider in unsafeProviders {
            let ref = ReviewSessionReference(provider: badProvider, id: "ses_1")
            XCTAssertNil(ref.provider, "Unsafe provider should be rejected: \(badProvider.debugDescription)")
            XCTAssertEqual(ref.id, "ses_1")
        }
    }

    // MARK: - Metadata Sanitization, Bounding, Empty Collapsing & Codable Parity

    func testMetadataSanitizesControlsVisualSpoofingBoundsUTF8AndCollapsesEmpties() {
        let dirtyTitle = "  Plan\r\nUpdate\t\u{0000}\u{001B}[31m\u{202E}Rollback\u{200B}\u{FEFF}\u{E0041}  "
        let dirtyMessage = "  First line\r\nSecond line\rThird\tline \u{0007}\u{007F}\u{0085}\u{2066}spoof\u{2069}\u{2028}\u{2029}\u{3164}  "
        let dirtyAgent = "  Codex\nCLI\u{200F}\u{00AD}  "

        let meta = ReviewSubmissionMetadata(
            title: dirtyTitle,
            message: dirtyMessage,
            agent: dirtyAgent,
            session: ReviewSessionReference(url: "codex://threads/\(sampleUUID)")
        )

        XCTAssertFalse(meta.isEmpty)
        XCTAssertEqual(meta.title, "Plan Update [31mRollback")
        XCTAssertEqual(meta.message, "First line\nSecond line\nThird line spoof")
        XCTAssertEqual(meta.agent, "Codex CLI")
        XCTAssertEqual(meta.session?.codexURL?.absoluteString, "codex://threads/\(sampleUUID)")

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

        // Empty, whitespace-only, control-only, and invalid-session fields collapse to nil / isEmpty.
        let empty = ReviewSubmissionMetadata(
            title: "   \t\r\n  ",
            message: "\u{0000}\u{202E}\u{200B}",
            agent: "  ",
            session: ReviewSessionReference(url: "https://evil.example")
        )
        XCTAssertTrue(empty.isEmpty)
        XCTAssertNil(empty.title)
        XCTAssertNil(empty.message)
        XCTAssertNil(empty.agent)
        XCTAssertNil(empty.session)
    }

    func testCodableDecodeEnforcesCanonicalizationAndRejectsUntrustedRawJSON() throws {
        let rawJSON = """
        {
          "title": "  Migration\\r\\nPlan\\u202E  ",
          "message": "   \\u200B  ",
          "agent": "Claude\\u0000 Code",
          "session": {
            "provider": "  CODEX ",
            "id": "\(sampleUUIDUpper)",
            "url": "codex://threads/\(sampleUUID)?injected=1"
          }
        }
        """

        let decoded = try JSONDecoder().decode(ReviewSubmissionMetadata.self, from: Data(rawJSON.utf8))
        XCTAssertEqual(decoded.title, "Migration Plan")
        XCTAssertNil(decoded.message)
        XCTAssertEqual(decoded.agent, "Claude Code")
        // Invalid query-bearing Codex URL rejected and empty session collapsed to nil.
        XCTAssertNil(decoded.session)

        // Round-trip stability after canonicalization.
        let reencoded = try JSONEncoder().encode(decoded)
        let redecoded = try JSONDecoder().decode(ReviewSubmissionMetadata.self, from: reencoded)
        XCTAssertEqual(redecoded, decoded)

        // Valid raw Codex link JSON infers missing provider and id on decode.
        let codexLinkJSON = """
        {
          "title": "Review Plan",
          "session": {
            "url": "codex://threads/\(sampleUUIDUpper)"
          }
        }
        """
        let decodedCodex = try JSONDecoder().decode(
            ReviewSubmissionMetadata.self,
            from: Data(codexLinkJSON.utf8)
        )
        XCTAssertEqual(decodedCodex.title, "Review Plan")
        XCTAssertEqual(decodedCodex.session?.provider, "codex")
        XCTAssertEqual(decodedCodex.session?.id, sampleUUID)
        XCTAssertEqual(decodedCodex.session?.url, "codex://threads/\(sampleUUID)")
        XCTAssertEqual(decodedCodex.session?.codexURL?.absoluteString, "codex://threads/\(sampleUUID)")
    }
}
