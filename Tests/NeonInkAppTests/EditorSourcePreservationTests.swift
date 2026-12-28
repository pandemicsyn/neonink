import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import XCTest

@MainActor
final class EditorSourcePreservationTests: XCTestCase {
    func testMergeKeepsDraftBytesOnBothSidesOfSavedChange() throws {
        for (context, ending) in [("café", ""), ("cafe\u{301}", "\n"), ("cafe\u{301}", "")] {
            let draft = "\(context)\nLocal\n\(context)"
            let disk = "café\nDisk\ncafé\(ending)"
            let diff = DocumentDiffEngine.diff(
                prior: draft, current: disk, format: .markdown, limits: DocumentDiffLimits(contextLines: 1)
            )
            let snapshot = EditorConflictDiffSnapshot(
                inputPair: .init(draftText: draft, diskText: disk), result: diff
            )
            let hunk = try XCTUnwrap(diff.hunks.first)
            let merged = try XCTUnwrap(
                EditorConflictMerger.applyDiskHunk(hunk, from: snapshot, toDraft: draft, diskText: disk)
            )
            XCTAssertEqual(Data(merged.utf8), Data("\(context)\nDisk\n\(context)".utf8))
        }
    }

    func testFirstSaveKeepsAdjacentLineBreaksDistinct() throws {
        for (original, expected) in [
            ("a\rb\nc\n", "a\r\r\nc\n"),
            ("a\nb\nc\n", "a\n\nc\n"),
            ("a\rb\rc\r", "a\r\rc\r"),
            ("a\r\nb\r\nc\r\n", "a\r\n\r\nc\r\n"),
            ("a\rdelete\n\nc\n", "a\r\r\nc\n")
        ] {
            let raw = Data(original.utf8)
            let base = try XCTUnwrap(SourceTextCodec.decode(raw))
            let saved = SourceTextCodec.encode(
                editedText: "a\n\nc\n", baseEditorText: base.editorText, baseRawData: raw, profile: base.profile
            )
            XCTAssertEqual(saved, Data(expected.utf8))
            XCTAssertEqual(SourceTextCodec.decode(saved)?.editorText, "a\n\nc\n")
        }
    }

    func testDeletedSelectionDoesNotJumpToAnotherOccurrence() {
        let old = "keep fox\nremove fox\n"
        let selection = EditorSelection(location: 16, length: 3)
        for updated in ["keep fox\nremove \n", "keep fox\nremove cat\n", "keep fox\nremove cats changed\n"] {
            XCTAssertEqual(EditorSourceChange(from: old, to: updated).remap(selection), EditorSelection(location: 16))
        }
        XCTAssertEqual(EditorSourceChange(from: old, to: old).remap(selection), selection)
        XCTAssertEqual(EditorSourceChange(from: old, to: "").remap(selection), EditorSelection())
    }

    func testDeletingWholeParagraphDoesNotRecoverDuplicateOutsideEdit() {
        let change = EditorSourceChange(from: "fox\nkeep\nfox\nend", to: "fox\nkeep\nend")
        XCTAssertEqual(change.offset(10), 9)
        XCTAssertEqual(change.remap(EditorSelection(location: 9, length: 3)), EditorSelection(location: 9))
    }

    func testReloadRequiresUniqueSurvivorBetweenDisjointEdits() {
        let selection = EditorSelection(location: 2, length: 3)
        let old = "A\nfox\nB"
        let updated = "Longer\nfox\nC"
        let change = EditorSourceChange(from: old, to: updated)
        XCTAssertEqual(change.remap(selection), EditorSelection(location: 7, length: 3))
        XCTAssertEqual(change.offset(3), 8)
        for (before, after) in [(old, "D\nfox fox\nC"), ("A\nfox fox\nB", updated)] {
            let ambiguous = EditorSourceChange(from: before, to: after)
            XCTAssertEqual(ambiguous.remap(selection), EditorSelection())
        }
    }

    func testPartialDeletionKeepsOnlySurvivingSelection() {
        let change = EditorSourceChange(from: "abcDEFghi", to: "abcXghi")
        XCTAssertEqual(change.remap(EditorSelection(location: 1, length: 4)), EditorSelection(location: 1, length: 2))
        XCTAssertEqual(change.remap(EditorSelection(location: 4, length: 4)), EditorSelection(location: 4, length: 2))
    }

    func testSharedPrefixInsertionKeepsOriginalEvenWithEarlierDuplicate() {
        let old = "Line 3 🌊\nLine 3 🌊\n"
        let updated = "Line 3 🌊\nLine 2 🐚\nLine 3 🌊\n"
        let selected = EditorSelection((old as NSString).range(of: "Line 3 🌊", options: .backwards))
        let expected = (updated as NSString).range(of: "Line 3 🌊", options: .backwards)
        XCTAssertEqual(EditorSourceChange(from: old, to: updated).remap(selected).nsRange, expected)
    }
}
