import Foundation
@testable import NeonInkCore
import XCTest

@MainActor
final class MarkdownTagInsertionTests: XCTestCase {
    func testAppendsAParagraphOrJoinsAPlainTagLineWithoutReformatting() async throws {
        let notes = [
            ("", "#sky"),
            ("A night in Reykjavík 🌙", "A night in Reykjavík 🌙\n\n#sky"),
            ("North\n", "North\n\n#sky\n"),
            ("North\n\n", "North\n\n#sky\n"),
            ("# Trip\n\n#travel/iceland #water   \n\n", "# Trip\n\n#travel/iceland #water #sky   \n\n"),
            ("#trip and a story", "#trip and a story\n\n#sky"),
            ("---\ntags: [travel, trip]\n---\n", "---\ntags: [travel, trip]\n---\n\n#sky\n"),
            ("---\ntags: [travel]\n---", "---\ntags: [travel]\n---\n\n#sky"),
            ("    #sky\n", "    #sky\n\n#sky\n"),
            ("#sky/blue\n", "#sky/blue #sky\n")
        ]
        for (before, after) in notes {
            let insertion = try await MarkdownTagInsertion.make(tag: "#sky", in: before)
            let updated = (before as NSString).replacingCharacters(in: NSRange(location: insertion.offset, length: 0), with: insertion.text)
            XCTAssertEqual(Array(updated.utf8), Array(after.utf8), before)
        }
    }

    func testRejectsDuplicatesInvalidNamesAndTagsThatWouldNotBeFound() async throws {
        for (before, tag, expected) in [
            ("---\ntags: [Travel/ICELAND]\n---\n# Trip", "#travel/iceland", MarkdownTagInsertion.Failure.duplicate),
            ("A #Café today.", "cafe\u{301}", .duplicate),
            ("", "a name", .invalid),
            ("", "tag\n#other", .invalid),
            ("", "#122", .invalid),
            ("", "travel//sea", .invalid),
            ("~~~swift\nlet lights = 1", "sky", .placement),
            ("<!--\n#hidden", "sky", .placement),
            ("---\ntags: [one]", "sky", .placement)
        ] {
            do {
                _ = try await MarkdownTagInsertion.make(tag: tag, in: before)
                XCTFail("Accepted \(tag) in \(before)")
            } catch let error as MarkdownTagInsertion.Failure {
                XCTAssertEqual(error, expected, before)
            }
        }
    }
}
