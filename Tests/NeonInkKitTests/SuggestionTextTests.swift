import Foundation
@testable import NeonInkKit
import XCTest

final class SuggestionTextTests: XCTestCase {
    private func clean(_ fill: String, _ before: String, _ after: String = "") -> String? {
        SuggestionText.clean("<fill>\(fill)</fill>", for: .init(before: before, after: after))
    }

    func testRequestIsLimitedToTheTextAroundTheCaret() throws {
        let text = String(repeating: "a", count: 3000) + " " + String(repeating: "b", count: 3000)
        let request = try XCTUnwrap(SuggestionRequest(text: text as NSString, caret: 3000))
        XCTAssertEqual(request.before.utf16.count, 1000)
        XCTAssertEqual(request.after.utf16.count, 500)
        XCTAssertFalse(request.before.contains("b"))

        let short = try XCTUnwrap(SuggestionRequest(text: "Hello, ", caret: 7))
        XCTAssertEqual(short, .init(before: "Hello, ", after: ""))
    }

    func testRequestKeepsEmojiWholeAtItsEdges() throws {
        let family = "👨‍👩‍👧"
        let text = "x" + String(repeating: family, count: 300) + " end\n" + String(repeating: family, count: 200)
        let caret = (text as NSString).range(of: "\n").location
        let request = try XCTUnwrap(SuggestionRequest(text: text as NSString, caret: caret))
        XCTAssertTrue(request.before.hasPrefix(family))
        XCTAssertTrue(request.after.hasSuffix(family))
        XCTAssertLessThanOrEqual(request.before.utf16.count, 1000)
        XCTAssertLessThanOrEqual(request.after.utf16.count, 500)
    }

    func testNoRequestInsideAWordOrBeforeTheFirstOne() {
        XCTAssertNil(SuggestionRequest(text: "server", caret: 3))
        XCTAssertNil(SuggestionRequest(text: "# ", caret: 2))
        XCTAssertNil(SuggestionRequest(text: "", caret: 0))
        XCTAssertNil(SuggestionRequest(text: "a", caret: 2))
        XCTAssertNotNil(SuggestionRequest(text: "ser. Next", caret: 3))
    }

    func testOnlyTaggedTextIsUsed() {
        let request = SuggestionRequest(before: "We should", after: "")
        XCTAssertEqual(SuggestionText.clean("Sure!\n<fill> go home</fill>", for: request), " go home")
        XCTAssertNil(SuggestionText.clean("I can help with that.", for: request))
        XCTAssertNil(SuggestionText.clean("<fill> go ho", for: request))
        XCTAssertNil(clean("", "We should"))
        XCTAssertNil(clean("  ", "We should"))
        XCTAssertNil(clean("\nA new line", "We should"))
        XCTAssertEqual(clean(" go home\nand rest", "We should"), " go home")
        XCTAssertEqual(clean(" go\u{7}\u{202E} home", "We should"), " go home")
    }

    func testRepeatedNeighborsAreDropped() {
        XCTAssertEqual(clean("server now", "Turn off the old ser"), "ver now")
        XCTAssertEqual(clean("ver now", "Turn off the old ser"), "ver now")
        XCTAssertEqual(clean("0 items", "There are 10"), "0 items")
        XCTAssertEqual(clean(" cancel the meeting", "We can"), " cancel the meeting")
        XCTAssertEqual(clean(" can cancel it", "We can"), " cancel it")
        XCTAssertEqual(clean(" stop here", "If they differ, "), "stop here")
        XCTAssertEqual(clean("2. Compare them", "1. Copy\n2. "), "Compare them")
        XCTAssertEqual(clean(" wipe and", "Then we should", " and recycle them"), " wipe")
        XCTAssertEqual(clean(" finish.", "Then we", "."), " finish")
        XCTAssertNil(clean("The next paragraph", "Done.\n", "\nThe next paragraph starts here."))
    }

    func testMissingSpaceBeforeANewWordIsRestored() {
        let words: Set = ["we", "switch", "server", "said", "can", "Open"]
        func joined(_ before: String, _ fill: String) -> String? {
            SuggestionText.clean("<fill>\(fill)</fill>", for: .init(before: before, after: "")) { words.contains($0) }
        }
        XCTAssertEqual(joined("Only then should we", "switch it on"), " switch it on")
        XCTAssertEqual(joined("the old ser", "ver"), "ver")
        XCTAssertEqual(joined("Priya", "said yes"), " said yes")
        XCTAssertEqual(joined("Kuber", "netes"), "netes", "Unknown words stay whole")
        XCTAssertEqual(joined("we", " switch"), " switch")
        XCTAssertEqual(joined("we", ", then"), ", then")
        XCTAssertEqual(joined("we ", "switch"), "switch")
        XCTAssertEqual(joined("We said", "Anna can"), " Anna can")
        XCTAssertEqual(joined("i", "Phone"), "Phone")
        XCTAssertEqual(joined("OpenAI can. Open", "AI said"), "AI said", "The note already spells it this way")
    }

    func testLongRepliesEndBetweenWords() throws {
        let result = try XCTUnwrap(clean(String(repeating: " word", count: 90), "One"))
        XCTAssertLessThanOrEqual(result.count, 200)
        XCTAssertTrue(result.hasSuffix(" word"))
    }
}
