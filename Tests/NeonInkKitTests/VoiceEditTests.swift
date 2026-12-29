import Foundation
import NeonInkKit
import XCTest

final class VoiceEditTests: XCTestCase {
    func testCursorUsesCharactersAndInsertReplacesSelection() throws {
        let note = "Title\n🌊 hello"
        let range = (note as NSString).range(of: "hello")
        let edit = try VoiceEdit(note: note, selection: range, transcript: "a wave")
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(edit.prompt.utf8)) as? [String: Any])
        XCTAssertEqual(payload["line"] as? Int, 2)
        XCTAssertEqual(payload["column"] as? Int, 3)
        XCTAssertEqual(payload["selection"] as? String, "hello")
        XCTAssertEqual(payload["note"] as? String, note)
        let change = try edit.replacement(for: #"{"insert":"**wave**"}"#)
        XCTAssertEqual(change.range, range)
        XCTAssertEqual(change.text, "**wave**")
        let deletion = try edit.replacement(for: #"{"insert":""}"#)
        XCTAssertEqual(deletion.range, range)
        XCTAssertEqual(deletion.text, "")
    }

    func testMovesATaskAndPreservesTheTextBetweenPassages() throws {
        let note = "# Tasks\n- [ ] Book train\n- [ ] Pack 🎒\n# Done\n"
        let edit = try VoiceEdit(note: note, selection: NSRange(location: 0, length: 0), transcript: "Move book train to done")
        let change = try edit.replacement(for: ##"{"edits":[{"find":"# Done","replace":"# Done\n- [x] Book train"},{"find":"- [ ] Book train\n","replace":""}]}"##)
        XCTAssertEqual((note as NSString).replacingCharacters(in: change.range, with: change.text), "# Tasks\n- [ ] Pack 🎒\n# Done\n- [x] Book train\n")
    }

    func testMatchCannotSplitAnAccentedCharacter() throws {
        let edit = try VoiceEdit(note: "cafe\u{301}", selection: NSRange(location: 0, length: 0), transcript: "tea")
        XCTAssertThrowsError(try edit.replacement(for: #"{"edits":[{"find":"cafe","replace":"tea"}]}"#))
    }

    func testInvalidOrAmbiguousEditsAreRejectedAsAUnit() throws {
        let edit = try VoiceEdit(note: "banana", selection: NSRange(location: 0, length: 0), transcript: "fruit")
        for response in [
            #"{"edits":[{"find":"ana","replace":"x"}]}"#,
            #"{"edits":[{"find":"ban","replace":"x"},{"find":"nana","replace":"y"}]}"#,
            #"{"edits":[{"find":"ban","replace":"x"},{"find":"missing","replace":"z"}]}"#,
            #"{"insert":"hello","edits":[]}"#, #"{"edits":[]}"#, #"{"insert":"partial"#, "Here is the note."
        ] { XCTAssertThrowsError(try edit.replacement(for: response), response) }
    }
}
